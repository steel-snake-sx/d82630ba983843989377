import CryptoKit
import Foundation

enum MediaLocationError: LocalizedError {
    case invalidURL
    case invalidCatalog
    case http(Int)
    case torrentNeedsEngine

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "Нужна полная HTTPS-ссылка."
        case .invalidCatalog: return "Источник вернул некорректный каталог."
        case .http(let code): return "Источник ответил HTTP \(code)."
        case .torrentNeedsEngine: return "В этой сборке торрент-движок ещё не подключён."
        }
    }
}

func httpsURL(_ raw: String) -> URL? {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.contains("\\"), let parts = URLComponents(string: text),
          parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
          parts.user == nil, parts.password == nil else { return nil }
    return parts.url
}

enum PlaybackLocation: Equatable {
    case stream(URL)
    case torrent(URL)

    init(_ raw: String) throws {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let magnetText = text.lowercased().hasPrefix("magnet:")
            ? String(text.prefix { $0 != "#" }) : text
        if let url = URL(string: magnetText), url.scheme?.lowercased() == "magnet",
           let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
           parts.host == nil, parts.queryItems?.contains(where: {
               $0.name == "xt" && $0.value?.range(
                   of: #"^(urn:btih:([0-9a-f]{40}|[a-z2-7]{32})|urn:btmh:1220[0-9a-f]{64})$"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
           }) == true {
            self = .torrent(url)
        } else if let url = httpsURL(text) {
            self = url.pathExtension.lowercased() == "torrent" ? .torrent(url) : .stream(url)
        } else {
            throw MediaLocationError.invalidURL
        }
    }

    var playableURL: URL {
        get throws {
            guard case .stream(let url) = self else { throw MediaLocationError.torrentNeedsEngine }
            return url
        }
    }
}

struct LibraryItem: Codable, Identifiable, Equatable {
    var id: String
    let title: String
    var overview: String = ""
    var poster: String?
    var sources: [MediaLink] = []
    var trailer: String?
    var stremio: StremioReference?
    var kind: MediaKind?
    var anime: Bool?
    var year: Int?
    var rating: Double?
    var episodeCount: Int?
    var aniLibriaIDs: [Int]?
    var personal: PersonalReference?
    var kodik: KodikReference?
    var originalTitle: String?
    var backdrop: String?
    var genres: [String]?
    var catalogTMDBID: Int?
    var alternateTitles: [String]?
    var catalogClassification: CatalogClassification?
    var catalogShikimoriID: Int?

    static func animeID(mal: Int?, fallback: String) -> String {
        guard let mal, mal > 0 else { return fallback }
        return "mal:anime:\(mal)"
    }

    var metadataOnly: Self {
        var copy = self
        copy.sources = []
        if id.hasPrefix("feed:") {
            // Artwork and trailers in private feeds can contain signed URLs.
            copy.poster = nil
            copy.backdrop = nil
            copy.trailer = nil
        }
        if let kodik {
            copy.kodik = KodikReference(providerID: kodik.providerID, translation: kodik.translation, episodes: [],
                                        imdbID: kodik.imdbID, shikimoriID: kodik.shikimoriID)
        }
        return copy
    }

