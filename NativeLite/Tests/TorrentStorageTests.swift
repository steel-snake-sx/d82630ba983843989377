import XCTest
@testable import NativeLite

final class TorrentStorageTests: XCTestCase {
    func testPeerWaitUsesMonotonicDeadlineAndRoundsRemainingUp() {
        let start = ContinuousClock.now
        let wait = TorrentPeerWait(seconds: 15, now: start)
        XCTAssertEqual(wait.remaining(at: start), 15)
        XCTAssertEqual(wait.remaining(at: start.advanced(by: .milliseconds(14_999))), 1)
        XCTAssertEqual(wait.remaining(at: wait.deadline), 0)
        XCTAssertEqual(TorrentPeerWait(seconds: 0, now: start).remaining(at: start), 60)
    }
    func testMagnetNormalizationPreservesEncodedTrackerTokens() throws {
        let hash = String(repeating: "A", count: 40)
        let tracker = "http%3A%2F%2Ftracker.example%2Fannounce%3Fpass%3DFixture%252BToken"
        let input = try XCTUnwrap(URL(string: "MAGNET:?xt=URN%3ABTIH%3A\(hash)&tr=\(tracker)#not-a-query-item"))
        XCTAssertEqual(TorrentMetainfo.magnetURI(input), "magnet:?xt=urn:btih:\(hash.lowercased())&tr=\(tracker)")
        let nested = "\(tracker)%2523Private"
        let raw = "magnet:?xt=urn:btih:\(hash)&tr=\(nested)#&tr=https%3A%2F%2Fdo-not-use.example"
        guard case .torrent(let parsed) = try PlaybackLocation(raw) else { return XCTFail("Expected magnet") }
        XCTAssertEqual(TorrentMetainfo.magnetURI(parsed), "magnet:?xt=urn:btih:\(hash.lowercased())&tr=\(nested)")
    }

    func testImportedFileIsBoundedAndDoesNotBroadenFeedPlaybackSchemes() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("fixture.TORRENT")
        XCTAssertTrue(TorrentMetainfo.isLocalTorrent(file))
        XCTAssertFalse(TorrentMetainfo.isLocalTorrent(root.appendingPathComponent("fixture.mp4")))
        XCTAssertFalse(TorrentMetainfo.isLocalTorrent(URL(string: "https://example.test/fixture.torrent")!))
        XCTAssertThrowsError(try PlaybackLocation(file.absoluteString))

