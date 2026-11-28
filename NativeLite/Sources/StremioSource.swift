import Foundation
import Security

struct StremioReference: Codable, Equatable, Sendable {
    let type: String
    let itemID: String
    var scope: String?

    var isGlobal: Bool { scope == nil && CatalogIdentity.imdbID(itemID) }

    func allowedEndpoints(_ configured: [StremioEndpoint]) -> [StremioEndpoint] {
        if let scope { return configured.filter { $0.identity == scope } }
        // Old custom references predate scoping. If their origin is no
        // longer unambiguous, require reopening the current catalog card.
        return isGlobal || configured.count == 1 ? configured : []
    }

    var catalogID: String {
        if let scope { return "stremio:\(scope):\(type):\(itemID)" }
        return "stremio:\(type):\(itemID)"
    }
}

struct StremioEndpoint: Equatable, Sendable {
    static let openSubtitlesURL = "https://opensubtitles.stremio.homes/en%7Cru/ai-translated=false%7Cfrom=all/manifest.json"
    let manifest: URL
    var identity: String { PlaybackVariantPreference.digest(manifest.absoluteString) }

    init(_ input: String) throws {
        let normalized = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = normalized.hasPrefix("stremio://")
            ? "https://" + String(normalized.dropFirst("stremio://".count)) : normalized
        guard let url = httpsURL(address), url.lastPathComponent == "manifest.json", url.fragment == nil else {
            throw MediaLocationError.invalidCatalog
        }
        manifest = url
    }

    func url(resource: String, type: String, id: String, search: String = "", genre: String? = nil,
             subtitleFile: StremioSubtitleFile? = nil, subtitleFilename: String? = nil) throws -> URL {
        guard ["catalog", "meta", "stream", "subtitles"].contains(resource),
              ["movie", "series"].contains(type), !id.isEmpty, id.utf8.count <= 256,
              id != ".", id != "..", !id.contains("/"), !id.contains("\\"),
              genre == nil || (resource == "catalog" && search.isEmpty && genre?.isEmpty == false),
              (subtitleFile == nil && subtitleFilename == nil) || resource == "subtitles",
              resource != "subtitles" || (search.isEmpty && genre == nil),
              var parts = URLComponents(url: manifest, resolvingAgainstBaseURL: false) else {
            throw MediaLocationError.invalidCatalog
        }
        // Keep the addon's configuration prefix and query private, and encode
        // IDs/search as path data rather than letting them modify the endpoint.
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let identifier = id.addingPercentEncoding(withAllowedCharacters: unreserved),
              let term = String(search.prefix(120)).addingPercentEncoding(withAllowedCharacters: unreserved),
              let separator = parts.percentEncodedPath.lastIndex(of: "/") else {
            throw MediaLocationError.invalidCatalog
        }
        let prefix = String(parts.percentEncodedPath[...separator])
        let extra: String
        if resource == "subtitles" {
            var fields: [String] = []
            if let subtitleFile {
                fields.append("videoHash=\(subtitleFile.hash)")
                if let size = subtitleFile.bytes { fields.append("videoSize=\(size)") }
            }
            if let name = Self.releaseName(subtitleFilename)?.addingPercentEncoding(withAllowedCharacters: unreserved) {
                fields.append("filename=\(name)")
            }
            extra = fields.isEmpty ? "" : "/" + fields.joined(separator: "&")
        } else if let genre {
            guard genre.utf8.count <= 120, let value = genre.addingPercentEncoding(withAllowedCharacters: unreserved) else {
                throw MediaLocationError.invalidCatalog
            }
            extra = "/genre=\(value)"
        } else {
            extra = search.isEmpty ? "" : "/search=\(term)"
        }
        parts.percentEncodedPath = "\(prefix)\(resource)/\(type)/\(identifier)\(extra).json"
        guard let url = parts.url else { throw MediaLocationError.invalidCatalog }
        return url
    }

    static func releaseName(_ name: String?) -> String? {
        guard let name = CatalogIdentity.nonblank(name), name.utf8.count <= 240,
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              !name.contains("/"), !name.contains("\\"), !name.contains("?") else { return nil }
        return name
    }
}

