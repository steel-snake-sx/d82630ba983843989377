import Foundation

/// Native HDVB multi-voice balancer ported from `lampac-nextgen/lampac` (`Modules/OnlineRUS/HDVB`).
/// Resolves the live HDVB iframe URL via `tartugi.name/CDN/ChangeCDN.php` (`Плеер H`),
/// extracts `href`/`key`/`file` for direct `x-csrf-token` playlist lookup when available,
/// and falls back to `HeadlessStreamSniffer` for JS-assembled streams.
struct HDVBSource {
    let session: URLSession
    private static let cdnLookupHost = "https://231126.tartugi.name"
    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    private struct ChangeCDNResponse: Decodable {
        let data: String?
    }

    func resolve(imdbID: String?, kinopoiskID: String? = nil, season: Int?, episode: Int?) async -> [MediaLink] {
        guard let iframeURL = try? await resolveIframeURL(imdbID: imdbID, kinopoiskID: kinopoiskID) else {
            return []
        }

        // For movies, try fast direct HTTP playlist extraction first (from Lampac HDVBController)
        if season == nil, let directM3U8 = await tryDirectMovieM3U8(iframeURL: iframeURL) {
            return [
                MediaLink(
                    title: "HDVB · Full HD",
                    url: directM3U8,
                    voice: "HDVB",
                    quality: "1080p",
                    playbackContainer: .hls
                )
            ]
        }

        // Fallback to HeadlessStreamSniffer on the iframe with tartugi Referer
        if let captured = await HeadlessStreamSniffer.captureM3U8(from: iframeURL, referer: "\(Self.cdnLookupHost)/", timeoutSeconds: 14) {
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

    private func resolveIframeURL(imdbID: String?, kinopoiskID: String?) async throws -> URL? {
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

        let pattern = #"https://[^'"\\\s]+/iframe\?d=tartugi\.net"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range, in: html) else { return nil }
        let raw = String(html[range]).replacingOccurrences(of: "\\/", with: "/")
        return httpsURL(raw)
    }

    private func tryDirectMovieM3U8(iframeURL: URL) async -> String? {
        var req = URLRequest(url: iframeURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        req.httpShouldHandleCookies = false
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("\(Self.cdnLookupHost)/", forHTTPHeaderField: "Referer")

        guard let data = try? await boundedHTTPSData(session: session, request: req, limit: 512 * 1024),
              let html = String(data: data, encoding: .utf8) else { return nil }

        guard let href = firstMatch(#""href":"([^"]+)""#, in: html),
              let key = firstMatch(#""key":"([^"]+)""#, in: html)?.replacingOccurrences(of: "\\", with: ""),
              var file = firstMatch(#""file":"([^"]+)""#, in: html)?.replacingOccurrences(of: "\\", with: "") else {
            return nil
        }

        if file.hasPrefix("/playlist/") { file = String(file.dropFirst("/playlist/".count)) }
        if file.hasPrefix("/") { file = String(file.dropFirst()) }
        if file.hasSuffix(".txt") { file = String(file.dropLast(4)) }

        guard let scheme = iframeURL.scheme, let host = iframeURL.host,
              let postURL = URL(string: "https://vid11.\(href)/playlist/\(file).txt") else { return nil }
        let origin = "\(scheme)://\(host)"

        var postReq = URLRequest(url: postURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        postReq.httpMethod = "POST"
        postReq.httpShouldHandleCookies = false
        postReq.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        postReq.setValue(origin, forHTTPHeaderField: "Origin")
        postReq.setValue("\(origin)/", forHTTPHeaderField: "Referer")
        postReq.setValue(key, forHTTPHeaderField: "x-csrf-token")

        guard let respData = try? await boundedHTTPSData(session: session, request: postReq, limit: 256 * 1024),
              let respText = String(data: respData, encoding: .utf8),
              respText.contains(".m3u8"),
              let url = httpsURL(respText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return nil
        }
        return url.absoluteString
    }

    private func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}
