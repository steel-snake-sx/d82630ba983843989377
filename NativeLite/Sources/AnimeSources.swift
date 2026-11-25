import Foundation

struct ShikimoriCatalog {
    let session: URLSession

    func load(query: String) async throws -> [LibraryItem] {
        var request = URLRequest(url: URL(string: "https://shikimori.io/api/graphql")!)
        request.httpMethod = "POST"
        request.setValue("iLampa Lite", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let variables: [String: String] = query.isEmpty ? [:] : ["search": String(query.prefix(120))]
        let payload: [String: Any] = [
            "query": """
                query AnimeCatalog($search: String) {
                    animes(search: $search, limit: 24, censored: true) {
                        id malId name russian kind description episodes score
                        airedOn { year } poster { mainUrl }
                        videos { kind url }
                    }
                }
                """,
            "variables": variables
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return try Self.decode(await boundedHTTPSData(session: session, request: request))
    }

    static func decode(_ data: Data) throws -> [LibraryItem] {
        struct Anime: Decodable {
            struct Poster: Decodable { let mainUrl: String? }
            struct Date: Decodable { let year: Int? }
            struct Video: Decodable { let kind: String?; let url: String? }
            let id: String
            let malId: String?
            let name: String
            let russian: String?
            let kind: String?
            let description: String?
            let episodes: Int?
            let score: Double?
            let airedOn: Date?
            let poster: Poster?
            let videos: [Video]?
        }
        struct Results: Decodable { let animes: [Anime] }
        struct Envelope: Decodable { let data: Results? }
        guard let results = try JSONDecoder().decode(Envelope.self, from: data).data else {
            throw MediaLocationError.invalidCatalog
        }
        return results.animes.compactMap { row in
            guard let id = Int(row.id), id > 0 else { return nil }
            let title = (row.russian ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let trailer = row.videos?.lazy
                .filter { ["pv", "trailer", "teaser"].contains($0.kind ?? "") }
                .compactMap { $0.url.flatMap(httpsURL)?.absoluteString }.first
            return LibraryItem(id: LibraryItem.animeID(mal: row.malId.flatMap { Int($0) }, fallback: "shiki:\(id)"),
                               title: title.isEmpty ? row.name : title, overview: row.description ?? "",
                               poster: row.poster?.mainUrl.flatMap(httpsURL)?.absoluteString, trailer: trailer,
                               kind: animeKind(row.kind), anime: true, year: row.airedOn?.year,
                               rating: row.score, episodeCount: row.episodes)
        }
    }
}

/// Native AniLibria API, adapted from the old resolver without Lampa identity guesses.
struct AniLibriaSource {
    let session: URLSession
    private static let root = "https://anilibria.top"

    func load(query: String) async throws -> [LibraryItem] {
        let path = query.isEmpty ? "anime/releases/latest" : "app/search/releases"
        var parts = URLComponents(string: "\(Self.root)/api/v1/\(path)")!
        parts.queryItems = query.isEmpty ? [.init(name: "limit", value: "20")]
            : [.init(name: "query", value: String(query.prefix(120)))]
        return try Self.decodeCatalog(await boundedHTTPSData(session: session, url: parts.url!))
    }

    func episodes(for release: Int) async throws -> [Episode] {
        guard release > 0 else { throw MediaLocationError.invalidCatalog }
        let url = URL(string: "\(Self.root)/api/v1/anime/releases/\(release)?include=episodes,is_blocked_by_geo,is_blocked_by_copyrights")!
        return try Self.decodeEpisodes(await boundedHTTPSData(session: session, url: url), release: release)
    }

    static func decodeCatalog(_ data: Data) throws -> [LibraryItem] {
        struct Release: Decodable {
            struct Name: Decodable { let main: String?; let english: String? }
            struct Poster: Decodable { let src: String? }
            struct Kind: Decodable { let value: String? }
            struct External: Decodable { let id: Int?; let rating: Double? }
            let id: Int
            let year: Int?
            let name: Name
            let poster: Poster?
            let description: String?
            let type: Kind?
            let mal: External?
            let episodes_total: Int?
            let is_blocked_by_geo: Bool?
            let is_blocked_by_copyrights: Bool?
        }
        return try JSONDecoder().decode([Release].self, from: data).prefix(50).compactMap { row in
            guard row.id > 0, let name = row.name.main ?? row.name.english,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let poster = row.poster?.src.flatMap { path in
                path.hasPrefix("/") && !path.hasPrefix("//") ? httpsURL(Self.root + path) : httpsURL(path)
            }
            let allowed = row.is_blocked_by_geo != true && row.is_blocked_by_copyrights != true
            return LibraryItem(id: LibraryItem.animeID(mal: row.mal?.id, fallback: "anilibria:\(row.id)"), title: name,
                               overview: row.description ?? "", poster: poster?.absoluteString,
                               kind: animeKind(row.type?.value), anime: true, year: row.year,
                               rating: row.mal?.rating, episodeCount: row.episodes_total,
                               aniLibriaIDs: allowed ? [row.id] : nil)
        }
    }

    struct Episode: Decodable {
        let id: String
        let name: String?
        let ordinal: Double
        let release_id: Int
        let hls_480: String?
        let hls_720: String?
        let hls_1080: String?

        var label: String {
            let number = ordinal.formatted(.number.grouping(.never).precision(.fractionLength(0...3)))
            return ["Серия \(number)", name].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }

        var links: [MediaLink] {
            [(1080, hls_1080), (720, hls_720), (480, hls_480)].compactMap { height, address in
                guard let url = address.flatMap(httpsURL),
                      url.pathExtension.caseInsensitiveCompare("m3u8") == .orderedSame else { return nil }
                return MediaLink(title: "AniLibria", url: url.absoluteString, voice: "AniLibria", quality: "\(height)p")
            }
        }
    }

    static func decodeEpisodes(_ data: Data, release: Int) throws -> [Episode] {
        struct Details: Decodable {
            let episodes: [Episode]?
            let is_blocked_by_geo: Bool?
            let is_blocked_by_copyrights: Bool?
        }
        let details = try JSONDecoder().decode(Details.self, from: data)
        guard details.is_blocked_by_copyrights != true, details.is_blocked_by_geo != true else { return [] }
        var seen = Set<String>()
        return (details.episodes ?? []).prefix(1000).filter {
            $0.release_id == release && $0.ordinal.isFinite && $0.ordinal >= 0 && !$0.id.isEmpty
                && seen.insert($0.id).inserted
        }.sorted { ($0.ordinal, $0.id) < ($1.ordinal, $1.id) }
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
