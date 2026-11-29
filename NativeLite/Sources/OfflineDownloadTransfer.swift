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

    static func isSystemFileError(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        return [.cannotCreateFile, .cannotOpenFile, .cannotCloseFile, .cannotWriteToFile,
                .cannotMoveFile, .noPermissionsToReadFile].contains(code)
    }

    static func isBackgroundDaemonError(_ error: Error) -> Bool {
        if isSystemFileError(error) { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorUnknown
    }

    static func storageMessage(_ error: Error) -> String? {
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(POSIXErrorCode.ENOSPC.rawValue) {
            return "Хранилище iPhone: недостаточно свободного места."
        }
        if ns.domain == NSCocoaErrorDomain {
            if ns.code == CocoaError.Code.fileWriteOutOfSpace.rawValue {
                return "Хранилище iPhone: недостаточно свободного места."
            }
            if (0..<1024).contains(ns.code) { return "Хранилище iPhone: \(ns.localizedDescription)" }
        }
        if isSystemFileError(error) || ns.domain == NSPOSIXErrorDomain {
            return "Хранилище iPhone: не удалось записать файл загрузки (\(ns.code))."
        }
        return nil
    }
}

/// Bypass URLSessionDownloadTask's temporary-file handling after a system
/// file error. The manager still validates and commits each range as usual.
enum OfflineStagedTransfer {
    static func write(_ request: URLRequest, session: URLSession, to destination: URL,
                      progress: @Sendable (Int64, Int64?) async -> Void) async throws -> HTTPURLResponse {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, let url = http.url,
              httpsURL(url.absoluteString) != nil || (request.url?.scheme == "http" && request.url?.host == "127.0.0.1"
                  && url.scheme == "http" && url.host == "127.0.0.1") else { throw URLError(.badServerResponse) }

        let mime = http.mimeType ?? ""
        if ![200, 206].contains(http.statusCode) || ["text/html", "text/xml", "application/json", "application/xml"].contains(mime) {
            var preview = Data()
            for try await byte in bytes {
                preview.append(byte)
                if preview.count == 4096 { break }
            }
            throw OfflineDownloadFailure.rejection(http, prefix: preview, stage: "Медиа CDN", requestedURL: request.url)
                ?? OfflineDownloadFailure.invalidResponse("Медиа CDN")
        }
        try Task.checkCancellation()
        try Data().write(to: destination, options: .atomic)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        let range = OfflineByteCheckpoint.RangeReply(http.value(forHTTPHeaderField: "Content-Range"))
        let offset = range?.start ?? 0
        let total = range?.total ?? (http.expectedContentLength > 0 ? http.expectedContentLength : nil)
        let rangeLength = range.map { $0.end - $0.start + 1 }
        var received: Int64 = 0
        var buffer = Data()
        let bufferSize = 256 * 1024
        buffer.reserveCapacity(bufferSize)
        for try await byte in bytes {
            received += 1
            if let rangeLength, received > rangeLength { throw OfflineDownloadFailure.invalidResponse("Медиа CDN") }
            buffer.append(byte)
            if buffer.count == bufferSize {
                try Task.checkCancellation()
                try handle.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
                if received == Int64(bufferSize) || received.isMultiple(of: 4 * Int64(bufferSize)) {
                    await progress(offset + received, total)
                }
            }
        }
        try Task.checkCancellation()
        if !buffer.isEmpty { try handle.write(contentsOf: buffer) }
        try handle.synchronize()
        return http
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
