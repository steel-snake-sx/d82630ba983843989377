import Foundation

enum OfflineSubtitles {
    static let maximumTrackCount = 12
    static let maximumTrackBytes = 1024 * 1024
    private static let concurrentTracks = 2

    enum Format: String, Codable, Hashable, Sendable {
        case srt, ass, vtt
    }

    struct Track: Codable, Hashable, Sendable {
        let label: String
        let slot: Int
        let format: Format

        var filename: String { "subtitle-\(slot).\(format.rawValue)" }
    }

    struct Request: Sendable {
        let label: String
        let slot: Int
        let request: URLRequest
    }

    struct FetchedTrack: Sendable {
        let track: Track
        let data: Data
    }

    private enum FetchResult: Sendable {
        case track(FetchedTrack?)
        case deadline
    }

    static func requests(for subtitles: [ExternalSubtitle], makeRequest: (URL) -> URLRequest) -> [Request] {
        var requests: [Request] = []
        var seen = Set<URL>()
        for subtitle in subtitles {
            let label = subtitle.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty, let url = httpsURL(subtitle.url),
                  var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { continue }
            components.fragment = nil
            guard let resource = components.url, seen.insert(resource).inserted else { continue }
            requests.append(Request(label: String(label.prefix(80)), slot: requests.count, request: makeRequest(resource)))
            if requests.count == maximumTrackCount { break }
        }
        return requests
    }

    static func fetch(_ requests: [Request], session: URLSession, sourceName: String) async -> [FetchedTrack] {
        guard !requests.isEmpty else { return [] }
        let fetch: @Sendable (Request) async -> FetchResult = { request in
            .track(try? await fetchTrack(request, session: session, sourceName: sourceName))
        }
        return await withTaskGroup(of: FetchResult.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                try? await Task.sleep(for: .seconds(10))
                return .deadline
            }
            for request in requests.prefix(concurrentTracks) {
                group.addTask { await fetch(request) }
            }
            var pending = requests.dropFirst(concurrentTracks).makeIterator()
            var remaining = requests.count
            var fetched: [FetchedTrack] = []
            while remaining > 0, let result = await group.next(),
                  case .track(let track) = result, !Task.isCancelled {
                remaining -= 1
                if let track { fetched.append(track) }
                if let next = pending.next() { group.addTask { await fetch(next) } }
            }
            return fetched.sorted { $0.track.slot < $1.track.slot }
        }
    }

    private static func fetchTrack(_ candidate: Request, session: URLSession, sourceName: String) async throws -> FetchedTrack {
        try Task.checkCancellation()
        let request = candidate.request
        let data: Data
        if session === NetworkManager.sourceSession, let url = request.url {
            data = try await RoutedNetworkCore.shared.fetchRouted(for: url, sourceHint: sourceName) { route in
                try await fetchData(request, session: route)
            }
        } else {
            data = try await fetchData(request, session: session)
        }
        try Task.checkCancellation()
        _ = try ExternalSubtitleTimeline(data: data)
        let header = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
            .prefix { !$0.isNewline }
        let format: Format
        if header == "[Script Info]" {
            format = .ass
        } else if header == "WEBVTT" || header.hasPrefix("WEBVTT ") || header.hasPrefix("WEBVTT\t") {
            format = .vtt
        } else {
            format = .srt
        }
        return FetchedTrack(track: Track(label: candidate.label, slot: candidate.slot, format: format), data: data)
    }

    private static func fetchData(_ request: URLRequest, session: URLSession) async throws -> Data {
        guard let url = request.url, httpsURL(url.absoluteString) != nil else { throw MediaLocationError.invalidURL }
        let (bytes, response) = try await session.bytes(for: request, delegate: SecureRedirect())
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, let final = http.url,
              httpsURL(final.absoluteString) != nil else { throw MediaLocationError.invalidURL }
        guard http.statusCode == 200 else { throw MediaLocationError.http(http.statusCode) }
        guard http.expectedContentLength <= Int64(maximumTrackBytes) else { throw MediaLocationError.invalidCatalog }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumTrackBytes else { throw MediaLocationError.invalidCatalog }
            data.append(byte)
        }
        return data
    }

    private final class SecureRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard let url = request.url, httpsURL(url.absoluteString) != nil else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    static func save(_ fetched: [FetchedTrack], item: DownloadItem, in root: URL) -> [Track] {
        guard !fetched.isEmpty, let folder = directory(for: item, in: root, create: true) else { return [] }
        return fetched.compactMap { subtitle in
            let file = folder.appendingPathComponent(subtitle.track.filename)
            let existing = try? FileManager.default.attributesOfItem(atPath: file.path)
            guard existing?[.type] as? FileAttributeType != .typeSymbolicLink else { return nil }
            do {
                try subtitle.data.write(to: file, options: .atomic)
                return subtitle.track
            } catch {
                return nil
            }
        }
    }

    static func playbackTracks(for item: DownloadItem, in root: URL) -> [ExternalSubtitle] {
        guard item.status == .completed, let tracks = item.savedSubtitleTracks, !tracks.isEmpty,
              let folder = directory(for: item, in: root) else { return [] }
        var seen = Set<Int>()
        return tracks.prefix(maximumTrackCount).compactMap { track in
            guard (0..<maximumTrackCount).contains(track.slot) else { return nil }
            let file = folder.appendingPathComponent(track.filename)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? NSNumber,
                  (1...maximumTrackBytes).contains(size.intValue),
                  seen.insert(track.slot).inserted else { return nil }
            return ExternalSubtitle(label: track.label, url: file.absoluteString)
        }
    }

    private static func directory(for item: DownloadItem, in root: URL, create: Bool = false) -> URL? {
        let mediaFolder = item.storageMediaDirectoryName
        guard root.isFileURL, !["", ".", ".."].contains(mediaFolder) else { return nil }
        let fm = FileManager.default
        func isDirectory(_ url: URL) -> Bool {
            let attributes = try? fm.attributesOfItem(atPath: url.path)
            return attributes?[.type] as? FileAttributeType == .typeDirectory
        }
        guard isDirectory(root) else { return nil }
        let media = root.resolvingSymlinksInPath().appendingPathComponent(mediaFolder, isDirectory: true)
        guard isDirectory(media) else { return nil }
        let folder = media.appendingPathComponent(item.id.uuidString, isDirectory: true)
        if !isDirectory(folder), create {
            try? fm.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        return isDirectory(folder) ? folder : nil
    }
}
