import Foundation

/// Verified release-season numbers, keyed by MAL work ID. These use the
/// TVDB/Cinemeta ordering; TMDB may group several arcs into one season.
enum AnimeSeasonMetadata {
    struct Entry {
        let number: Int
        let aniLibriaID: Int
        var aliases: [String] = []
    }

    private static let entries: [Int: Entry] = [
        // Shikimori's relations (42249 → 50608 → 54918 → 59088) and
        // github.com/Anime-Lists/anime-lists (AniDB 15601, 17064, 17969, 18693; TVDB 393478).
        42249: .init(number: 1, aniLibriaID: 8965),
        50608: .init(number: 2, aniLibriaID: 9331),
        54918: .init(number: 3, aniLibriaID: 9545),
        59088: .init(number: 4, aniLibriaID: 10303, aliases: [
            // Shikimori /api/animes/59088 and AniLibria release 10303.
            "Токийские мстители: Битва трёх небожителей",
            "Токийские мстители: Арка Трёх Небожителей",
            "Tokyo Revengers: War of the Three Titans Arc",
            "Tokyo Revengers: Santen Sensou-hen"
        ])
    ]

    static func entry(for malID: Int?, aniLibriaID: Int? = nil) -> Entry? {
        guard let malID, let entry = entries[malID],
              aniLibriaID == nil || aniLibriaID == entry.aniLibriaID else { return nil }
        return entry
    }
}

struct ShikimoriCatalog {
    let session: URLSession

    enum Shelf: String, CaseIterable {
        case season, ranked

        var title: String {
            switch self {
            case .season: return "Аниме этого года"
            case .ranked: return "Аниме с высокой оценкой"
            }
        }
    }

    func load(query: String, includeAdult: Bool = false) async throws -> [LibraryItem] {
        try await CatalogTitleSearch.load(query: query, recovery: !query.isEmpty) { term in
            try await fetch(Self.request(query: term, censored: !includeAdult))
        }
    }

    func filtered(query: String, facets: Set<CatalogFacet.ID>, rating: CatalogClassification.AgeRating?,
                  policy: CatalogAgePolicy) async throws -> [LibraryItem] {
        try await CatalogTitleSearch.load(query: query, recovery: !query.isEmpty) { term in
            try await fetch(Self.request(query: term, facets: facets, rating: rating?.shikimoriValue,
                                         censored: !policy.showAdult))
        }
    }

    func fetchTaxonomy() async throws -> CatalogTaxonomy {
        struct Envelope: Decodable {
            struct Payload: Decodable {
                struct Row: Decodable { let id: String; let name: String; let russian: String; let kind: String }
                let genres: [Row]
            }
            let data: Payload
        }
        let request = try Self.graphQL("""
            { genres(entryType: Anime) { id name russian kind } }
            """)
        let rows = try JSONDecoder().decode(Envelope.self, from: await boundedHTTPSData(session: session, request: request))
        let facets = rows.data.genres.compactMap { row -> CatalogFacet? in
            guard let id = Int(row.id), id > 0, let kind = CatalogFacet.Kind(rawValue: row.kind),
                  let title = CatalogIdentity.nonblank(row.russian) ?? CatalogIdentity.nonblank(row.name) else { return nil }
            return .init(id: .init(scope: .anime, value: id), title: title, kind: kind)
        }
        guard !facets.isEmpty else { throw MediaLocationError.invalidCatalog }
        return .init(facets: facets, ratings: CatalogClassification.AgeRating.shikimoriOptions)
    }

