import Foundation

struct CatalogCredit: Identifiable, Equatable, Sendable {
    let id: Int
    let name: String
    let role: String?
    let portrait: String?
}

struct CatalogCredits {
    struct TMDBTitle: Equatable, Sendable {
        enum Kind: String, Sendable {
            case movie, tv

            var creditsField: String { self == .movie ? "credits" : "aggregate_credits" }
        }

        let kind: Kind
        let id: Int

        init?(item: LibraryItem) {
            let itemKind: Kind? = switch item.kind {
            case .movie: .movie
            case .series: .tv
            default: nil
            }
            let parts = item.id.split(separator: ":", omittingEmptySubsequences: false)
            if parts.first == "tmdb" {
                guard parts.count == 3, let kind = Kind(rawValue: String(parts[1])),
                      let id = CatalogCredits.positiveID(parts[2]),
                      item.kind == nil || itemKind == kind,
                      item.catalogTMDBID == nil || item.catalogTMDBID == id else { return nil }
                self.kind = kind
                self.id = id
            } else {
                guard let itemKind, let id = item.catalogTMDBID, id > 0 else { return nil }
                kind = itemKind
                self.id = id
            }
        }
    }

    enum ShikimoriTitle: Equatable, Sendable {
        case shikimori(Int)
        case myAnimeList(Int)

        init?(item: LibraryItem) {
            let parts = item.id.split(separator: ":", omittingEmptySubsequences: false)
            switch parts.count {
            case 2 where parts[0] == "shiki":
                guard let id = CatalogCredits.positiveID(parts[1]) else { return nil }
                self = .shikimori(id)
            case 3 where parts[0] == "mal" && parts[1] == "anime":
                guard let id = CatalogCredits.positiveID(parts[2]) else { return nil }
                self = .myAnimeList(id)
            default:
                return nil
            }
        }

        var id: Int {
            switch self {
            case .shikimori(let id), .myAnimeList(let id): id
            }
        }

        fileprivate func matches(id: String, malID: String?) -> Bool {
            switch self {
            case .shikimori: id == String(self.id)
            case .myAnimeList: malID == String(self.id)
            }
        }
    }

    struct TMDBDetails: Equatable, Sendable {
        let backdrop: String?
        let cast: [CatalogCredit]
        var title: String? = nil
        var overview: String? = nil
    }

    let session: URLSession

    func tmdbDetails(for title: TMDBTitle, token: String) async throws -> TMDBDetails {
        let data = try await boundedHTTPSData(session: session, request: Self.tmdbRequest(for: title, token: token),
                                              limit: 512 * 1024, delegate: VideoHubCatalog.NoRedirects())
        return try Self.decodeTMDB(data, for: title)
    }

    func shikimoriCharacters(for title: ShikimoriTitle) async throws -> [CatalogCredit] {
        let data = try await boundedHTTPSData(session: session, request: Self.shikimoriRequest(for: title),
                                              limit: 512 * 1024)
        return try Self.decodeShikimori(data, for: title)
    }