    /// Catalog IDs are namespaced; never join variants just because their titles match.
    static func merged(_ items: [Self]) -> [Self] {
        var result: [Self] = []
        var index: [String: Int] = [:]
        for item in items {
            guard let i = index[item.id] else {
                index[item.id] = result.count
                result.append(item)
                continue
            }
            guard result[i].kind == nil || item.kind == nil || result[i].kind == item.kind else { continue }
            if result[i].overview.isEmpty { result[i].overview = item.overview }
            result[i].kind = result[i].kind ?? item.kind
            result[i].anime = result[i].anime ?? item.anime
            result[i].poster = result[i].poster ?? item.poster
            result[i].trailer = result[i].trailer ?? item.trailer
            result[i].year = result[i].year ?? item.year
            result[i].rating = result[i].rating ?? item.rating
            result[i].episodeCount = result[i].episodeCount ?? item.episodeCount
            result[i].stremio = result[i].stremio ?? item.stremio
            result[i].originalTitle = result[i].originalTitle ?? item.originalTitle
            result[i].backdrop = result[i].backdrop ?? item.backdrop
            result[i].catalogTMDBID = result[i].catalogTMDBID ?? item.catalogTMDBID
            result[i].catalogShikimoriID = result[i].catalogShikimoriID ?? item.catalogShikimoriID
            if let classification = item.catalogClassification {
                result[i].catalogClassification = result[i].catalogClassification?.merging(classification) ?? classification
            }
            let aliases = (result[i].alternateTitles ?? []) + [item.title, item.originalTitle].compactMap { $0 }
                + (item.alternateTitles ?? [])
            var seenTitles = Set([result[i].title, result[i].originalTitle].compactMap { $0 })
            let distinct = aliases.filter { seenTitles.insert($0).inserted }
            if !distinct.isEmpty { result[i].alternateTitles = distinct }
            if let genres = item.genres, !genres.isEmpty {
                let existing = result[i].genres ?? []
                var known = Set(existing.map { $0.lowercased() })
                result[i].genres = existing + genres.filter { known.insert($0.lowercased()).inserted }
            }
            if result[i].kodik == nil || (result[i].kodik?.episodes.isEmpty == true && item.kodik?.episodes.isEmpty == false) {
                result[i].kodik = item.kodik
            }
            let releases = (result[i].aniLibriaIDs ?? []) + (item.aniLibriaIDs ?? [])
            var seen = Set<Int>()
            if !releases.isEmpty { result[i].aniLibriaIDs = releases.filter { seen.insert($0).inserted } }
            var links = Set(result[i].sources)
            result[i].sources += item.sources.filter { links.insert($0).inserted }
        }
        return result
    }
}

enum MediaKind: String, Codable {
    case movie, series, special
}

enum PlaybackContainer: String, Codable, Hashable, Sendable {
    case mp4, hls
}

struct MediaLink: Codable, Hashable, Sendable {
    let title: String
    let url: String
    var voice: String?
    var quality: String?
    var torrentFileIndex: Int?
    var opensExternally: Bool?
    var externalSubtitles: [ExternalSubtitle]?
    var continuityID: String?
    var hdRezkaDownload: HDRezkaDownloadReference?
    var sourceName: String?
    var playbackContainer: PlaybackContainer?
    var skipMetadata: MediaSkipMetadata?
    var subtitleFile: StremioSubtitleFile?
    var subtitleReleaseName: String?

    var nativeSubtitles: [ExternalSubtitle] {
        var seen = Set<String>()
        return (externalSubtitles ?? []).filter {
            httpsURL($0.url) != nil && !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && seen.insert($0.url).inserted
        }.prefix(12).map { $0 }
    }

    /// Keep the same named direct variant between episodes, never infer a
    /// different dub from resolution or pick a torrent automatically.
    func continuesEpisode(from prior: MediaLink) -> Bool {
        guard opensExternally != true, prior.opensExternally != true, title == prior.title,
              normalized(voice) == normalized(prior.voice),
              (normalized(quality) ?? StreamQuality.declared(in: title))
                == (normalized(prior.quality) ?? StreamQuality.declared(in: prior.title)),
              case .stream? = try? PlaybackLocation(url),
              case .stream? = try? PlaybackLocation(prior.url) else { return false }
        return true
    }

