import Foundation

struct ExternalSubtitle: Codable, Hashable, Sendable {
    let label: String
    let url: String
    var language: ExternalSubtitleLanguage?
}

enum ExternalSubtitleLanguage: String, CaseIterable, Codable, Sendable {
    static let key = "player-external-subtitle-language-v1"
    static let autoSearchKey = "player-external-subtitle-auto-search-v1"
    case any, russian, english

    var title: String {
        switch self {
        case .any: "Русский и английский"
        case .russian: "Русский"
        case .english: "Английский"
        }
    }

    init?(providerCode: String?) {
        guard let value = providerCode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              let primary = value.split(whereSeparator: { $0 == "-" || $0 == "_" }).first else { return nil }
        switch primary {
        case "ru", "rus", "russian", "русский": self = .russian
        case "en", "eng", "english", "английский": self = .english
        default: return nil
        }
    }
}

struct SubtitleSearchResult: Sendable {
    enum Match: Int, Sendable {
        case metadata, identifier, fileHash

        var label: String {
            switch self {
            case .fileHash: "Точный хеш"
            case .identifier: "По ID"
            case .metadata: "По названию и году"
            }
        }
    }

    let id: String
    let url: String
    let language: ExternalSubtitleLanguage
    let provider: String
    let release: String?
    let match: Match
    var matchingReleaseName = false
    var durationDifference: Double?
    var trusted = false
    var priority = 0

    var subtitle: ExternalSubtitle {
        let timing = durationDifference.map { abs($0) <= 1 ? "±1 с по длительности" : "Другая длительность" }
        let details = [match.label, timing].compactMap { $0 }.joined(separator: " · ")
        let title = [language.title, provider, release, details].compactMap { $0 }.joined(separator: " · ")
        return .init(label: title, url: url, language: language)
    }

    static func tracks(from results: [Self], excluding urls: Set<String>) -> [ExternalSubtitle] {
        let sorted = results.sorted { lhs, rhs in
            if lhs.match != rhs.match { return lhs.match.rawValue > rhs.match.rawValue }
            if lhs.matchingReleaseName != rhs.matchingReleaseName { return lhs.matchingReleaseName }
            let a = lhs.durationRank
            let b = rhs.durationRank
            if a != b { return a > b }
            if lhs.language != rhs.language { return lhs.language == .russian }
            if lhs.trusted != rhs.trusted { return lhs.trusted }
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            return (lhs.release ?? "", lhs.id, lhs.url) < (rhs.release ?? "", rhs.id, rhs.url)
        }
        var ids = Set<String>()
        var seen = urls
        var counts: [ExternalSubtitleLanguage: Int] = [:]
        return sorted.compactMap { result in
            guard counts[result.language, default: 0] < 12, !seen.contains(result.url),
                  ids.insert(result.id).inserted else { return nil }
            seen.insert(result.url)
            counts[result.language, default: 0] += 1
            return result.subtitle
        }
    }

    private var durationRank: Int {
        guard let durationDifference else { return 1 }
        return abs(durationDifference) <= 1 ? 2 : 0
    }

    static func safeLabel(_ value: String?) -> String? {
        guard let value else { return nil }
        let clean = String(value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        return CatalogIdentity.nonblank(String(clean.prefix(100)))
    }
}

struct StremioSubtitleFile: Codable, Hashable, Sendable {
    static let blockSize = 64 * 1024
    let hash: String
    let bytes: Int64?

    init?(hash: String?, bytes: Int64?) {
        guard let hash, hash.utf8.count == 16,
              hash.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
              hash != "0000000000000000" else { return nil }
        self.hash = hash.lowercased()
        self.bytes = bytes.flatMap { $0 > 0 ? $0 : nil }
    }

    private enum CodingKeys: String, CodingKey { case hash, bytes }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard let validated = try Self(hash: fields.decode(String.self, forKey: .hash),
                                        bytes: fields.decodeIfPresent(Int64.self, forKey: .bytes)) else {
            throw DecodingError.dataCorruptedError(forKey: .hash, in: fields, debugDescription: "Invalid OpenSubtitles hash")
        }
        self = validated
    }

