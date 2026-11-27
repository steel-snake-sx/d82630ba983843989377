import Foundation

/// An episode ID is only meaningful within its provider's lineup, not at a
/// matching season/episode number in another provider or release.
struct EpisodeNavigation: Sendable {
    enum Track: Codable, Hashable, Sendable {
        case stremio
        case aniLibria(release: Int)
        case personal(provider: PersonalProvider, connection: UUID)
        case kodik(releaseID: String)
        case openCinema
        case catalog(label: String)

        var label: String {
            switch self {
            case .stremio: return "Stremio"
            case .aniLibria(let release): return "AniLibria · релиз \(release)"
            case .personal(let provider, _): return provider.rawValue
            case .kodik: return "Kodik"
            case .openCinema: return OpenCinemaSource.name
            case .catalog(let label): return label
            }
        }
    }

    struct Episode: Identifiable, Sendable {
        struct ID: Hashable, Sendable {
            let track: Track
            let value: String

            func value(in expected: Track) -> String? { track == expected ? value : nil }

            // Keep existing history IDs. A personal history target also has a
            // card ID that already contains its library connection UUID.
            var historyID: String {
                switch track {
                case .stremio: return "stremio:\(value)"
                case .aniLibria(let release): return "anilibria:\(release):\(value)"
                case .personal: return "personal:\(value)"
                case .kodik: return value
                case .openCinema: return "opencinema:\(value)"
                case .catalog: return "catalog:\(value)"
                }
            }
        }

        let id: ID
        var season: String?
        let number: String?
        let title: String?
        var links: [MediaLink] = []
        var providerSeason: String? = nil

        var label: String {
            let name = title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = [number.map { "Серия \($0)" }, name].compactMap { $0 }.filter { !$0.isEmpty }
            return parts.isEmpty ? "Серия без номера" : parts.joined(separator: " · ")
        }

        var historyLabel: String {
            [season.map { "Сезон \($0)" }, label, id.track.label].compactMap { $0 }.joined(separator: " · ")
        }

        func matches(search query: String) -> Bool {
            let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { return true }
            let locale = Locale(identifier: "en_US_POSIX")
            if query.range(of: #"^\d+([.,]\d+)?$"#, options: .regularExpression) != nil,
               let numeric = Decimal(string: query.replacingOccurrences(of: ",", with: "."), locale: locale) {
                return number.flatMap { Decimal(string: $0.replacingOccurrences(of: ",", with: "."), locale: locale) } == numeric
            }
            return number?.localizedCaseInsensitiveContains(query) == true
                || title?.localizedStandardContains(query) == true
        }
    }

    struct Season: Identifiable, Sendable {
        struct ID: Hashable, Sendable {
            let track: Track
            let key: String?
            var number: Int? { key.flatMap { Int($0) } }
        }

        struct Choice: Identifiable {
            let id: Episode.ID
            let label: String
        }

        let id: ID
        let episodes: [Episode]
        var label: String { id.key.map { "Сезон \($0)" } ?? "Без номера сезона" }

        func nearby(_ selected: Episode.ID?, limit: Int = 5) -> [Episode] {
            guard limit > 0 else { return [] }
            let index = episodes.firstIndex { $0.id == selected } ?? 0
            let start = min(max(0, index - limit / 2), max(0, episodes.count - limit))
            return Array(episodes.dropFirst(start).prefix(limit))
        }

        var choices: [Choice] {
            let groups = Dictionary(grouping: episodes, by: \.label)
            var occurrences: [String: Int] = [:]
            return episodes.map { episode in
                let label = episode.label
                let count = groups[label]?.count ?? 0
                guard count > 1 else { return Choice(id: episode.id, label: label) }
                occurrences[label, default: 0] += 1
                return Choice(id: episode.id, label: "\(label) (\(occurrences[label, default: 0]) из \(count))")
            }
        }
    }

    struct Selection: Equatable {
        var track: Track? = nil
        var season: Season.ID? = nil
        var episode: Episode.ID? = nil
    }

    let tracks: [Track]
    private let seasonsByTrack: [Track: [Season]]
    private let episodesByID: [Episode.ID: Episode]