    private func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

func boundedHTTPSData(session: URLSession, url: URL, limit: Int = 2 * 1024 * 1024,
                      delegate: URLSessionTaskDelegate? = nil) async throws -> Data {
    try await boundedHTTPSData(session: session, request: URLRequest(url: url), limit: limit, delegate: delegate)
}

private let builtInURLProtocolIDs: Set<ObjectIdentifier> = Set(
    (URLSessionConfiguration.ephemeral.protocolClasses ?? []).map(ObjectIdentifier.init)
)

func boundedHTTPSData(session: URLSession, request: URLRequest, limit: Int = 2 * 1024 * 1024,
                       delegate: URLSessionTaskDelegate? = nil,
                       mapHTTPError: ((Int, Data) -> Error)? = nil) async throws -> Data {
    if session === NetworkManager.sourceSession {
        return try await RoutedNetworkCore.shared.routedHTTPSData(
            request: request,
            limit: limit,
            delegate: delegate,
            mapHTTPError: mapHTTPError
        )
    }
    guard let url = request.url, httpsURL(url.absoluteString) != nil else { throw MediaLocationError.invalidURL }
    let hasCustomProtocols = (session.configuration.protocolClasses ?? []).contains {
        !builtInURLProtocolIDs.contains(ObjectIdentifier($0))
    }
    let canUseDoHFallback = !hasCustomProtocols
        && (session.configuration.connectionProxyDictionary?.isEmpty ?? true)
    if canUseDoHFallback, let host = url.host, DoHDirectTransport.shared.isKnownPoisoned(host: host) {
        return try await RoutedNetworkCore.dohHTTPSData(
            request: request,
            limit: limit,
            allowsRedirects: delegate == nil,
            mapHTTPError: mapHTTPError
        )
    }
    let (bytes, response): (URLSession.AsyncBytes, URLResponse)
    do {
        (bytes, response) = try await session.bytes(for: request, delegate: delegate)
    } catch {
        guard canUseDoHFallback, DoHDirectTransport.canFallback(for: error, url: url) else {
            throw error
        }
        return try await RoutedNetworkCore.dohHTTPSData(
            request: request,
            limit: limit,
            allowsRedirects: delegate == nil,
            mapHTTPError: mapHTTPError
        )
    }
    guard let http = response as? HTTPURLResponse, let final = http.url,
          httpsURL(final.absoluteString) != nil else { throw MediaLocationError.invalidURL }
    guard (200...299).contains(http.statusCode) else {
        guard let mapHTTPError else { throw MediaLocationError.http(http.statusCode) }
        var prefix = Data()
        for try await byte in bytes {
            prefix.append(byte)
            if prefix.count == 4096 { break }
        }
        throw mapHTTPError(http.statusCode, prefix)
    }
    guard http.expectedContentLength <= Int64(limit) else { throw MediaLocationError.invalidCatalog }
    var body = Data()
    for try await byte in bytes {
        guard body.count < limit else { throw MediaLocationError.invalidCatalog }
        body.append(byte)
    }
    return body
}

/// Data only: remote feeds cannot supply executable adapters or scripts.
struct MediaFeed {
    let session: URLSession

    func load(from url: URL, bearer: String? = nil) async throws -> [LibraryItem] {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let delegate: CatalogAuthorizationRedirect?
        if let bearer, !bearer.isEmpty {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
            delegate = CatalogAuthorizationRedirect(origin: url)
        } else {
            delegate = nil
        }
        let data = try await boundedHTTPSData(session: session, request: request, delegate: delegate)
        return try Self.decode(data, origin: url)
    }

    static func namespace(for origin: URL) -> String {
        let digest = SHA256.hash(data: Data(origin.absoluteString.utf8))
        return "feed:" + digest.map { String(format: "%02x", $0) }.joined() + ":"
    }

    static func migratedBookmark(_ item: LibraryItem) -> LibraryItem {
        guard item.id.hasPrefix("https:"), let split = item.id.lastIndex(of: "#"),
              let origin = httpsURL(String(item.id[..<split])) else { return item }
        var copy = item
        copy.id = namespace(for: origin) + String(item.id[item.id.index(after: split)...])
        return copy.metadataOnly
    }

    static func decode(_ data: Data, origin: URL) throws -> [LibraryItem] {
        struct Envelope: Decodable {
            let version: Int
            let items: [Item]
        }
        struct Item: Decodable {
            let id: String
            let title: String
            let overview: String?
            let poster: String?
            let sources: [MediaLink]?
            let trailer: String?
            let kind: String?
            let year: Int?
            let originalTitle: String?
            let backdrop: String?
            let genres: [String]?
        }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard envelope.version == 1, envelope.items.count <= 5000 else { throw MediaLocationError.invalidCatalog }
        var identities = Set<String>()
        let namespace = namespace(for: origin)
        return try envelope.items.map { row in
            guard !row.id.isEmpty, row.id.count <= 128, identities.insert(row.id).inserted,
                  !row.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MediaLocationError.invalidCatalog
            }
            return LibraryItem(id: namespace + row.id, title: row.title,
                               overview: MetadataTextCleaner.clean(row.overview), poster: row.poster.flatMap { httpsURL($0)?.absoluteString },
                               sources: (row.sources ?? []).filter { (try? PlaybackLocation($0.url)) != nil },
                               trailer: row.trailer.flatMap { httpsURL($0)?.absoluteString },
                               kind: row.kind.flatMap(MediaKind.init(rawValue:)), year: row.year,
                               originalTitle: row.originalTitle, backdrop: row.backdrop.flatMap { httpsURL($0)?.absoluteString },
                               genres: row.genres)
        }
    }
}

private final class CatalogAuthorizationRedirect: NSObject, URLSessionTaskDelegate {
    private let origin: URL

