import Foundation

struct ExternalSubtitle: Codable, Hashable, Sendable {
    let label: String
    let url: String
}

enum ExternalSubtitleLanguage: String, CaseIterable {
    static let key = "player-external-subtitle-language-v1"
    case any, russian, english

    var title: String {
        switch self {
        case .any: "Русский и английский"
        case .russian: "Русский"
        case .english: "Английский"
        }
    }

    init?(providerCode: String?) {
        switch providerCode?.lowercased() {
        case "ru", "rus": self = .russian
        case "en", "eng": self = .english
        default: return nil
        }
    }
}

struct StremioSubtitleFile: Codable, Hashable, Sendable {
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

    init(data: Data) throws {
        guard data.count <= 1024 * 1024, let raw = String(data: data, encoding: .utf8) else {
            throw MediaLocationError.invalidCatalog
        }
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

    static func load(_ subtitle: ExternalSubtitle, session: URLSession, sourceHint: String) async throws -> ExternalSubtitleTimeline {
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
        return try .init(data: data)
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
