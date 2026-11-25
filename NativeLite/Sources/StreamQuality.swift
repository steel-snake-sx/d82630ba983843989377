import Foundation

enum StreamQuality {
    struct Resolution: Hashable, Identifiable {
        let width: Int
        let height: Int
        var id: Self { self }
        var dimensions: String { "\(width)×\(height)" }
    }

    /// AVPlayerItem.presentationSize describes the presented video, not the
    /// display or the maximum resolution advertised by a playlist.
    static func presentedResolution(width: Double, height: Double) -> Resolution? {
        guard width.isFinite, height.isFinite,
              (1...16_384).contains(width), (1...16_384).contains(height) else { return nil }
        return Resolution(width: Int(width.rounded()), height: Int(height.rounded()))
    }

    static func declaredLabel(for link: MediaLink) -> String? {
        guard let quality = link.quality?.trimmingCharacters(in: .whitespacesAndNewlines), !quality.isEmpty else {
            return declared(in: link.title)
        }
        // Canonicalize aliases only if the entire explicit label is an
        // alias; retain distinguishing suffixes such as "HDR" or "HEVC".
        switch quality.lowercased() {
        case "8k": return "4320p"
        case "4k", "uhd": return "2160p"
        default:
            let lower = quality.lowercased()
            return declared(in: lower) == lower ? lower : quality
        }
    }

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
        hlsResolutions(from: text).map(\.height).max()
    }

    static func hlsResolutions(from text: String) -> [Resolution] {
        let rows = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        guard rows.first == "#EXTM3U" else { return [] }
        let resolutions = rows.indices.dropLast().compactMap { i -> Resolution? in
            let row = rows[i]
            guard row.hasPrefix("#EXT-X-STREAM-INF:"),
                  !rows[i + 1].isEmpty, !rows[i + 1].hasPrefix("#"),
                  let resolution = attribute("RESOLUTION", in: row.dropFirst("#EXT-X-STREAM-INF:".count)),
                  resolution.range(of: #"^[1-9][0-9]{0,4}x[1-9][0-9]{0,4}$"#, options: .regularExpression) != nil,
                  let width = Int(resolution.split(separator: "x").first ?? ""),
                  let height = Int(resolution.split(separator: "x").last ?? ""),
                  (1...15360).contains(width), (1...8640).contains(height) else { return nil }
            return Resolution(width: width, height: height)
        }
        return Set(resolutions).sorted { ($0.height, $0.width) < ($1.height, $1.width) }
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
        let resolutions = try await advertisedResolutions(session: session, url: url)
        return resolutions.map(\.height).max()
    }

    static func canInspectHLS(at url: URL) -> Bool {
        httpsURL(url.absoluteString) != nil && url.pathExtension.lowercased() == "m3u8"
    }

    static func advertisedResolutions(session: URLSession, url: URL) async throws -> [Resolution] {
        // Only fetch playlists here; never download a video to guess its height.
        guard canInspectHLS(at: url) else { return [] }
        let data = try await boundedHTTPSData(session: session, url: url, limit: 512 * 1024)
        return String(data: data, encoding: .utf8).map(hlsResolutions) ?? []
    }
}