    init(origin: URL) { self.origin = origin }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let url = request.url, url.scheme?.lowercased() == "https",
              origin.host?.lowercased() == url.host?.lowercased(),
              (origin.port ?? 443) == (url.port ?? 443) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

struct TMDBCatalog {
    static let defaultAPIKey = "4ef0d7355d9ffb5151e987764708ce96"

    enum Shelf: String, CaseIterable {
        case trending = "В тренде"
        case popularMovies = "Популярные фильмы"
        case popularSeries = "Популярные сериалы"
        case anime = "Популярное аниме"
        case topMovies = "Лучшие фильмы"

        var path: String {
            switch self {
            case .trending: return "trending/all/week"
            case .popularMovies: return "movie/popular"
            case .popularSeries: return "tv/popular"
            case .anime: return "discover/tv"
            case .topMovies: return "movie/top_rated"
            }
        }

        var defaultKind: String? {
            switch self {
            case .trending: return nil
            case .popularMovies, .topMovies: return "movie"
            case .popularSeries, .anime: return "tv"
            }
        }

    }

    let session: URLSession
    let token: String

    init(session: URLSession, token: String = "") {
        self.session = session
        self.token = token
    }

    func load(query: String, includeAdult: Bool = false, expandNames: Bool = true) async throws -> [LibraryItem] {
        let trending = query.isEmpty
        let path = trending ? "trending/all/week" : "search/multi"
        let params: [URLQueryItem] = trending ? [] : [.init(name: "query", value: query),
                                                     .init(name: "include_adult", value: String(includeAdult))]
        async let data = get(path, query: params)
        async let movies = taxonomy(.movie)
        async let tv = taxonomy(.tv)
        let directories: [CatalogScope: [CatalogFacet]] = await [.movie: movies ?? [], .tv: tv ?? []]
        let rows = try await Self.decode(data, directories: directories)
        guard expandNames, !trending else { return rows }
        return try await expandSearchNames(rows, query: query, path: path, params: params, directories: directories)
    }

    func homeShelves() async throws -> [CatalogIdentityShelf] {
        async let movieDirectory = taxonomy(.movie)
        async let tvDirectory = taxonomy(.tv)
        let directories: [CatalogScope: [CatalogFacet]] = await [.movie: movieDirectory ?? [], .tv: tvDirectory ?? []]
        let shelves = await withTaskGroup(of: (Int, CatalogIdentityShelf?).self) { group in
            for (index, shelf) in Shelf.allCases.enumerated() {
                group.addTask {
                    var query: [URLQueryItem] = []
                    if shelf == .anime {
                        guard let animation = Self.animation(in: directories[.tv] ?? []) else { return (index, nil) }
                        query = [.init(name: "with_genres", value: String(animation)),
                                 .init(name: "with_original_language", value: "ja")]
                    }
                    guard let data = try? await get(shelf.path, query: query),
                          let items = try? Self.decode(data, defaultMediaType: shelf.defaultKind, isAnimeShelf: shelf == .anime,
                                                       directories: directories),
                          !items.isEmpty else {
                        return (index, nil)
                    }
                    return (index, CatalogIdentityShelf(id: "tmdb-\(shelf.path)", title: shelf.rawValue, items: items))
                }
            }
            var result: [(Int, CatalogIdentityShelf)] = []
            for await (index, shelf) in group {
                if let shelf { result.append((index, shelf)) }
            }
            return result.sorted { $0.0 < $1.0 }.map(\.1)
        }
        try Task.checkCancellation()
        guard !shelves.isEmpty else { throw MediaLocationError.invalidCatalog }
        return shelves
    }

