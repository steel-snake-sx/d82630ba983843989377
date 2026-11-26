import Foundation

enum PersonalProvider: String, CaseIterable, Codable, Identifiable, Sendable {
    case jellyfin = "Jellyfin"
    case plex = "Plex"
    case emby = "Emby"

    var id: String { rawValue }
    var tokenHeader: String { self == .plex ? "X-Plex-Token" : "X-Emby-Token" }
    var tokenQuery: String { self == .plex ? "X-Plex-Token" : "api_key" }
}

struct PersonalReference: Codable, Equatable {
    let provider: PersonalProvider
    let connectionID: UUID
    let itemID: String
}

struct PersonalConnection: Equatable {
    let id: UUID
    let provider: PersonalProvider
    let base: URL
    let token: String
    let userID: String?

    init(id: UUID = UUID(), provider: PersonalProvider, address: String, token: String, userID: String) throws {
        guard let base = httpsURL(address), let parts = URLComponents(url: base, resolvingAgainstBaseURL: false),
              parts.query == nil, parts.fragment == nil else { throw MediaLocationError.invalidURL }
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, token.utf8.count <= 1024,
              token.utf8.allSatisfy({ (33...126).contains($0) }),
              provider == .plex || user.isEmpty || Self.safeID(user) else { throw MediaLocationError.invalidCatalog }
        self.id = id
        self.provider = provider
        self.base = base
        self.token = token
        self.userID = user.isEmpty || provider == .plex ? nil : user
    }

    func url(_ path: String, query: [URLQueryItem] = [], playback: Bool = false) -> URL? {
        let partsOfPath = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !partsOfPath.isEmpty, partsOfPath.allSatisfy({ Self.safeID(String($0), allowDot: true) }),
              var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        let prefix = parts.percentEncodedPath.hasSuffix("/") ? String(parts.percentEncodedPath.dropLast()) : parts.percentEncodedPath
        parts.percentEncodedPath = prefix + "/" + path
        let parameters = query + (playback ? [URLQueryItem(name: provider.tokenQuery, value: token)] : [])
        if !parameters.isEmpty {
            parts.queryItems = parameters
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        return parts.url
    }

    static func safeID(_ value: String, allowDot: Bool = false) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 128, value != ".", value != ".." else { return false }
        return value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 95 || (allowDot && $0 == 46)
        }
    }

    static func load() -> [Self] {
        PersonalProvider.allCases.compactMap { provider in
            let fields = AddonSettings.load(storeKey(provider))
            guard fields.count == 4, let id = UUID(uuidString: fields[0]) else { return nil }
            return try? Self(id: id, provider: provider, address: fields[1], token: fields[2], userID: fields[3])
        }
    }

    static func storeKey(_ provider: PersonalProvider) -> String { "personal-v1:\(provider.id)" }
    func save() -> Bool {
        AddonSettings.save([id.uuidString, base.absoluteString, token, userID ?? ""], account: Self.storeKey(provider))
    }
}

struct PersonalLibrarySource {
    struct Episode {
        let id: String
        let title: String
        let season: Int?
        let number: Int?
    }

    let session: URLSession
    let connection: PersonalConnection

    func catalog(query: String) async throws -> [LibraryItem] {
        if connection.provider == .plex {
            if !query.isEmpty {
                let data = try await get("search", [URLQueryItem(name: "query", value: String(query.prefix(120)))])
                return try decodeCatalog(data)
            }
            let sections: PlexResponse = try decode(await get("library/sections"))
            var cards: [LibraryItem] = []
            var successes = 0
            var failure: Error?
            for section in (sections.MediaContainer.Directory ?? []).filter({ ["movie", "show"].contains($0.type) }).prefix(6) {
                guard PersonalConnection.safeID(section.key) else { continue }
                do {
                    let data = try await get("library/sections/\(section.key)/all",
                                             [.init(name: "X-Plex-Container-Start", value: "0"),
                                              .init(name: "X-Plex-Container-Size", value: "25")])
                    cards += try decodeCatalog(data)
                    successes += 1
                } catch { failure = error }
                try Task.checkCancellation()
            }
            if successes == 0, let failure { throw failure }
            return cards
        }

        var params: [URLQueryItem] = [
            .init(name: "IncludeItemTypes", value: "Movie,Series"),
            .init(name: "Recursive", value: "true"),
            .init(name: "Limit", value: "60"),
            .init(name: "SortBy", value: "DateCreated"),
            .init(name: "SortOrder", value: "Descending"),
            .init(name: "Fields", value: "Overview")
        ]
        if !query.isEmpty { params.append(.init(name: "SearchTerm", value: String(query.prefix(120)))) }
        if connection.provider == .emby, let userID = connection.userID {
            return try decodeCatalog(await get(restPath("Users/\(userID)/Items"), params))
        }
        return try decodeCatalog(await get(restPath("Items"), params + userQuery))
    }

