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
            copy.kodik = KodikReference(providerID: kodik.providerID, translation: kodik.translation, episodes: [])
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
    let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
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

        var extraQuery: [URLQueryItem] {
            switch self {
            case .anime:
                return [
                    .init(name: "with_genres", value: "16"),
                    .init(name: "with_original_language", value: "ja"),
                    .init(name: "sort_by", value: "popularity.desc")
                ]
            default:
                return []
            }
        }
    }

    let session: URLSession
    let token: String

    init(session: URLSession, token: String = "") {
        self.session = session
        self.token = token
    }

    func load(query: String) async throws -> [LibraryItem] {
        let trending = query.isEmpty
        var parts = URLComponents(string: "https://api.themoviedb.org/3/\(trending ? "trending/all/week" : "search/multi")")!
        parts.queryItems = [URLQueryItem(name: "language", value: "ru-RU")]
        if !trending { parts.queryItems?.append(.init(name: "query", value: query)) }
        let request = authorizedRequest(for: parts)
        let data = try await boundedHTTPSData(session: session, request: request, delegate: NoRedirects())
        return try Self.decode(data)
    }

    func homeShelves() async throws -> [CatalogIdentityShelf] {
        let shelves = await withTaskGroup(of: (Int, CatalogIdentityShelf?).self) { group in
            for (index, shelf) in Shelf.allCases.enumerated() {
                group.addTask {
                    var parts = URLComponents(string: "https://api.themoviedb.org/3/\(shelf.path)")!
                    parts.queryItems = [.init(name: "language", value: "ru-RU")] + shelf.extraQuery
                    let request = authorizedRequest(for: parts)
                    guard let data = try? await boundedHTTPSData(session: session, request: request, delegate: NoRedirects()),
                          let items = try? Self.decode(data, defaultMediaType: shelf.defaultKind, isAnimeShelf: shelf == .anime),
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
        var parts = components
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            var items = parts.queryItems ?? []
            items.append(.init(name: "api_key", value: Self.defaultAPIKey))
            parts.queryItems = items
        }
        var request = URLRequest(url: parts.url!, timeoutInterval: 15)
        if !trimmed.isEmpty {
            request.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    static func decode(_ data: Data, defaultMediaType: String? = nil, isAnimeShelf: Bool = false) throws -> [LibraryItem] {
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
        }
        struct Response: Decodable { let results: [Result] }
        return try JSONDecoder().decode(Response.self, from: data).results.compactMap {
            guard let mediaType = $0.media_type ?? defaultMediaType,
                  ["movie", "tv"].contains(mediaType),
                  let title = $0.title ?? $0.name else { return nil }
            let isAnime = isAnimeShelf || ($0.genre_ids?.contains(16) == true && mediaType == "tv")
            return LibraryItem(id: "tmdb:\(mediaType):\($0.id)", title: title,
                               overview: MetadataTextCleaner.clean($0.overview), poster: artwork($0.poster_path, width: 342),
                               kind: mediaType == "movie" ? .movie : .series,
                               anime: isAnime ? true : nil,
                               year: ($0.release_date ?? $0.first_air_date).flatMap { Int($0.prefix(4)) },
                               rating: $0.vote_average, originalTitle: $0.original_title ?? $0.original_name,
                                backdrop: artwork($0.backdrop_path, width: 780),
                                genres: $0.genre_ids?.compactMap { genreNames[$0] },
                                catalogTMDBID: $0.id,
                                catalogClassification: CatalogClassification(
                                    countries: ($0.origin_country?.value ?? []).compactMap(CatalogClassification.Country.init)
                                ))
        }
    }

    private static func artwork(_ path: String?, width: Int) -> String? {
        guard let path, path.range(of: #"\A/[a-zA-Z0-9_-]+\.(?:jpg|png|webp)\z"#,
                                   options: .regularExpression) != nil else { return nil }
        return "https://image.tmdb.org/t/p/w\(width)\(path)"
    }

    private static let genreNames = [
        12: "Приключения", 14: "Фэнтези", 16: "Анимация", 18: "Драма", 27: "Ужасы",
        28: "Боевик", 35: "Комедия", 36: "История", 37: "Вестерн", 53: "Триллер",
        80: "Криминал", 99: "Документальный", 878: "Фантастика", 9648: "Детектив",
        10402: "Музыка", 10749: "Мелодрама", 10751: "Семейный", 10752: "Военный",
        10759: "Боевик и приключения", 10762: "Детский", 10763: "Новости", 10764: "Реалити",
        10765: "Фантастика и фэнтези", 10766: "Мыльная опера", 10767: "Ток-шоу",
        10768: "Война и политика", 10770: "Телефильм"
    ]

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