    func fetchTaxonomy(_ scope: CatalogScope) async throws -> CatalogTaxonomy {
        async let genres = get("genre/\(scope.rawValue)/list")
        async let certifications = get("certification/\(scope.rawValue)/list")
        struct GenreList: Decodable { struct Genre: Decodable { let id: Int; let name: String }; let genres: [Genre] }
        struct CertificationList: Decodable {
            struct Entry: Decodable { let certification: String; let order: Int }
            let certifications: [String: [Entry]]
        }
        let facets = try await JSONDecoder().decode(GenreList.self, from: genres).genres.compactMap { genre -> CatalogFacet? in
            guard genre.id > 0, let title = CatalogIdentity.nonblank(genre.name) else { return nil }
            return .init(id: .init(scope: scope, value: genre.id), title: title, kind: .genre)
        }
        guard !facets.isEmpty else { throw MediaLocationError.invalidCatalog }
        // Genres are usable even on a route where the separate age-rating
        // endpoint is unavailable. Cancellation must still cancel the refresh.
        let ratings = (try? await JSONDecoder().decode(CertificationList.self, from: certifications).certifications["RU"]) ?? []
        try Task.checkCancellation()
        return CatalogTaxonomy(facets: facets, ratings: ratings.sorted { $0.order < $1.order }
            .compactMap { Self.regionalRating($0.certification, scope: scope) })
    }

    func filtered(query: String, scope: CatalogScope, facets: Set<CatalogFacet.ID>,
                  rating: CatalogClassification.AgeRating?, policy: CatalogAgePolicy,
                  expandNames: Bool = true) async throws -> [LibraryItem] {
        let path = "\(query.isEmpty ? "discover" : "search")/\(scope.rawValue)"
        var params = [URLQueryItem(name: "include_adult", value: String(policy.showAdult))]
        if query.isEmpty {
            if !facets.isEmpty {
                let ids = facets.map(\.value).sorted().map(String.init).joined(separator: ",")
                params.append(.init(name: "with_genres", value: ids))
            }
            if scope == .movie, let rating, policy.unknown != .only {
                params += [.init(name: "certification_country", value: "RU"),
                           .init(name: "certification", value: rating.code)]
            }
        } else {
            params.append(.init(name: "query", value: query))
        }
        async let data = get(path, query: params)
        async let directory = taxonomy(scope)
        let directories = await [scope: directory ?? []]
        let rows = try await Self.decode(data, defaultMediaType: scope.rawValue, directories: directories).filter {
            facets.isSubset(of: $0.catalogClassification?.facets ?? [])
        }
        guard expandNames, !query.isEmpty else { return rows }
        return try await expandSearchNames(rows, query: query, path: path, params: params, directories: directories,
                                           scope: scope, facets: facets)
    }

    private func expandSearchNames(_ rows: [LibraryItem], query: String, path: String, params: [URLQueryItem],
                                   directories: [CatalogScope: [CatalogFacet]], scope: CatalogScope? = nil,
                                   facets: Set<CatalogFacet.ID> = []) async throws -> [LibraryItem] {
        let words = CatalogTitleSearch.tokens(query)
        guard !rows.isEmpty, !CatalogTitleSearch.hasFullMatch(rows, words: words) else { return rows }
        var candidates = rows
        if query.utf8.contains(where: { (65...90).contains($0) || (97...122).contains($0) }),
           let english = try? await get(path, query: params, language: "en-US"),
           let localized = try? Self.decode(english, defaultMediaType: scope?.rawValue, directories: directories) {
            candidates = LibraryItem.merged(rows + localized.filter {
                facets.isSubset(of: $0.catalogClassification?.facets ?? [])
            })
        }
        try Task.checkCancellation()
        guard CatalogTitleSearch.rank(candidates, query: query).isEmpty else { return candidates }
        // Search can match localized aliases that aren’t included in the
        // response. Resolve them only for the first few provider candidates.
        let aliases = await withTaskGroup(of: (Int, [String]).self) { group in
            for (index, item) in candidates.prefix(3).enumerated() {
                group.addTask { (index, await alternativeTitles(for: item)) }
            }
            var values: [(Int, [String])] = []
            for await row in group { values.append(row) }
            return values
        }
        try Task.checkCancellation()
        for (index, names) in aliases where !names.isEmpty {
            candidates[index].alternateTitles = (candidates[index].alternateTitles ?? []) + names
        }
        return candidates
    }

    private func alternativeTitles(for item: LibraryItem) async -> [String] {
        struct Titles: Decodable {
            struct Entry: Decodable { let title: String }
            let titles: [Entry]?
            let results: [Entry]?
        }
        guard let id = item.catalogTMDBID, let kind = item.kind,
              let data = try? await get("\(kind == .movie ? "movie" : "tv")/\(id)/alternative_titles"),
              let titles = try? JSONDecoder().decode(Titles.self, from: data) else { return [] }
        return (titles.titles ?? titles.results ?? []).prefix(64).compactMap { CatalogIdentity.nonblank($0.title) }
    }

