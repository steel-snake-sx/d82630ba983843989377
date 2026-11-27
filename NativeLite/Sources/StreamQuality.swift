import Foundation

enum StreamQuality {
    private static let aliases = [
        "8k": 4320, "4k": 2160, "uhd": 2160, "2k": 1440, "qhd": 1440,
        "fhd": 1080, "fullhd": 1080, "full hd": 1080, "full-hd": 1080,
        "hd": 720, "sd": 480
    ]
    static let commonHeights = [4320, 2160, 1440, 1080, 720, 576, 540, 480, 360, 240, 144]
    private static let named1080 = #"(?:1080p?|fhd|full[ -]?hd)(?:[\s._-]+|\s*\(\s*)(?:ultra|super)"#
    private static let resolution = #"8k|4k|uhd|2k|qhd|fhd|full[ -]?hd|[1-9][0-9]{2,3}[pi]"#
    private static let titleQuality = boundedPattern(named1080 + "|" + resolution)
    private static let labelQuality = boundedPattern(named1080 + "|" + resolution + "|" + commonHeights.map(String.init).joined(separator: "|"))

    enum Option: Hashable, Codable, Sendable {
        case resolution(Int)
        case ultra1080
        case super1080

        var height: Int {
            switch self {
            case .resolution(let height): height
            case .ultra1080, .super1080: 1080
            }
        }

        var label: String {
            switch self {
            case .resolution(let height): "\(height)p"
            case .ultra1080: "1080p Ultra"
            case .super1080: "1080p Super"
            }
        }
    }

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
            if let named = plainNamedOption(of: lower) { return named.label }
            return declared(in: lower) == lower ? lower : quality
        }
    }

    static func declared(in title: String) -> String? {
        let title = title.lowercased()
        guard let match = title.range(of: titleQuality, options: .regularExpression) else { return nil }
        let token = String(title[match])
        if let named = namedOption(from: token) { return named.label }
        if let height = aliases[token] { return "\(height)p" }
        return tokenHeight(token) == nil ? nil : token
    }

    /// Height of a quality label, excluding incidental numbers and codec names.
    static func declaredHeight(of label: String?) -> Int? {
        option(for: label)?.height
    }

    static func option(for label: String?) -> Option? {
        guard let label = label?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        if let height = tokenHeight(label) { return .resolution(height) }
        guard let match = label.range(of: labelQuality, options: .regularExpression) else { return nil }
        let token = String(label[match])
        return namedOption(from: token) ?? tokenHeight(token).map(Option.resolution)
    }

    /// Canonicalize standalone names without collapsing encodes with extra qualifiers.
    static func plainNamedOption(of label: String) -> Option? {
        guard let match = label.range(of: "^" + named1080 + #"\)?$"#, options: .regularExpression) else { return nil }
        return namedOption(from: label[match].trimmingCharacters(in: CharacterSet(charactersIn: ")")))
    }

    private static func namedOption(from token: String) -> Option? {
        if token.hasSuffix("ultra") { return .ultra1080 }
        if token.hasSuffix("super") { return .super1080 }
        return nil
    }

    private static func boundedPattern(_ alternatives: String) -> String {
        #"(?<![\p{L}\p{N}])(?:"# + alternatives + #")(?![\p{L}\p{N}])"#
    }

    /// Plain progressive labels can share a rendition key. Interlaced labels and named encodes cannot.
    static func plainHeight(of label: String) -> Int? {
        if let height = aliases[label] { return height }
        let digits = label.hasSuffix("p") ? label.dropLast() : label[...]
        guard digits.allSatisfy(\.isNumber), let height = Int(digits), (144...4320).contains(height) else { return nil }
        return height
    }

    private static func tokenHeight(_ token: String) -> Int? {
        if token.hasSuffix("i"), token.first?.isNumber == true {
            return plainHeight(of: String(token.dropLast()))
        }
        return plainHeight(of: token)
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
