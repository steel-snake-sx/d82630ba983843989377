import Foundation

struct TorrentFileChoice: Identifiable, Hashable, Sendable {
    let id: Int32
    let name: String
    let path: String
    let bytes: Int64

    init(id: Int32, name: String, path: String? = nil, bytes: Int64) {
        self.id = id
        self.name = name
        self.path = (path?.isEmpty == false ? path! : name)
        self.bytes = bytes
    }
}

enum TorrentRuntime {
    static var isSupported: Bool {
        #if NATIVE_TORRENT
        true
        #else
        false
        #endif
    }
}

/// Maps multi-file torrent entries (e.g. full anime/TV season packs or
/// multi-cut movie releases) to catalog episodes or primary video files.
enum TorrentEpisodeMatcher {
    struct EpisodeMatch: Sendable {
        let episode: EpisodeNavigation.Episode
        let file: TorrentFileChoice
    }

    private static let extraFolderComponents: Set<String> = [
        "extras", "extra", "bonus", "bonuses", "special", "specials",
        "ncop", "nced", "op", "ed", "pv", "cm", "trailer", "trailers",
        "sample", "samples", "menu", "menus", "scans", "featurettes",
        "creditless", "clean", "опенинги", "эндинги", "трейлеры", "допы", "бонус"
    ]

    static func isExtraOrSample(_ file: TorrentFileChoice) -> Bool {
        let components = file.path.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        if components.dropLast().contains(where: { extraFolderComponents.contains($0) }) {
            return true
        }
        let stem = ((file.name as NSString).deletingPathExtension).lowercased()
        let extraPatterns = [
            #"(?:^|[^a-zа-яё0-9])(sample|trailer|teaser|preview|creditless|menu)(?:[^a-zа-яё0-9]|$)"#,
            #"(?:^|[^a-z0-9])(?:nc(?:op|ed)|op|ed)\s*\d*(?:v\d+)?(?:[^a-z0-9]|$)"#,
            #"(?:^|[^a-z0-9])pv\s*\d*(?:[^a-z0-9]|$)"#
        ]
        if extraPatterns.contains(where: { stem.range(of: $0, options: .regularExpression) != nil }) {
            return true
        }
        return false
    }

    static func mainMovieFiles(in files: [TorrentFileChoice]) -> [TorrentFileChoice] {
        let regular = files.filter { !isExtraOrSample($0) }
        let pool = regular.isEmpty ? files : regular
        guard let maxBytes = pool.map(\.bytes).max(), pool.count > 1 else {
            return pool.sorted { $0.bytes > $1.bytes }
        }
        // Keep full cuts/versions (at least 35% of largest file), drop tiny featurettes if multiple remain.
        let threshold = max(1, maxBytes * 35 / 100)
        let primary = pool.filter { $0.bytes >= threshold }
        return (primary.isEmpty ? pool : primary).sorted { $0.bytes > $1.bytes }
    }

    static func preferredMovieFile(in files: [TorrentFileChoice], preferredIndex: Int? = nil) -> TorrentFileChoice? {
        if let preferredIndex, let exact = files.first(where: { Int($0.id) == preferredIndex }) {
            return exact
        }
        return mainMovieFiles(in: files).first ?? files.max(by: { $0.bytes < $1.bytes })
    }

    static func episodeIdentity(for file: TorrentFileChoice) -> (season: Int?, episode: Int)? {
        let components = file.path.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .map(String.init)
        let folderText = components.dropLast().joined(separator: " ")
        let stem = (file.name as NSString).deletingPathExtension
        let cleanedStem = stripTechnicalTags(stem)

        let explicitSeason = extractSeason(from: stem) ?? extractSeason(from: folderText)

        // 1. Standard S01E05 / 1x05
        for pattern in [
            #"(?i)(?:^|[^a-z0-9])S(\d{1,3})\s*[._-]?\s*E(\d{1,4})(?:\s*[-–~]\s*E?\d{1,4})?(?:[^0-9]|$)"#,
            #"(?i)(?:^|[^a-z0-9])(\d{1,3})x(\d{1,4})(?:\s*[-–~]\s*\d{1,4})?(?:[^0-9]|$)"#
        ] {
            if let caps = firstCaptures(in: stem, pattern: pattern),
               caps.count >= 2, let s = Int(caps[0]), let e = Int(caps[1]), e > 0 {
                return (s, e)
            }
        }

        // 2. Word-prefixed episode markers (Ep05, Episode 5, E05, 5 серия, Серия 5)
        for pattern in [
            #"(?i)(?:^|[^a-zа-яё0-9])(?:ep?|episode|серия|сер\.?|эпизод)\s*[.#№_-]*\s*(\d{1,4})(?:v\d+)?(?:[^0-9]|$)"#,
            #"(?i)(?:^|[^a-zа-яё0-9])(\d{1,4})\s*(?:серия|сер\.?|из\s+\d+)(?:[^a-zа-яё0-9]|$)"#
        ] {
            if let caps = firstCaptures(in: cleanedStem, pattern: pattern),
               let e = Int(caps[0]), e > 0, e <= 2500 {
                return (explicitSeason, e)
            }
        }

        // 3. Common anime/fansub release numbering (` - 01`, `[01]`, `[01 из 28]`, leading `01. `, trailing ` 01`)
        for pattern in [
            #"(?:^|\s)[-–—]\s*(\d{1,4})(?:v\d+)?(?:\s|$|\[|\()"#,
            #"(?i)\[(\d{1,4})(?:v\d+)?(?:\s*(?:of|из)\s*\d+)?\]"#,
            #"(?i)(?:^|[^0-9])(\d{1,4})(?:v\d+)?\s*(?:of|из)\s*\d+(?:[^0-9]|$)"#,
            #"^\s*(\d{1,4})(?:v\d+)?(?:\s*[.\-_ ]|\s*$)"#,
            #"(?:^|\s)(\d{1,3})(?:v\d+)?\s*$"#
        ] {
            if let caps = firstCaptures(in: cleanedStem, pattern: pattern),
               let e = Int(caps[0]), e > 0, e <= 2500 {
                return (explicitSeason, e)
            }
        }
        return nil
    }