    static func probe(_ url: URL, headers: [String: String], sourceHint: String,
                      session: URLSession) async throws -> Self {
        guard httpsURL(url.absoluteString) != nil else { throw MediaLocationError.invalidURL }
        if session === NetworkManager.sourceSession {
            return try await RoutedNetworkCore.shared.fetchRouted(for: url, sourceHint: sourceHint) { routed in
                try await readFile(url, headers: headers, session: routed)
            }
        }
        return try await readFile(url, headers: headers, session: session)
    }

    static func fromVerifiedTorrentBytes(length: Int64, read: (Int64) async throws -> Data) async throws -> Self {
        guard length >= Int64(blockSize * 2) else { throw MediaLocationError.invalidCatalog }
        try Task.checkCancellation()
        let first = try await read(0)
        try Task.checkCancellation()
        let last = try await read(length - Int64(blockSize))
        try Task.checkCancellation()
        return try makeHash(length: length, first: first, last: last)
    }

    private static func readFile(_ url: URL, headers: [String: String], session: URLSession) async throws -> Self {
        let count = Int64(blockSize)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.allHTTPHeaderFields = headers
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=0-\(count - 1)", forHTTPHeaderField: "Range")
        let (first, head) = try await readBlock(request, from: 0, session: session)
        let length = head.total
        guard length >= count * 2 else { throw MediaLocationError.invalidCatalog }
        let tailStart = length - count
        request.setValue("bytes=\(tailStart)-\(length - 1)", forHTTPHeaderField: "Range")
        if let tag = head.tag, !tag.hasPrefix("W/") { request.setValue(tag, forHTTPHeaderField: "If-Range") }
        let (last, tail) = try await readBlock(request, from: tailStart, session: session)
        guard head == tail else { throw MediaLocationError.invalidCatalog }
        return try makeHash(length: length, first: first, last: last)
    }

    private static func makeHash(length: Int64, first: Data, last: Data) throws -> Self {
        guard first.count == blockSize, last.count == blockSize else { throw MediaLocationError.invalidCatalog }
        // OpenSubtitles moviehash: length plus little-endian 64-bit words,
        // with wrapping addition over the first and last 64 KiB.
        var value = UInt64(length)
        for data in [first, last] {
            data.withUnsafeBytes { buffer in
                for offset in stride(from: 0, to: blockSize, by: MemoryLayout<UInt64>.size) {
                    value &+= UInt64(littleEndian: buffer.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
                }
            }
        }
        guard let file = Self(hash: String(format: "%016llx", value), bytes: length) else {
            throw MediaLocationError.invalidCatalog
        }
        return file
    }

    private struct Resource: Equatable {
        let url: URL
        let total: Int64
        let tag: String?
        let modified: String?
    }

    private static func readBlock(_ request: URLRequest, from offset: Int64,
                                  session: URLSession) async throws -> (Data, Resource) {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, let final = http.url,
              httpsURL(final.absoluteString) != nil else {
            throw MediaLocationError.invalidURL
        }
        guard http.statusCode == 206 else { throw MediaLocationError.http(http.statusCode) }
        let end = offset + Int64(blockSize) - 1
        let prefix = "bytes \(offset)-\(end)/"
        let range = http.value(forHTTPHeaderField: "Content-Range") ?? ""
        guard range.hasPrefix(prefix), let total = Int64(range.dropFirst(prefix.count)), total > end,
              http.expectedContentLength == -1 || http.expectedContentLength == Int64(blockSize),
              (http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity") == "identity" else {
            throw MediaLocationError.invalidCatalog
        }
        let mime = http.mimeType?.lowercased() ?? ""
        guard !mime.contains("mpegurl"), !mime.hasPrefix("text/"), mime != "application/json" else {
            throw MediaLocationError.invalidCatalog
        }
        var data = Data(capacity: blockSize)
        for try await byte in bytes {
            guard data.count < blockSize else { throw MediaLocationError.invalidCatalog }
            data.append(byte)
        }
        guard data.count == blockSize else { throw MediaLocationError.invalidCatalog }
        return (data, Resource(url: final, total: total, tag: http.value(forHTTPHeaderField: "ETag"),
                               modified: http.value(forHTTPHeaderField: "Last-Modified")))
    }
}

/// Text cues for independent WebVTT, SubRip and ASS subtitles.
/// Display as text only: cue markup, positioning and styles are not executed.
struct ExternalSubtitleTimeline {
    struct Cue: Equatable {
        let start: Double
        let end: Double
        let text: String
    }

