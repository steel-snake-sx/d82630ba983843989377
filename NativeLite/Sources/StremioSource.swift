import Foundation
import Security

struct StremioReference: Codable, Equatable {
    let type: String
    let itemID: String
}

struct StremioEndpoint: Equatable {
    let manifest: URL

    init(_ input: String) throws {
        let normalized = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = normalized.hasPrefix("stremio://")
            ? "https://" + String(normalized.dropFirst("stremio://".count)) : normalized
        guard let url = httpsURL(address), url.lastPathComponent == "manifest.json", url.fragment == nil else {
            throw MediaLocationError.invalidCatalog
        }
        manifest = url
    }

    func url(resource: String, type: String, id: String, search: String = "", genre: String? = nil) throws -> URL {
        guard ["catalog", "meta", "stream"].contains(resource),
              ["movie", "series"].contains(type), !id.isEmpty, id.utf8.count <= 256,
              id != ".", id != "..", !id.contains("/"), !id.contains("\\"),
              genre == nil || (resource == "catalog" && search.isEmpty && genre?.isEmpty == false),
              var parts = URLComponents(url: manifest, resolvingAgainstBaseURL: false) else {
            throw MediaLocationError.invalidCatalog
        }
        // Keep the addon's configuration prefix and query private, and encode
        // IDs/search as path data rather than letting them modify the endpoint.
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let identifier = id.addingPercentEncoding(withAllowedCharacters: unreserved),
              let term = String(search.prefix(120)).addingPercentEncoding(withAllowedCharacters: unreserved),
              let separator = parts.percentEncodedPath.lastIndex(of: "/") else {
            throw MediaLocationError.invalidCatalog
        }
        let prefix = String(parts.percentEncodedPath[...separator])
        let extra: String
        if let genre {
            guard genre.utf8.count <= 120, let value = genre.addingPercentEncoding(withAllowedCharacters: unreserved) else {
                throw MediaLocationError.invalidCatalog
            }
            extra = "/genre=\(value)"
        } else {
            extra = search.isEmpty ? "" : "/search=\(term)"
        }
        parts.percentEncodedPath = "\(prefix)\(resource)/\(type)/\(identifier)\(extra).json"
        guard let url = parts.url else { throw MediaLocationError.invalidCatalog }
        return url
    }
}

struct StremioManifest: Decodable {
    struct Catalog: Decodable {
        struct Extra: Decodable {
            let name: String
            let isRequired: Bool?
            let options: [String]?
        }
        let type: String
        let id: String
        let extra: [Extra]?
        let extraSupported: [String]?
        let extraRequired: [String]?

        func supports(query: String) -> Bool {
            guard ["movie", "series"].contains(type) else { return false }
            let extras = Set(extra?.map(\.name) ?? []).union(extraSupported ?? [])
            let required = Set(extra?.filter { $0.isRequired == true }.map(\.name) ?? []).union(extraRequired ?? [])
            return query.isEmpty ? required.isEmpty : extras.contains("search") && required.isSubset(of: ["search"])
        }

        func supports(genre: String) -> Bool {
            guard ["movie", "series"].contains(type),
                  extra?.contains(where: { $0.name == "genre" && $0.options?.contains(genre) == true }) == true else { return false }
            let required = Set(extra?.filter { $0.isRequired == true }.map(\.name) ?? []).union(extraRequired ?? [])
            return required.isSubset(of: ["genre"])
        }
    }

    enum Resource: Decodable {
        struct Rules: Decodable {
            let name: String
            let types: [String]?
            let idPrefixes: [String]?
        }
        case name(String)
        case rules(Rules)

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let name = try? container.decode(String.self) { self = .name(name) }
            else { self = .rules(try container.decode(Rules.self)) }
        }
    }

    let id: String
    let name: String
    let resources: [Resource]
    let types: [String]?
    let idPrefixes: [String]?
    let catalogs: [Catalog]?

    func provides(_ resource: String, item: StremioReference) -> Bool {
        resources.contains { entry in
            let declared: String
            let mediaTypes: [String]?
            let prefixes: [String]?
            switch entry {
            case .name(let name): (declared, mediaTypes, prefixes) = (name, types, idPrefixes)
            case .rules(let rules): (declared, mediaTypes, prefixes) = (rules.name, rules.types ?? types, rules.idPrefixes ?? idPrefixes)
            }
            return resource == declared && (mediaTypes?.contains(item.type) ?? true)
                && (prefixes?.contains(where: { item.itemID.hasPrefix($0) }) ?? true)
        }
    }
}

