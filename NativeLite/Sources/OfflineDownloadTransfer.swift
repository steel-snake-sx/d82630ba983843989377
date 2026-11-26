import Foundation

enum OfflineDownloadFailure: LocalizedError {
    case http(Int, stage: String, host: String, retryAfter: TimeInterval?)
    case expired(String)
    case accessDenied(String)
    case invalidResponse(String)
    case qualityUnavailable(String)

    var errorDescription: String? {
        switch self {
        case let .http(code, stage, host, _): return "\(stage) · \(host): HTTP \(code)."
        case .expired(let stage): return "\(stage): срок действия ссылки истёк."
        case .accessDenied(let stage): return "\(stage): источник не разрешил офлайн-загрузку."
        case .invalidResponse(let stage): return "\(stage): неполные или некорректные медиаданные."
        case .qualityUnavailable(let quality): return "Источник не предоставил выбранное качество \(quality) для загрузки."
        }
    }

    var isExpired: Bool {
        if case .expired = self { return true }
        return false
    }

    var allowsRereadingPlaylist: Bool {
        switch self {
        case .expired: return true
        case .http(403, let stage, _, _): return stage != "плейлист"
        default: return false
        }
    }

    static func rejection(_ http: HTTPURLResponse, prefix: Data, stage: String, requestedURL: URL? = nil) -> Self? {
        let body = String(decoding: prefix, as: UTF8.self).lowercased()
        if body.contains("you don't have permissions to access offline downloads")
            || body.contains("you don’t have permissions to access offline downloads") {
            return .accessDenied(stage)
        }
        guard !(200...299).contains(http.statusCode) else { return nil }
        if [401, 403, 410].contains(http.statusCode),
           ["expiredtoken", "request has expired", "token expired", "signature expired", "url has expired"].contains(where: body.contains)
            || ([http.url, requestedURL].compactMap { $0 }.contains { hasExpired($0) }) {
            return .expired(stage)
        }
        let retry = http.value(forHTTPHeaderField: "Retry-After").flatMap { value -> TimeInterval? in
            if let seconds = Double(value), seconds.isFinite, seconds >= 0 { return seconds }
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            return format.date(from: value).map { max(0, $0.timeIntervalSinceNow) }
        }
        return .http(http.statusCode, stage: stage, host: http.url?.host ?? "CDN", retryAfter: retry)
    }

    private static func hasExpired(_ url: URL) -> Bool {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains {
            guard ["expires", "exp"].contains($0.name.lowercased()), let value = $0.value,
                  let seconds = TimeInterval(value), seconds >= 1_000_000_000 else { return false }
            return Date(timeIntervalSince1970: seconds) < Date()
        } == true
    }

    static func retryDelay(for error: Error, attempt: Int) -> TimeInterval? {
        guard (1...6).contains(attempt) else { return nil }
        let backoff = min(60, pow(2, Double(attempt - 1)) * 2)
        if case Self.http(let code, _, _, let retryAfter) = error,
           [408, 425, 429, 500, 502, 503, 504].contains(code) {
            return max(backoff, retryAfter ?? 0)
        }
        if case MediaLocationError.http(let code) = error, [408, 425, 429, 500, 502, 503, 504].contains(code) { return backoff }
        if let error = error as? URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost,
                 .cannotFindHost, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff:
                return backoff
            default: break
            }
        }
        return nil
    }
}

/// A durable Range checkpoint. Never append to a different object, even
/// when a refreshed URL points at the same logical episode and quality.
struct OfflineByteCheckpoint: Codable {
    static let chunkSize: Int64 = 16 * 1024 * 1024
    let committed: Int64
    let total: Int64
    let validator: String
    let resource: URL

    struct RangeReply {
        let start: Int64
        let end: Int64
        let total: Int64

        init?(_ header: String?) {
            guard let header, header.hasPrefix("bytes ") else { return nil }
            let parts = header.dropFirst(6).split(whereSeparator: { $0 == "-" || $0 == "/" })
            guard parts.count == 3, let start = Int64(parts[0]), let end = Int64(parts[1]), let total = Int64(parts[2]),
                  start >= 0, start <= end, end < total else { return nil }
            self.start = start; self.end = end; self.total = total
        }
    }

    static func validator(of response: HTTPURLResponse) -> String? {
        if let tag = response.value(forHTTPHeaderField: "ETag"), tag.hasPrefix("\""), tag.hasSuffix("\"") { return tag }
        return response.value(forHTTPHeaderField: "Last-Modified")
    }

    static func byteCount(at url: URL) throws -> Int64 {
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            throw OfflineDownloadFailure.invalidResponse("Файл")
        }
        return Int64(size)
    }

    static func validateMedia(_ prefix: Data, mimeType: String?) throws {
        let marker = String(decoding: prefix.prefix(512), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty, !marker.hasPrefix("<"), !marker.hasPrefix("{"), !marker.hasPrefix("#EXTM3U"),
              mimeType != "text/html", mimeType != "application/json", mimeType != "application/xml" else {
            throw OfflineDownloadFailure.invalidResponse("CDN")
        }
    }
}
