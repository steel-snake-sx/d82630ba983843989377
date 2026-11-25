import Foundation

enum StreamQuality {
    static func declared(in title: String) -> String? {
        let values = title.lowercased()
        let pattern = #"(?<![a-z0-9])(8k|4k|uhd|2160p|4320p|1440p|1080p|1080i|720p|576p|540p|480p|360p)(?![a-z0-9])"#
        guard let match = values.range(of: pattern, options: .regularExpression) else { return nil }
        switch values[match] {
        case "4k", "uhd": return "2160p"
        case "8k": return "4320p"
        default: return String(values[match])
        }
    }

    static func hlsMaximum(from text: String) -> Int? {
        let rows = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        guard rows.first == "#EXTM3U" else { return nil }
        return rows.indices.dropLast().compactMap { i -> Int? in
            let row = rows[i]
            guard row.hasPrefix("#EXT-X-STREAM-INF:"),
                  !rows[i + 1].isEmpty, !rows[i + 1].hasPrefix("#"),
                  let resolution = attribute("RESOLUTION", in: row.dropFirst("#EXT-X-STREAM-INF:".count)),
                  resolution.range(of: #"^[1-9][0-9]{0,4}x[1-9][0-9]{0,4}$"#, options: .regularExpression) != nil,
                  let height = Int(resolution.split(separator: "x").last ?? ""),
                  (1...8640).contains(height) else { return nil }
            return height
        }.max()
    }

    private static func attribute(_ key: String, in text: Substring) -> String? {
        var quoted = false
        var start = text.startIndex
        func value(in field: Substring) -> String? {
            field.hasPrefix(key + "=") ? String(field.dropFirst(key.count + 1)) : nil
        }
        for index in text.indices {
            if text[index] == "\"" { quoted.toggle() }
            if text[index] == "," && !quoted {
                if let value = value(in: text[start..<index]) { return value }
                start = text.index(after: index)
            }
        }
        return quoted ? nil : value(in: text[start...])
    }

    static func advertisedMaximum(session: URLSession, url: URL) async throws -> Int? {
        // Only fetch playlists here; never download a video to guess its height.
        guard url.pathExtension.lowercased() == "m3u8" else { return nil }
        let data = try await boundedHTTPSData(session: session, url: url, limit: 512 * 1024)
        return String(data: data, encoding: .utf8).flatMap(hlsMaximum)
    }
}
