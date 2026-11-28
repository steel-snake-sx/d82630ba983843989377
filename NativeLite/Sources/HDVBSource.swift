import Foundation

/// Native HDVB Full HD multi-voice balancer ported from `lampac-nextgen/lampac` (`Modules/OnlineRUS/HDVB`).
/// Queries `apivb.com/api/videos.json` by `kinopoisk_id` (resolved from `VeoVeoCatalogIndex` when only
/// `imdb_id` is available), fetches each voice's iframe with `Referer: https://movielab.one/`,
/// extracts `href`/`key`/`file`, and POSTs `vid11.{href}/playlist/{file}.txt` with `x-csrf-token`.
/// Falls back to `TartugiCDNLookup` + `HeadlessStreamSniffer` if no KP ID matches.
struct HDVBSource {
    struct VideoEntry: Decodable, Sendable {
        let translator: String?
        let quality: String?
        let type: String?
        let iframe_url: String?
        let block: Bool?
    }

    private struct SerialSeason: Decodable {
        let id: String?
        let folder: [SerialEpisode]?
    }

    private struct SerialEpisode: Decodable {
        let episode: String?
        let folder: [SerialVoice]?
    }

    private struct SerialVoice: Decodable {
        let title: String?
        let file: String?
    }

    let session: URLSession
    private static let apiHost = "https://apivb.com"
    private static let apiToken = "5e2fe4c70bafd9a7414c4f170ee1b192"
    private static let fallbackIframeHost = "https://vid1733431681.entouaedon.com"
    private static let iframeReferer = "https://movielab.one/"
    private static let tartugiReferer = "https://231126.tartugi.name/"
    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    func resolve(imdbID: String?, kinopoiskID: String? = nil, season: Int?, episode: Int?) async -> [MediaLink] {
        var resolvedKP = kinopoiskID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolvedKP == nil || resolvedKP?.isEmpty == true {
            resolvedKP = await VeoVeoCatalogIndex.shared.kinopoiskID(imdbID: imdbID)
        }

        if let kp = resolvedKP, !kp.isEmpty, kp.allSatisfy(\.isNumber) {
            let apiLinks = await resolveViaAPI(kinopoiskID: kp, season: season, episode: episode)
            if !apiLinks.isEmpty {
                return apiLinks
            }
        }

        guard let fallbackIframe = try? await resolveTartugiIframeURL(imdbID: imdbID, kinopoiskID: resolvedKP) else {
            return []
        }
        if season == nil, let directM3U8 = await extractDirectM3U8(iframeURL: fallbackIframe, referer: Self.tartugiReferer, season: nil, episode: nil, voice: nil) {
            return [
                MediaLink(
                    title: "HDVB · 1080p",
                    url: directM3U8,
                    voice: "HDVB",
                    quality: "1080p",
                    playbackContainer: .hls
                )
            ]
        }
        if let captured = await HeadlessStreamSniffer.captureM3U8(from: fallbackIframe, referer: Self.tartugiReferer, timeoutSeconds: 14) {
            return [
                MediaLink(
                    title: "HDVB · HLS",
                    url: captured.url,
                    voice: "HDVB",
                    quality: "HLS",
                    playbackContainer: .hls
                )
            ]
        }
        return []
    }

