import Foundation

/// Native CDN VideoHub player client ported from `online_mod.js` (`cdnvideohub`).
/// Uses `plapi.cdnvideohub.com/api/v1/player/sv/` with `aggr=imdb` or `aggr=kp`
/// and resolves `vkId` entries to direct HLS / MP4 streams.
struct CDNVideoHubPlayerSource {
    struct PlaylistItem: Decodable, Sendable {
        let cvhId: String?
        let vkId: String?
        let season: Int?
        let episode: Int?
        let voiceStudio: String?
        let voiceType: String?

        var voiceLabel: String {
            let studio = voiceStudio?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let type = voiceType?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !studio.isEmpty && !type.isEmpty && studio != type {
                return "\(studio) (\(type))"
            }
            return !studio.isEmpty ? studio : (!type.isEmpty ? type : "Озвучка")
        }
    }

    struct Playlist: Decodable, Sendable {
        let titleName: String?
        let isSerial: Bool?
        let items: [PlaylistItem]
    }

    struct VideoResponse: Decodable, Sendable {
        struct Sources: Decodable, Sendable {
            let hlsUrl: String?
            let mpeg2kUrl: String?
            let mpeg4kUrl: String?
            let mpegQhdUrl: String?
            let mpegFullHdUrl: String?
            let mpegHighUrl: String?
            let mpegMediumUrl: String?
            let mpegLowUrl: String?
        }

        let status: String?
        let sources: Sources?
    }

    let session: URLSession

    func playlist(imdbID: String? = nil, kinopoiskID: String? = nil) async throws -> Playlist? {
        let candidates: [(aggr: String, id: String)] = [
            kinopoiskID.flatMap { id in
                let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
                return !trimmed.isEmpty && trimmed.allSatisfy(\.isNumber) ? ("kp", trimmed) : nil
            },
            imdbID.flatMap { id in
                let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.range(of: #"^tt\d+$"#, options: .regularExpression) != nil ? ("imdb", trimmed) : nil
            }
        ].compactMap { $0 }

        for candidate in candidates {
            try Task.checkCancellation()
            guard await !OnlineSessionCache.shared.shouldSkip(host: "plapi.cdnvideohub.com"),
                  let url = playlistURL(aggr: candidate.aggr, id: candidate.id) else { continue }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
            request.httpShouldHandleCookies = false
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("https://plapi.cdnvideohub.com", forHTTPHeaderField: "Origin")
            request.setValue("https://plapi.cdnvideohub.com/", forHTTPHeaderField: "Referer")
            request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
            do {
                SourceDiscoveryLog.current?.attempt(candidate.aggr, candidate.id)
                let data = try await boundedHTTPSData(session: session, request: request, limit: 4 * 1024 * 1024)
                let decoded = try JSONDecoder().decode(Playlist.self, from: data)
                if decoded.items.isEmpty { SourceDiscoveryLog.current?.results(0) }
                if !decoded.items.isEmpty { return decoded }
            } catch {
                SourceDiscoveryLog.current?.failure(error)
                await OnlineSessionCache.shared.recordFailure(host: "plapi.cdnvideohub.com", error: error)
                continue
            }
        }
        return nil
    }

    func resolveStreams(for items: [PlaylistItem], maxVoices: Int = 8,
                        onLinks: @escaping @Sendable ([MediaLink]) -> Void = { _ in }) async -> [MediaLink] {
        let valid = items.filter { ($0.vkId ?? "").isEmpty == false }.prefix(maxVoices)
        guard !valid.isEmpty else { return [] }
        return await withTaskGroup(of: [MediaLink].self) { group in
            var queue = valid.makeIterator()
            func enqueue() {
                guard !Task.isCancelled, let entry = queue.next(), let vkId = entry.vkId else { return }
                group.addTask {
                    await fetchVideoLinks(vkID: vkId, voice: entry.voiceLabel)
                }
            }
            for _ in 0..<3 { enqueue() }
            var result: [MediaLink] = []
            for await links in group {
                result.append(contentsOf: links)
                if !links.isEmpty, !Task.isCancelled { onLinks(links) }
                enqueue()
            }
            return result
        }
    }

    private func fetchVideoLinks(vkID: String, voice: String) async -> [MediaLink] {
        guard let url = videoURL(vkID: vkID) else { return [] }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("https://plapi.cdnvideohub.com", forHTTPHeaderField: "Origin")
        request.setValue("https://plapi.cdnvideohub.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        let decoded: VideoResponse
        do {
            SourceDiscoveryLog.current?.attempt("rendition", "video")
            let data = try await boundedHTTPSData(session: session, request: request, limit: 512 * 1024)
            decoded = try JSONDecoder().decode(VideoResponse.self, from: data)
        } catch {
            SourceDiscoveryLog.current?.failure(error)
            return []
        }
        guard let sources = decoded.sources else { return [] }

        var links: [MediaLink] = []
        if let hls = sources.hlsUrl.flatMap(httpsURL) {
            links.append(MediaLink(title: "CDNVideoHub · \(voice) · HLS", url: hls.absoluteString,
                                   voice: voice, quality: "HLS", playbackContainer: .hls))
        }
        // Note from online_mod.js: mpeg2kUrl is 4K and mpeg4kUrl is 2K in CDNVideoHub responses.
        let mp4Candidates: [(String?, String)] = [
            (sources.mpeg2kUrl, "2160p"),
            (sources.mpeg4kUrl, "1440p"),
            (sources.mpegQhdUrl, "1440p"),
            (sources.mpegFullHdUrl, "1080p"),
            (sources.mpegHighUrl, "720p"),
            (sources.mpegMediumUrl, "480p"),
            (sources.mpegLowUrl, "360p")
        ]
        var seenURLs = Set(links.map(\.url))
        for (raw, label) in mp4Candidates {
            guard let url = raw.flatMap(httpsURL), seenURLs.insert(url.absoluteString).inserted else { continue }
            links.append(MediaLink(title: "CDNVideoHub · \(voice) · \(label)", url: url.absoluteString,
                                   voice: voice, quality: label, playbackContainer: .mp4))
        }
        return links
    }

    func playlistURL(aggr: String, id: String) -> URL? {
        var parts = URLComponents(string: "https://plapi.cdnvideohub.com/api/v1/player/sv/playlist")!
        parts.queryItems = [
            .init(name: "pub", value: "12"),
            .init(name: "aggr", value: aggr),
            .init(name: "id", value: id)
        ]
        return parts.url
    }

    func videoURL(vkID: String) -> URL? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard !vkID.isEmpty, vkID.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return URL(string: "https://plapi.cdnvideohub.com/api/v1/player/sv/video/\(vkID)")
    }
}