    init(_ rows: [Episode] = [], item: LibraryItem? = nil) {
        let rawSeasons = Dictionary(grouping: rows, by: { $0.id.track }).mapValues { Set($0.map(\.season)) }
        let inferredSeason = item.flatMap { TitleMatching.effectiveSeason(for: $0, selectedSeason: 1) }
        var trackOrder: [Track] = []
        var grouped: [Track: [Episode]] = [:]
        var byID: [Episode.ID: Episode] = [:]
        for original in rows where !original.id.value.isEmpty && byID[original.id] == nil {
            var row = original
            let track = row.id.track
            if let inferredSeason, inferredSeason > 1, rawSeasons[track]?.count == 1, row.season == "1" {
                switch track {
                case .aniLibria, .catalog, .kodik:
                    row.providerSeason = row.providerSeason ?? row.season
                    row.season = String(inferredSeason)
                default: break
                }
            }
            if grouped[track] == nil { trackOrder.append(track) }
            grouped[track, default: []].append(row)
            byID[row.id] = row
        }
        tracks = trackOrder
        episodesByID = byID
        seasonsByTrack = grouped.mapValues { lineup in
            let groups = Dictionary(grouping: lineup) { Season.ID(track: $0.id.track, key: $0.season) }
            return groups.keys.sorted { Self.seasonIsBefore($0, $1) }.compactMap { id in
                guard let rows = groups[id] else { return nil }
                let ordered = rows.enumerated().sorted { a, b in
                    if a.element.number == b.element.number { return a.offset < b.offset }
                    return Self.isBefore(a.element.number, b.element.number)
                }.map(\.element)
                return Season(id: id, episodes: ordered)
            }
        }
    }

    func seasons(for track: Track) -> [Season] { seasonsByTrack[track] ?? [] }

    func episode(_ id: Episode.ID) -> Episode? { episodesByID[id] }

    func selection(for track: Track?) -> Selection {
        guard let track, let seasons = seasonsByTrack[track] else { return Selection() }
        return Selection(track: track, season: seasons.count == 1 ? seasons.first?.id : nil)
    }

    func selection(for id: Episode.ID) -> Selection? {
        guard let row = episode(id) else { return nil }
        return Selection(track: id.track, season: .init(track: id.track, key: row.season), episode: id)
    }

    func initialSelection(historyID: String?) -> Selection {
        if let historyID {
            let matches = episodesByID.keys.filter { $0.historyID == historyID }
            if matches.count == 1, let id = matches.first, let selection = selection(for: id) { return selection }
        }
        return selection(for: tracks.count == 1 ? tracks.first : nil)
    }

    /// Presentation fallback only: history lookup remains exact and never crosses lineups.
    func firstEpisode(for track: Track?, season: Season.ID? = nil) -> Selection {
        guard let track, let seasons = seasonsByTrack[track] else { return .init() }
        let chosen = seasons.first { $0.id == season }
            ?? seasons.first { $0.id.number != 0 }
            ?? seasons.first
        guard let row = chosen?.episodes.first else { return .init(track: track, season: chosen?.id) }
        return selection(for: row.id) ?? .init()
    }

    func neighbors(of id: Episode.ID) -> (previous: Episode.ID?, next: Episode.ID?) {
        let ordered = seasons(for: id.track).flatMap { $0.episodes.map(\.id) }
        guard let index = ordered.firstIndex(of: id) else { return (nil, nil) }
        return (index > 0 ? ordered[index - 1] : nil, index + 1 < ordered.count ? ordered[index + 1] : nil)
    }

    private static func seasonIsBefore(_ left: Season.ID, _ right: Season.ID) -> Bool {
        switch (left.number, right.number) {
        case (let left?, let right?) where left != right: return left < right
        case (_?, nil): return true
        case (nil, _?): return false
        default: return isBefore(left.key, right.key)
        }
    }

    private static func isBefore(_ left: String?, _ right: String?) -> Bool {
        guard let left else { return false }
        guard let right else { return true }
        let a = Double(left).flatMap { $0.isFinite ? $0 : nil }
        let b = Double(right).flatMap { $0.isFinite ? $0 : nil }
        switch (a, b) {
        case (let a?, let b?) where a != b: return a < b
        case (_?, nil): return true
        case (nil, _?): return false
        default:
            let order = left.compare(right, options: .numeric, locale: Locale(identifier: "en_US_POSIX"))
            return order == .orderedSame ? left < right : order == .orderedAscending
        }
    }
}
