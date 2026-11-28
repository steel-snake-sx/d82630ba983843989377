import Foundation

struct ExternalSubtitleSearch {
    enum Update: Sendable {
        case tracks([SubtitleSearchResult])
        case failed
    }

    let session: URLSession
    let endpoints: [StremioEndpoint]
    let directVideo: StremioReference?
    let metadata: PlaybackMetadataLookup?
    let language: ExternalSubtitleLanguage
    let releaseName: String?
    let duration: Double
    let suppliedHash: StremioSubtitleFile?

    func updates(probe: (() async -> StremioSubtitleFile?)?) -> AsyncStream<Update> {
        AsyncStream { output in
            let work = Task(priority: .utility) {
                let hash = probe.map { probe in Task { await probe() } }
                defer { hash?.cancel(); output.finish() }
                await withTaskCancellationHandler {
                    await collect(hash: hash, output: output)
                } onCancel: {
                    hash?.cancel()
                }
            }
            output.onTermination = { _ in work.cancel() }
        }
    }

    private func collect(hash: Task<StremioSubtitleFile?, Never>?, output: AsyncStream<Update>.Continuation) async {
        await withTaskGroup(of: Void.self) { group in
            if language != .english, let metadata {
                group.addTask {
                    let plan = await metadata.load(session: session)
                    guard !Task.isCancelled, let release = plan.release else { return }
                    do {
                        let tracks = try await Anime365SubtitleSource(session: session)
                            .search(release: release, anilistID: plan.anilistID, videoDuration: duration)
                        output.yield(.tracks(tracks))
                    } catch {
                        if !Task.isCancelled { output.yield(.failed) }
                    }
                }
            }
            for endpoint in endpoints {
                group.addTask {
                    let addon = StremioSource(session: session, endpoint: endpoint)
                    do {
                        let videos: [StremioReference]
                        if let directVideo { videos = [directVideo] }
                        else { videos = await metadata?.load(session: session).subtitleVideos ?? [] }
                        guard !Task.isCancelled, !videos.isEmpty else { return }
                        let manifest = try await addon.manifest()
                        await withTaskGroup(of: Void.self) { requests in
                            for video in videos where manifest.provides("subtitles", item: video) {
                                requests.addTask {
                                    await search(addon, manifest, video, file: nil, output: output)
                                }
                                if suppliedHash != nil || hash != nil {
                                    requests.addTask {
                                        let file: StremioSubtitleFile?
                                        if let suppliedHash { file = suppliedHash }
                                        else { file = await hash?.value }
                                        guard let file else { return }
                                        await search(addon, manifest, video, file: file, exactOnly: true, output: output)
                                    }
                                }
                            }
                        }
                    } catch {
                        if !Task.isCancelled { output.yield(.failed) }
                    }
                }
            }
        }
    }

    private func search(_ addon: StremioSource, _ manifest: StremioManifest, _ video: StremioReference,
                        file: StremioSubtitleFile?, exactOnly: Bool = false,
                        output: AsyncStream<Update>.Continuation) async {
        guard !Task.isCancelled else { return }
        do {
            let tracks = try await addon.searchSubtitles(manifest: manifest, video: video, file: file,
                                                         releaseName: releaseName, language: language)
            output.yield(.tracks(exactOnly ? tracks.filter { $0.match == .fileHash } : tracks))
        } catch {
            if !Task.isCancelled { output.yield(.failed) }
        }
    }
}