    static func tmdbRequest(for title: TMDBTitle, token: String) -> URLRequest {
        var parts = URLComponents(string: "https://api.themoviedb.org/3/\(title.kind.rawValue)/\(title.id)")!
        parts.queryItems = [.init(name: "language", value: "ru-RU"),
                            .init(name: "append_to_response", value: title.kind.creditsField)]
        let bearer = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if bearer.isEmpty { parts.queryItems?.append(.init(name: "api_key", value: TMDBCatalog.defaultAPIKey)) }
        var request = URLRequest(url: parts.url!, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !bearer.isEmpty { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        return request
    }

    static func shikimoriRequest(for title: ShikimoriTitle) throws -> URLRequest {
        var request = URLRequest(url: URL(string: "https://shikimori.io/api/graphql")!, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("iLampa Lite", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "query": """
                query AnimeCharacters($ids: String) {
                    animes(ids: $ids, limit: 1, censored: true) {
                        id malId
                        characterRoles { rolesEn character { id name russian poster { mainUrl } } }
                    }
                }
                """,
            "variables": ["ids": String(title.id)]
        ])
        return request
    }

    static func decodeTMDB(_ data: Data, for title: TMDBTitle) throws -> TMDBDetails {
        struct Cast: Decodable {
            struct Role: Decodable { let character: String? }
            let id: Int?
            let name: String?
            let original_name: String?
            let character: String?
            let profile_path: String?
            let roles: [Role]?

            var credit: CatalogCredit? {
                guard let id, id > 0,
                      let name = CatalogIdentity.nonblank(name) ?? CatalogIdentity.nonblank(original_name) else { return nil }
                let role = CatalogIdentity.nonblank(character) ?? roles?.lazy.compactMap {
                    CatalogIdentity.nonblank($0.character)
                }.first
                return CatalogCredit(id: id, name: name, role: role,
                                     portrait: CatalogCredits.tmdbArtwork(profile_path, width: 185))
            }
        }
        struct Credits: Decodable {
            let cast: [Cast]

            init(from decoder: Decoder) throws {
                enum Key: CodingKey { case cast }
                let container = try decoder.container(keyedBy: Key.self)
                var rows = try container.nestedUnkeyedContainer(forKey: .cast)
                var cast: [Cast] = []
                while !rows.isAtEnd {
                    let row = try rows.superDecoder()
                    if let member = try? Cast(from: row) { cast.append(member) }
                }
                self.cast = cast
            }
        }
        struct Details: Decodable {
            let id: Int
            let title: String?
            let name: String?
            let overview: String?
            let backdrop: String?
            let movie: Credits?
            let tv: Credits?

            init(from decoder: Decoder) throws {
                enum Key: CodingKey { case id, title, name, overview, backdrop_path, credits, aggregate_credits }
                let row = try decoder.container(keyedBy: Key.self)
                id = try row.decode(Int.self, forKey: .id)
                title = try? row.decode(String.self, forKey: .title)
                name = try? row.decode(String.self, forKey: .name)
                overview = try? row.decode(String.self, forKey: .overview)
                backdrop = try? row.decode(String.self, forKey: .backdrop_path)
                movie = try? row.decode(Credits.self, forKey: .credits)
                tv = try? row.decode(Credits.self, forKey: .aggregate_credits)
            }
        }
        let details = try JSONDecoder().decode(Details.self, from: data)
        guard details.id == title.id else { throw MediaLocationError.invalidCatalog }
        let credits = title.kind == .movie ? details.movie : details.tv
        let localizedTitle = CatalogIdentity.nonblank(details.title) ?? CatalogIdentity.nonblank(details.name)
        let localizedOverview = MetadataTextCleaner.clean(details.overview ?? "")
        return TMDBDetails(backdrop: tmdbArtwork(details.backdrop, width: 780),
                           cast: uniqueCredits((credits?.cast ?? []).compactMap(\.credit)),
                           title: localizedTitle,
                           overview: localizedOverview.isEmpty ? nil : localizedOverview)
    }

    static func decodeShikimori(_ data: Data, for title: ShikimoriTitle) throws -> [CatalogCredit] {
        struct CharacterRole: Decodable {
            struct Character: Decodable {
                struct Poster: Decodable { let mainUrl: String? }
                let id: String?
                let name: String?
                let russian: String?
                let poster: Poster?
            }
            let rolesEn: [String]?
            let character: Character?
        }
        struct Anime: Decodable {
            let id: String
            let malId: String?
            let characterRoles: [CharacterRole?]?
        }
        struct GraphQLData: Decodable { let animes: [Anime] }
        struct Envelope: Decodable { let data: GraphQLData? }
        guard let data = try JSONDecoder().decode(Envelope.self, from: data).data else {
            throw MediaLocationError.invalidCatalog
        }
        guard let anime = data.animes.first(where: { title.matches(id: $0.id, malID: $0.malId) }) else { return [] }
        var main: [CatalogCredit] = []
        var supporting: [CatalogCredit] = []
        for row in anime.characterRoles ?? [] {
            guard let row, let character = row.character, let rawID = character.id,
                  let id = positiveID(rawID[...]),
                  let name = CatalogIdentity.nonblank(character.russian) ?? CatalogIdentity.nonblank(character.name) else {
                continue
            }
            let portrait = character.poster?.mainUrl.flatMap(httpsURL)?.absoluteString
            if row.rolesEn?.contains("Main") == true {
                main.append(CatalogCredit(id: id, name: name, role: "Главный персонаж", portrait: portrait))
            } else {
                let role = row.rolesEn?.contains("Supporting") == true ? "Второстепенный персонаж" : nil
                supporting.append(CatalogCredit(id: id, name: name, role: role, portrait: portrait))
            }
        }
        return uniqueCredits(main + supporting)
    }

    private static func positiveID(_ value: Substring) -> Int? {
        guard let id = Int(value), id > 0, String(id) == value else { return nil }
        return id
    }

    private static func uniqueCredits(_ credits: [CatalogCredit]) -> [CatalogCredit] {
        var seen = Set<Int>()
        return Array(credits.filter { seen.insert($0.id).inserted }.prefix(12))
    }

    private static func tmdbArtwork(_ path: String?, width: Int) -> String? {
        guard let path, path.range(of: #"\A/[a-zA-Z0-9_-]+\.(?:jpg|png|webp)\z"#, options: .regularExpression) != nil
        else { return nil }
        return "https://image.tmdb.org/t/p/w\(width)\(path)"
    }
}