    let cues: [Cue]
    private let maximumEnd: [Double]

    init(data: Data, language: ExternalSubtitleLanguage? = nil) throws {
        try self.init(text: Self.decodedText(data, language: language))
    }

    static func decodedText(_ data: Data, language: ExternalSubtitleLanguage?) throws -> String {
        guard data.count <= 1024 * 1024 else { throw MediaLocationError.invalidCatalog }
        if let text = String(data: data, encoding: .utf8) { return text }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]),
           let text = String(data: data, encoding: .utf16) { return text }
        let encoding: String.Encoding = language == .russian ? .windowsCP1251 : .windowsCP1252
        guard let text = String(data: data, encoding: encoding) else {
            throw MediaLocationError.invalidCatalog
        }
        return text
    }

    init(text raw: String) throws {
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
            .components(separatedBy: .newlines)
        if lines.first(where: { !$0.isEmpty }) == "[Script Info]" {
            try self.init(cues: Self.assCues(lines))
            return
        }
        var blocks: [[String]] = []
        var current: [String] = []
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if !current.isEmpty { blocks.append(current); current.removeAll(keepingCapacity: true) }
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty { blocks.append(current) }

        let tags = try NSRegularExpression(pattern: "<[^>]{0,120}>")
        let parsed: [Cue] = blocks.compactMap { block in
            guard let first = block.first, !first.hasPrefix("WEBVTT"), !first.hasPrefix("NOTE"),
                  first != "STYLE", first != "REGION" else { return nil }
            let timingIndex = first.contains("-->") ? 0 : 1
            guard block.count > timingIndex + 1 else { return nil }
            let range = block[timingIndex].components(separatedBy: "-->")
            guard range.count == 2, let start = Self.timestamp(range[0]),
                  let finish = range[1].split(whereSeparator: \.isWhitespace).first,
                  let end = Self.timestamp(String(finish)), end > start else { return nil }
            let content = block.dropFirst(timingIndex + 1).prefix(4).map { String($0.prefix(360)) }.joined(separator: "\n")
            let text = tags.stringByReplacingMatches(in: content, range: NSRange(content.startIndex..., in: content),
                                                      withTemplate: "")
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&nbsp;", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : Cue(start: start, end: end, text: text)
        }
        try self.init(cues: parsed)
    }

    private init(cues unsorted: [Cue]) throws {
        guard !unsorted.isEmpty, unsorted.count <= 10_000 else { throw MediaLocationError.invalidCatalog }
        let sorted = unsorted.sorted { $0.start < $1.start }
        cues = sorted
        var end = 0.0
        maximumEnd = sorted.map { cue in
            end = max(end, cue.end)
            return end
        }
    }

    static func loadText(_ subtitle: ExternalSubtitle, session: URLSession) async throws -> String {
        let data: Data
        if let url = URL(string: subtitle.url), url.isFileURL {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let size = values.fileSize, size <= 1024 * 1024 else {
                throw MediaLocationError.invalidCatalog
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            data = try file.read(upToCount: 1024 * 1024 + 1) ?? Data()
        } else if let url = httpsURL(subtitle.url) {
            let sourceHint = url.host ?? "Субтитры"
            let request = NetworkManager.mediaRequest(for: url, sourceHint: sourceHint, timeout: 10)
            if session === NetworkManager.sourceSession {
                data = try await RoutedNetworkCore.shared.routedHTTPSData(request: request, sourceHint: sourceHint, limit: 1024 * 1024)
            } else {
                data = try await boundedHTTPSData(session: session, request: request, limit: 1024 * 1024)
            }
        } else {
            throw MediaLocationError.invalidCatalog
        }
        try Task.checkCancellation()
        let label = subtitle.label.split(separator: "·").first?.trimmingCharacters(in: .whitespaces)
        let language = subtitle.language ?? ExternalSubtitleLanguage(providerCode: label)
        return try decodedText(data, language: language)
    }

    func text(at time: Double) -> String? {
        guard time.isFinite, time >= 0 else { return nil }
        var low = 0
        var high = cues.count
        while low < high {
            let mid = (low + high) / 2
            if cues[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        var matches: [String] = []
        var index = low - 1
        while index >= 0, maximumEnd[index] > time, matches.count < 3 {
            if cues[index].end > time { matches.append(cues[index].text) }
            index -= 1
        }
        return matches.isEmpty ? nil : matches.reversed().joined(separator: "\n")
    }

    private static func assCues(_ lines: [String]) throws -> [Cue] {
        let overrides = try NSRegularExpression(pattern: #"\{[^}]*\}"#)
        let drawings = try NSRegularExpression(pattern: #"\{[^}]*\\p[1-9]"#)
        var inEvents = false
        var columns: [String] = []
        var cues: [Cue] = []
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inEvents = line.caseInsensitiveCompare("[Events]") == .orderedSame
                columns = []
                continue
            }
            guard inEvents, let colon = line.firstIndex(of: ":") else { continue }
            let value = line[line.index(after: colon)...]
            switch line[..<colon].lowercased() {
            case "format":
                columns = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            case "dialogue":
                guard (3...16).contains(columns.count), columns.last == "text",
                      let startIndex = columns.firstIndex(of: "start"), let endIndex = columns.firstIndex(of: "end") else { continue }
                let fields = value.split(separator: ",", maxSplits: columns.count - 1, omittingEmptySubsequences: false)
                guard fields.count == columns.count,
                      let start = timestamp(String(fields[startIndex]), fractionDigits: 2),
                      let end = timestamp(String(fields[endIndex]), fractionDigits: 2), end > start else { continue }
                let content = String(fields[columns.count - 1].prefix(1_440))
                let range = NSRange(content.startIndex..., in: content)
                guard drawings.firstMatch(in: content, range: range) == nil else { continue }
                let text = overrides.stringByReplacingMatches(in: content, range: range, withTemplate: "")
                    .replacingOccurrences(of: "\\N", with: "\n")
                    .replacingOccurrences(of: "\\n", with: "\n")
                    .replacingOccurrences(of: "\\h", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { cues.append(Cue(start: start, end: end, text: text)) }
            default: break
            }
            guard cues.count <= 10_000 else { throw MediaLocationError.invalidCatalog }
        }
        return cues
    }

    private static func timestamp(_ value: String, fractionDigits: Int = 3) -> Double? {
        let text = value.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count),
              let minutes = Int(parts[parts.count - 2]), (0...59).contains(minutes),
              let final = parts.last else { return nil }
        let fraction = final.split(separator: ".", omittingEmptySubsequences: false)
        guard fraction.count == 2, fraction[1].count == fractionDigits,
              let seconds = Int(fraction[0]), (0...59).contains(seconds),
              let millis = Int(fraction[1]), (0...999).contains(millis) else { return nil }
        let hours = parts.count == 3 ? Int(parts[0]) : 0
        guard let hours, (0...99).contains(hours) else { return nil }
        return Double(hours * 3600 + minutes * 60 + seconds) + Double(millis) / (fractionDigits == 2 ? 100 : 1000)
    }
}
