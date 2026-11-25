import Foundation

struct KodikSource {
    let session: URLSession
    let token: String

    func search(_ query: String) async throws -> [LibraryItem] {
        guard !query.isEmpty else { return [] }
        let url = Self.searchURL(token: token, query: query)
        return try Self.decode(await boundedHTTPSData(session: session, url: url, delegate: NoRedirects()))
    }

    static func searchURL(token: String, query: String) -> URL {
        var parts = URLComponents(string: "https://kodik-api.com/search")!
        parts.queryItems = [
            .init(name: "token", value: token),
            .init(name: "title", value: String(query.prefix(120))),
            .init(name: "limit", value: "30")
        ]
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

    static func decode(_ data: Data) throws -> [LibraryItem] {
        struct Response: Decodable { let results: [Entry] }
        struct Translation: Decodable { let title: String?; let type: String? }
        struct Entry: Decodable {
            let id: String
            let title: String
            let link: String?
            let quality: String?
            let translation: Translation?
        }
        return try JSONDecoder().decode(Response.self, from: data).results.prefix(30).compactMap { item in
            guard !item.id.isEmpty, !item.title.isEmpty, let raw = item.link,
                  let link = httpsURL(raw.hasPrefix("//") ? "https:\(raw)" : raw) else { return nil }
            let quality = item.quality.flatMap(StreamQuality.declared) ?? item.quality
            let voice = item.translation?.title.map {
                item.translation?.type == "subtitles" ? "Субтитры: \($0)" : $0
            }
            return LibraryItem(id: "kodik:\(item.id)", title: item.title,
                               sources: [MediaLink(title: "Kodik", url: link.absoluteString,
                                                   voice: voice, quality: quality, opensExternally: true)])
        }
    }
}