struct StremioManifest: Decodable {
    struct Catalog: Decodable {
        struct Extra: Decodable {
            let name: String
            let isRequired: Bool?
            let options: [String]?
        }
        let type: String
        let id: String
        let extra: [Extra]?
        let extraSupported: [String]?
        let extraRequired: [String]?

        func supports(query: String) -> Bool {
            guard ["movie", "series"].contains(type) else { return false }
            let extras = Set(extra?.map(\.name) ?? []).union(extraSupported ?? [])
            let required = Set(extra?.filter { $0.isRequired == true }.map(\.name) ?? []).union(extraRequired ?? [])
            return query.isEmpty ? required.isEmpty : extras.contains("search") && required.isSubset(of: ["search"])
        }

        func supports(genre: String) -> Bool {
            guard ["movie", "series"].contains(type),
                  extra?.contains(where: { $0.name == "genre" && $0.options?.contains(genre) == true }) == true else { return false }
            let required = Set(extra?.filter { $0.isRequired == true }.map(\.name) ?? []).union(extraRequired ?? [])
            return required.isSubset(of: ["genre"])
        }
    }

    enum Resource: Decodable {
        struct Rules: Decodable {
            let name: String
            let types: [String]?
            let idPrefixes: [String]?
        }
        case name(String)
        case rules(Rules)

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let name = try? container.decode(String.self) { self = .name(name) }
            else { self = .rules(try container.decode(Rules.self)) }
        }
    }

    let id: String
    let name: String
    let resources: [Resource]
    let types: [String]?
    let idPrefixes: [String]?
    let catalogs: [Catalog]?

    var hasStreams: Bool {
        resources.contains {
            switch $0 {
            case .name(let name): name == "stream"
            case .rules(let rules): rules.name == "stream"
            }
        }
    }

    func provides(_ resource: String, item: StremioReference) -> Bool {
        resources.contains { entry in
            let declared: String
            let mediaTypes: [String]?
            let prefixes: [String]?
            switch entry {
            case .name(let name): (declared, mediaTypes, prefixes) = (name, types, idPrefixes)
            case .rules(let rules): (declared, mediaTypes, prefixes) = (rules.name, rules.types ?? types, rules.idPrefixes ?? idPrefixes)
            }
            return resource == declared && (mediaTypes?.contains(item.type) ?? true)
                && (prefixes?.contains(where: { item.itemID.hasPrefix($0) }) ?? true)
        }
    }

    func providesExplicitPrefix(_ prefix: String, type: String) -> Bool {
        resources.contains { entry in
            switch entry {
            case .name(let name):
                return name == "stream" && (types?.contains(type) ?? true) &&
                    (idPrefixes?.contains { $0 == prefix || $0 == "\(prefix):" } ?? false)
            case .rules(let rules):
                return rules.name == "stream" && ((rules.types ?? types)?.contains(type) ?? true) &&
                    ((rules.idPrefixes ?? idPrefixes)?.contains { $0 == prefix || $0 == "\(prefix):" } ?? false)
            }
        }
    }
}

struct StremioVideo: Decodable, Hashable {
    let id: String
    let title: String?
    let season: Int?
    let episode: Int?
}

struct StremioMetadata: Decodable {
    let id: String
    let type: String?
    let name: String?
    let description: String?
    let poster: String?
    let releaseInfo: DisplayScalar?
    let imdbRating: DisplayScalar?
    let videos: [StremioVideo]?
    let trailers: [Trailer]?

    struct Trailer: Decodable {
        let source: String?
        let type: String?
    }

    // The public protocol uses strings, but some add-ons emit a JSON number.
    struct DisplayScalar: Decodable {
        let value: String?

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self) {
                value = text
            } else if let integer = try? container.decode(Int.self) {
                value = String(integer)
            } else if let number = try? container.decode(Double.self) {
                value = String(number)
            } else {
                value = nil
            }
        }
    }

    var trailerURL: String? {
        trailers?.compactMap { trailer -> String? in
            guard let value = trailer.source else { return nil }
            if let url = httpsURL(value) { return url.absoluteString }
            guard trailer.type?.lowercased() == "trailer" || trailer.type?.lowercased() == "youtube",
                  value.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil else { return nil }
            return "https://www.youtube.com/watch?v=\(value)"
        }.first
    }
}