    func homeShelves(year: Int = Calendar(identifier: .gregorian)
                      .component(.year, from: Date())) async throws -> [CatalogIdentityShelf] {
        let shelves = await withTaskGroup(of: (Int, CatalogIdentityShelf?).self) { group in
            for (index, shelf) in Shelf.allCases.enumerated() {
                group.addTask {
                    do {
                        let items = try await fetch(Self.request(shelf: shelf, year: year))
                        return (index, items.isEmpty ? nil : .init(id: "shikimori-\(shelf.rawValue)", title: shelf.title, items: items))
                    } catch {
                        return (index, nil)
                    }
                }
            }
            var result: [(Int, CatalogIdentityShelf)] = []
            for await (index, shelf) in group {
                if let shelf { result.append((index, shelf)) }
            }
            return result.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
        try Task.checkCancellation()
        guard !shelves.isEmpty else { throw MediaLocationError.invalidCatalog }
        return shelves
    }

    private func fetch(_ request: URLRequest) async throws -> [LibraryItem] {
        try Self.decode(await boundedHTTPSData(session: session, request: request))
    }

    private static func graphQL(_ query: String, variables: [String: Any] = [:]) throws -> URLRequest {
        var request = URLRequest(url: URL(string: "https://shikimori.io/api/graphql")!, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("iLampa Lite", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        return request
    }

    struct PlaybackWork: Decodable, Sendable {
        struct AirDate: Decodable, Sendable { let year: Int? }
        struct Relation: Decodable, Sendable {
            struct Work: Decodable, Sendable { let malId: String? }
            let relationKind: String
            let anime: Work?
        }
        let id: String
        let malId: String?
        let name: String
        let russian: String?
        let english: String?
        let japanese: String?
        let synonyms: [String]?
        let kind: String?
        let episodes: Int?
        let episodesAired: Int?
        let duration: Int?
        let airedOn: AirDate?
        let related: [Relation]?

        var titles: [String] { [russian, name, english, japanese].compactMap { $0 } + (synonyms ?? []) }
        var mediaKind: MediaKind? { animeKind(kind) }
        var episodeCount: Int? {
            [episodes, episodesAired].compactMap { $0 }.filter { $0 > 0 }.max()
        }
    }

    func playbackWorks(ids: [Int]) async throws -> [PlaybackWork] {
        guard !ids.isEmpty, ids.count <= 24, ids.allSatisfy({ $0 > 0 }) else { return [] }
        struct Payload: Decodable { let animes: [PlaybackWork] }
        struct Envelope: Decodable { let data: Payload }
        var request = try Self.graphQL("""
            query PlaybackWorks($ids: String!) {
                animes(ids: $ids, limit: 24) {
                    id malId name russian english japanese synonyms episodes episodesAired duration kind airedOn { year }
                    related { relationKind anime { malId } }
                }
            }
            """, variables: ["ids": ids.map(String.init).joined(separator: ",")])
        request.timeoutInterval = 6
        let result = try JSONDecoder().decode(Envelope.self, from: await boundedHTTPSData(session: session, request: request))
        return result.data.animes
    }

    static func request(query: String = "", shelf: Shelf? = nil, year: Int? = nil,
                        facets: Set<CatalogFacet.ID> = [], rating: String? = nil, censored: Bool = true) throws -> URLRequest {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var variables: [String: Any] = [:]
        if !text.isEmpty {
            variables = ["search": String(text.prefix(120))]
        } else {
            switch shelf {
            case .season:
                guard let year, (1917...9999).contains(year) else { throw MediaLocationError.invalidCatalog }
                variables = ["order": "popularity", "season": String(year)]
            case .ranked:
                variables = ["order": "ranked"]
            case nil:
                variables = ["order": "popularity"]
            }
        }
        variables["censored"] = censored
        variables["genre"] = facets.isEmpty ? nil : facets.map(\.value).sorted().map(String.init).joined(separator: ",")
        variables["rating"] = rating
        return try graphQL("""
                query AnimeCatalog($search: String, $order: OrderEnum, $season: SeasonString,
                                   $genre: String, $rating: RatingString, $censored: Boolean) {
                    animes(search: $search, order: $order, season: $season, genre: $genre, rating: $rating,
                           limit: 24, censored: $censored) {
                         id malId name russian english japanese synonyms kind description episodes episodesAired score rating status
                        airedOn { year } poster { mainUrl }
                        genres { id name russian kind }
                        videos { kind url }
                    }
                }
                """, variables: variables)
    }

    static func decode(_ data: Data) throws -> [LibraryItem] {
        struct Anime: Decodable {
            struct Poster: Decodable { let mainUrl: String? }
            struct Date: Decodable { let year: Int? }
            struct Video: Decodable { let kind: String?; let url: String? }
            struct Genre: Decodable { let id: String?; let name: String?; let russian: String?; let kind: String? }
            let id: String
            let malId: String?
            let name: String
            let russian: String?
            let english: String?
            let japanese: String?
            let synonyms: [String]?
            let kind: String?
            let description: String?
            let episodes: Int?
            let episodesAired: Int?
            let score: Double?
            let rating: CatalogClassification.Field<String>?
            let status: CatalogClassification.Field<String>?
            let airedOn: Date?
            let poster: Poster?
            let videos: [Video]?
            let genres: [Genre]?
        }
        struct Results: Decodable { let animes: [Anime] }
        struct Envelope: Decodable { let data: Results? }
        guard let results = try JSONDecoder().decode(Envelope.self, from: data).data else {
            throw MediaLocationError.invalidCatalog
        }
        return results.animes.prefix(24).compactMap { row in
            guard let id = Int(row.id), id > 0,
                  let title = CatalogIdentity.nonblank(row.russian) ?? CatalogIdentity.nonblank(row.name) else { return nil }
            let kind = animeKind(row.kind)
            let original = [row.english, row.name, row.japanese].compactMap(CatalogIdentity.nonblank).first { $0 != title }
            let trailer = row.videos?.lazy
                .filter { ["pv", "trailer", "teaser"].contains($0.kind ?? "") }
                .compactMap { $0.url.flatMap(httpsURL)?.absoluteString }.first
            let classification = CatalogClassification(
                ageRatings: [CatalogClassification.AgeRating.shikimori(row.rating?.value)].compactMap { $0 },
                shikimoriStatus: CatalogClassification.ReleaseStatus.shikimori(row.status?.value),
                facets: row.genres.map { Set($0.compactMap { genre in
                    guard let id = genre.id.flatMap({ Int($0) }), id > 0 else { return nil }
                    return CatalogFacet.ID(scope: .anime, value: id)
                }) },
                adult: row.rating?.value == "rx" ? true : nil,
                regionalRatingChecked: row.rating?.value != nil ? true : nil
            )
            return LibraryItem(id: LibraryItem.animeID(mal: kind == nil ? nil : row.malId.flatMap { Int($0) },
                                                       fallback: "shiki:\(id)"),
                                title: title, overview: MetadataTextCleaner.clean(row.description),
                                poster: row.poster?.mainUrl.flatMap(httpsURL)?.absoluteString, trailer: trailer,
                                kind: kind, anime: true, year: row.airedOn?.year,
                                rating: row.score,
                                episodeCount: [row.episodes, row.episodesAired].compactMap { $0 }.filter { $0 > 0 }.max(),
                                originalTitle: original,
                                genres: row.genres?.filter { $0.kind == "genre" }.compactMap {
                                    CatalogIdentity.nonblank($0.russian) ?? CatalogIdentity.nonblank($0.name)
                                   }, alternateTitles: ([row.russian, row.english, row.name, row.japanese]
                                      .compactMap { $0 } + (row.synonyms ?? []))
                                      .compactMap(CatalogIdentity.nonblank).filter { $0 != title && $0 != original },
                                  catalogClassification: classification, catalogShikimoriID: id)
        }
    }
}

/// Native AniLibria API, adapted from the old resolver without Lampa identity guesses.
struct AniLibriaSource {
    let session: URLSession
    private static let root = "https://anilibria.top"
    private static let fallbackRoots = ["https://anilibria.top", "https://aniliberty.top"]

    struct SearchRelease: Decodable, Sendable {
        struct Name: Decodable, Sendable {
            let main: String?
            let english: String?
            let alternative: String?
            init(main: String?, english: String?, alternative: String? = nil) {
                self.main = main
                self.english = english
                self.alternative = alternative
            }

            var aliases: [String] {
                (alternative?.split(separator: ",") ?? []).compactMap { CatalogIdentity.nonblank(String($0)) }
            }

            var titles: [String] {
                [main, english].compactMap(CatalogIdentity.nonblank) + aliases
            }
        }
        struct Kind: Decodable, Sendable { let value: String? }
        struct MAL: Decodable, Sendable {
            let id: Int?
            let rating: Double?

            private enum CodingKeys: CodingKey { case id, rating }

            init(id: Int?, rating: Double?) {
                self.id = id
                self.rating = rating
            }

            init(from decoder: Decoder) {
                let values = try? decoder.container(keyedBy: CodingKeys.self)
                id = try? values?.decode(Int.self, forKey: .id)
                rating = try? values?.decode(Double.self, forKey: .rating)
            }
        }
        let id: Int
        let year: Int?
        let name: Name
        let type: Kind?
        let episodes_total: Int?
        let is_blocked_by_geo: Bool?
        let is_blocked_by_copyrights: Bool?
        var mal: MAL? = nil
        var average_duration_of_episode: Int? = nil
        var mediaKind: MediaKind? { animeKind(type?.value) }
    }

    func load(query: String) async throws -> [LibraryItem] {
        try await CatalogTitleSearch.load(query: query, fetch: fetchCatalog)
    }

    private func fetchCatalog(query: String) async throws -> [LibraryItem] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = text.isEmpty ? "anime/releases/latest" : "app/search/releases"
        var lastError: Error = MediaLocationError.invalidCatalog
        for base in await orderedRoots() {
            try Task.checkCancellation()
            var parts = URLComponents(string: "\(base)/api/v1/\(path)")!
            parts.queryItems = text.isEmpty ? [.init(name: "limit", value: "20")]
                : [.init(name: "query", value: String(text.prefix(120)))]
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            do {
                let data = try await boundedHTTPSData(session: session, url: parts.url!)
                let items = try Self.decodeCatalog(data, root: base)
                if let host = URL(string: base)?.host {
                    await rememberAPIHost(host)
                }
                return items
            } catch {
                try Task.checkCancellation()
                lastError = error
                DebugDiagnosticsStore.log("AniLibria", "stage=catalog domain=\(URL(string: base)?.host ?? "") err=\(NetworkFailureKind.classify(error).shortLabel)")
            }
        }
        throw lastError
    }

    func searchReleases(query: String) async -> [SearchRelease] {
        (try? await fetchReleaseMatches(query: query))?.filter {
            $0.is_blocked_by_geo != true && $0.is_blocked_by_copyrights != true
        } ?? []
    }

    func fetchReleaseMatches(query: String) async throws -> [SearchRelease] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        var lastError: Error = URLError(.cannotConnectToHost)
        for base in await orderedRoots() {
            try Task.checkCancellation()
            guard let host = URL(string: base)?.host,
                  await !OnlineSessionCache.shared.shouldSkip(host: host) else { continue }
            var parts = URLComponents(string: "\(base)/api/v1/app/search/releases")!
            parts.queryItems = [.init(name: "query", value: String(text.prefix(120)))]
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            guard let url = parts.url else { continue }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
            req.httpShouldHandleCookies = false
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            do {
                SourceDiscoveryLog.current?.attempt("title", text)
                let data = try await boundedHTTPSData(session: session, request: req)
                let releases = try JSONDecoder().decode([SearchRelease].self, from: data)
                SourceDiscoveryLog.current?.results(releases.count)
                await rememberAPIHost(host)
                // Both domains expose the same catalog. A valid empty result
                // is a title miss, not a reason to repeat it on a mirror.
                return releases
            } catch {
                lastError = error
                await OnlineSessionCache.shared.recordFailure(host: host, error: error)
                DebugDiagnosticsStore.log("AniLibria", "stage=search domain=\(host) query='\(text)' err=\(NetworkFailureKind.classify(error).shortLabel)")
            }
        }
        throw lastError
    }

    func findBestRelease(queries: [String], year: Int?, season: Int?, kind: MediaKind?) async -> SearchRelease? {
        var seen = Set<String>()
        let searchQueries = (kind == .movie ? queries : queries + queries.map(TitleMatching.withoutSeasonSuffix))
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        for raw in searchQueries.prefix(4) {
            let candidates = await searchReleases(query: raw)
            guard !candidates.isEmpty else { continue }
            if let best = Self.pickBestRelease(from: candidates, queries: queries, year: year, season: season, kind: kind) {
                return best
            }
        }
        return nil
    }

    static func rejection(_ row: SearchRelease, for target: PlaybackDiscoveryTarget) -> PlaybackDiscoveryTarget.Rejection? {
        guard row.id > 0 else { return .identity }
        if row.is_blocked_by_geo == true || row.is_blocked_by_copyrights == true { return .unavailable }
        let matchedID = target.malID != nil && target.malID == row.mal?.id
        if target.malID != nil, let other = row.mal?.id, !matchedID {
            return target.adjacentMALIDs.contains(other) ? .season : .identity
        }
        if !target.releaseScoped, let selected = target.global,
           (PlaybackDiscoveryTarget.explicitSeason(row.name.titles) ?? 1) != selected.season { return .season }
        return target.rejection(names: row.name.titles, year: row.year, kind: row.mediaKind, identified: matchedID,
                                expectedEpisodeCount: target.releaseScoped ? target.item.episodeCount : nil,
                                candidateEpisodeCount: row.episodes_total, candidateDuration: row.average_duration_of_episode)
    }

    static func pickBestRelease(from releases: [SearchRelease], queries: [String], year: Int?,
                                season: Int?, kind: MediaKind?) -> SearchRelease? {
        let targetSeason = season ?? 1
        let queryNames = queries.map(CatalogTitleSearch.tokens).filter { !$0.isEmpty }
        var best: (score: Double, release: SearchRelease)?
        var tied = false
        for r in releases {
            guard r.id > 0, r.is_blocked_by_geo != true, r.is_blocked_by_copyrights != true else { continue }
            let releaseKind = animeKind(r.type?.value)
            if let kind, let releaseKind, kind != releaseKind { continue }
            let verified = releaseKind == .series ? AnimeSeasonMetadata.entry(for: r.mal?.id, aniLibriaID: r.id) : nil
            let titles = r.name.titles + (verified?.aliases ?? [])
            let exactTitle = titles.contains { queryNames.contains(CatalogTitleSearch.tokens($0)) }

            if kind != .movie, kind != .special {
                let seasons = Set(r.name.titles.compactMap(TitleMatching.extractedSeason))
                guard seasons.count <= 1, verified == nil || seasons.isEmpty || seasons.first == verified?.number else { continue }
                let releaseSeason = verified?.number ?? seasons.first ?? 1
                // Standalone cards may ask for their local season 1.
                let namedArc = verified != nil && targetSeason == 1 && exactTitle && year != nil && year == r.year
                guard releaseSeason == targetSeason || namedArc else { continue }
            }

            let titleScore: Double
            if exactTitle {
                titleScore = 1.5
            } else if verified != nil {
                // A season ID confirms the number, but still require the full
                // franchise title when the query doesn't name the arc.
                let sharesBase = titles.contains { title in
                    guard let colon = title.firstIndex(of: ":") else { return false }
                    return queryNames.contains(CatalogTitleSearch.tokens(String(title[..<colon])))
                }
                guard sharesBase else { continue }
                titleScore = 1.25
            } else {
                titleScore = titles.map { TitleMatching.similarityScore(candidate: $0, queries: queries) }.max() ?? 0
                guard titleScore >= 0.72 else { continue }
            }
            var score = titleScore * 10
            if kind == releaseKind { score += 3 }
            if targetSeason == 1, let year, let ry = r.year {
                guard (1...9999).contains(year), (1...9999).contains(ry), abs(year - ry) <= 1 else { continue }
                score += year == ry ? 1.5 : 1
            }
            if best == nil || score > best!.score {
                best = (score, r)
                tied = false
            } else if score == best?.score, r.id != best?.release.id {
                tied = true
            }
        }
        return tied ? nil : best?.release
    }

    func episodes(for release: Int) async throws -> [Episode] {
        try await episodeList(for: release).episodes
    }

    func episodeList(for release: Int) async throws -> EpisodeList {
        guard release > 0 else { throw MediaLocationError.invalidCatalog }
        var lastError: Error = MediaLocationError.invalidCatalog
        for base in await orderedRoots() {
            try Task.checkCancellation()
            guard let url = URL(string: "\(base)/api/v1/anime/releases/\(release)?include=name,mal,type,episodes,is_blocked_by_geo,is_blocked_by_copyrights"),
                  let host = url.host,
                  await !OnlineSessionCache.shared.shouldSkip(host: host) else { continue }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
            req.httpShouldHandleCookies = false
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            do {
                let data = try await boundedHTTPSData(session: session, request: req)
                let list = try Self.decodeEpisodeList(data, release: release)
                DebugDiagnosticsStore.log("AniLibria", "stage=episodes domain=\(host) release=\(release) -> \(list.episodes.count) eps")
                await rememberAPIHost(host)
                return list
            } catch {
                lastError = error
                await OnlineSessionCache.shared.recordFailure(host: host, error: error)
                DebugDiagnosticsStore.log("AniLibria", "stage=episodes domain=\(host) release=\(release) err=\(NetworkFailureKind.classify(error).shortLabel)")
            }
        }
        throw lastError
    }

    private func orderedRoots() async -> [String] {
        guard let host = await NetworkManager.shared.preferredHost(for: "AniLibria API") else { return Self.fallbackRoots }
        let preferred = "https://\(host)"
        guard Self.fallbackRoots.contains(preferred) else { return Self.fallbackRoots }
        return [preferred] + Self.fallbackRoots.filter { $0 != preferred }
    }

    private func rememberAPIHost(_ host: String) async {
        await OnlineSessionCache.shared.recordSuccess(host: host)
        await NetworkManager.shared.rememberWorkingHost(host, for: "AniLibria API")
    }

    static func decodeCatalog(_ data: Data, root: String = AniLibriaSource.root) throws -> [LibraryItem] {
        struct Release: Decodable {
            struct Poster: Decodable { let src: String? }
            struct AgeRating: Decodable { let label: String?; let is_adult: Bool? }
            struct Genre: Decodable { let name: String? }
            let id: Int
            let year: Int?
            let name: SearchRelease.Name
            let poster: Poster?
            let description: String?
            let type: SearchRelease.Kind?
            let mal: SearchRelease.MAL?
            let episodes_total: Int?
            let age_rating: CatalogClassification.Field<AgeRating>?
            let is_ongoing: CatalogClassification.Field<Bool>?
            let genres: CatalogClassification.Field<[Genre]>?
            let is_blocked_by_geo: Bool?
            let is_blocked_by_copyrights: Bool?
        }
        return try JSONDecoder().decode([Release].self, from: data).prefix(50).compactMap { row in
            guard row.id > 0, let name = CatalogIdentity.nonblank(row.name.main)
                ?? CatalogIdentity.nonblank(row.name.english) else { return nil }
            let poster = row.poster?.src.flatMap { path in
                path.hasPrefix("/") && !path.hasPrefix("//") ? httpsURL(root + path) : httpsURL(path)
            }
            let allowed = row.is_blocked_by_geo != true && row.is_blocked_by_copyrights != true
            let kind = animeKind(row.type?.value)
            let original = CatalogIdentity.nonblank(row.name.english)
            let alternative = CatalogIdentity.nonblank(row.name.alternative)
            let aliases = [alternative].compactMap { $0 } + row.name.aliases.filter { $0 != alternative }
            let classification = CatalogClassification(
                ageRatings: [CatalogClassification.AgeRating.aniLibria(row.age_rating?.value?.label)].compactMap { $0 },
                aniLibriaOngoing: row.is_ongoing?.value,
                adult: row.age_rating?.value?.is_adult
            )
            return LibraryItem(id: LibraryItem.animeID(mal: kind == nil ? nil : row.mal?.id,
                                                       fallback: "anilibria:\(row.id)"), title: name,
                                overview: MetadataTextCleaner.clean(row.description), poster: poster?.absoluteString,
                                kind: kind, anime: true, year: row.year,
                                rating: row.mal?.rating, episodeCount: row.episodes_total,
                                 aniLibriaIDs: allowed ? [row.id] : nil,
                                 originalTitle: original == name ? nil : original,
                                 genres: row.genres?.value?.compactMap { CatalogIdentity.nonblank($0.name) },
                                 alternateTitles: aliases.isEmpty ? nil : aliases,
                                 catalogClassification: classification)
        }
    }

    struct Episode: Decodable, Sendable {
        let id: String
        let name: String?
        let ordinal: Double
        let release_id: Int
        let hls_480: String?
        let hls_720: String?
        let hls_1080: String?
        private let skip: MediaSkipAniLibriaEpisode?

        private enum CodingKeys: String, CodingKey { case id, name, ordinal, release_id, hls_480, hls_720, hls_1080 }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            id = try fields.decode(String.self, forKey: .id)
            name = try fields.decodeIfPresent(String.self, forKey: .name)
            ordinal = try fields.decode(Double.self, forKey: .ordinal)
            release_id = try fields.decode(Int.self, forKey: .release_id)
            hls_480 = try fields.decodeIfPresent(String.self, forKey: .hls_480)
            hls_720 = try fields.decodeIfPresent(String.self, forKey: .hls_720)
            hls_1080 = try fields.decodeIfPresent(String.self, forKey: .hls_1080)
            skip = try? MediaSkipAniLibriaEpisode(from: decoder)
        }

        var label: String {
            let number = ordinal.formatted(.number.grouping(.never).precision(.fractionLength(0...3)))
            return ["Серия \(number)", name].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }

        var links: [MediaLink] {
            [(1080, hls_1080), (720, hls_720), (480, hls_480)].compactMap { height, address in
                guard let url = address.flatMap(httpsURL),
                      url.pathExtension.caseInsensitiveCompare("m3u8") == .orderedSame else { return nil }
                return MediaLink(title: "AniLibria", url: url.absoluteString, voice: "AniLibria", quality: "\(height)p",
                                 playbackContainer: .hls, skipMetadata: skip?.metadata(for: url.absoluteString))
            }
        }
    }