struct StremioVideo: Decodable, Hashable {
    let id: String
    let title: String?
    let season: Int?
    let episode: Int?
}

struct StremioMetadata: Decodable {
    let id: String
    let type: String?
    let name: String?
    let description: String?
    let poster: String?
    let releaseInfo: DisplayScalar?
    let imdbRating: DisplayScalar?
    let videos: [StremioVideo]?
    let trailers: [Trailer]?

    struct Trailer: Decodable {
        let source: String?
        let type: String?
    }

    // The public protocol uses strings, but some add-ons emit a JSON number.
    struct DisplayScalar: Decodable {
        let value: String?

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self) {
                value = text
            } else if let integer = try? container.decode(Int.self) {
                value = String(integer)
            } else if let number = try? container.decode(Double.self) {
                value = String(number)
            } else {
                value = nil
            }
        }
    }

    var trailerURL: String? {
        trailers?.compactMap { trailer -> String? in
            guard let value = trailer.source else { return nil }
            if let url = httpsURL(value) { return url.absoluteString }
            guard trailer.type?.lowercased() == "trailer" || trailer.type?.lowercased() == "youtube",
                  value.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil else { return nil }
            return "https://www.youtube.com/watch?v=\(value)"
        }.first
    }
}

struct StremioSource {
    let session: URLSession
    let endpoint: StremioEndpoint

    func manifest() async throws -> StremioManifest {
        try await decode(StremioManifest.self, at: endpoint.manifest)
    }

    func catalog(_ entry: StremioManifest.Catalog, query: String, genre: String? = nil) async throws -> [LibraryItem] {
        struct Response: Decodable { let metas: [StremioMetadata] }
        let url = try endpoint.url(resource: "catalog", type: entry.type, id: entry.id, search: query, genre: genre)
        let items = try await decode(Response.self, at: url).metas
        return items.compactMap { meta in
            guard meta.type == nil || meta.type == entry.type, !meta.id.isEmpty,
                  let title = meta.name, !title.isEmpty else { return nil }
            return LibraryItem(id: "stremio:\(entry.type):\(meta.id)", title: title,
                               overview: meta.description ?? "", poster: meta.poster.flatMap { httpsURL($0)?.absoluteString },
                               trailer: meta.trailerURL, stremio: .init(type: entry.type, itemID: meta.id),
                               kind: entry.type == "movie" ? .movie : .series,
                               year: meta.releaseInfo?.value.flatMap { Int($0.prefix(4)) },
                               rating: meta.imdbRating?.value.flatMap { Double($0) })
        }
    }

    func metadata(_ item: StremioReference) async throws -> StremioMetadata {
        struct Response: Decodable { let meta: StremioMetadata }
        let url = try endpoint.url(resource: "meta", type: item.type, id: item.itemID)
        let result = try await decode(Response.self, at: url).meta
        guard result.id == item.itemID, result.type == nil || result.type == item.type else {
            throw MediaLocationError.invalidCatalog
        }
        return result
    }

    func streams(_ item: StremioReference, videoID: String?) async throws -> [MediaLink] {
        // A series card is not a playable movie. Use the addon's actual video ID.
        guard item.type != "series" || videoID != nil else { return [] }
        let url = try endpoint.url(resource: "stream", type: item.type, id: videoID ?? item.itemID)
        return try Self.decodeStreams(await boundedHTTPSData(session: session, url: url))
    }

