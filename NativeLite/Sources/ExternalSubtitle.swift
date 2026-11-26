import Foundation

struct ExternalSubtitle: Codable, Hashable, Sendable {
    let label: String
    let url: String
}

/// WebVTT and SubRip cues for independent, HTTPS-delivered subtitle files.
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
        guard !parsed.isEmpty, parsed.count <= 10_000 else { throw MediaLocationError.invalidCatalog }
        let sorted = parsed.sorted { $0.start < $1.start }
        cues = sorted
        var end = 0.0
        maximumEnd = sorted.map { cue in
            end = max(end, cue.end)
            return end
        }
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

    private static func timestamp(_ value: String) -> Double? {
        let text = value.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count),
              let minutes = Int(parts[parts.count - 2]), (0...59).contains(minutes),
              let final = parts.last else { return nil }
        let fraction = final.split(separator: ".", omittingEmptySubsequences: false)
        guard fraction.count == 2, fraction[1].count == 3,
              let seconds = Int(fraction[0]), (0...59).contains(seconds),
              let millis = Int(fraction[1]), (0...999).contains(millis) else { return nil }
        let hours = parts.count == 3 ? Int(parts[0]) : 0
        guard let hours, (0...99).contains(hours) else { return nil }
        return Double(hours * 3600 + minutes * 60 + seconds) + Double(millis) / 1000
    }
}