    func episodes(for id: String) async throws -> [Episode] {
        guard PersonalConnection.safeID(id) else { throw MediaLocationError.invalidCatalog }
        if connection.provider == .plex {
            let result: PlexResponse = try decode(await get("library/metadata/\(id)/allLeaves"))
            return (result.MediaContainer.Metadata ?? []).prefix(1000).compactMap { row in
                guard row.type == "episode", row.grandparentRatingKey == id,
                      PersonalConnection.safeID(row.ratingKey) else { return nil }
                return Episode(id: row.ratingKey, title: row.title, season: row.parentIndex, number: row.index)
            }
        }
        let response: RestItems = try decode(await get(restPath("Shows/\(id)/Episodes"), userQuery))
        return response.Items.prefix(1000).compactMap { row in
            guard row.type == "Episode", row.SeriesId == id, PersonalConnection.safeID(row.Id) else { return nil }
            return Episode(id: row.Id, title: row.Name, season: row.ParentIndexNumber, number: row.IndexNumber)
        }
    }

    func streams(for id: String, episode: Bool) async throws -> [MediaLink] {
        guard PersonalConnection.safeID(id) else { throw MediaLocationError.invalidCatalog }
        let data = if connection.provider == .plex {
            try await get("library/metadata/\(id)")
        } else {
            try await get(restPath("Items/\(id)/PlaybackInfo"), userQuery)
        }
        return try decodeStreams(data, id: id, episode: episode)
    }

    func artwork(for id: String) async throws -> Data {
        guard PersonalConnection.safeID(id) else { throw MediaLocationError.invalidCatalog }
        // Construct the known server route, not a token-bearing remote thumbnail URL.
        let path = connection.provider == .plex ? "library/metadata/\(id)/thumb" : restPath("Items/\(id)/Images/Primary")
        let size: [URLQueryItem] = connection.provider == .plex ? [] : [.init(name: "maxWidth", value: "360")]
        return try await get(path, size, accept: "image/jpeg,image/png,image/webp", limit: 2 * 1024 * 1024)
    }

    func decodeCatalog(_ data: Data) throws -> [LibraryItem] {
        if connection.provider == .plex {
            let result: PlexResponse = try decode(data)
            return (result.MediaContainer.Metadata ?? []).prefix(60).compactMap { row in
                guard let kind: MediaKind = row.type == "movie" ? .movie : row.type == "show" ? .series : nil else { return nil }
                return card(row.ratingKey, row.title, row.summary, kind, row.year, row.rating)
            }
        }
        let result: RestItems = try decode(data)
        return result.Items.prefix(60).compactMap { row in
            guard let kind: MediaKind = row.type == "Movie" ? .movie : row.type == "Series" ? .series : nil else { return nil }
            return card(row.Id, row.Name, row.Overview, kind, row.ProductionYear, row.CommunityRating)
        }
    }

    func decodeStreams(_ data: Data, id: String, episode: Bool) throws -> [MediaLink] {
        guard PersonalConnection.safeID(id) else { throw MediaLocationError.invalidCatalog }
        if connection.provider == .plex {
            let result: PlexResponse = try decode(data)
            let metadata = result.MediaContainer.Metadata ?? []
            guard let item = metadata.first(where: { $0.ratingKey == id && $0.type == (episode ? "episode" : "movie") }) else { return [] }
            return (item.Media ?? []).compactMap { media in
                guard media.Part?.count == 1, let part = media.Part?.first,
                      let container = (part.container ?? media.container)?.lowercased(), ["mp4", "mov", "m4v"].contains(container),
                      part.key.hasPrefix("/library/parts/"),
                      let url = connection.url(String(part.key.dropFirst()), playback: true) else { return nil }
                return link(url, height: media.height)
            }
        }
        let result: PlaybackInfo = try decode(data)
        return (result.MediaSources ?? []).compactMap { source in
            guard let container = source.Container?.lowercased(), ["mp4", "mov", "m4v"].contains(container),
                  source.SupportsDirectPlay != false, source.IsRemote != true,
                  let sourceID = source.Id, PersonalConnection.safeID(sourceID),
                  let url = connection.url(restPath("Videos/\(id)/stream.\(container)"),
                                           query: [.init(name: "static", value: "true"),
                                                   .init(name: "MediaSourceId", value: sourceID)], playback: true) else { return nil }
            let tracks = (source.MediaStreams ?? []).filter {
                $0.type == "Subtitle" && $0.IsExternal == true && $0.IsTextSubtitleStream == true
            }.prefix(12).compactMap { track -> ExternalSubtitle? in
                guard let index = track.Index, (0...10_000).contains(index),
                      let address = connection.url(restPath("Videos/\(id)/\(sourceID)/Subtitles/\(index)/Stream.vtt"),
                                                   playback: true) else { return nil }
                let label = track.DisplayTitle ?? track.Language ?? "Дорожка \(index)"
                return ExternalSubtitle(label: String(label.prefix(80)), url: address.absoluteString)
            }
            return link(url, height: source.MediaStreams?.first { $0.type == "Video" }?.Height,
                        subtitles: tracks)
        }
    }