struct StremioSource {
    let session: URLSession
    let endpoint: StremioEndpoint

    func manifest() async throws -> StremioManifest {
        try await decode(StremioManifest.self, at: endpoint.manifest)
    }

    func catalog(_ entry: StremioManifest.Catalog, query: String, genre: String? = nil) async throws -> [LibraryItem] {
        struct Response: Decodable { let metas: [StremioMetadata] }
        let url = try endpoint.url(resource: "catalog", type: entry.type, id: entry.id, search: query, genre: genre)
        let items = try await decode(Response.self, at: url).metas
        return items.compactMap { meta in
            guard meta.type == nil || meta.type == entry.type, !meta.id.isEmpty,
                  let title = meta.name, !title.isEmpty else { return nil }
            let reference = StremioReference(type: entry.type, itemID: meta.id,
                                             scope: CatalogIdentity.imdbID(meta.id) ? nil : endpoint.identity)
            return LibraryItem(id: reference.catalogID, title: title,
                                overview: MetadataTextCleaner.clean(meta.description), poster: meta.poster.flatMap { httpsURL($0)?.absoluteString },
                                trailer: meta.trailerURL, stremio: reference,
                               kind: entry.type == "movie" ? .movie : .series,
                               year: meta.releaseInfo?.value.flatMap { Int($0.prefix(4)) },
                               rating: meta.imdbRating?.value.flatMap { Double($0) })
        }
    }

    func metadata(_ item: StremioReference) async throws -> StremioMetadata {
        struct Response: Decodable { let meta: StremioMetadata }
        let url = try endpoint.url(resource: "meta", type: item.type, id: item.itemID)
        let result = try await decode(Response.self, at: url).meta
        guard result.id == item.itemID, result.type == nil || result.type == item.type else {
            throw MediaLocationError.invalidCatalog
        }
        return result
    }

    func streams(_ item: StremioReference, videoID: String?) async throws -> [MediaLink] {
        // A series card is not a playable movie. Use the addon's actual video ID.
        guard item.type != "series" || videoID != nil else { return [] }
        let url = try endpoint.url(resource: "stream", type: item.type, id: videoID ?? item.itemID)
        return try Self.decodeStreams(await boundedHTTPSData(session: session, url: url))
    }

    static func decodeStreams(_ data: Data) throws -> [MediaLink] {
        struct Response: Decodable {
            let streams: [MediaLink]
            enum CodingKeys: CodingKey { case streams }

            init(from decoder: Decoder) throws {
                let response = try decoder.container(keyedBy: CodingKeys.self)
                var rows = try response.nestedUnkeyedContainer(forKey: .streams)
                var links: [MediaLink] = []
                var malformed = 0
                var unsupported = 0
                while !rows.isAtEnd, rows.currentIndex < 150 {
                    // A malformed or unsupported row must not hide other playable streams.
                    let row = try rows.superDecoder()
                    guard let stream = try? Stream(from: row) else { malformed += 1; continue }
                    guard let link = stream.link else { unsupported += 1; continue }
                    links.append(link)
                }
                if let trace = SourceDiscoveryLog.current {
                    trace.results(rows.count ?? rows.currentIndex)
                    trace.filter(unsupported, reason: "unsupported-stream-or-headers")
                    trace.filter(max(0, (rows.count ?? rows.currentIndex) - rows.currentIndex), reason: "response-limit")
                    if malformed > 0 {
                        trace.filter(malformed, reason: "malformed-stream-row")
                        if links.isEmpty && unsupported == 0 {
                            trace.failure(MediaLocationError.invalidCatalog)
                        }
                    }
                }
                streams = links
            }
        }
        return try JSONDecoder().decode(Response.self, from: data).streams
    }

