import Foundation

/// CDN VideoHub partner metadata only. With provider approval for this app,
/// create `VideoHubCatalog(partnerBearer:)` from the partner bearer entered by
/// the user. Call `browse(cursor:limit:)` with the previous page's `nextCursor`,
/// or `search(_:limit:)` for a nonblank query. The bearer is held in memory only.
/// It does not retrieve embeds or streams.
/// Contract: https://public-api.cdnvideohub.com/api/v1/docs/doc.json
struct VideoHubCatalog {
    struct Page {
        let items: [LibraryItem]
        let nextCursor: String?
    }

    enum InputError: LocalizedError, Equatable {
        case invalidBearer, blankQuery, invalidLimit, blankCursor

        var errorDescription: String? {
            switch self {
            case .invalidBearer: return "Нужен действующий партнёрский токен CDN VideoHub."
            case .blankQuery: return "Введите название для поиска в CDN VideoHub."
            case .invalidLimit: return "Размер страницы CDN VideoHub должен быть от 1 до 100."
            case .blankCursor: return "Некорректный курсор страницы CDN VideoHub."
            }
        }
    }

    private static let origin = "https://public-api.cdnvideohub.com"
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    private let partnerBearer: String

    init(partnerBearer: String) throws {
        let token = partnerBearer.trimmingCharacters(in: .whitespaces)
        guard token.utf8.count <= 4096,
              token.range(of: #"\A[A-Za-z0-9._~+/\-]+=*\z"#, options: .regularExpression) != nil else {
            throw InputError.invalidBearer
        }
        self.partnerBearer = token
    }

    func browse(cursor: String? = nil, limit: Int = 20) async throws -> Page {
        let request = try browseRequest(cursor: cursor, limit: limit)
        let data = try await boundedHTTPSData(session: Self.session, request: request)
        return try Self.decodePage(data, requestedCursor: cursor)
    }

    func search(_ query: String, limit: Int = 20) async throws -> [LibraryItem] {
        let request = try searchRequest(query, limit: limit)
        let data = try await boundedHTTPSData(session: Self.session, request: request)
        return try Self.decodeSearch(data)
    }

    func browseRequest(cursor: String? = nil, limit: Int = 20) throws -> URLRequest {
        var parameters: [URLQueryItem] = []
        if let cursor {
            guard !cursor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw InputError.blankCursor
            }
            parameters.append(.init(name: "cursor", value: cursor))
        }
        return try request(path: "/api/v1/titles", parameters: parameters, limit: limit)
    }

    func searchRequest(_ query: String, limit: Int = 20) throws -> URLRequest {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw InputError.blankQuery }
        return try request(path: "/api/v1/titles/search", parameters: [.init(name: "q", value: text)], limit: limit)
    }

    private func request(path: String, parameters: [URLQueryItem], limit: Int) throws -> URLRequest {
        guard (1...100).contains(limit) else { throw InputError.invalidLimit }
        var parts = URLComponents(string: Self.origin)!
        parts.path = path
        parts.queryItems = parameters + [.init(name: "limit", value: String(limit))]
        // URLComponents leaves '+' literal; form-style query decoders treat it as space.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = parts.url else { throw MediaLocationError.invalidURL }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(partnerBearer)", forHTTPHeaderField: "Authorization")
        return request
    }

    final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func decodePage(_ data: Data, requestedCursor: String? = nil) throws -> Page {
        let envelope = try decode(data)
        let items = cards(envelope.items)
        guard envelope.hasMore == true else { return Page(items: items, nextCursor: nil) }
        guard let cursor = envelope.nextCursor, cursor != requestedCursor,
              !cursor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MediaLocationError.invalidCatalog
        }
        return Page(items: items, nextCursor: cursor)
    }

    static func decodeSearch(_ data: Data) throws -> [LibraryItem] {
        try cards(decode(data).items)
    }

    private struct Envelope: Decodable {
        let items: [Title]
        let hasMore: Bool?
        let nextCursor: String?
    }

    private struct Title: Decodable {
        let id: String?
        let name: String?
        let type: String?
        let isSeries: Bool?
        let posterUrl: String?
        let year: Int?
        let imdbRating: Double?
    }

    private static func decode(_ data: Data) throws -> Envelope {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let envelope = try? decoder.decode(Envelope.self, from: data) else {
            throw MediaLocationError.invalidCatalog
        }
        return envelope
    }

    private static func cards(_ rows: [Title]) -> [LibraryItem] {
        var seen = Set<String>()
        return rows.compactMap { row in
            let kind: MediaKind
            switch row.type {
            case "movie": kind = .movie
            case "tv": kind = .series
            default: return nil
            }
            // A documented series flag must not contradict the declared type.
            // External IDs are an untyped provider map and do not bind to
            // other catalog/playback sources without a verified contract.
            if let isSeries = row.isSeries, isSeries != (kind == .series) { return nil }
            guard let id = row.id, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let title = row.name?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
                  seen.insert(id).inserted else { return nil }
            let rating = row.imdbRating.flatMap { (0.01...10).contains($0) ? $0 : nil }
            return LibraryItem(id: "cdnvideohub:\(id)", title: title,
                               overview: "CDN VideoHub · каталог, без воспроизведения",
                               poster: row.posterUrl.flatMap(httpsURL)?.absoluteString,
                               kind: kind, year: row.year, rating: rating)
        }
    }
}
