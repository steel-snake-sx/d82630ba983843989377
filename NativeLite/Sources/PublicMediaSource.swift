import Foundation

/// Public-domain films from Prelinger Archives, not the general Internet Archive upload catalog.
/// Rights: https://www.panix.com/~footage/prelarch.html
/// APIs: https://archive.org/advancedsearch.php and https://archive.org/developers/md-read.html
struct PublicMediaSource {
    static let name = "Prelinger Archives"
    private static let origin = "archive.org"
    private static let idPrefix = "archive:prelinger:"
    private static let catalogLimit = 20
    private static let probeSize = 32
    private static let mp4Formats: Set<String> = ["h.264 IA", "h.264"]
    private static let userAgent = "iLampaLite/0.1 (https://github.com/steel-snake-sx/ILampa-CI)"

    let session: URLSession

    /// One bounded catalog page. Playback is resolved only when a card is opened.
    func catalog(query: String) async throws -> [LibraryItem] {
        guard let request = Self.catalogRequest(query: query) else { return [] }
        let data = try await boundedHTTPSData(session: session, request: request, limit: 256 * 1024,
                                             delegate: Redirects(media: false))
        return try Self.decodeCatalog(data)
    }

    static func handles(_ itemID: String) -> Bool { identifier(for: itemID) != nil }

    /// Rechecks the item's rights and access, then verifies one direct MP4 with a 32-byte range request.
    func streams(for itemID: String) async throws -> [MediaLink] {
        guard let id = Self.identifier(for: itemID), let url = Self.url(path: "/metadata/\(id)") else {
            throw MediaLocationError.invalidCatalog
        }
        let request = Self.request(url: url)
        let data = try await boundedHTTPSData(session: session, request: request, limit: 1024 * 1024,
                                             delegate: Redirects(media: false))
        guard let candidate = try Self.decodeCandidate(data, itemID: itemID), let media = httpsURL(candidate.url),
              try await confirmsMP4(media) else { return [] }
        return [candidate]
    }

    static func catalogRequest(query: String) -> URLRequest? {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var expression = "collection:prelinger AND mediatype:movies AND licenseurl:* AND format:h.264"
        if !text.isEmpty {
            // Only plain words enter the search expression; user input is never Lucene syntax.
            let words = text.prefix(100).split { !$0.isLetter && !$0.isNumber }.prefix(8)
            guard !words.isEmpty else { return nil }
            expression += " AND title:(\(words.map { $0.lowercased() }.joined(separator: " ")))"
        }
        let fields = ["identifier", "title", "mediatype", "licenseurl", "format", "date"]
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = origin
        parts.path = "/advancedsearch.php"
        var items: [URLQueryItem] = [.init(name: "q", value: expression),
                                     .init(name: "rows", value: String(catalogLimit)),
                                     .init(name: "page", value: "1"),
                                     .init(name: "output", value: "json")]
        items += fields.map { .init(name: "fl[]", value: $0) }
        if text.isEmpty { items.append(.init(name: "sort[]", value: "downloads desc")) }
        parts.queryItems = items
        return parts.url.map { request(url: $0) }
    }

    static func decodeCatalog(_ data: Data) throws -> [LibraryItem] {
        let envelope = try JSONDecoder().decode(SearchEnvelope.self, from: data)
        guard let response = envelope.response, envelope.error == nil else { throw MediaLocationError.invalidCatalog }
        var seen = Set<String>()
        return response.docs.prefix(catalogLimit).compactMap { row in
            guard let id = row.identifier, safeIdentifier(id), row.mediatype == "movies",
                  isDedicated(row.licenseurl), let format = row.format, format.values.contains(where: mp4Formats.contains),
                  let title = row.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
                  seen.insert(id).inserted else { return nil }
            return LibraryItem(id: idPrefix + id, title: String(title.prefix(240)),
                               overview: "\(name) · Internet Archive · Public Domain Dedication",
                               poster: url(path: "/services/img/\(id)")?.absoluteString,
                               kind: .movie, year: row.date.flatMap { Int($0.prefix(4)) }.flatMap {
                                   (1800...2100).contains($0) ? $0 : nil
                               })
        }
    }

    static func decodeCandidate(_ data: Data, itemID: String) throws -> MediaLink? {
        guard let id = identifier(for: itemID) else { throw MediaLocationError.invalidCatalog }
        let decoder = JSONDecoder()
        let envelope: MetadataEnvelope
        do {
            envelope = try decoder.decode(MetadataEnvelope.self, from: data)
        } catch {
            // MDAPI represents a missing item as [] rather than a JSON object.
            if let missing = try? decoder.decode([String].self, from: data), missing.isEmpty { return nil }
            throw error
        }
        guard envelope.error == nil else { throw MediaLocationError.invalidCatalog }
        guard envelope.isDark?.active != true, let item = envelope.metadata, item.identifier == id,
              item.mediatype == "movies", item.collection?.values.contains("prelinger") == true,
              item.accessRestricted?.active != true, isDedicated(item.licenseurl) else { return nil }

        let candidates = (envelope.files ?? []).compactMap { file -> (String, MediaLink)? in
            guard file.source == "derivative", file.isPrivate?.active != true,
                  let format = file.format, mp4Formats.contains(format), let name = file.name,
                  let encoded = encodedMP4Name(name), let download = url(path: "/download/\(id)/\(encoded)") else {
                return nil
            }
            let height = file.height.flatMap(Int.init).flatMap { (1...8640).contains($0) ? "\($0)p" : nil }
            return (format, MediaLink(title: "\(PublicMediaSource.name) · MP4", url: download.absoluteString, quality: height))
        }
        return (candidates.first { $0.0 == "h.264 IA" } ?? candidates.first)?.1
    }