    private struct Stream: Decodable {
        enum Keys: CodingKey { case name, title, description, url, infoHash, fileIdx, sources, subtitles, behaviorHints }
        enum HintKeys: CodingKey { case proxyHeaders, bingeGroup, videoHash, videoSize, filename }
        enum SubtitleKeys: CodingKey { case url, lang, label }
        let link: MediaLink?

        init(from decoder: Decoder) throws {
            let row = try decoder.container(keyedBy: Keys.self)
            let name = try? row.decode(String.self, forKey: .name)
            let description = (try? row.decode(String.self, forKey: .description))
                ?? (try? row.decode(String.self, forKey: .title))
            let title = [name, description].compactMap { $0 }.filter { !$0.isEmpty }
                .joined(separator: " · ")
            let label = title.isEmpty ? "Источник Stremio" : String(title.prefix(240))
            let quality = StreamQuality.declared(in: title)

            let index = try? row.decode(Int32.self, forKey: .fileIdx)
            let validIndex: Bool
            if let index {
                validIndex = index >= 0
            } else {
                validIndex = !row.contains(.fileIdx) || (try? row.decodeNil(forKey: .fileIdx)) == true
            }
            let fileIndex = index.map(Int.init)
            let needsHeaders: Bool
            let continuityID: String?
            let subtitleFile: StremioSubtitleFile?
            let subtitleReleaseName: String?
            if let hints = try? row.nestedContainer(keyedBy: HintKeys.self, forKey: .behaviorHints) {
                needsHeaders = hints.contains(.proxyHeaders) && (try? hints.decodeNil(forKey: .proxyHeaders)) != true
                continuityID = (try? hints.decode(String.self, forKey: .bingeGroup)).flatMap {
                    $0.utf8.count <= 256 ? PlaybackVariantPreference.nonempty($0) : nil
                }
                subtitleFile = StremioSubtitleFile(hash: try? hints.decode(String.self, forKey: .videoHash),
                                                     bytes: try? hints.decode(Int64.self, forKey: .videoSize))
                subtitleReleaseName = StremioEndpoint.releaseName(try? hints.decode(String.self, forKey: .filename))
            } else {
                needsHeaders = row.contains(.behaviorHints) && (try? row.decodeNil(forKey: .behaviorHints)) != true
                continuityID = nil
                subtitleFile = nil
                subtitleReleaseName = nil
            }
            let subtitles = Self.subtitles(in: row)

            if let url = try? row.decode(String.self, forKey: .url), let location = try? PlaybackLocation(url) {
                switch location {
                case .stream(let direct) where !needsHeaders:
                    link = MediaLink(title: label, url: direct.absoluteString, quality: quality,
                                      externalSubtitles: subtitles, continuityID: continuityID, subtitleFile: subtitleFile,
                                      subtitleReleaseName: subtitleReleaseName)
                    return
                case .torrent(let torrent) where validIndex && (!needsHeaders || torrent.scheme?.lowercased() == "magnet"):
                    link = MediaLink(title: label, url: torrent.absoluteString, quality: quality,
                                     torrentFileIndex: fileIndex, externalSubtitles: subtitles,
                                     subtitleFile: fileIndex == nil ? nil : subtitleFile,
                                     subtitleReleaseName: fileIndex == nil ? nil : subtitleReleaseName)
                    return
                default: break
                }
            }
            guard validIndex, let hash = try? row.decode(String.self, forKey: .infoHash),
                  hash.utf8.count == 40, hash.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
                link = nil
                return
            }
            var sources: [String] = []
            if var values = try? row.nestedUnkeyedContainer(forKey: .sources) {
                while !values.isAtEnd, values.currentIndex < 64 {
                    let value = try values.superDecoder().singleValueContainer()
                    if let source = try? value.decode(String.self) { sources.append(source) }
                }
            }
            link = MediaLink(title: label, url: Self.magnet(hash: hash, sources: sources),
                             quality: quality, torrentFileIndex: fileIndex, externalSubtitles: subtitles,
                             subtitleFile: fileIndex == nil ? nil : subtitleFile,
                             subtitleReleaseName: fileIndex == nil ? nil : subtitleReleaseName)
        }