    /// Search and TV Discover do not accept regional rating filters. Resolve
    /// certifications only for the bounded result page, with four in flight.
    func applyingRegionalRatings(_ items: [LibraryItem], scope: CatalogScope) async -> [LibraryItem] {
        var result: [LibraryItem] = []
        for start in stride(from: 0, to: items.count, by: 4) {
            if Task.isCancelled { break }
            let batch = await withTaskGroup(of: (Int, LibraryItem).self) { group in
                for index in start..<min(start + 4, items.count) {
                    let item = items[index]
                    group.addTask { (index, await withRegionalRatings(item, scope: scope)) }
                }
                var rows: [(Int, LibraryItem)] = []
                for await row in group { rows.append(row) }
                return rows.sorted { $0.0 < $1.0 }.map(\.1)
            }
            result += batch
        }
        return result
    }

    private func withRegionalRatings(_ item: LibraryItem, scope: CatalogScope) async -> LibraryItem {
        struct TV: Decodable {
            struct Entry: Decodable { let iso_3166_1: String; let rating: String }
            let results: [Entry]
        }
        struct Movie: Decodable {
            struct Entry: Decodable {
                struct Release: Decodable { let certification: String }
                let iso_3166_1: String
                let release_dates: [Release]
            }
            let results: [Entry]
        }
        guard let id = item.catalogTMDBID, let data = try? await get("\(scope.rawValue)/\(id)/\(scope == .movie ? "release_dates" : "content_ratings")")
        else { return item }
        let codes: [String]
        if scope == .movie {
            guard let rows = try? JSONDecoder().decode(Movie.self, from: data).results else { return item }
            codes = rows.filter { $0.iso_3166_1 == "RU" }.flatMap { $0.release_dates.map(\.certification) }
        } else {
            guard let rows = try? JSONDecoder().decode(TV.self, from: data).results else { return item }
            codes = rows.filter { $0.iso_3166_1 == "RU" }.map(\.rating)
        }
        let ratings = Set(codes.compactMap { Self.regionalRating($0, scope: scope) }).sorted { $0.code < $1.code }
        guard let classification = CatalogClassification(ageRatings: ratings, regionalRatingChecked: true) else { return item }
        var copy = item
        copy.catalogClassification = item.catalogClassification?.merging(classification) ?? classification
        return copy
    }

    private static func regionalRating(_ code: String, scope: CatalogScope) -> CatalogClassification.AgeRating? {
        guard let code = CatalogIdentity.nonblank(code), code != "NR" else { return nil }
        return .init(system: scope == .movie ? .tmdbMovieRU : .tmdbTVRU, code: code)
    }

    private func taxonomy(_ scope: CatalogScope) async -> [CatalogFacet]? {
        let cache = CatalogTaxonomyCache.shared
        if let saved = await cache.cached(scope) { return saved.facets }
        return try? await cache.refresh(scope) { try await fetchTaxonomy(scope) }.facets
    }

    private func get(_ path: String, query: [URLQueryItem] = [], language: String = "ru-RU") async throws -> Data {
        var parts = URLComponents(string: "https://api.themoviedb.org/3/\(path)")!
        parts.queryItems = [.init(name: "language", value: language)] + query
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return try await boundedHTTPSData(session: session, request: authorizedRequest(for: parts), delegate: NoRedirects())
    }

    struct PlaybackDetails: Decodable, Sendable {
        struct Titles: Decodable, Sendable {
            struct Row: Decodable, Sendable { let title: String; let iso_3166_1: String; let type: String? }
            let titles: [Row]?
            let results: [Row]?
        }
        struct Translations: Decodable, Sendable {
            struct Row: Decodable, Sendable {
                struct Fields: Decodable, Sendable { let name: String?; let title: String? }
                let iso_639_1: String
                let data: Fields
            }
            let translations: [Row]
        }
        struct ExternalIDs: Decodable, Sendable { let imdb_id: String?; let tvdb_id: Int? }
        struct Season: Decodable, Sendable {
            let season_number: Int
            let name: String?
            let air_date: String?
            let episode_count: Int
        }
        let id: Int
        let name: String?
        let title: String?
        let original_name: String?
        let original_title: String?
        let first_air_date: String?
        let release_date: String?
        let alternative_titles: Titles?
        let translations: Translations?
        let external_ids: ExternalIDs?
        let seasons: [Season]?
        let original_language: String?
        let runtime: Int?
        let genres: [Genre]?