        let payload = Data(repeating: 42, count: TorrentMetainfo.limit)
        try payload.write(to: file)
        XCTAssertEqual(try TorrentMetainfo.readRegularFile(file), payload)
        let writer = try FileHandle(forWritingTo: file)
        try writer.truncate(atOffset: UInt64(TorrentMetainfo.limit + 1))
        try writer.close()
        XCTAssertThrowsError(try TorrentMetainfo.readRegularFile(file)) { error in
            XCTAssertEqual(error as? TorrentMetainfo.Failure, .tooLarge)
        }
        try Data().write(to: file)
        XCTAssertThrowsError(try TorrentMetainfo.readRegularFile(file))
        XCTAssertThrowsError(try TorrentMetainfo.readRegularFile(root))
        let link = root.appendingPathComponent("link.torrent")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try TorrentMetainfo.readRegularFile(link))
    }

    func testCleanupRetiresClosedAndAbandonedCachesButKeepsLiveAndUnrelatedFiles() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let space = TorrentScratchSpace()
        let manager = FileManager.default
        let live = try space.make(in: root)
        let namespace = live.deletingLastPathComponent()
        let stale = namespace.appendingPathComponent("Torrent-\(UUID().uuidString)", isDirectory: true)
        let legacy = root.appendingPathComponent("Torrent-\(UUID().uuidString)", isDirectory: true)
        let unrelated = namespace.appendingPathComponent("Torrent-user-data", isDirectory: true)
        let old = Date().addingTimeInterval(-TorrentScratchSpace.maximumAge - 60)
        for path in [stale, legacy, unrelated] {
            try manager.createDirectory(at: path, withIntermediateDirectories: false)
        }
        for path in [live, stale, legacy, unrelated] {
            try manager.setAttributes([.modificationDate: old], ofItemAtPath: path.path)
        }

        let fresh = try space.make(in: root)
        XCTAssertTrue(manager.fileExists(atPath: live.path))
        XCTAssertFalse(manager.fileExists(atPath: stale.path))
        XCTAssertFalse(manager.fileExists(atPath: legacy.path))
        XCTAssertTrue(manager.fileExists(atPath: unrelated.path))

        space.remove(live)
        space.remove(fresh)
        space.remove(fresh)
        XCTAssertFalse(manager.fileExists(atPath: live.path))
        XCTAssertFalse(manager.fileExists(atPath: fresh.path))
        XCTAssertTrue(manager.fileExists(atPath: unrelated.path))
    }

    func testTorrentEpisodeMatcherHandlesSeasonPacksExtrasAndMovieCuts() {
        let track = EpisodeNavigation.Track.catalog(label: "Серии")
        let ep1 = EpisodeNavigation.Episode(id: .init(track: track, value: "1:1"), season: "1", number: "1", title: "Конец")
        let ep2 = EpisodeNavigation.Episode(id: .init(track: track, value: "1:2"), season: "1", number: "2", title: "Посох")
        let s2ep1 = EpisodeNavigation.Episode(id: .init(track: track, value: "2:1"), season: "2", number: "1", title: "Новый путь")

        let seasonPack: [TorrentFileChoice] = [
            .init(id: 0, name: "Sousou no Frieren [NCOP].mkv", path: "Extras/Sousou no Frieren [NCOP].mkv", bytes: 95_000_000),
            .init(id: 1, name: "Sousou no Frieren - 01 [1080p][9A4F2C1B].mkv", path: "Sousou no Frieren - 01 [1080p][9A4F2C1B].mkv", bytes: 420_000_000),
            .init(id: 2, name: "Sousou no Frieren - 02v2 (BDRip 1080p x265 10bit).mkv", path: "Sousou no Frieren - 02v2 (BDRip 1080p x265 10bit).mkv", bytes: 410_000_000),
            .init(id: 3, name: "sample.mkv", path: "Sample/sample.mkv", bytes: 15_000_000)
        ]
        let matched = TorrentEpisodeMatcher.match(episodes: [ep1, ep2], in: seasonPack)
        XCTAssertEqual(matched.map(\.file.id), [1, 2])
        XCTAssertEqual(matched.map(\.episode.id), [ep1.id, ep2.id])

        let multiSeasonPack: [TorrentFileChoice] = [
            .init(id: 10, name: "01.mkv", path: "Season 1/01.mkv", bytes: 400_000_000),
            .init(id: 11, name: "01.mkv", path: "Season 2/01.mkv", bytes: 430_000_000)
        ]
        let multiMatched = TorrentEpisodeMatcher.match(episodes: [ep1, s2ep1], in: multiSeasonPack)
        XCTAssertEqual(multiMatched.map(\.file.id), [10, 11])

        let movieFiles: [TorrentFileChoice] = [
            .init(id: 0, name: "Iron.Man.Sample.mkv", path: "Sample/Iron.Man.Sample.mkv", bytes: 45_000_000),
            .init(id: 1, name: "Iron.Man.2008.1080p.mkv", path: "Iron.Man.2008.1080p.mkv", bytes: 6_400_000_000)
        ]
        XCTAssertEqual(TorrentEpisodeMatcher.preferredMovieFile(in: movieFiles)?.id, 1)
    }

    func testDownloadVariantSelectionAndTorrentBatchPlanner() {
        let torrentLink = MediaLink(title: "Фрирен [1-2 из 2]", url: "magnet:?xt=urn:btih:" + String(repeating: "a", count: 40),
                                    voice: "rutracker · 830 MB · S:366", quality: "1080p")
        let torrentVariant = DetailVariant(source: .online(name: "JacRed (Торренты)"), link: torrentLink)
        let directVariant = DetailVariant(source: .online(name: "HDRezka"),
                                          link: MediaLink(title: "720p", url: "https://example.test/video.mp4", voice: "Дубляж", quality: "720p"))

        XCTAssertTrue(DetailVariant.isDownloadable(torrentVariant, torrentSupported: true))
        XCTAssertFalse(DetailVariant.isDownloadable(torrentVariant, torrentSupported: false))

        let selection = DownloadVariantSelection(initial: directVariant, currentEpisode: nil, seasonEpisodes: [], seasonLabel: nil)
        var settings = DisplayQualitySettings(selection: .only([.resolution(720)]))
        settings.includeUnknown = false
        XCTAssertEqual(selection.availableVariants([torrentVariant], settings: settings, includeTorrents: true),
                       [directVariant, torrentVariant])
        XCTAssertEqual(selection.availableVariants([torrentVariant], settings: settings, includeTorrents: false),
                       [directVariant])

        let item = LibraryItem(id: "mal:anime:52991", title: "Фрирен", kind: .series)
        let track = EpisodeNavigation.Track.catalog(label: "Серии")
        let ep1 = EpisodeNavigation.Episode(id: .init(track: track, value: "1:1"), season: "1", number: "1", title: "Начало")
        let ep2 = EpisodeNavigation.Episode(id: .init(track: track, value: "1:2"), season: "1", number: "2", title: "Вторая")
        let ep3 = EpisodeNavigation.Episode(id: .init(track: track, value: "1:3"), season: "1", number: "3", title: "Третья")
        let files: [TorrentFileChoice] = [
            .init(id: 0, name: "Frieren - 01.mkv", path: "Frieren - 01.mkv", bytes: 400_000_000),
            .init(id: 1, name: "Frieren - 02.mkv", path: "Frieren - 02.mkv", bytes: 410_000_000)
        ]

        let autoPlan = BatchDownloadSheet.planTorrentRequests(
            item: item, posterURL: nil, frozen: torrentVariant, isSingleMedia: false,
            episodes: [ep1, ep2, ep3], files: files, selectedFileIDs: [], manualSelection: false
        )
        XCTAssertEqual(autoPlan.requests.map(\.torrentFileIndex), [0, 1])
        XCTAssertEqual(autoPlan.requests.map(\.torrentFileName), ["Frieren - 01.mkv", "Frieren - 02.mkv"])
        XCTAssertEqual(autoPlan.missing, ["3"])

        let manualPlan = BatchDownloadSheet.planTorrentRequests(
            item: item, posterURL: nil, frozen: torrentVariant, isSingleMedia: false,
            episodes: [ep1, ep2, ep3], files: files, selectedFileIDs: [1], manualSelection: true
        )
        XCTAssertEqual(manualPlan.requests.map(\.torrentFileIndex), [1])
        XCTAssertEqual(manualPlan.requests.first?.episode, 2)
    }

    @MainActor
    func testDownloadManagerCompletesAndCleansUpTorrentItem() async throws {
        let root = try temporaryDirectory()
        let index = root.appendingPathComponent("downloads.json")
        let sampleMP4 = Data(base64Encoded: "AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAMNbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAA+gAAQAAAQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAjh0cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAA+gAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAEAAAAAgAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAPoAAAAAAABAAAAAAGwbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAABAAAAAQABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAABW21pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAARtzdGJsAAAAt3N0c2QAAAAAAAAAAQAAAKdhdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAEAAIABIAAAASAAAAAAAAAABFUxhdmM2MS4xOS4xMDEgbGlieDI2NAAAAAAAAAAAAAAAGP//AAAALWF2Y0MBQsAK/+EAFmdCwAraEWwEQAAAAwBAAAADAIPEiagBAARozg/IAAAAEHBhc3AAAAABAAAAAQAAABRidHJ0AAAAAAAAAOgAAAAAAAAAGHN0dHMAAAAAAAAAAQAAAAEAAEAAAAAAHHN0c2MAAAAAAAAAAQAAAAEAAAABAAAAAQAAABRzdHN6AAAAAAAAAB0AAAABAAAAFHN0Y28AAAAAAAAAAQAAAz0AAABhdWR0YQAAAFltZXRhAAAAAAAAACFoZGxyAAAAAAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAACxpbHN0AAAAJKl0b28AAAAcZGF0YQAAAAEAAAAATGF2ZjYxLjcuMTAzAAAACGZyZWUAAAAlbWRhdAAAABlliIQ6EYoAAjFxwABDyjgACAXJycnXXXXg")!
        let manager = DownloadManager(
            indexFileURL: index,
            verifyMedia: { url, _ in
                XCTAssertEqual(url.pathExtension, "mp4")
                return 2.0
            },
            torrentTransfer: { item, scratch, dest, onProgress in
                XCTAssertEqual(item.torrentFileIndex, 1)
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
                await onProgress(.init(bytesDownloaded: Int64(sampleMP4.count / 2), totalBytes: Int64(sampleMP4.count), speedBytesPerSec: 128_000))
                try sampleMP4.write(to: dest, options: .atomic)
                await onProgress(.init(bytesDownloaded: Int64(sampleMP4.count), totalBytes: Int64(sampleMP4.count), speedBytesPerSec: 256_000))
                return (Int64(sampleMP4.count), "mp4")
            }
        )
        defer {
            for item in manager.items { manager.cancelAndDelete(id: item.id) }
            try? FileManager.default.removeItem(at: root)
        }

        let magnet = "magnet:?xt=urn:btih:" + String(repeating: "c", count: 40)
        let req1 = DownloadRequest(
            mediaID: "t-test", title: "Фрирен", originalTitle: nil, posterURL: nil, kind: .series,
            season: 1, episode: 1, episodeTitle: "Первая", sourceName: "JacRed (Торренты)",
            voice: "rutracker", quality: "1080p", remoteURL: magnet, subtitles: [],
            torrentFileIndex: 1, torrentFileName: "Frieren - 01.mp4", torrentFileBytes: Int64(sampleMP4.count)
        )
        let req2 = DownloadRequest(
            mediaID: "t-test", title: "Фрирен", originalTitle: nil, posterURL: nil, kind: .series,
            season: 1, episode: 2, episodeTitle: "Вторая", sourceName: "JacRed (Торренты)",
            voice: "rutracker", quality: "1080p", remoteURL: magnet, subtitles: [],
            torrentFileIndex: 2, torrentFileName: "Frieren - 02.mp4", torrentFileBytes: Int64(sampleMP4.count)
        )
        let enqueued = manager.enqueue([req1, req2])
        XCTAssertEqual(enqueued.added, 2)
        // Only run req1 to verify completion cleanly while checking distinct file deduplication.
        manager.pause(id: manager.items.first { $0.episode == 2 }!.id)

        let deadline = Date().addingTimeInterval(10)
        while manager.items.first(where: { $0.episode == 1 })?.status == .queued || manager.items.first(where: { $0.episode == 1 })?.status == .downloading {
            guard Date() < deadline else { return XCTFail("Timed out waiting for torrent download completion") }
            try await Task.sleep(for: .milliseconds(25))
        }
        let completed = try XCTUnwrap(manager.items.first { $0.episode == 1 })
        XCTAssertEqual(completed.status, .completed, completed.errorMessage ?? "")
        let file = try XCTUnwrap(completed.localPlaybackURL)
        XCTAssertEqual(try Data(contentsOf: file), sampleMP4)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }
}