        private static func subtitles(in row: KeyedDecodingContainer<Keys>) -> [ExternalSubtitle]? {
            guard var tracks = try? row.nestedUnkeyedContainer(forKey: .subtitles) else { return nil }
            var result: [ExternalSubtitle] = []
            var seen = Set<String>()
            while !tracks.isAtEnd, tracks.currentIndex < 32, result.count < 16 {
                guard let next = try? tracks.superDecoder() else { break }
                guard let track = try? next.container(keyedBy: SubtitleKeys.self),
                      let raw = try? track.decode(String.self, forKey: .url), raw.utf8.count <= 8192,
                      let url = httpsURL(raw)?.absoluteString, seen.insert(url).inserted else { continue }
                let label = [SubtitleKeys.label, .lang].lazy.compactMap { key -> String? in
                    let value = (try? track.decode(String.self, forKey: key))?.trimmingCharacters(in: .whitespacesAndNewlines)
                    return value.flatMap { $0.isEmpty ? nil : String($0.prefix(80)) }
                }.first ?? "Субтитры"
                result.append(ExternalSubtitle(label: label, url: url,
                                               language: ExternalSubtitleLanguage(providerCode: try? track.decode(String.self, forKey: .lang))))
            }
            return result.isEmpty ? nil : result
        }

