import Foundation

/// Native ZetflixDB / VideoDB Full HD balancer ported from `lampac-nextgen/lampac` (`Modules/OnlineRUS/ZetflixDB`).
/// Resolves `obrut.show/embed/ITM/content/...` via `tartugi.name/CDN/ChangeCDN.php` (`Плеер T`)
/// or direct `obrut.show/embed/AO/kinopoisk/{reversedBase64}/`, then captures `.m3u8` via `HeadlessStreamSniffer`.
struct ZetflixDBSource {
    let session: URLSession
    private static let cdnLookupHost = "https://231126.tartugi.name"
    private static let apiHost = "https://54243ba5.obrut.show"
    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    private struct ChangeCDNResponse: Decodable {
        let data: String?
    }

    func resolve(imdbID: String?, kinopoiskID: String? = nil) async -> [MediaLink] {
        let embedURL: URL?
        if let kp = kinopoiskID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !kp.isEmpty, kp.allSatisfy(\.isNumber),
           let encoded = Self.encodeKinopoiskID(kp) {
            embedURL = URL(string: "\(Self.apiHost)/embed/AO/kinopoisk/\(encoded)/")
        } else {
            embedURL = try? await lookupObrutEmbed(imdbID: imdbID, kinopoiskID: kinopoiskID)
        }

        guard let targetURL = embedURL,
              let captured = await HeadlessStreamSniffer.captureM3U8(from: targetURL, referer: "\(Self.cdnLookupHost)/", timeoutSeconds: 14) else {
            return []
        }
        return [
            MediaLink(
                title: "ZetflixDB · Full HD",
                url: captured.url,
                voice: "ZetflixDB",
                quality: "HLS",
                playbackContainer: .hls
            )
        ]
    }

    static func encodeKinopoiskID(_ kp: String) -> String? {
        guard !kp.isEmpty, kp.allSatisfy(\.isNumber),
              let data = kp.data(using: .utf8) else { return nil }
        let b64 = data.base64EncodedString().replacingOccurrences(of: "=", with: "")
        return String(b64.reversed())
    }

    private func lookupObrutEmbed(imdbID: String?, kinopoiskID: String?) async throws -> URL? {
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

        let pattern = #"https://[^'"\\\s]+\.obrut\.show/embed/[^'"\\\s]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range, in: html) else { return nil }
        let raw = String(html[range]).replacingOccurrences(of: "\\/", with: "/")
        return httpsURL(raw)
    }
}