    private func confirmsMP4(_ url: URL) async throws -> Bool {
        let (bytes, response) = try await session.bytes(for: Self.probeRequest(url), delegate: Redirects(media: true))
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { return false }
        guard (200...299).contains(http.statusCode) else { throw MediaLocationError.http(http.statusCode) }
        guard Self.validMP4Range(http) else { return false }
        var prefix = Data()
        for try await byte in bytes {
            guard prefix.count < Self.probeSize else { return false }
            prefix.append(byte)
        }
        return Self.hasMP4Signature(prefix)
    }

    static func validMP4Range(_ response: HTTPURLResponse) -> Bool {
        let expectedRange = "bytes 0-\(probeSize - 1)/"
        guard let url = response.url, isMediaURL(url), response.statusCode == 206,
              response.mimeType?.lowercased() == "video/mp4",
              response.expectedContentLength == Int64(probeSize),
              let range = response.value(forHTTPHeaderField: "Content-Range"), range.hasPrefix(expectedRange),
              let size = Int64(range.dropFirst(expectedRange.count)), size >= Int64(probeSize) else { return false }
        return true
    }

    static func hasMP4Signature(_ data: Data) -> Bool {
        data.count == probeSize && data.dropFirst(4).prefix(4).elementsEqual("ftyp".utf8)
    }

    private static func request(url: URL, accept: String = "application/json") -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpShouldHandleCookies = false
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        return request
    }

    private static func probeRequest(_ url: URL) -> URLRequest {
        var request = Self.request(url: url, accept: "video/mp4")
        request.setValue("bytes=0-\(probeSize - 1)", forHTTPHeaderField: "Range")
        return request
    }

    /// Paths are assembled only from fixed endpoints, vetted IDs, and an individually encoded file name.
    private static func url(path: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = origin
        parts.percentEncodedPath = path
        return parts.url
    }

    private static func identifier(for itemID: String) -> String? {
        guard itemID.hasPrefix(idPrefix) else { return nil }
        let id = String(itemID.dropFirst(idPrefix.count))
        return safeIdentifier(id) ? id : nil
    }

    private static func safeIdentifier(_ id: String) -> Bool {
        id.utf8.count <= 100 && id.range(of: #"\A[A-Za-z0-9][A-Za-z0-9_.-]*\z"#,
                                        options: .regularExpression) != nil
    }

    private static func encodedMP4Name(_ name: String) -> String? {
        guard name.utf8.count <= 240, name.lowercased().hasSuffix(".mp4"), name.count > 4,
              !name.contains("/"), !name.contains("\\"),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return name.addingPercentEncoding(withAllowedCharacters: unreserved)
    }

    private static func isDedicated(_ value: StringList?) -> Bool {
        guard let licenses = value?.values, !licenses.isEmpty else { return false }
        return licenses.allSatisfy {
            // The collection's FAQ specifically affirms the retired CC Public Domain Dedication.
            $0.range(of: #"\Ahttps?://creativecommons\.org/licenses/publicdomain/?\z"#,
                     options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    private static func isMediaURL(_ url: URL) -> Bool {
        guard httpsURL(url.absoluteString) != nil, url.port == nil || url.port == 443,
              let host = url.host?.lowercased(), url.pathExtension.lowercased() == "mp4" else { return false }
        return host == origin || host.hasSuffix("." + origin)
    }

    private final class Redirects: NSObject, URLSessionTaskDelegate {
        let media: Bool

        init(media: Bool) { self.media = media }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard media, let url = request.url, PublicMediaSource.isMediaURL(url) else {
                completionHandler(nil)
                return
            }
            // Keep the same bounded range request on first-party storage redirects.
            completionHandler(PublicMediaSource.probeRequest(url))
        }
    }

    private struct StringList: Decodable {
        let values: [String]

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let text = try? value.decode(String.self) {
                values = [text]
            } else {
                values = try value.decode([String].self)
            }
        }
    }

    private struct Restriction: Decodable {
        let active: Bool

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let flag = try? value.decode(Bool.self) { active = flag }
            else if let flag = try? value.decode(Int.self) { active = flag != 0 }
            else if let flag = try? value.decode(String.self) { active = !["false", "0"].contains(flag.lowercased()) }
            else { active = true }
        }
    }

    private struct SearchEnvelope: Decodable {
        struct Response: Decodable { let docs: [Row] }
        struct Row: Decodable {
            let identifier: String?
            let title: String?
            let mediatype: String?
            let licenseurl: StringList?
            let format: StringList?
            let date: String?
        }
        let response: Response?
        let error: String?
    }

    private struct MetadataEnvelope: Decodable {
        struct Item: Decodable {
            let identifier: String?
            let mediatype: String?
            let collection: StringList?
            let licenseurl: StringList?
            let accessRestricted: Restriction?

            enum CodingKeys: String, CodingKey {
                case identifier, mediatype, collection, licenseurl
                case accessRestricted = "access-restricted-item"
            }
        }

        struct File: Decodable {
            let name: String?
            let format: String?
            let height: String?
            let source: String?
            let isPrivate: Restriction?

            enum CodingKeys: String, CodingKey {
                case name, format, height, source
                case isPrivate = "private"
            }
        }

        let metadata: Item?
        let files: [File]?
        let error: String?
        let isDark: Restriction?

        enum CodingKeys: String, CodingKey {
            case metadata, files, error
            case isDark = "is_dark"
        }
    }
}