    static func decodeStreams(_ data: Data) throws -> [MediaLink] {
        struct Response: Decodable { let streams: [Stream] }
        struct Hints: Decodable {
            let proxyHeaders: Headers?
            struct Headers: Decodable {}
        }
        struct Stream: Decodable {
            let name: String?
            let title: String?
            let description: String?
            let url: String?
            let infoHash: String?
            let fileIdx: Int?
            let behaviorHints: Hints?
        }
        return try JSONDecoder().decode(Response.self, from: data).streams.prefix(150).compactMap { item in
            let title = [item.name, item.description ?? item.title].compactMap { $0 }.filter { !$0.isEmpty }
                .joined(separator: " · ")
            let label = title.isEmpty ? "Источник Stremio" : String(title.prefix(240))
            let quality = StreamQuality.declared(in: title)
            if let url = item.url, let location = try? PlaybackLocation(url), item.behaviorHints?.proxyHeaders == nil {
                switch location {
                case .stream, .torrent:
                    return MediaLink(title: label, url: url, quality: quality)
                }
            }
            if let hash = item.infoHash, hash.range(of: #"^[0-9a-fA-F]{40}$"#, options: .regularExpression) != nil,
               item.fileIdx.map({ $0 >= 0 }) ?? true {
                return MediaLink(title: label, url: "magnet:?xt=urn:btih:\(hash.lowercased())",
                                 quality: quality, torrentFileIndex: item.fileIdx)
            }
            return nil
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, at url: URL) async throws -> T {
        let data = try await boundedHTTPSData(session: session, url: url)
        return try JSONDecoder().decode(type, from: data)
    }
}

/// No account is needed for the default film and series cards. Home uses
/// advertised genre shelves, not the unfiltered endpoint that returned 403.
enum CinemetaCatalog {
    static let endpoint = try! StremioEndpoint("https://v3-cinemeta.strem.io/manifest.json")

    static func load(_ query: String, session: URLSession) async throws -> [LibraryItem] {
        let source = StremioSource(session: session, endpoint: endpoint)
        let manifest = try await source.manifest()
        let catalogs = manifest.catalogs ?? []
        let movieGenre = query.isEmpty ? "Action" : nil
        let seriesGenre = query.isEmpty ? "Drama" : nil
        let movie = shelf(in: catalogs, type: "movie", query: query, genre: movieGenre)
        let series = shelf(in: catalogs, type: "series", query: query, genre: seriesGenre)
        async let movies = loadShelf(movie, from: source, query: query, genre: movieGenre)
        async let shows = loadShelf(series, from: source, query: query, genre: seriesGenre)
        let (movieCards, seriesCards) = await (movies, shows)
        try Task.checkCancellation()
        guard movieCards != nil || seriesCards != nil else { throw MediaLocationError.invalidCatalog }
        let films = Array((movieCards ?? []).prefix(24))
        let tv = Array((seriesCards ?? []).prefix(24))
        var cards: [LibraryItem] = []
        for index in 0..<max(films.count, tv.count) {
            if films.indices.contains(index) { cards.append(films[index]) }
            if tv.indices.contains(index) { cards.append(tv[index]) }
        }
        return cards
    }

    private static func shelf(in catalogs: [StremioManifest.Catalog], type: String,
                              query: String, genre: String?) -> StremioManifest.Catalog? {
        catalogs.first { catalog in
            guard catalog.type == type, catalog.id == "top" else { return false }
            if let genre { return catalog.supports(genre: genre) }
            return catalog.supports(query: query)
        }
    }

    private static func loadShelf(_ catalog: StremioManifest.Catalog?,
                                  from source: StremioSource, query: String, genre: String?) async -> [LibraryItem]? {
        guard let catalog else { return nil }
        return try? await source.catalog(catalog, query: query, genre: genre)
    }
}

/// Configured manifest URLs can contain private keys in their path or query.
enum AddonSettings {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.steelsnake.ilampa.lite.sources",
         kSecAttrAccount as String: account]
    }

    static func load(_ account: String = "stremio-manifests-v1") -> [String] {
        var lookup = query(account)
        lookup[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return [] }
        return (try? JSONDecoder().decode([String].self, from: data)) ?? []
    }

    static func save(_ urls: [String], account: String = "stremio-manifests-v1") -> Bool {
        let query = query(account)
        guard let data = try? JSONEncoder().encode(urls) else { return false }
        let fields: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, fields as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}
