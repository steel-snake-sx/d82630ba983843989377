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
        if let url = URL(string: text), url.scheme?.lowercased() == "magnet",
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
    let id: String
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

    static func animeID(mal: Int?, fallback: String) -> String {
        guard let mal, mal > 0 else { return fallback }
        return "mal:anime:\(mal)"
    }

    var metadataOnly: Self {
        var copy = self
        copy.sources = []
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

struct MediaLink: Codable, Hashable {
    let title: String
    let url: String
    var voice: String?
    var quality: String?
    var torrentFileIndex: Int?
    var opensExternally: Bool?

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
                      delegate: URLSessionTaskDelegate? = nil) async throws -> Data {
    guard let url = request.url, httpsURL(url.absoluteString) != nil else { throw MediaLocationError.invalidURL }
    let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
    guard let http = response as? HTTPURLResponse, let final = http.url,
          httpsURL(final.absoluteString) != nil else { throw MediaLocationError.invalidURL }
    guard (200...299).contains(http.statusCode) else { throw MediaLocationError.http(http.statusCode) }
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

    func load(from url: URL) async throws -> [LibraryItem] {
        try Self.decode(await boundedHTTPSData(session: session, url: url), origin: url)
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
        }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard envelope.version == 1, envelope.items.count <= 5000 else { throw MediaLocationError.invalidCatalog }
        var identities = Set<String>()
        return try envelope.items.map { row in
            guard !row.id.isEmpty, row.id.count <= 128, identities.insert(row.id).inserted,
                  !row.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MediaLocationError.invalidCatalog
            }
            return LibraryItem(id: "\(origin.absoluteString)#\(row.id)", title: row.title,
                               overview: row.overview ?? "", poster: row.poster.flatMap { httpsURL($0)?.absoluteString },
                               sources: (row.sources ?? []).filter { (try? PlaybackLocation($0.url)) != nil },
                               trailer: row.trailer.flatMap { httpsURL($0)?.absoluteString },
                               kind: row.kind.flatMap(MediaKind.init(rawValue:)), year: row.year)
        }
    }
}

struct TMDBCatalog {
    let session: URLSession
    let token: String

    func load(query: String) async throws -> [LibraryItem] {
        let trending = query.isEmpty
        var parts = URLComponents(string: "https://api.themoviedb.org/3/\(trending ? "trending/all/week" : "search/multi")")!
        parts.queryItems = [URLQueryItem(name: "language", value: "ru-RU")]
        if !trending { parts.queryItems?.append(.init(name: "query", value: query)) }
        var request = URLRequest(url: parts.url!, timeoutInterval: 15)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw MediaLocationError.invalidCatalog }
        guard (200...299).contains(http.statusCode) else { throw MediaLocationError.http(http.statusCode) }
        return try Self.decode(data)
    }

    static func decode(_ data: Data) throws -> [LibraryItem] {
        struct Result: Decodable {
            let id: Int
            let media_type: String
            let title: String?
            let name: String?
            let overview: String?
            let poster_path: String?
            let release_date: String?
            let first_air_date: String?
            let vote_average: Double?
        }
        struct Response: Decodable { let results: [Result] }
        return try JSONDecoder().decode(Response.self, from: data).results.compactMap {
            guard ["movie", "tv"].contains($0.media_type), let title = $0.title ?? $0.name else { return nil }
            let poster: String? = $0.poster_path.flatMap { path in
                path.range(of: #"^/[a-zA-Z0-9_.-]+$"#, options: .regularExpression) == nil
                    ? nil : "https://image.tmdb.org/t/p/w342\(path)"
            }
            return LibraryItem(id: "tmdb:\($0.media_type):\($0.id)", title: title,
                               overview: $0.overview ?? "", poster: poster,
                               kind: $0.media_type == "movie" ? .movie : .series,
                               year: ($0.release_date ?? $0.first_air_date).flatMap { Int($0.prefix(4)) },
                               rating: $0.vote_average)
        }
    }
}