    private func card(_ id: String, _ title: String, _ about: String?, _ kind: MediaKind,
                      _ year: Int?, _ rating: Double?) -> LibraryItem? {
        guard PersonalConnection.safeID(id), !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return LibraryItem(id: "personal:\(connection.id.uuidString):\(id)", title: title,
                           overview: MetadataTextCleaner.clean(about), kind: kind, year: year, rating: rating,
                           personal: PersonalReference(provider: connection.provider, connectionID: connection.id, itemID: id))
    }

    private func link(_ url: URL, height: Int?, subtitles: [ExternalSubtitle] = []) -> MediaLink {
        MediaLink(title: "\(connection.provider.rawValue) · прямое видео", url: url.absoluteString,
                  quality: height.flatMap { (1...8640).contains($0) ? "\($0)p" : nil },
                  externalSubtitles: subtitles.isEmpty ? nil : subtitles)
    }

    private func restPath(_ path: String) -> String {
        connection.provider == .emby && connection.base.lastPathComponent.lowercased() != "emby" ? "emby/" + path : path
    }

    private var userQuery: [URLQueryItem] {
        connection.userID.map { [.init(name: "UserId", value: $0)] } ?? []
    }

    private func get(_ path: String, _ query: [URLQueryItem] = [],
                     accept: String = "application/json", limit: Int = 2 * 1024 * 1024) async throws -> Data {
        guard let url = connection.url(path, query: query) else { throw MediaLocationError.invalidURL }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue(connection.token, forHTTPHeaderField: connection.provider.tokenHeader)
        return try await boundedHTTPSData(session: session, request: request, limit: limit, delegate: NoRedirects())
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T { try JSONDecoder().decode(T.self, from: data) }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private struct RestItems: Decodable { let Items: [RestItem] }
    private struct RestItem: Decodable {
        let Id: String
        let Name: String
        let type: String
        let ProductionYear: Int?
        let Overview: String?
        let CommunityRating: Double?
        let SeriesId: String?
        let ParentIndexNumber: Int?
        let IndexNumber: Int?

        private enum CodingKeys: String, CodingKey {
            case Id, Name, ProductionYear, Overview, CommunityRating, SeriesId, ParentIndexNumber, IndexNumber
            case type = "Type"
        }
    }
    private struct PlaybackInfo: Decodable {
        struct Source: Decodable {
            struct Track: Decodable {
                let type: String?
                let Height: Int?
                let Index: Int?
                let IsExternal: Bool?
                let IsTextSubtitleStream: Bool?
                let DisplayTitle: String?
                let Language: String?

                private enum CodingKeys: String, CodingKey {
                    case type = "Type"
                    case Height, Index, IsExternal, IsTextSubtitleStream, DisplayTitle, Language
                }
            }
            let Id: String?
            let Container: String?
            let SupportsDirectPlay: Bool?
            let IsRemote: Bool?
            let MediaStreams: [Track]?
        }
        let MediaSources: [Source]?
    }
    private struct PlexResponse: Decodable {
        struct Container: Decodable {
            struct Section: Decodable { let key: String; let type: String }
            struct Item: Decodable {
                struct MediaVersion: Decodable {
                    struct PartInfo: Decodable { let key: String; let container: String? }
                    let container: String?
                    let height: Int?
                    let Part: [PartInfo]?
                }
                let ratingKey: String
                let type: String
                let title: String
                let summary: String?
                let year: Int?
                let rating: Double?
                let index: Int?
                let parentIndex: Int?
                let grandparentRatingKey: String?
                let Media: [MediaVersion]?
            }
            let Directory: [Section]?
            let Metadata: [Item]?
        }
        let MediaContainer: Container
    }
}
