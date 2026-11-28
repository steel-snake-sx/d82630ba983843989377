import Foundation

/// Native AnimeLib aggregator source ported from `lampac-nextgen/lampac` (`Modules/OnlineAnime/AnimeLib`).
/// Queries `api.cdnlibs.org` without requiring auth for search/episodes/players, extracts
/// multi-voice Kodik and direct AnimeLib streams, and resolves Kodik embeds via `KodikStreamResolver`.
struct AnimeLibSource {
    struct SearchEntry: Decodable, Sendable {
        struct Cover: Decodable, Sendable {
            let `default`: String?
        }
        let id: Int
        let name: String?
        let rus_name: String?
        let eng_name: String?
        let slug_url: String?
        let releaseDateString: String?
        let shikimori_href: String?
        let cover: Cover?

        var year: Int? {
            guard let releaseDateString else { return nil }
            let pattern = #"\b((?:19|20)\d{2})\b"#
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: releaseDateString, range: NSRange(releaseDateString.startIndex..., in: releaseDateString)),
                  let range = Range(match.range(at: 1), in: releaseDateString) else { return nil }
            return Int(releaseDateString[range])
        }

        var shikimoriID: Int? {
            guard let shikimori_href else { return nil }
            let pattern = #"/animes/(?:[a-z]+)?(\d+)"#
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                  let match = regex.firstMatch(in: shikimori_href, range: NSRange(shikimori_href.startIndex..., in: shikimori_href)),
                  let range = Range(match.range(at: 1), in: shikimori_href) else { return nil }
            return Int(shikimori_href[range])
        }

        var allNames: [String] {
            [rus_name, eng_name, name]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
    }

    struct EpisodeEntry: Decodable, Sendable {
        let id: Int
        let name: String?
        let number: String?
        let season: String?
        let item_number: Double?

        var seasonNumber: Int {
            Int(season?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 1
        }

        var episodeNumber: Int? {
            if let number = Int(number?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") {
                return number
            }
            if let item_number {
                return Int(item_number.rounded(.towardZero))
            }
            return nil
        }
    }

    struct PlayerEntry: Decodable, Sendable {
        struct TranslationType: Decodable, Sendable {
            let id: Int?
            let label: String?
        }
        struct Team: Decodable, Sendable {
            let name: String?
        }
        struct VideoInfo: Decodable, Sendable {
            struct QualityItem: Decodable, Sendable {
                let href: String?
                let quality: Int?
            }
            let quality: [QualityItem]?
        }

        let id: Int
        let player: String?
        let translation_type: TranslationType?
        let team: Team?
        let src: String?
        let video_domain: String?
        let video: VideoInfo?

        var voiceLabel: String {
            let teamName = team?.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let base = (teamName?.isEmpty == false) ? teamName! : "AnimeLib"
            let typeLabel = translation_type?.label?.lowercased() ?? ""
            if typeLabel.contains("субтитр") || typeLabel.contains("sub") {
                return "Субтитры: \(base)"
            }
            return base
        }
    }

    private struct APIEnvelope<T: Decodable>: Decodable {
        let data: T?
    }

    private struct EpisodeDetailsPayload: Decodable {
        let players: [PlayerEntry]?
    }

    private struct VideoConstantsPayload: Decodable {
        struct Server: Decodable {
            let id: String?
            let url: String?
        }
        let videoServers: [Server]?
    }

    let session: URLSession
    private static let apiHost = "https://api.cdnlibs.org"
    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    func search(query: String) async throws -> [SearchEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var comps = URLComponents(string: "\(Self.apiHost)/api/anime") else { return [] }
        comps.queryItems = [
            URLQueryItem(name: "fields[]", value: "rate_avg"),
            URLQueryItem(name: "fields[]", value: "rate"),
            URLQueryItem(name: "fields[]", value: "releaseDate"),
            URLQueryItem(name: "q", value: String(trimmed.prefix(120)))
        ]
        guard let url = comps.url else { return [] }
        let data = try await boundedHTTPSData(session: session, request: makeRequest(url: url), limit: 2 * 1024 * 1024)
        return try JSONDecoder().decode(APIEnvelope<[SearchEntry]>.self, from: data).data ?? []
    }

    func episodes(slugURL: String) async throws -> [EpisodeEntry] {
        guard var comps = URLComponents(string: "\(Self.apiHost)/api/episodes") else { return [] }
        comps.queryItems = [URLQueryItem(name: "anime_id", value: slugURL)]
        guard let url = comps.url else { return [] }
        let data = try await boundedHTTPSData(session: session, request: makeRequest(url: url), limit: 2 * 1024 * 1024)
        return try JSONDecoder().decode(APIEnvelope<[EpisodeEntry]>.self, from: data).data ?? []
    }