    static func match(episodes: [EpisodeNavigation.Episode], in files: [TorrentFileChoice]) -> [EpisodeMatch] {
        guard !episodes.isEmpty, !files.isEmpty else { return [] }
        let regular = files.filter { !isExtraOrSample($0) }
        let pool = regular.isEmpty ? files : regular
        let parsed = pool.compactMap { file -> (file: TorrentFileChoice, season: Int?, episode: Int)? in
            guard let id = episodeIdentity(for: file) else { return nil }
            return (file, id.season, id.episode)
        }
        let explicitSeasons = Set(parsed.compactMap(\.season))
        let multiSeasonPack = explicitSeasons.count > 1

        var matches: [EpisodeMatch] = []
        var usedFileIDs = Set<Int32>()

        for ep in episodes {
            guard let epNum = ep.number.flatMap(Int.init) else { continue }
            let targetSeasons = Set([ep.providerSeason, ep.season].compactMap { $0.flatMap(Int.init) })

            let exact = parsed.filter { entry in
                guard !usedFileIDs.contains(entry.file.id), entry.episode == epNum else { return false }
                if let fileSeason = entry.season {
                    return targetSeasons.isEmpty ? fileSeason == 1 : targetSeasons.contains(fileSeason)
                }
                return !multiSeasonPack
            }

            let chosen = exact.max(by: { $0.file.bytes < $1.file.bytes })
            if let chosen {
                usedFileIDs.insert(chosen.file.id)
                matches.append(EpisodeMatch(episode: ep, file: chosen.file))
            }
        }
        return matches
    }

    private static func extractSeason(from text: String) -> Int? {
        for pattern in [
            #"(?i)(?:^|[^a-zа-яё0-9])S(\d{1,3})(?:\s|$|[^a-z0-9]|E\d)"#,
            #"(?i)(?:^|[^a-zа-яё0-9])(?:season|сезон|тв|tv)\s*[.#№_-]*\s*(\d{1,3})(?:[^0-9]|$)"#,
            #"(?i)(?:^|[^a-zа-яё0-9])(\d{1,2})\s*(?:st|nd|rd|th)?\s*(?:season|сезон)(?:[^a-zа-яё0-9]|$)"#
        ] {
            if let caps = firstCaptures(in: text, pattern: pattern), let s = Int(caps[0]), s > 0 {
                return s
            }
        }
        return nil
    }

    private static func stripTechnicalTags(_ stem: String) -> String {
        var result = stem
        let noisePatterns = [
            #"\[[^\]]*[0-9A-Fa-f]{8}[^\]]*\]"#,
            #"(?i)\b(?:2160|1440|1080|720|576|480|360)p\b"#,
            #"(?i)\b\d{3,4}x\d{3,4}\b"#,
            #"(?i)\b(?:[xh]\.?26[45]|hevc|avc|av1|xvid|divx|10bit|8bit|aac\d*|flac|ac3|eac3|dts(?:-hd)?|truehd|atmos|hdr\d*|dv|remux|bdrip|web-?dl(?:rip)?|webrip|hdtv(?:rip)?|dvdrip)\b"#,
            #"\((?:19|20)\d{2}\)|\[(?:19|20)\d{2}\]"#
        ]
        for pattern in noisePatterns {
            result = result.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        return result
    }

    private static func firstCaptures(in text: String, pattern: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1 else { return nil }
        return (1..<match.numberOfRanges).compactMap { idx in
            Range(match.range(at: idx), in: text).map { String(text[$0]) }
        }
    }
}