        struct Genre: Decodable, Sendable { let id: Int }

        var isJapaneseAnimation: Bool {
            original_language == "ja" && genres?.contains { $0.id == 16 } == true
        }

        var names: [String] {
            let localized = translations?.translations.filter { ["ru", "en", "ja"].contains($0.iso_639_1) }
                .compactMap { $0.data.name ?? $0.data.title } ?? []
            let aliases = (alternative_titles?.titles ?? alternative_titles?.results ?? []).filter {
                ["RU", "US", "GB", "JP"].contains($0.iso_3166_1) ||
                    ($0.type?.localizedCaseInsensitiveContains("roman") == true)
            }.map(\.title)
            return [title, name, original_title, original_name].compactMap { $0 } + localized + aliases
        }
    }

    func playbackDetails(id: Int, isSeries: Bool) async throws -> PlaybackDetails {
        guard id > 0 else { throw MediaLocationError.invalidCatalog }
        let path = isSeries ? "tv" : "movie"
        var parts = URLComponents(string: "https://api.themoviedb.org/3/\(path)/\(id)")!
        parts.queryItems = [.init(name: "language", value: "ru-RU"),
                            .init(name: "append_to_response", value: "external_ids,alternative_titles,translations")]
        var request = authorizedRequest(for: parts)
        request.timeoutInterval = 6
        let data = try await boundedHTTPSData(session: session, request: request, delegate: NoRedirects())
        let details = try JSONDecoder().decode(PlaybackDetails.self, from: data)
        guard details.id == id else { throw MediaLocationError.invalidCatalog }
        return details
    }

    func playbackID(imdbID: String, isSeries: Bool) async throws -> Int? {
        guard CatalogIdentity.imdbID(imdbID) else { return nil }
        struct Results: Decodable {
            struct Row: Decodable { let id: Int }
            let movie_results: [Row]
            let tv_results: [Row]
        }
        var parts = URLComponents(string: "https://api.themoviedb.org/3/find/\(imdbID)")!
        parts.queryItems = [.init(name: "external_source", value: "imdb_id")]
        var request = authorizedRequest(for: parts)
        request.timeoutInterval = 6
        let data = try await boundedHTTPSData(session: session, request: request, delegate: NoRedirects())
        let result = try JSONDecoder().decode(Results.self, from: data)
        let candidates = isSeries ? result.tv_results : result.movie_results
        return candidates.count == 1 ? candidates.first?.id : nil
    }

    func externalIMDbID(tmdbID: Int, isSeries: Bool) async -> String? {
        let kind = isSeries ? "tv" : "movie"
        let parts = URLComponents(string: "https://api.themoviedb.org/3/\(kind)/\(tmdbID)/external_ids")!
        let request = authorizedRequest(for: parts)
        struct Resp: Decodable { let imdb_id: String? }
        guard let data = try? await boundedHTTPSData(session: session, request: request, delegate: NoRedirects()),
              let resp = try? JSONDecoder().decode(Resp.self, from: data),
              let imdb = resp.imdb_id, imdb.range(of: #"^tt\d+$"#, options: .regularExpression) != nil else {
            return nil
        }
        return imdb
    }

    func tvSeasons(tmdbID: Int) async -> [(season: Int, episodeCount: Int)] {
        var parts = URLComponents(string: "https://api.themoviedb.org/3/tv/\(tmdbID)")!
        parts.queryItems = [.init(name: "language", value: "ru-RU")]
        let request = authorizedRequest(for: parts)
        struct Season: Decodable { let season_number: Int; let episode_count: Int }
        struct Resp: Decodable { let seasons: [Season]? }
        guard let data = try? await boundedHTTPSData(session: session, request: request, delegate: NoRedirects()),
              let resp = try? JSONDecoder().decode(Resp.self, from: data),
              let seasons = resp.seasons else { return [] }
        return seasons
            .filter { $0.season_number > 0 && $0.episode_count > 0 }
            .sorted { $0.season_number < $1.season_number }
            .map { ($0.season_number, $0.episode_count) }
    }

    private func authorizedRequest(for components: URLComponents) -> URLRequest {
        Self.authorizedRequest(for: components, token: token)
    }