    private func resolveViaAPI(kinopoiskID: String, season: Int?, episode: Int?) async -> [MediaLink] {
        guard var comps = URLComponents(string: "\(Self.apiHost)/api/videos.json") else { return [] }
        comps.queryItems = [
            URLQueryItem(name: "token", value: Self.apiToken),
            URLQueryItem(name: "id_kp", value: kinopoiskID)
        ]
        guard let apiURL = comps.url else { return [] }

        var req = URLRequest(url: apiURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        req.httpShouldHandleCookies = false
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        guard let data = try? await boundedHTTPSData(session: session, request: req, limit: 2 * 1024 * 1024),
              let entries = try? JSONDecoder().decode([VideoEntry].self, from: data) else {
            return []
        }

        let wantSerial = (season != nil && episode != nil)
        let filtered = entries.filter { entry in
            guard entry.block != true,
                  let rawURL = entry.iframe_url, httpsURL(rawURL) != nil else { return false }
            let kind = entry.type?.lowercased() ?? ""
            if wantSerial { return kind == "serial" || kind.isEmpty }
            return kind == "movie" || kind.isEmpty
        }

        var seenKeys = Set<String>()
        var candidates: [(translator: String, quality: String, iframeURL: URL)] = []
        for entry in filtered {
            guard let rawURL = entry.iframe_url, let url = httpsURL(rawURL) else { continue }
            let translator = entry.translator?.trimmingCharacters(in: .whitespacesAndNewlines)
            let voice = (translator?.isEmpty == false) ? translator! : "HDVB"
            let dedupKey = "\(voice)|\(url.absoluteString)"
            guard seenKeys.insert(dedupKey).inserted else { continue }
            let quality = Self.normalizedQuality(entry.quality)
            candidates.append((voice, quality, url))
            if candidates.count >= 6 { break }
        }

        guard !candidates.isEmpty else { return [] }

        return await withTaskGroup(of: MediaLink?.self) { group in
            for candidate in candidates {
                group.addTask {
                    guard let m3u8 = await extractDirectM3U8(
                        iframeURL: candidate.iframeURL,
                        referer: Self.iframeReferer,
                        season: season,
                        episode: episode,
                        voice: candidate.translator
                    ) else {
                        if let altURL = Self.rewrittenIframe(candidate.iframeURL, hostBase: Self.fallbackIframeHost),
                           let m3u8Alt = await extractDirectM3U8(
                               iframeURL: altURL,
                               referer: Self.iframeReferer,
                               season: season,
                               episode: episode,
                               voice: candidate.translator
                           ) {
                            return MediaLink(
                                title: "HDVB · \(candidate.quality)",
                                url: m3u8Alt,
                                voice: candidate.translator,
                                quality: candidate.quality,
                                playbackContainer: .hls
                            )
                        }
                        return nil
                    }
                    return MediaLink(
                        title: "HDVB · \(candidate.quality)",
                        url: m3u8,
                        voice: candidate.translator,
                        quality: candidate.quality,
                        playbackContainer: .hls
                    )
                }
            }

            var results: [MediaLink] = []
            var seenURLs = Set<String>()
            for await link in group {
                guard let link, seenURLs.insert(link.url).inserted else { continue }
                results.append(link)
            }
            return results
        }
    }

    private func resolveTartugiIframeURL(imdbID: String?, kinopoiskID: String?) async throws -> URL? {
        guard let html = await TartugiCDNLookup.shared.fetchHTML(
            session: session,
            imdbID: imdbID,
            kinopoiskID: kinopoiskID
        ) else { return nil }

        let pattern = #"https://[^'"\\\s]+/iframe\?d=tartugi\.net"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range, in: html) else { return nil }
        let raw = String(html[range]).replacingOccurrences(of: "\\/", with: "/")
        return httpsURL(raw)
    }

    private func extractDirectM3U8(
        iframeURL: URL,
        referer: String,
        season: Int?,
        episode: Int?,
        voice: String?
    ) async -> String? {
        var req = URLRequest(url: iframeURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        req.httpShouldHandleCookies = false
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(referer, forHTTPHeaderField: "Referer")

        guard let data = try? await boundedHTTPSData(session: session, request: req, limit: 512 * 1024),
              let html = String(data: data, encoding: .utf8) else { return nil }

        guard let href = firstMatch(#""href":"([^"]+)""#, in: html),
              let key = firstMatch(#""key":"([^"]+)""#, in: html)?.replacingOccurrences(of: "\\", with: ""),
              var file = firstMatch(#""file":"([^"]+)""#, in: html)?.replacingOccurrences(of: "\\", with: ""),
              let scheme = iframeURL.scheme, let host = iframeURL.host else {
            return nil
        }
        let origin = "\(scheme)://\(host)"

        guard let firstResponse = await postPlaylist(href: href, file: file, origin: origin, key: key) else {
            return nil
        }

        if firstResponse.contains(".m3u8"),
           let m3u8URL = httpsURL(firstResponse.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return m3u8URL.absoluteString
        }

        // Serial playlist response is a JSON tree of seasons -> episodes -> translations
        if let season, let episode,
           let respData = firstResponse.data(using: .utf8),
           let seasons = try? JSONDecoder().decode([SerialSeason].self, from: respData) {
            let sStr = String(season)
            let eStr = String(episode)
            let epNode = seasons
                .first(where: { $0.id == sStr })?.folder?
                .first(where: { $0.episode == eStr })
            let voiceFile = epNode?.folder?.first(where: {
                guard let voice, !voice.isEmpty else { return false }
                return $0.title?.caseInsensitiveCompare(voice) == .orderedSame
            })?.file ?? epNode?.folder?.first?.file

            if let voiceFile,
               let epResponse = await postPlaylist(href: href, file: voiceFile, origin: origin, key: key),
               epResponse.contains(".m3u8"),
               let m3u8URL = httpsURL(epResponse.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return m3u8URL.absoluteString
            }
        }

        // Nested playlist redirect {"file": "..."}
        if let nested = firstMatch(#""file":"([^"]+)""#, in: firstResponse)?.replacingOccurrences(of: "\\", with: ""),
           nested != file,
           let secondResponse = await postPlaylist(href: href, file: nested, origin: origin, key: key),
           secondResponse.contains(".m3u8"),
           let m3u8URL = httpsURL(secondResponse.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return m3u8URL.absoluteString
        }

        return nil
    }

    private func postPlaylist(href: String, file: String, origin: String, key: String) async -> String? {
        var cleanFile = file.replacingOccurrences(of: "\\", with: "")
        if cleanFile.hasPrefix("/playlist/") { cleanFile = String(cleanFile.dropFirst("/playlist/".count)) }
        if cleanFile.hasPrefix("/") { cleanFile = String(cleanFile.dropFirst()) }
        if cleanFile.hasSuffix(".txt") { cleanFile = String(cleanFile.dropLast(4)) }
        guard !cleanFile.isEmpty,
              let postURL = URL(string: "https://vid11.\(href)/playlist/\(cleanFile).txt") else { return nil }

        var postReq = URLRequest(url: postURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        postReq.httpMethod = "POST"
        postReq.httpShouldHandleCookies = false
        postReq.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        postReq.setValue(origin, forHTTPHeaderField: "Origin")
        postReq.setValue("\(origin)/", forHTTPHeaderField: "Referer")
        postReq.setValue(key, forHTTPHeaderField: "x-csrf-token")

        guard let respData = try? await boundedHTTPSData(session: session, request: postReq, limit: 1024 * 1024) else {
            return nil
        }
        return String(data: respData, encoding: .utf8)
    }

    private static func rewrittenIframe(_ url: URL, hostBase: String) -> URL? {
        guard let base = URL(string: hostBase), var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        comps.scheme = base.scheme
        comps.host = base.host
        return comps.url
    }

    private static func normalizedQuality(_ raw: String?) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.contains("2160") || trimmed.localizedCaseInsensitiveContains("4k") { return "2160p" }
        if trimmed.contains("1080") || trimmed.localizedCaseInsensitiveContains("webrip")
            || trimmed.localizedCaseInsensitiveContains("bdrip")
            || trimmed.localizedCaseInsensitiveContains("hdrip") {
            // HDVB master m3u8 provides adaptive streams up to 1080p for HDRip/WEBRip/BDRip.
            return "1080p"
        }
        if trimmed.contains("720") { return "720p" }
        return "1080p"
    }

    private func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range])
    }
}
