import Foundation

struct KodikReference: Codable, Equatable {
    let providerID: String
    let translation: KodikTranslation?
    let episodes: [KodikEpisode]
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
        guard !query.isEmpty else { return [] }
        let url = Self.searchURL(token: token, query: query, withEpisodes: true)
        return try Self.decode(await boundedHTTPSData(session: session, url: url, delegate: NoRedirects()))
    }

    func item(id: String) async throws -> LibraryItem? {
        guard !id.isEmpty, id.utf8.count <= 120 else { throw MediaLocationError.invalidCatalog }
        let url = Self.requestURL(token: token, criterion: .init(name: "id", value: id), withEpisodes: true)
        let data = try await boundedHTTPSData(session: session, url: url, delegate: NoRedirects())
        return try Self.decode(data).first { $0.kodik?.providerID == id }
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

    static func decode(_ data: Data) throws -> [LibraryItem] {
        struct Response: Decodable { let results: [Entry] }
        struct Entry: Decodable {
            let id: String
            let title: String
            let link: String?
            let quality: String?
            let type: String?
            let translation: KodikTranslation?
            let seasons: Seasons?
        }
        return try JSONDecoder().decode(Response.self, from: data).results.prefix(30).compactMap { item in
            guard !item.id.isEmpty, !item.title.isEmpty else { return nil }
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
                    return KodikEpisode(id: episodeID(item.id, season, episode), season: season, episode: episode,
                                        title: value.title, link: link)
                }
            }.sorted {
                $0.season == $1.season ? keyIsBefore($0.episode, $1.episode) : keyIsBefore($0.season, $1.season)
            }
            let link = item.link.flatMap(embed)
            guard link != nil || !episodes.isEmpty else { return nil }

            // Each API result already represents a translation/release; never join by title or episode number.
            var card = LibraryItem(id: "kodik:\(item.id)", title: item.title, sources: link.map { [$0] } ?? [])
            if !episodes.isEmpty || item.type?.hasSuffix("-serial") == true { card.kind = .series }
            if !episodes.isEmpty { card.episodeCount = episodes.count }
            card.kodik = KodikReference(providerID: item.id, translation: item.translation, episodes: episodes)
            return card
        }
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
