import Foundation

/// Shared, deduplicated CDN lookup for `tartugi.name/CDN/ChangeCDN.php`.
/// Prevents VeoVeo, HDVB, and ZetflixDB from firing redundant parallel TLS requests
/// against `tartugi.name` for the same movie/series.
actor TartugiCDNLookup {
    static let shared = TartugiCDNLookup()

    private struct CacheEntry {
        let html: String
        let storedAt: Date
    }

    private var cache: [String: CacheEntry] = [:]
    private var inFlight: [String: Task<String?, Never>] = [:]
    private let ttl: TimeInterval = 600

    private static let hosts = ["https://231126.tartugi.name"]
    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    private struct ChangeCDNResponse: Decodable {
        let data: String?
    }

    func fetchHTML(session: URLSession, imdbID: String?, kinopoiskID: String?) async -> String? {
        let cleanKP = kinopoiskID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanIMDb = imdbID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let kpValue = (!cleanKP.isEmpty && cleanKP.allSatisfy(\.isNumber)) ? cleanKP : "0"
        let imdbValue = CatalogIdentity.imdbID(cleanIMDb) ? cleanIMDb : ""
        guard kpValue != "0" || !imdbValue.isEmpty else { return nil }

        let key = "\(kpValue)|\(imdbValue)"
        if let entry = cache[key], Date().timeIntervalSince(entry.storedAt) < ttl {
            return entry.html
        }
        if let running = inFlight[key] {
            return await running.value
        }

        let task = Task<String?, Never> {
            for host in Self.hosts {
                if Task.isCancelled { return nil }
                guard var comps = URLComponents(string: "\(host)/CDN/ChangeCDN.php") else { continue }
                comps.queryItems = [
                    URLQueryItem(name: "kpid", value: kpValue),
                    URLQueryItem(name: "imdbid", value: imdbValue),
                    URLQueryItem(name: "tmdbid", value: ""),
                    URLQueryItem(name: "all", value: "yes")
                ]
                guard let url = comps.url else { continue }

                var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
                req.httpShouldHandleCookies = false
                req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
                req.setValue("\(host)/", forHTTPHeaderField: "Referer")
                req.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")

                if let data = try? await boundedHTTPSData(session: session, request: req, limit: 512 * 1024),
                   let payload = try? JSONDecoder().decode(ChangeCDNResponse.self, from: data),
                   let html = payload.data, !html.isEmpty {
                    return html
                }
            }
            return nil
        }

        inFlight[key] = task
        let html = await task.value
        inFlight[key] = nil
        if let html {
            cache[key] = CacheEntry(html: html, storedAt: Date())
        }
        return html
    }
}
