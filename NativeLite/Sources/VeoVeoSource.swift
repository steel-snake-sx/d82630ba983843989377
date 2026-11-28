import Foundation

/// Native VeoVeo multi-voice balancer ported from `lampac-nextgen/lampac` (`Modules/OnlineRUS/VeoVeo` + `NinePeso` CDN lookup).
/// Resolves `movie_id` via `tartugi.name/CDN/ChangeCDN.php` using `kinopoisk_id` or `imdb_id`,
/// then fetches all seasons, episodes, and voiceover variants from `api.rstprgapipt.com`.
struct VeoVeoSource {
    struct EpisodeVariant: Decodable, Sendable {
        let id: Int?
        let filepath: String?
        let title: String?
        let streamQuality: String?
    }

    struct SeasonRef: Decodable, Sendable {
        let id: Int?
        let order: Int?
    }

    struct EpisodeItem: Decodable, Sendable {
        let id: Int
        let title: String?
        let order: Int?
        let season: SeasonRef?
        let m3u8MasterFilePath: String?
        let episodeVariants: [EpisodeVariant]?
    }

    private struct ChangeCDNResponse: Decodable {
        let state: Int?
        let data: String?
    }

    private struct ParsedJSONPlaylist: Decodable {
        struct SourceEntry: Decodable {
            let link: String?
        }
        let sources: [SourceEntry]?
    }

    let session: URLSession
    private static let cdnLookupHost = "https://231126.tartugi.name"
    private static let apiHost = "https://api.rstprgapipt.com"
    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    func resolveMovieID(imdbID: String? = nil, kinopoiskID: String? = nil) async throws -> Int? {
        let cleanKP = kinopoiskID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanIMDb = imdbID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let kpValue = (!cleanKP.isEmpty && cleanKP.allSatisfy(\.isNumber)) ? cleanKP : "0"
        let imdbValue = CatalogIdentity.imdbID(cleanIMDb) ? cleanIMDb : ""
        guard kpValue != "0" || !imdbValue.isEmpty else { return nil }

        guard var comps = URLComponents(string: "\(Self.cdnLookupHost)/CDN/ChangeCDN.php") else { return nil }
        comps.queryItems = [
            URLQueryItem(name: "kpid", value: kpValue),
            URLQueryItem(name: "imdbid", value: imdbValue),
            URLQueryItem(name: "tmdbid", value: ""),
            URLQueryItem(name: "all", value: "yes")
        ]
        guard let url = comps.url else { return nil }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        req.httpShouldHandleCookies = false
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("\(Self.cdnLookupHost)/", forHTTPHeaderField: "Referer")
        req.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")

        let data = try await boundedHTTPSData(session: session, request: req, limit: 512 * 1024)
        let payload = try JSONDecoder().decode(ChangeCDNResponse.self, from: data)
        guard let html = payload.data, !html.isEmpty else { return nil }

        let pattern = #"movie_id=(\d+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range(at: 1), in: html),
              let movieID = Int(html[range]), movieID > 0 else { return nil }
        return movieID
    }

    func fetchEpisodes(movieID: Int) async throws -> [EpisodeItem] {
        guard var comps = URLComponents(string: "\(Self.apiHost)/balancer-api/proxy/playlists/catalog-api/episodes") else {
            return []
        }
        comps.queryItems = [URLQueryItem(name: "content-id", value: String(movieID))]
        guard let url = comps.url else { return [] }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.httpShouldHandleCookies = false
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let data = try await boundedHTTPSData(session: session, request: req, limit: 4 * 1024 * 1024)
        return try JSONDecoder().decode([EpisodeItem].self, from: data)
    }

    func links(from episodes: [EpisodeItem], season: Int?, episode: Int?) async -> [MediaLink] {
        guard !episodes.isEmpty else { return [] }
        let isMovie = episodes.first?.season?.order == 0 || (season == nil && episode == nil)

        let targetItems: [EpisodeItem]
        if isMovie {
            targetItems = [episodes[0]]
        } else if let season, let episode {
            targetItems = episodes.filter { ($0.season?.order ?? 0) == season && ($0.order ?? 0) == episode }
        } else {
            targetItems = []
        }

        var result: [MediaLink] = []
        var seenURLs = Set<String>()

        for item in targetItems {
            let variants = item.episodeVariants ?? []
            for variant in variants {
                guard let rawPath = variant.filepath?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawPath.isEmpty else { continue }

                let resolvedURLString: String?
                if rawPath.contains(".json"), let jsonURL = httpsURL(rawPath) {
                    resolvedURLString = await resolveJSONPlaylist(url: jsonURL)
                } else {
                    resolvedURLString = httpsURL(rawPath)?.absoluteString
                }

                guard let finalURL = resolvedURLString, seenURLs.insert(finalURL).inserted else { continue }

                let rawVoice = variant.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                let voice = (rawVoice?.isEmpty == false && rawVoice?.lowercased() != "default") ? rawVoice! : "VeoVeo"
                let quality = variant.streamQuality?.trimmingCharacters(in: .whitespacesAndNewlines)
                let qualityLabel = (quality?.isEmpty == false) ? quality! : (finalURL.contains(".m3u8") ? "HLS" : "MP4")

                result.append(MediaLink(
                    title: "VeoVeo · \(qualityLabel)",
                    url: finalURL,
                    voice: voice,
                    quality: qualityLabel
                ))
            }

            if result.isEmpty, let master = item.m3u8MasterFilePath, let url = httpsURL(master)?.absoluteString,
               seenURLs.insert(url).inserted {
                result.append(MediaLink(title: "VeoVeo · HLS", url: url, voice: "VeoVeo", quality: "HLS"))
            }
        }

        return result
    }

    private func resolveJSONPlaylist(url: URL) async -> String? {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        req.httpShouldHandleCookies = false
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        guard let data = try? await boundedHTTPSData(session: session, request: req, limit: 512 * 1024),
              let parsed = try? JSONDecoder().decode(ParsedJSONPlaylist.self, from: data),
              let rawLink = parsed.sources?.first?.link else { return nil }
        return httpsURL(rawLink)?.absoluteString
    }
}