        private static func magnet(hash: String, sources: [String]) -> String {
            var result = "magnet:?xt=urn:btih:\(hash.lowercased())"
            let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
            var seen = Set<String>()
            for source in sources where source.hasPrefix("tracker:") {
                let address = String(source.dropFirst("tracker:".count))
                // `dht:<hash>` is not a bootstrap endpoint. libtorrent uses
                // its own DHT; this build has UDP and HTTP tracker support.
                guard address.utf8.count <= 1024, !address.contains("\\"),
                      address.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
                      var tracker = URLComponents(string: address),
                      let scheme = tracker.scheme?.lowercased(), ["udp", "http"].contains(scheme),
                      tracker.host?.isEmpty == false, tracker.user == nil, tracker.password == nil, tracker.fragment == nil,
                      tracker.port.map({ (1...65535).contains($0) }) ?? (scheme == "http") else { continue }
                tracker.scheme = scheme
                guard let value = tracker.url?.absoluteString, !seen.contains(value),
                      let encoded = value.addingPercentEncoding(withAllowedCharacters: unreserved),
                      result.utf8.count + 4 + encoded.utf8.count <= 8192 else { continue }
                seen.insert(value)
                result += "&tr=\(encoded)"
                if seen.count == 16 { break }
            }
            return result
        }
    }

    func searchSubtitles(manifest: StremioManifest, video: StremioReference, file: StremioSubtitleFile?, releaseName: String?,
                         language: ExternalSubtitleLanguage) async throws -> [SubtitleSearchResult] {
        guard manifest.provides("subtitles", item: video) else { return [] }
        let url = try endpoint.url(resource: "subtitles", type: video.type, id: video.itemID,
                                   subtitleFile: file, subtitleFilename: releaseName)
        return Self.subtitleResults(try await decode(SubtitleResponse.self, at: url), video: video, file: file,
                                    releaseName: releaseName, language: language,
                                    provider: SubtitleSearchResult.safeLabel(manifest.name) ?? endpoint.manifest.host ?? "Stremio",
                                    providerID: manifest.id)
    }

    private struct SubtitleResponse: Decodable {
        struct Entry: Decodable {
            let url: String
            let lang: String?
            let lang_code: String?
            let moviehash: String?
            let id: String?
            let sub_id: Int?
            let label: String?
            let title: String?
            let movieReleaseName: String?
            let subtitleFileName: String?
            let from_trusted: Bool?
            let ai_translated: Bool?
            let season: Int?
            let episode: Int?
        }
        let subtitles: [CatalogClassification.Field<Entry>]
    }

    static func decodeMatchingSubtitles(_ data: Data, file: StremioSubtitleFile,
                                       language: ExternalSubtitleLanguage) throws -> [ExternalSubtitle] {
        let exact = try decodeSubtitleResults(data, video: .init(type: "movie", itemID: ""), file: file, language: language)
            .filter { $0.match == .fileHash }
        var seen = Set<String>()
        return exact.compactMap { result in
            guard seen.insert(result.url).inserted else { return nil }
            return .init(label: "\(result.language.title) · OpenSubtitles", url: result.url, language: result.language)
        }
    }

    static func decodeSubtitleResults(_ data: Data, video: StremioReference, file: StremioSubtitleFile?,
                                      language: ExternalSubtitleLanguage, releaseName: String? = nil) throws -> [SubtitleSearchResult] {
        subtitleResults(try JSONDecoder().decode(SubtitleResponse.self, from: data), video: video, file: file,
                        releaseName: releaseName, language: language, provider: "OpenSubtitles", providerID: "opensubtitles")
    }

    private static let numberedSubtitle = try! NSRegularExpression(
        pattern: #"(?i)(?<![\p{L}\p{N}])S(\d{1,3})[ ._-]*E(\d{1,4})(?!\d)|(?<![\p{L}\p{N}])(\d{1,3})x(\d{1,4})(?![\p{L}\p{N}])"#
    )
    private static let animeSubtitle = try! NSRegularExpression(
        pattern: #"^(\d{1,4})(?:\.(?:srt|ass|ssa|vtt|mkv|mp4))?$|\s[-–—]\s(\d{1,4})(?=$|\s|\.(?:srt|ass|ssa|vtt|mkv|mp4)$)"#,
        options: .caseInsensitive
    )

    private static func conflictingSubtitleNumber(_ entry: SubtitleResponse.Entry, episode: Int, season: Int?) -> Bool {
        let names = [entry.subtitleFileName, entry.movieReleaseName, entry.title].compactMap { $0 }
        for name in names {
            let text = String(name.prefix(240))
            let range = NSRange(text.startIndex..., in: text)
            if let match = numberedSubtitle.firstMatch(in: text, range: range) {
                let numbers = (1..<match.numberOfRanges).compactMap { index in
                    Range(match.range(at: index), in: text).flatMap { Int(text[$0]) }
                }
                if numbers.count == 2 {
                    if let season, numbers[0] != season || numbers[1] != episode { return true }
                    if season == nil, numbers[0] == 1, numbers[1] != episode { return true }
                }
            } else if season == nil || season == 1,
                      let match = animeSubtitle.firstMatch(in: text, range: range),
                      let digits = Range(match.range(at: 1), in: text) ?? Range(match.range(at: 2), in: text),
                      let number = Int(text[digits]), !(1900...2099).contains(number),
                      number != episode {
                return true
            }
        }
        return false
    }

    private static func subtitleResults(_ response: SubtitleResponse, video: StremioReference, file: StremioSubtitleFile?,
                                        releaseName: String?, language: ExternalSubtitleLanguage,
                                        provider: String, providerID: String) -> [SubtitleSearchResult] {
        let coordinates = video.itemID.split(separator: ":")
        let imdbSeries = video.type == "series" && coordinates.count == 3 && coordinates[0].hasPrefix("tt")
        let kitsuSeries = video.type == "series" && coordinates.count == 3 && coordinates[0] == "kitsu"
        let season = imdbSeries ? Int(coordinates[1]) : nil
        let episode = imdbSeries || kitsuSeries ? Int(coordinates[2]) : nil
        let releaseKey = releaseName.map { CatalogTitleSearch.tokens(($0 as NSString).deletingPathExtension) }
        return response.subtitles.prefix(400).compactMap { row in
            guard let entry = row.value, entry.ai_translated != true,
                   season == nil || entry.season == nil || entry.season == season,
                   episode == nil || entry.episode == nil || entry.episode == episode,
                   let lang = ExternalSubtitleLanguage(providerCode: entry.lang_code) ?? ExternalSubtitleLanguage(providerCode: entry.lang),
                   language == .any || language == lang,
                   entry.url.utf8.count <= 8192, let url = httpsURL(entry.url)?.absoluteString else { return nil }
            let release = SubtitleSearchResult.safeLabel(entry.movieReleaseName ?? entry.title ?? entry.subtitleFileName ?? entry.label)
            let matchingName = releaseKey.map { key in
                !key.isEmpty && [entry.subtitleFileName, entry.movieReleaseName, entry.title].compactMap { $0 }.contains {
                    CatalogTitleSearch.tokens($0) == key || CatalogTitleSearch.tokens(($0 as NSString).deletingPathExtension) == key
                }
            } ?? false
            let matchesHash = file.map { entry.moviehash?.lowercased() == $0.hash } ?? false
            if let episode, !matchesHash, conflictingSubtitleNumber(entry, episode: episode, season: season) {
                return nil
            }
            let identifier = entry.sub_id.map(String.init) ?? entry.id ?? url
            return .init(id: "\(providerID):\(lang.rawValue):\(identifier)", url: url, language: lang,
                         provider: provider, release: release, match: matchesHash ? .fileHash : .identifier,
                         matchingReleaseName: matchingName, trusted: entry.from_trusted == true)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, at url: URL) async throws -> T {
        if let host = url.host, await OnlineSessionCache.shared.shouldSkip(host: host) {
            throw URLError(.timedOut)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 7)
        request.httpShouldHandleCookies = false
        do {
            let data = try await boundedHTTPSData(session: session, request: request)
            return try JSONDecoder().decode(type, from: data)
        } catch {
            if let host = url.host {
                await OnlineSessionCache.shared.recordFailure(host: host, error: error)
            }
            throw error
        }
    }
}