    func players(episodeID: Int) async throws -> [PlayerEntry] {
        guard let url = URL(string: "\(Self.apiHost)/api/episodes/\(episodeID)") else { return [] }
        let data = try await boundedHTTPSData(session: session, request: makeRequest(url: url), limit: 2 * 1024 * 1024)
        return try JSONDecoder().decode(APIEnvelope<EpisodeDetailsPayload>.self, from: data).data?.players ?? []
    }

    func videoServers() async throws -> [String: String] {
        guard var comps = URLComponents(string: "\(Self.apiHost)/api/constants") else { return [:] }
        comps.queryItems = [URLQueryItem(name: "fields[]", value: "videoServers")]
        guard let url = comps.url else { return [:] }
        let data = try await boundedHTTPSData(session: session, request: makeRequest(url: url), limit: 512 * 1024)
        let servers = try JSONDecoder().decode(APIEnvelope<VideoConstantsPayload>.self, from: data).data?.videoServers ?? []
        var map: [String: String] = [:]
        for server in servers {
            guard let id = server.id, let rawURL = server.url,
                  let parsed = httpsURL(rawURL) else { continue }
            map[id] = parsed.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        return map
    }

    func resolveStreams(
        for players: [PlayerEntry],
        includeKodikFallback: Bool = false,
        onLinks: @Sendable ([MediaLink]) -> Void,
        onRegionDenial: @escaping @Sendable () -> Void = {}
    ) async -> [MediaLink] {
        var collected: [MediaLink] = []

        // 1. Direct AnimeLib Full HD video entries (preferred; non-Kodik)
        let directPlayers = players.filter { $0.player?.caseInsensitiveCompare("Animelib") == .orderedSame }
        if !directPlayers.isEmpty, let servers = try? await videoServers(), !servers.isEmpty {
            var directLinks: [MediaLink] = []
            for player in directPlayers {
                guard let domain = player.video_domain,
                      let baseHost = servers[domain],
                      let qualities = player.video?.quality else { continue }
                let voice = player.voiceLabel
                for q in qualities.sorted(by: { ($0.quality ?? 0) > ($1.quality ?? 0) }) {
                    guard let href = q.href?.trimmingCharacters(in: CharacterSet(charactersIn: "/")), !href.isEmpty,
                          let streamURL = httpsURL("\(baseHost)/\(href)") else { continue }
                    let qualityLabel = q.quality.map { "\($0)p" } ?? "Auto"
                    directLinks.append(MediaLink(
                        title: "AnimeLib · \(qualityLabel)",
                        url: streamURL.absoluteString,
                        voice: voice,
                        quality: qualityLabel
                    ))
                }
            }
            if !directLinks.isEmpty {
                collected.append(contentsOf: directLinks)
                onLinks(directLinks)
            }
        }

        // 2. Skip 720p Kodik mirror entries by default so AnimeLib doesn't duplicate Kodik.
        guard includeKodikFallback else { return collected }
        var seenVoices = Set<String>()
        var kodikEmbeds: [(url: URL, voice: String)] = []
        for player in players {
            guard player.player?.caseInsensitiveCompare("Kodik") == .orderedSame,
                  var rawSrc = player.src?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawSrc.isEmpty else { continue }
            if rawSrc.hasPrefix("//") { rawSrc = "https:" + rawSrc }
            guard let embedURL = httpsURL(rawSrc) else { continue }
            let voice = player.voiceLabel
            if seenVoices.insert(voice).inserted {
                kodikEmbeds.append((embedURL, voice))
            }
            if kodikEmbeds.count >= 12 { break }
        }

        guard !kodikEmbeds.isEmpty else { return collected }

        await withTaskGroup(of: [MediaLink].self) { group in
            for item in kodikEmbeds {
                group.addTask {
                    await KodikStreamResolver.resolve(
                        embedURL: item.url,
                        voice: item.voice,
                        session: session,
                        onRegionDenial: onRegionDenial
                    )
                }
            }
            for await batch in group {
                if Task.isCancelled { break }
                guard !batch.isEmpty else { continue }
                collected.append(contentsOf: batch)
                onLinks(batch)
            }
        }

        return collected
    }

    private func makeRequest(url: URL) -> URLRequest {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        req.httpShouldHandleCookies = false
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("5", forHTTPHeaderField: "site-id")
        req.setValue("https://anilib.me", forHTTPHeaderField: "Origin")
        req.setValue("https://anilib.me/", forHTTPHeaderField: "Referer")
        return req
    }
}