    struct EpisodeList: Sendable {
        let season: Int?
        let episodes: [Episode]
    }

    static func decodeEpisodes(_ data: Data, release: Int) throws -> [Episode] {
        try decodeEpisodeList(data, release: release).episodes
    }

    static func decodeEpisodeList(_ data: Data, release: Int) throws -> EpisodeList {
        struct Details: Decodable {
            let name: SearchRelease.Name?
            let mal: SearchRelease.MAL?
            let type: SearchRelease.Kind?
            let episodes: [Episode]?
            let is_blocked_by_geo: Bool?
            let is_blocked_by_copyrights: Bool?
        }
        let details = try JSONDecoder().decode(Details.self, from: data)
        guard details.is_blocked_by_copyrights != true, details.is_blocked_by_geo != true else {
            return EpisodeList(season: nil, episodes: [])
        }
        var seen = Set<String>()
        let episodes = (details.episodes ?? []).prefix(1000).filter {
            $0.release_id == release && $0.ordinal.isFinite && $0.ordinal >= 0 && !$0.id.isEmpty
                && seen.insert($0.id).inserted
        }.sorted { ($0.ordinal, $0.id) < ($1.ordinal, $1.id) }
        let namedSeasons = Set((details.name?.titles ?? []).compactMap(TitleMatching.extractedSeason))
        let verified = animeKind(details.type?.value) == .series
            ? AnimeSeasonMetadata.entry(for: details.mal?.id, aniLibriaID: release) : nil
        let season = verified?.number ?? (namedSeasons.count == 1 ? namedSeasons.first : nil)
        return EpisodeList(season: season, episodes: episodes)
    }
}

private func animeKind(_ value: String?) -> MediaKind? {
    switch value?.lowercased() {
    case "movie": return .movie
    case "tv": return .series
    case "special", "ova", "ona", "oad", "tv_special", "music": return .special
    default: return nil
    }
}