    static func authorizedRequest(for components: URLComponents, token: String, timeoutInterval: TimeInterval = 15) -> URLRequest {
        var parts = components
        let raw = token.trimmingCharacters(in: .whitespacesAndNewlines)
        var cleaned = raw
        var forceBearer = false
        var forceQueryKey = false
        if raw.lowercased().hasPrefix("bearer ") {
            cleaned = String(raw.dropFirst("bearer ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            forceBearer = true
        } else if raw.lowercased().hasPrefix("api_key=") {
            cleaned = String(raw.dropFirst("api_key=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            forceQueryKey = true
        }
        let looksLikeV3Key = !cleaned.isEmpty && !forceBearer && (
            forceQueryKey || (cleaned.count == 32 && cleaned.allSatisfy(\.isHexDigit))
        )
        var bearerToken: String?
        if cleaned.isEmpty {
            var items = (parts.queryItems ?? []).filter { $0.name != "api_key" }
            items.append(.init(name: "api_key", value: Self.defaultAPIKey))
            parts.queryItems = items
        } else if looksLikeV3Key {
            var items = (parts.queryItems ?? []).filter { $0.name != "api_key" }
            items.append(.init(name: "api_key", value: cleaned))
            parts.queryItems = items
        } else {
            bearerToken = cleaned
        }
        var request = URLRequest(url: parts.url!, timeoutInterval: timeoutInterval)
        if let bearerToken {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    static func decode(_ data: Data, defaultMediaType: String? = nil, isAnimeShelf: Bool = false,
                       directories: [CatalogScope: [CatalogFacet]] = [:]) throws -> [LibraryItem] {
        struct Result: Decodable {
            let id: Int
            let media_type: String?
            let title: String?
            let name: String?
            let original_title: String?
            let original_name: String?
            let overview: String?
            let poster_path: String?
            let backdrop_path: String?
            let genre_ids: [Int]?
            let release_date: String?
            let first_air_date: String?
            let vote_average: Double?
            let origin_country: CatalogClassification.Field<[String]>?
            let adult: Bool?
        }
        struct Response: Decodable { let results: [Result] }
        let names = directories.mapValues { Dictionary(uniqueKeysWithValues: $0.map { ($0.id.value, $0.title) }) }
        let animation = animation(in: directories[.tv] ?? [])
        return try JSONDecoder().decode(Response.self, from: data).results.compactMap { row in
            guard let mediaType = row.media_type ?? defaultMediaType,
                  let scope = CatalogScope(rawValue: mediaType), scope != .anime,
                  let title = row.title ?? row.name else { return nil }
            let isAnime = isAnimeShelf || (scope == .tv && animation.map { row.genre_ids?.contains($0) == true } == true)
            let facets = row.genre_ids.map { Set($0.map { CatalogFacet.ID(scope: scope, value: $0) }) }
            return LibraryItem(id: "tmdb:\(mediaType):\(row.id)", title: title,
                               overview: MetadataTextCleaner.clean(row.overview), poster: artwork(row.poster_path, width: 342),
                               kind: mediaType == "movie" ? .movie : .series,
                               anime: isAnime ? true : nil,
                                year: (row.release_date ?? row.first_air_date).flatMap { Int($0.prefix(4)) },
                                rating: row.vote_average, originalTitle: row.original_title ?? row.original_name,
                                 backdrop: artwork(row.backdrop_path, width: 780),
                                 genres: row.genre_ids?.compactMap { names[scope]?[$0] },
                                 catalogTMDBID: row.id,
                                catalogClassification: CatalogClassification(
                                     countries: (row.origin_country?.value ?? []).compactMap(CatalogClassification.Country.init),
                                     facets: facets, adult: row.adult
                                ))
        }
    }

    private static func artwork(_ path: String?, width: Int) -> String? {
        guard let path, path.range(of: #"\A/[a-zA-Z0-9_-]+\.(?:jpg|png|webp)\z"#,
                                   options: .regularExpression) != nil else { return nil }
        return "https://image.tmdb.org/t/p/w\(width)\(path)"
    }

    // Only used for the existing animation shelf; filters use the provider IDs.
    private static func animation(in facets: [CatalogFacet]) -> Int? {
        facets.first { ["мультфильм", "анимация", "animation"].contains($0.title.lowercased()) }?.id.value
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
