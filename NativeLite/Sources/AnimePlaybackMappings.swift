import Foundation

/// Fribb links catalog IDs; Anime-Lists supplies episode coordinates. Keep the
/// upstream datasets separate because the reduced JSON omits episode overrides.
actor AnimePlaybackMappings {
    static let shared = AnimePlaybackMappings()

    struct IDs: Decodable, Sendable {
        struct TMDB: Decodable, Sendable {
            let tv: Int?
            let movie: [Int]?
        }
        let anidb_id: Int
        let mal_id: Int?
        var anilist_id: Int? = nil
        let kitsu_id: Int?
        let tvdb_id: Int?
        let imdb_id: [String]?
        let themoviedb_id: TMDB?
    }

    struct Index: Sendable {
        private struct OptionalIDs: Decodable {
            let value: IDs?

            init(from decoder: Decoder) {
                // Fribb also publishes rows that have only a MAL or AniList
                // ID. Those rows cannot join the AniDB episode mapping.
                value = try? IDs(from: decoder)
            }
        }

        let byMAL: [Int: [IDs]]
        let byTMDBSeries: [Int: [IDs]]
        let byTVDB: [Int: [IDs]]
        let byTMDBMovie: [Int: [IDs]]
        fileprivate let lineups: [Int: Lineup]

        init(ids: Data, episodes: Data) throws {
            let rows = try JSONDecoder().decode([OptionalIDs].self, from: ids).compactMap(\.value)
            guard !rows.isEmpty else { throw MediaLocationError.invalidCatalog }
            var mal: [Int: [IDs]] = [:], tmdb: [Int: [IDs]] = [:], tvdb: [Int: [IDs]] = [:], movies: [Int: [IDs]] = [:]
            for row in rows where row.anidb_id > 0 {
                if let value = row.mal_id { mal[value, default: []].append(row) }
                if let value = row.themoviedb_id?.tv { tmdb[value, default: []].append(row) }
                if let value = row.tvdb_id { tvdb[value, default: []].append(row) }
                for value in row.themoviedb_id?.movie ?? [] { movies[value, default: []].append(row) }
            }
            byMAL = mal
            byTMDBSeries = tmdb
            byTVDB = tvdb
            byTMDBMovie = movies
            let parser = XMLParser(data: episodes)
            let reader = LineupReader()
            parser.shouldResolveExternalEntities = false
            parser.delegate = reader
            guard parser.parse(), !reader.lineups.isEmpty else { throw MediaLocationError.invalidCatalog }
            lineups = reader.lineups
        }

        enum Order: Sendable { case tmdb, tvdb }

        func global(_ local: PlaybackDiscoveryTarget.Episode, for ids: IDs,
                    order: Order) -> PlaybackDiscoveryTarget.Episode? {
            guard local.number > 0, let lineup = lineups[ids.anidb_id] else { return nil }
            switch order {
            case .tmdb:
                guard lineup.tmdb != nil, lineup.tmdb == ids.themoviedb_id?.tv else { return nil }
            case .tvdb:
                guard lineup.tvdb != nil, lineup.tvdb == ids.tvdb_id else { return nil }
            }
            let rules = lineup.rules.filter { $0.order == order && $0.sourceSeason == local.season }
            var explicit = Set<PlaybackDiscoveryTarget.Episode>()
            var unmapped = false
            for rule in rules {
                if let targets = rule.numbers[local.number] {
                    if targets.count != 1 || targets.first == 0 { unmapped = true }
                    else if let number = targets.first { explicit.insert(.init(season: rule.season, number: number)) }
                }
            }
            if unmapped || explicit.count > 1 { return nil }
            if let exact = explicit.first { return exact }
            let ranged = Set(rules.compactMap { rule -> PlaybackDiscoveryTarget.Episode? in
                guard let start = rule.start, let end = rule.end, let offset = rule.offset,
                      start <= local.number, local.number <= end else { return nil }
                return Self.add(offset, to: local.number).map { .init(season: rule.season, number: $0) }
            })
            if ranged.count > 1 { return nil }
            if let match = ranged.first { return match }
            guard local.season == 1 else { return nil }
            let season = order == .tmdb ? lineup.tmdbSeason : lineup.tvdbSeason
            let offset = order == .tmdb ? lineup.tmdbOffset : lineup.tvdbOffset
            guard let season, season >= 0, let number = Self.add(offset, to: local.number) else { return nil }
            return .init(season: season, number: number)
        }

        func local(_ global: PlaybackDiscoveryTarget.Episode, for ids: IDs, order: Order,
                   count: Int) -> PlaybackDiscoveryTarget.Episode? {
            guard count > 0, count <= 2500 else { return nil }
            var found: PlaybackDiscoveryTarget.Episode?
            for number in 1...count {
                let local = PlaybackDiscoveryTarget.Episode(season: 1, number: number)
                if self.global(local, for: ids, order: order) == global {
                    guard found == nil else { return nil }
                    found = local
                }
            }
            return found
        }

        private static func add(_ offset: Int, to number: Int) -> Int? {
            let (sum, overflow) = number.addingReportingOverflow(offset)
            return !overflow && sum > 0 ? sum : nil
        }
    }

    private var cached: Index?
    private var loadedAt: ContinuousClock.Instant?
    private var retryAfter: ContinuousClock.Instant?
    private var loading: Task<Index, Error>?

    func index(session: URLSession) async throws -> Index {
        if let cached, let loadedAt, loadedAt.duration(to: .now) < .seconds(86_400) { return cached }
        if let retryAfter, retryAfter > .now {
            if let cached { return cached }
            throw URLError(.cannotConnectToHost)
        }
        if let loading { return try await loading.value }
        let task = Task.detached(priority: .utility) {
            let fribb = URL(string: "https://raw.githubusercontent.com/Fribb/anime-lists/master/anime-list-mini.json")!
            let lists = URL(string: "https://raw.githubusercontent.com/Anime-Lists/anime-lists/master/anime-list.xml")!
            async let ids = boundedHTTPSData(session: session, request: URLRequest(url: fribb, timeoutInterval: 10),
                                             limit: 9 * 1024 * 1024)
            async let episodes = boundedHTTPSData(session: session, request: URLRequest(url: lists, timeoutInterval: 10),
                                                  limit: 3 * 1024 * 1024)
            return try await Index(ids: ids, episodes: episodes)
        }
        loading = task
        defer { loading = nil }
        do {
            let index = try await task.value
            cached = index
            loadedAt = .now
            return index
        } catch {
            retryAfter = ContinuousClock.now.advanced(by: .seconds(60))
            if let cached { return cached }
            throw error
        }
    }

    fileprivate struct Rule {
        let order: Index.Order
        let sourceSeason: Int
        let season: Int
        let start: Int?
        let end: Int?
        let offset: Int?
        let numbers: [Int: [Int]]
    }

    fileprivate struct Lineup {
        let tvdb: Int?
        let tmdb: Int?
        let tvdbSeason: Int?
        let tmdbSeason: Int?
        let tvdbOffset: Int
        let tmdbOffset: Int
        var rules: [Rule] = []
    }

    private final class LineupReader: NSObject, XMLParserDelegate {
        var lineups: [Int: Lineup] = [:]
        private var id: Int?
        private var attributes: [String: String]?
        private var text = ""

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName: String?, attributes attributesDict: [String: String]) {
            if elementName == "anime", let newID = attributesDict["anidbid"].flatMap(Int.init), newID > 0 {
                id = newID
                lineups[newID] = .init(tvdb: attributesDict["tvdbid"].flatMap(Int.init),
                                       tmdb: attributesDict["tmdbtv"].flatMap(Int.init),
                                       tvdbSeason: attributesDict["defaulttvdbseason"].flatMap(Int.init),
                                       tmdbSeason: attributesDict["tmdbseason"].flatMap(Int.init),
                                       tvdbOffset: attributesDict["episodeoffset"].flatMap(Int.init) ?? 0,
                                       tmdbOffset: attributesDict["tmdboffset"].flatMap(Int.init) ?? 0)
            } else if elementName == "mapping", id != nil {
                attributes = attributesDict
                text = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if attributes != nil { text += string }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
            if elementName == "anime" { id = nil }
            guard elementName == "mapping", let id, let attributes else { return }
            defer { self.attributes = nil; text = "" }
            guard let source = attributes["anidbseason"].flatMap(Int.init) else { return }
            var numbers: [Int: [Int]] = [:]
            for clause in text.split(separator: ";") {
                let pair = clause.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "-", maxSplits: 1)
                guard pair.count == 2, let episode = Int(pair[0]) else { continue }
                numbers[episode, default: []].append(contentsOf: pair[1].split(separator: "+").compactMap { Int($0) })
            }
            for (key, order) in [("tvdbseason", Index.Order.tvdb), ("tmdbseason", .tmdb)] {
                guard let season = attributes[key].flatMap(Int.init), season >= 0 else { continue }
                lineups[id]?.rules.append(.init(order: order, sourceSeason: source, season: season,
                                                start: attributes["start"].flatMap(Int.init),
                                                end: attributes["end"].flatMap(Int.init),
                                                offset: attributes["offset"].flatMap(Int.init), numbers: numbers))
            }
        }
    }
}