/// No account is needed for the default film and series cards. Home uses
/// advertised genre shelves, not the unfiltered endpoint that returned 403.
enum CinemetaCatalog {
    static let endpoint = try! StremioEndpoint("https://v3-cinemeta.strem.io/manifest.json")

    static func load(_ query: String, session: URLSession) async throws -> [LibraryItem] {
        let source = StremioSource(session: session, endpoint: endpoint)
        let manifest = try await source.manifest()
        let catalogs = manifest.catalogs ?? []
        let movieGenre = query.isEmpty ? "Action" : nil
        let seriesGenre = query.isEmpty ? "Drama" : nil
        let movie = shelf(in: catalogs, type: "movie", query: query, genre: movieGenre)
        let series = shelf(in: catalogs, type: "series", query: query, genre: seriesGenre)
        async let movies = loadShelf(movie, from: source, query: query, genre: movieGenre)
        async let shows = loadShelf(series, from: source, query: query, genre: seriesGenre)
        let (movieCards, seriesCards) = await (movies, shows)
        try Task.checkCancellation()
        guard movieCards != nil || seriesCards != nil else { throw MediaLocationError.invalidCatalog }
        let films = Array((movieCards ?? []).prefix(24))
        let tv = Array((seriesCards ?? []).prefix(24))
        var cards: [LibraryItem] = []
        for index in 0..<max(films.count, tv.count) {
            if films.indices.contains(index) { cards.append(films[index]) }
            if tv.indices.contains(index) { cards.append(tv[index]) }
        }
        return cards
    }

    private static func shelf(in catalogs: [StremioManifest.Catalog], type: String,
                              query: String, genre: String?) -> StremioManifest.Catalog? {
        catalogs.first { catalog in
            guard catalog.type == type, catalog.id == "top" else { return false }
            if let genre { return catalog.supports(genre: genre) }
            return catalog.supports(query: query)
        }
    }

    private static func loadShelf(_ catalog: StremioManifest.Catalog?,
                                  from source: StremioSource, query: String, genre: String?) async -> [LibraryItem]? {
        guard let catalog else { return nil }
        return try? await source.catalog(catalog, query: query, genre: genre)
    }
}

/// Configured manifest URLs can contain private keys in their path or query.
enum AddonSettings {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.steelsnake.ilampa.lite.sources",
         kSecAttrAccount as String: account]
    }

    static func load(_ account: String = "stremio-manifests-v1") -> [String] {
        var lookup = query(account)
        lookup[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return [] }
        return (try? JSONDecoder().decode([String].self, from: data)) ?? []
    }

    static func save(_ urls: [String], account: String = "stremio-manifests-v1") -> Bool {
        let query = query(account)
        guard let data = try? JSONEncoder().encode(urls) else { return false }
        let fields: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, fields as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}
