import Foundation

struct KodikReference: Codable, Equatable {
    let providerID: String
    let translation: KodikTranslation?
    let episodes: [KodikEpisode]
    var imdbID: String? = nil
    var shikimoriID: Int? = nil
}

struct KodikTranslation: Codable, Equatable {
    let id: Int?
    let title: String?
    let type: String?

    var label: String? {
        guard let title else { return nil }
        return type == "subtitles" ? "Субтитры: \(title)" : title
    }
}

struct KodikEpisode: Codable, Equatable, Identifiable {
    let id: String
    let season: String
    let episode: String
    let title: String?
    let link: MediaLink
}

struct KodikSource {
    let session: URLSession
    let token: String

    func search(_ query: String) async throws -> [LibraryItem] {
        let title = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return [] }
        return try await load(Self.searchURL(token: token, query: title, withEpisodes: true))
    }

    func search(imdbID: String) async throws -> [LibraryItem] {
        guard CatalogIdentity.imdbID(imdbID) else { throw MediaLocationError.invalidCatalog }
        return try await load(Self.requestURL(token: token, criterion: .init(name: "imdb_id", value: imdbID), withEpisodes: true))
    }

    func search(shikimoriID: Int) async throws -> [LibraryItem] {
        guard shikimoriID > 0 else { throw MediaLocationError.invalidCatalog }
        return try await load(Self.requestURL(token: token, criterion: .init(name: "shikimori_id", value: String(shikimoriID)), withEpisodes: true))
    }

    func item(id: String) async throws -> LibraryItem? {
        guard Self.isValidID(id) else { throw MediaLocationError.invalidCatalog }
        let url = Self.requestURL(token: token, criterion: .init(name: "id", value: id), withEpisodes: true)
        return try await load(url).first { $0.kodik?.providerID == id }
    }

    private func load(_ url: URL) async throws -> [LibraryItem] {
        // These GET URLs contain an API token; don't serve them from cache or send cookies.
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4.5)
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.httpShouldHandleCookies = false
        do {
            return try Self.decode(await boundedHTTPSData(session: session, request: request, delegate: NoRedirects()))
        } catch let error as URLError {
            // URLSession's original error can include the token-bearing URL in userInfo.
            throw URLError(error.code)
        }
    }

    static func searchURL(token: String, query: String, withEpisodes: Bool = false) -> URL {
        requestURL(token: token, criterion: .init(name: "title", value: String(query.prefix(120))), withEpisodes: withEpisodes)
    }

    private static func requestURL(token: String, criterion: URLQueryItem, withEpisodes: Bool) -> URL {
        var parts = URLComponents(string: "https://kodik-api.com/search")!
        parts.queryItems = [
            .init(name: "token", value: token),
            criterion,
            .init(name: "limit", value: "30")
        ]
        if withEpisodes { parts.queryItems?.append(.init(name: "with_episodes", value: "true")) }
        // Form-style API parsers treat a literal '+' as a space.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url!
    }

    // The provider expects the user's token in the query. Never follow a redirect
    // that could carry it to an unrelated host.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    // The API returns maps, not ordered arrays: seasons[season].episodes[episode].
    // Parse optional episode data independently so one malformed row is not fatal.
    private struct Seasons: Decodable {
        let values: [String: Season]

        init(from decoder: Decoder) {
            values = (try? decoder.singleValueContainer().decode([String: Season].self)) ?? [:]
        }
    }

    private struct Season: Decodable {
        private enum CodingKeys: String, CodingKey { case episodes }
        let episodes: [String: EpisodeValue]

        init(from decoder: Decoder) {
            episodes = (try? decoder.container(keyedBy: CodingKeys.self)
                .decode([String: EpisodeValue].self, forKey: .episodes)) ?? [:]
        }
    }

    private struct EpisodeValue: Decodable {
        private enum CodingKeys: String, CodingKey { case link, title }
        let link: String?
        let title: String?

        init(from decoder: Decoder) {
            if let url = try? decoder.singleValueContainer().decode(String.self) {
                link = url
                title = nil
            } else {
                // The documented with_episodes_data variant can return objects instead.
                let details = try? decoder.container(keyedBy: CodingKeys.self)
                link = try? details?.decode(String.self, forKey: .link)
                title = try? details?.decode(String.self, forKey: .title)
            }
        }
    }

    private struct Entry: Decodable {
        private enum CodingKeys: String, CodingKey {
            case id, title, title_orig, other_title, year, imdb_id, shikimori_id, link, quality, type, translation, seasons
        }
        let id: String?
        let title: String?
        let link: String?
        let quality: String?
        let type: String?
        let translation: KodikTranslation?
        let seasons: Seasons?
        let original: String?
        let otherTitle: String?
        let year: Int?
        let imdbID: String?
        let shikimoriID: Int?

        init(from decoder: Decoder) {
            let fields = try? decoder.container(keyedBy: CodingKeys.self)
            // A malformed optional field should neither hide a release nor fail the entire search.
            func field<T: Decodable>(_ key: CodingKeys) -> T? {
                try? fields?.decode(T.self, forKey: key)
            }
            id = field(.id)
            title = field(.title)
            link = field(.link)
            quality = field(.quality)
            type = field(.type)
            translation = field(.translation)
            seasons = field(.seasons)
            original = field(.title_orig)
            otherTitle = field(.other_title)
            year = field(.year) ?? (field(.year) as String?).flatMap(Int.init)
            imdbID = field(.imdb_id)
            shikimoriID = field(.shikimori_id) ?? (field(.shikimori_id) as String?).flatMap(Int.init)
        }
    }

    static func decode(_ data: Data) throws -> [LibraryItem] {
        struct Response: Decodable { let results: [Entry] }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
            throw MediaLocationError.invalidCatalog
        }
        return response.results.prefix(30).compactMap { item in
            guard let id = item.id, isValidID(id),
                  let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
            let quality = item.quality.flatMap(StreamQuality.declared) ?? item.quality
            func embed(_ raw: String) -> MediaLink? {
                let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let url = httpsURL(text.hasPrefix("//") ? "https:\(text)" : text) else { return nil }
                return MediaLink(title: "Kodik", url: url.absoluteString, voice: item.translation?.label,
                                 quality: quality, opensExternally: true)
            }

            let episodes: [KodikEpisode] = (item.seasons?.values ?? [:]).flatMap { season, value in
                value.episodes.compactMap { episode, value -> KodikEpisode? in
                    guard !season.isEmpty, !episode.isEmpty, let link = value.link.flatMap(embed) else { return nil }
                    // Use the exact provider keys and result ID, not sorted positions or the embed URL.
                    return KodikEpisode(id: episodeID(id, season, episode), season: season, episode: episode,
                                        title: value.title, link: link)
                }
            }.sorted {
                $0.season == $1.season ? keyIsBefore($0.episode, $1.episode) : keyIsBefore($0.season, $1.season)
            }
            let link = item.link.flatMap(embed)
            guard link != nil || !episodes.isEmpty else { return nil }

            // Each API result already represents a translation/release; never join by title or episode number.
            var card = LibraryItem(id: "kodik:\(id)", title: title, sources: link.map { [$0] } ?? [])
            if !episodes.isEmpty || item.type?.hasSuffix("-serial") == true { card.kind = .series }
            else if item.type?.hasSuffix("-movie") == true || item.type == "movie" { card.kind = .movie }
            if !episodes.isEmpty { card.episodeCount = episodes.count }
            card.originalTitle = item.original
            card.alternateTitles = item.otherTitle.map { [$0] }
            card.year = item.year
            card.kodik = KodikReference(providerID: id, translation: item.translation, episodes: episodes,
                                        imdbID: item.imdbID, shikimoriID: item.shikimoriID)
            return card
        }
    }

    private static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 120 && id == id.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func keyIsBefore(_ left: String, _ right: String) -> Bool {
        let order = left.compare(right, options: .numeric, locale: Locale(identifier: "en_US_POSIX"))
        return order == .orderedSame ? left < right : order == .orderedAscending
    }

    private static func episodeID(_ providerID: String, _ season: String, _ episode: String) -> String {
        let parts = [providerID, season, episode].map {
            $0.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: ":", with: "%3A")
        }
        return "kodik:episode:" + parts.joined(separator: ":")
    }
}
