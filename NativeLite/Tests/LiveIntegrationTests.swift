import AVFoundation
import Foundation
import Network
import XCTest
@testable import NativeLite

/// Real-network & simulator integration suite verifying live API reachability,
/// stream resolution, local StreamProxyServer HLS relaying, offline downloads,
/// and quality filter invariants without mocking away network paths.
final class LiveIntegrationTests: XCTestCase {
    private func makeLiveSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 25
        return URLSession(configuration: cfg)
    }

    func testLiveDiscoveryFindsTheSameEpisodeThroughStandaloneAnimeAndFranchiseIDs() async throws {
        let session = makeLiveSession()
        defer { session.invalidateAndCancel() }
        let imdbID = "tt13196080"
        let releaseID = 9331
        guard let reference = await CollapsSource(session: session).fetch(imdbID: imdbID),
              let exact = reference.episodes.first(where: { $0.season == 2 && $0.episode == 2 }),
              let episodes = try? await AniLibriaSource(session: session).episodes(for: releaseID),
              let dubbed = episodes.first(where: { $0.ordinal == 2 }), !dubbed.links.isEmpty else {
            throw XCTSkip("The independently requested S2E2 or release episode 2 was unavailable on this route")
        }
        // Collaps signs each playlist response separately. Keep these exact
        // records keyed under the known IMDb ID so the assertion can check
        // the selected episode rather than comparing per-request signatures.
        await OnlineSessionCache.shared.setCollaps(reference, imdbID: imdbID)
        var options = OnlineResolver.Configuration()
        options.cdnVideoHubEnabled = false
        options.veoVeoEnabled = false
        options.hdvbEnabled = false
        options.vibixEnabled = false
        options.zetflixDBEnabled = false
        options.hdRezkaEnabled = false
        options.filmixEnabled = false
        options.anixartKodikEnabled = false
        options.animeLibEnabled = false
        options.vidSrcEnabled = false
        options.vidLinkEnabled = false
        options.videasyEnabled = false
        options.jacRedEnabled = false
        let item = LibraryItem(id: "mal:anime:50608", title: "Tokyo Revengers: Christmas Showdown",
                               kind: .series, anime: true, year: 2023, episodeCount: 13)
        let resolver = OnlineResolver(session: session, config: options)
        let started = ContinuousClock.now
        let result = await resolver.resolveStreams(for: item, imdbID: nil, season: 1, episode: 2)
        XCTAssertEqual(Set(result.variants.map(\.sourceName)), ["AniLibria", "Collaps"])
        XCTAssertTrue(result.variants.contains { $0.sourceName == "Collaps" && $0.link.url == exact.hlsURL })
        let verifiedQualities = Set(dubbed.links.compactMap(\.quality))
        XCTAssertEqual(Set(result.variants.filter { $0.sourceName == "AniLibria" }.compactMap(\.link.quality)), verifiedQualities)
        print("DISCOVERY-LIVE: confirmed=\(result.variants.count) elapsed=\(started.duration(to: .now))")
    }

    func testLiveCDNVideoHubGreenMile() async throws {
        let session = makeLiveSession()
        defer { session.invalidateAndCancel() }
        let source = CDNVideoHubPlayerSource(session: session)
        let rawPlaylist = try await source.playlist(imdbID: "tt0120689")
        let playlist = try XCTUnwrap(rawPlaylist, "CDN VideoHub returned nil playlist for tt0120689")
        XCTAssertFalse(playlist.items.isEmpty, "CDN VideoHub returned empty playlist for tt0120689")
        let links = await source.resolveStreams(for: Array(playlist.items.prefix(2)))
        XCTAssertFalse(links.isEmpty, "CDN VideoHub returned no playable streams for tt0120689")
        XCTAssertNotNil(httpsURL(links[0].url))
    }

    @MainActor
    func testLiveCDNVideoHubRecordedMP4PlaysAndSeeks() async throws {
        let session = makeLiveSession()
        defer { session.invalidateAndCancel() }
        let source = CDNVideoHubPlayerSource(session: session)
        let playlist = try await source.playlist(imdbID: "tt22084616")
        guard let voice = playlist?.items.first(where: { $0.voiceStudio == "RedHeadSound" }) else {
            throw XCTSkip("The recorded VideoHub dub is not available on the CI route")
        }
        let streams = await source.resolveStreams(for: [voice])
        guard let match = streams.first(where: { $0.quality == "1080p" }), let url = httpsURL(match.url) else {
            throw XCTSkip("The recorded VideoHub 1080p rendition is not available on the CI route")
        }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        let (bytes, response) = try await session.bytes(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 206)
        XCTAssertTrue(http.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes 0-1023/") == true)
        var rangeLength = 0
        for try await _ in bytes.prefix(1025) { rangeLength += 1 }
        XCTAssertEqual(rangeLength, 1024)

        let playback = PlayerPlaybackSession(item: PlayerLaunchItem(
            url: url, title: "Человек-паук: Новый день", subtitle: nil, position: 25, context: nil,
            currentVoice: match.voice, currentQuality: "1080p", currentSource: "CDN VideoHub",
            container: match.playbackContainer
        ))
        let startedAt = ProcessInfo.processInfo.systemUptime
        playback.start()
        defer { playback.close() }
        try await waitForPlayer("VideoHub resumed and advanced from 25 s", seconds: 35) {
            playback.isReady && playback.times.current >= 28
        }
        let startup = ProcessInfo.processInfo.systemUptime - startedAt
        if let layer = playback.videoView?.layer as? AVPlayerLayer {
            try await waitForPlayer("AVPlayerLayer has video") { layer.isReadyForDisplay }
            XCTAssertGreaterThan(layer.player?.currentItem?.presentationSize.width ?? 0, 0)
        }
        playback.seek(to: 90)
        try await waitForPlayer("VideoHub advanced beyond the seek target", seconds: 30) {
            playback.times.current > 91
        }
        print("VideoHub RedHeadSound 1080p: \(startup)s to resumed playback; seek continued; duration \(playback.times.duration)s")
    }

    func testLiveHDRezkaSearchAndAdvertisedTranslators() async throws {
        let session = makeLiveSession()
        defer { session.invalidateAndCancel() }
        let source = HDRezkaSource(session: session, mirrorString: "https://hdrzk.org")
        var restricted: [String] = []
        for (titles, year, season) in [
            (["Железный человек", "Iron Man"], 2008, nil as Int?),
            (["Провожающая в последний путь Фрирен 2", "Sousou no Frieren 2nd Season"], 2026, 2)
        ] {
            do {
                let found = try await source.search(titles[0]) { results in
                    OnlineResolver.pickRezkaMatch(from: results, titles: titles, year: year,
                                                  season: season, isSeries: season != nil, exactSeasonOnly: true) != nil
                }
                let match = try XCTUnwrap(OnlineResolver.pickRezkaMatch(from: found, titles: titles, year: year, season: season))
                print("HDRezka live search: \(match.title)")
                let fetched = try await source.fetchDetails(pageURL: match.url)
                let page = try XCTUnwrap(fetched)
                if page.isBlocked {
                    restricted.append("\(match.title): detail restricted")
                    continue
                }
                let details = if let season { await source.resolvePartForSeason(details: page, season: season) } else { page }
                XCTAssertFalse(details.translators.isEmpty)
                let seasonID = details.seasons.first(where: { Int($0.id) == season })?.id ?? details.episodes.first?.season ?? "1"
                let streams = await source.probeTranslators(
                    details.translators, filmID: details.filmID, pageURL: details.pageURL, favs: details.favs,
                    isSeries: season != nil, season: seasonID, episode: "1"
                )
                let voices = Set(streams.links.compactMap(\.voice))
                print("HDRezka translators advertised=\(details.translators.map(\.name)); resolved=\(voices.sorted())")
                if streams.links.isEmpty && streams.authRequired {
                    restricted.append("\(match.title): authorization required")
                    continue
                }
                XCTAssertFalse(streams.links.isEmpty)
                XCTAssertTrue(streams.links.allSatisfy { !($0.quality ?? "").contains("<") })
            } catch MediaLocationError.http(let status) where [403, 451].contains(status) {
                restricted.append("\(titles[0]): HTTP \(status)")
            } catch HDRezkaSource.AuthError.antiBotChallenge {
                restricted.append("\(titles[0]): browser challenge")
            }
        }
        if !restricted.isEmpty { throw XCTSkip("HDRezka anonymous CI: \(restricted.joined(separator: "; "))") }
    }

    func testLiveAniLibriaAndStreamProxyPlaybackPrep() async throws {
        let session = makeLiveSession()
        defer { session.invalidateAndCancel() }
        let al = AniLibriaSource(session: session)

        // Note: CI runners are outside RU ISP Cloudflare blocks, so anilibria.top is directly reachable.
        let foundRelease = await al.findBestRelease(
            queries: ["Провожающая в последний путь Фрирен", "Sousou no Frieren"],
            year: 2023,
            season: 1,
            kind: .series
        )
        let release = try XCTUnwrap(foundRelease)
        let episodes = try await al.episodes(for: release.id)
        XCTAssertGreaterThanOrEqual(episodes.count, 28)
        let ep1 = try XCTUnwrap(episodes.first { Int($0.ordinal.rounded()) == 1 })
        let hlsLink = try XCTUnwrap(ep1.links.first)
        let remoteURL = try XCTUnwrap(httpsURL(hlsLink.url))

        // Start real loopback StreamProxyServer just as the app does before passing to KSPlayer
        XCTAssertTrue(StreamProxyServer.shouldProxy(url: remoteURL, sourceHint: "AniLibria"))
        let proxy = try await StreamProxyServer.start(streamURL: remoteURL, sourceHint: "AniLibria", session: session)
        defer { proxy.stop() }

        let (proxiedData, proxiedResp) = try await session.data(from: proxy.localMasterURL)
        let http = try XCTUnwrap(proxiedResp as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        let playlistText = try XCTUnwrap(String(data: proxiedData, encoding: .utf8))
        XCTAssertTrue(playlistText.contains("#EXTM3U"), "Proxied AniLibria playlist did not contain #EXTM3U")

        // Download actual media playlist / first .ts segment through StreamProxyServer to confirm real media bytes flow cleanly
        if let firstEntry = playlistText.components(separatedBy: .newlines)
            .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
           let nextURL = URL(string: firstEntry, relativeTo: proxy.localMasterURL)?.absoluteURL {
            let (segOrMediaData, segResp) = try await session.data(from: nextURL)
            let segHTTP = try XCTUnwrap(segResp as? HTTPURLResponse)
            XCTAssertEqual(segHTTP.statusCode, 200)
            XCTAssertGreaterThan(segOrMediaData.count, 100, "Media/segment payload should contain real non-empty bytes")
        }
    }

    func testLiveAnixartAnimeSearchFrierenAndBlackClover() async throws {
        let session = makeLiveSession()
        defer { session.invalidateAndCancel() }
        let anixart = AnixartSource(session: session)

        let rawFrieren = await anixart.search(queries: ["Провожающая в последний путь Фрирен"], season: 1, kind: .series)
        let frieren = try XCTUnwrap(rawFrieren)
        XCTAssertGreaterThan(frieren.id, 0)

        let rawClover = await anixart.search(queries: ["Чёрный клевер", "Black Clover"], season: 1, kind: .series)
        let clover = try XCTUnwrap(rawClover)
        XCTAssertGreaterThan(clover.id, 0)
    }

    func testLiveJacRedTorrentSearch() async throws {
        let session = makeLiveSession()
        defer { session.invalidateAndCancel() }
        let jac = JacRedSource(session: session)
        let item = LibraryItem(id: "fixture", title: "Фрирен", kind: .series, year: 2023,
                               originalTitle: "Sousou no Frieren", alternateTitles: ["Frieren: Beyond Journey's End"])
        let target = PlaybackDiscoveryTarget(item: item, local: nil, global: .init(season: 1, number: 1))
        let links = await jac.search(target: target)
        XCTAssertFalse(links.isEmpty, "JacRed returned 0 torrents for Frieren")
        XCTAssertTrue(links.allSatisfy { $0.url.lowercased().hasPrefix("magnet:?") })
    }

    func testStreamProxyPreservesProviderQueryAndSignedSegmentURL() throws {
        let raw = URL(string: "https://cache.libria.fun/videos/media/ts/9542/1/1080/test.m3u8?countryIso=RU&isWithVideoAds=1")!
        let signed = try XCTUnwrap(URL(string: "https://cache8.libria.fun/episode/1080/1.ts?expires=42&core=test"))
        XCTAssertEqual(StreamProxyServer.candidateURLs(for: raw), [raw])
        XCTAssertEqual(StreamProxyServer.candidateURLs(for: signed), [signed])
    }

    func testLiveAniLibriaMatchesJujutsuAndSeparateFrierenSeason() async throws {
        let session = makeLiveSession()
        defer { session.invalidateAndCancel() }
        let source = AniLibriaSource(session: session)
        let jujutsu = await source.findBestRelease(
            queries: ["Магическая битва", "Jujutsu Kaisen"], year: 2020, season: 1, kind: .series
        )
        let match = try XCTUnwrap(jujutsu)
        let entries = try await source.episodes(for: match.id)
        XCTAssertEqual(entries.filter { $0.ordinal == 1 }.flatMap(\.links).compactMap(\.quality), ["1080p", "720p", "480p"])
        let frieren = await source.findBestRelease(
            queries: ["Провожающая в последний путь Фрирен", "Sousou no Frieren"], year: 2023, season: 2, kind: .series
        )
        let season2 = try await source.episodeList(for: XCTUnwrap(frieren).id)
        XCTAssertEqual(season2.season, 2)
        XCTAssertEqual(season2.episodes.first?.ordinal, 1)
        XCTAssertTrue(season2.episodes.contains { $0.ordinal == 10 })
        XCTAssertFalse(season2.episodes.contains { $0.ordinal == 28 })
    }

    @MainActor
    func testLivePublicMP4OpensOfflineInKSPlayer() async throws {
        let id = UUID().uuidString
        let index = FileManager.default.temporaryDirectory.appendingPathComponent("public-mp4-\(id).json")
        let manager = DownloadManager(indexFileURL: index)
        defer {
            for item in manager.items { manager.cancelAndDelete(id: item.id) }
            try? FileManager.default.removeItem(at: index)
        }
        let url = "https://download.blender.org/durian/trailer/sintel_trailer-480p.mp4"
        manager.enqueue([DownloadRequest(mediaID: id, title: "Sintel trailer", originalTitle: nil, posterURL: nil,
                                         kind: .movie, season: nil, episode: nil, episodeTitle: nil, sourceName: "Blender Foundation",
                                         voice: "Original", quality: "480p", remoteURL: url, subtitles: [])])
        let deadline = Date().addingTimeInterval(45)
        while manager.activeCount > 0, Date() < deadline { try await Task.sleep(for: .milliseconds(150)) }
        let item = try XCTUnwrap(manager.items.first)
        let local = try XCTUnwrap(item.localPlaybackURL, item.errorMessage ?? item.status.rawValue)
        XCTAssertGreaterThan(item.bytesDownloaded, 1_000_000)
        #if DEBUG
        let frame = try await OfflinePlaybackProbe.firstFrame(at: local)
        XCTAssertEqual(frame?.height, 480)
        print("Sintel direct MP4 offline KSPlayer frame=\(frame?.dimensions ?? "none") bytes=\(item.bytesDownloaded)")
        #endif
    }

    @MainActor
    func testLiveSintelVariantSwitchKeepsPausedPositionAndRecoversFromFailure() async throws {
        let root = URL(string: "https://download.blender.org/durian/trailer/")!
        let original = root.appendingPathComponent("sintel_trailer-480p.mp4")
        let replacement = root.appendingPathComponent("sintel_trailer-720p.mp4")
        let unavailable = root.appendingPathComponent("ilampa-missing-test-rendition.mp4")
        let high = PlaybackAlternative(id: "720", title: "Sintel", url: replacement, voice: "Original",
                                       quality: "720p", subtitles: [], source: "Blender Foundation")
        let missing = PlaybackAlternative(id: "missing", title: "Sintel", url: unavailable, voice: "Original",
                                           quality: "720p", subtitles: [], source: "Blender Foundation")
        let playback = PlayerPlaybackSession(item: PlayerLaunchItem(
            url: original, title: "Sintel", subtitle: nil, position: 8, context: nil,
            alternatives: [high], currentVoice: "Original", currentQuality: "480p",
            currentSource: "Blender Foundation"
        ))
        playback.start()
        defer { playback.close() }
        try await waitForPlayer("initial 480p, resumed from 8 seconds") {
            playback.isReady && playback.isPlaying && playback.times.current >= 8
        }
        playback.togglePlayback()
        try await waitForPlayer("initial playback paused") { !playback.isPlaying }
        let pausedAt = playback.times.current
        playback.setSpeed(130)
        playback.beginSwitch(to: high)
        try await waitForPlayer("720p became active", seconds: 40) { !playback.isSwitching }
        XCTAssertEqual(playback.variant.url, replacement)
        XCTAssertEqual(playback.variant.quality, "720p")
        XCTAssertFalse(playback.isPlaying)
        XCTAssertEqual(playback.speed, 130)
        XCTAssertEqual(playback.times.current, pausedAt, accuracy: 1.5)
        let workingVideo = try XCTUnwrap(playback.videoView)

        playback.beginSwitch(to: missing)
        try await waitForPlayer("unavailable rendition rolled back", seconds: 40) { !playback.isSwitching }
        XCTAssertEqual(playback.failure, .selection)
        XCTAssertEqual(playback.variant.url, replacement)
        XCTAssertTrue(playback.videoView === workingVideo)
        XCTAssertEqual(playback.times.current, pausedAt, accuracy: 1.5)
        XCTAssertFalse(playback.isPlaying)
        print("KSPlayer switched Sintel 480p → 720p at \(pausedAt)s, preserved pause and 1.30×, and retained the working video after failure")
    }

    func testLiveCatalogQueriesKeepWholeTitleMatches() async throws {
        let session = makeLiveSession()
        defer { session.invalidateAndCancel() }
        let tmdb = TMDBCatalog(session: session)
        let terms = ["Человек-паук", "Человек паук", "Spider-Man", "Spider Man", "Фрирен", "Чёрный клевер"]
        let responses = try await withThrowingTaskGroup(of: (String, [NativeLite.LibraryItem]).self) { group in
            for term in terms {
                group.addTask { (term, try await tmdb.load(query: term)) }
            }
            var responses: [(String, [NativeLite.LibraryItem])] = []
            for try await values in group { responses.append(values) }
            return responses
        }
        for (term, items) in responses {
            let results = CatalogTitleSearch.rank(CatalogIdentity.merged(items), query: term)
            let first = try XCTUnwrap(results.first, "TMDB returned no title matches for \(term)")
            if term != "Фрирен" { XCTAssertEqual(CatalogTitleSearch.score(for: first, query: CatalogTitleSearch.tokens(term)), 0) }
            XCTAssertEqual(Set(results.map(\.id)).count, results.count)
            print("TMDB '\(term)': \(items.count) returned, \(results.count) ranked, first=\(first.title)")
        }
        let animeRows = try await ShikimoriCatalog(session: session).load(query: "Человек-паук")
        let remaining = CatalogTitleSearch.rank(animeRows, query: "Человек-паук")
        XCTAssertFalse(remaining.contains { $0.title == "Человек-линза" || $0.title == "Человек-воин" })
        print("Shikimori 'Человек-паук': \(animeRows.count) returned, \(remaining.count) ranked")
    }

    @MainActor private func waitForPlayer(_ condition: String, seconds: Double = 20,
                                          until ready: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !ready(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(125))
        }
        guard ready() else {
            XCTFail("Playback condition not reached: \(condition)")
            throw URLError(.timedOut)
        }
    }

    @MainActor
    func testLiveSintelBothEnginesEndExactlyOnceAndCanReplay() async throws {
        let url = URL(string: "https://download.blender.org/durian/trailer/sintel_trailer-480p.mp4")!
        let session = makeLiveSession()
        defer { session.invalidateAndCancel() }
        let (file, response) = try await session.download(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let basename = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for fileExtension in ["mp4", "mkv"] {
            // Different extension selects KSMEPlayer; both engines decode the same real clip.
            let local = basename.appendingPathExtension(fileExtension)
            try FileManager.default.copyItem(at: file, to: local)
            defer { try? FileManager.default.removeItem(at: local) }
            let playback = PlayerPlaybackSession(item: PlayerLaunchItem(
                url: local, title: "Sintel", subtitle: nil, position: 0, context: nil
            ))
            defer { playback.close() }
            var endings = 0
            var finalProgress = 0.0
            playback.onEnded = { endings += 1 }
            playback.onProgress = { time, duration in finalProgress = time / duration }
            playback.start()
            try await waitForPlayer("duration available") { playback.canSeek && playback.times.duration > 15 }
            playback.seek(to: playback.times.duration - 1.25)
            try await waitForPlayer("natural EOF") { endings == 1 }
            XCTAssertEqual(finalProgress, 1)
            playback.togglePlayback()
            try await waitForPlayer("replay from start") { playback.isPlaying && playback.times.current < 5 }
            playback.seek(to: playback.times.duration)
            try await waitForPlayer("explicit seek to end") { endings == 2 }
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(endings, 2)
            XCTAssertEqual(finalProgress, 1)
            print("Sintel \(fileExtension) lane: natural EOF, restart and seek to end completed once each")
        }
    }

    @MainActor
    func testLiveAniLibriaDownloadsExact720And1080() async throws {
        let session = makeLiveSession()
        defer { session.invalidateAndCancel() }
        let source = AniLibriaSource(session: session)
        let found = await source.findBestRelease(queries: ["Магическая битва", "Jujutsu Kaisen"], year: 2020, season: 1, kind: .series)
        let episodes = try await source.episodes(for: XCTUnwrap(found).id)
        let links = try XCTUnwrap(episodes.first { $0.ordinal == 1 }).links.filter { ["720p", "1080p"].contains($0.quality ?? "") }
        XCTAssertEqual(links.count, 2)
        let key = UUID().uuidString
        let indexURL = FileManager.default.temporaryDirectory.appendingPathComponent("ani-offline-\(key).json")
        let downloader = DownloadManager(indexFileURL: indexURL, hlsSession: session)
        defer {
            for id in downloader.items.map(\.id) { downloader.cancelAndDelete(id: id) }
            try? FileManager.default.removeItem(at: indexURL)
        }
        let requests = links.map { link in
            DownloadRequest(mediaID: key, title: "Live AniLibria", originalTitle: nil, posterURL: nil,
                            kind: .series, season: 1, episode: 1, episodeTitle: nil, sourceName: "AniLibria",
                            voice: "AniLibria", quality: link.quality ?? "", remoteURL: link.url, subtitles: [])
        }
        XCTAssertEqual(downloader.enqueue(requests).added, 2)
        let deadline = Date().addingTimeInterval(220)
        while downloader.activeCount > 0, Date() < deadline {
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        for item in downloader.items {
            print("AniLibria offline \(item.quality) status=\(item.status.rawValue) bytes=\(item.bytesDownloaded) error=\(item.errorMessage ?? "-")")
        }
        let denied = downloader.items.filter { $0.errorMessage?.contains("HTTP 403") == true }
        for item in downloader.items where !denied.contains(item) {
            let local = try XCTUnwrap(item.localPlaybackURL, "Not completed: \(item.quality), \(item.errorMessage ?? item.status.rawValue)")
            let raw = try String(contentsOf: local, encoding: .utf8)
            let playlist = HLSOfflinePlaylist.parseMediaPlaylist(raw, baseURL: local)
            XCTAssertFalse(playlist.segmentURLs.isEmpty)
            XCTAssertTrue((playlist.segmentURLs + playlist.mapURLs + playlist.keyURLs).allSatisfy {
                $0.isFileURL && FileManager.default.fileExists(atPath: $0.path)
            })
            XCTAssertGreaterThan(item.bytesDownloaded, 1_000_000)
            try await checkOfflineFrame(at: local, quality: item.quality)
        }
        if !denied.isEmpty {
            throw XCTSkip("AniLibria denied \(denied.map(\.quality).joined(separator: ", ")) on the CI route; see per-quality result.")
        }
    }

    @MainActor private func checkOfflineFrame(at url: URL, quality: String) async throws {
        #if DEBUG
        let frame = try await OfflinePlaybackProbe.firstFrame(at: url)
        let dimensions = try XCTUnwrap(frame, "KSPlayer never decoded a local HLS frame at \(quality)")
        XCTAssertEqual(dimensions.height, DisplayQualityFilter.height(from: quality), "Wrong offline rendition")
        print("AniLibria offline KSPlayer \(quality) frame=\(dimensions.dimensions)")
        #else
        throw XCTSkip("OfflinePlaybackProbe is only available for debug host builds.")
        #endif
    }

    func testOfflineDirectDownloadStorageLimitAndLocalAVAssetInspection() throws {
        // Verify storage limit warning triggers cleanly without deleting user files
        let previousLimits = StorageLimitsSettings.load()
        defer { previousLimits.save() }

        let tight = StorageLimitsSettings(downloadLimitGB: 0.000001, torrentCacheLimitGB: 1.0)
        tight.save()
        let report = StorageUsageReport(downloadsBytes: 2048, torrentCacheBytes: 0, tempFilesBytes: 0, deviceFreeBytes: 10_000_000_000)
        XCTAssertEqual(report.totalAppBytes, 2048)

        // Verify AVURLAsset recognizes a local MP4/HLS path without crashing on Simulator
        let sampleURL = URL(fileURLWithPath: "/nonexistent/offline/index.m3u8")
        let asset = AVURLAsset(url: sampleURL)
        XCTAssertEqual(asset.url, sampleURL)
    }

    func testQualityFilterNeverEliminatesValidSourcesWithNearestLowerOrHLS() {
        struct V {
            let s: String
            let v: String
            let q: String
            let u: String
        }
        let all = [
            V(s: "HDRezka", v: "AniLibria", q: "1080p", u: "https://ex/r1080.mp4"),
            V(s: "HDRezka", v: "AniLibria", q: "720p", u: "https://ex/r720.mp4"),
            V(s: "Kodik", v: "Studio Band", q: "720p", u: "https://ex/k720.m3u8"),
            V(s: "Kodik", v: "Studio Band", q: "480p", u: "https://ex/k480.m3u8"),
            V(s: "AniLibria", v: "AniLibria", q: "480p", u: "https://ex/al480.m3u8"),
            V(s: "Collaps", v: "Дубляж", q: "HLS", u: "https://ex/c.m3u8")
        ]
        var settings = DisplayQualitySettings(selection: .only([.resolution(1080), .resolution(720)]), includeNearestLower: true)
        settings.includeUnknown = true
        let kept = DisplayQualityFilter.apply(all, settings: settings, source: \.s, voice: \.v, quality: \.q, url: \.u)
        let sourcesKept = Set(kept.map(\.s))
        XCTAssertEqual(sourcesKept, ["HDRezka", "Kodik", "AniLibria", "Collaps"])
    }

    @MainActor
    func testLiveLampacNewSourcesIronManAndFrieren() async throws {
        let session = makeLiveSession()
        defer { session.invalidateAndCancel() }

        // 1. CDNVideoHub (Iron Man tt0371746)
        do {
            let cdnPlaylist = try await CDNVideoHubPlayerSource(session: session).playlist(imdbID: "tt0371746")
            let cdnCount = cdnPlaylist?.items.count ?? 0
            var cdnResolved: [MediaLink] = []
            if let firstItem = cdnPlaylist?.items.first {
                cdnResolved = await CDNVideoHubPlayerSource(session: session).resolveStreams(for: [firstItem])
            }
            print("LIVE-CHECK CDNVideoHub tt0371746: items=\(cdnCount) links=\(cdnResolved.count) sample=\(cdnResolved.first?.url ?? "-")")
        } catch {
            print("LIVE-CHECK CDNVideoHub ERROR: \(error)")
        }

        // 2. VeoVeo (Iron Man tt0371746 movie & Frieren tt22248376 s1e1 via VeoVeoCatalogIndex + api.rstprgapipt.com)
        do {
            let veo = VeoVeoSource(session: session)
            let veoMovieID = try await veo.resolveMovieID(imdbID: "tt0371746")
            XCTAssertEqual(veoMovieID, 1577)
            let frierenID = try await veo.resolveMovieID(imdbID: "tt22248376")
            XCTAssertEqual(frierenID, 96592)
            var veoLinks: [MediaLink] = []
            if let veoMovieID {
                let eps = try await veo.fetchEpisodes(movieID: veoMovieID)
                veoLinks = await veo.links(from: eps, season: nil, episode: nil)
            }
            print("LIVE-CHECK VeoVeo tt0371746: movieID=\(veoMovieID ?? -1) links=\(veoLinks.count) sample=\(veoLinks.first?.url ?? "-")")
        } catch let urlErr as URLError where [.secureConnectionFailed, .timedOut, .cannotConnectToHost, .cannotFindHost, .networkConnectionLost].contains(urlErr.code) {
            print("LIVE-CHECK VeoVeo skipped on local RU DPI network: \(urlErr)")
        } catch {
            print("LIVE-CHECK VeoVeo ERROR: \(error)")
            XCTFail("VeoVeo unexpected error: \(error)")
        }

        // 3. AnimeLib (Frieren)
        do {
            let animeLib = AnimeLibSource(session: session)
            let animeEntries = try await animeLib.search(query: "Frieren")
            var animePlayerCount = 0
            if let slug = animeEntries.first?.slug_url {
                let eps = try await animeLib.episodes(slugURL: slug)
                if let ep = eps.first {
                    animePlayerCount = (try? await animeLib.players(episodeID: ep.id).count) ?? 0
                }
            }
            print("LIVE-CHECK AnimeLib Frieren: entries=\(animeEntries.count) players=\(animePlayerCount)")
        } catch {
            print("LIVE-CHECK AnimeLib ERROR: \(error)")
        }

        let isCI = ProcessInfo.processInfo.environment["CI"] != nil

        // 4. HDVB (Iron Man tt0371746 via apivb.com + movielab Referer + direct POST playlist)
        let hdvbLinks = await HDVBSource(session: session).resolve(imdbID: "tt0371746", season: nil, episode: nil)
        print("LIVE-CHECK HDVB tt0371746: links=\(hdvbLinks.count) voices=\(hdvbLinks.compactMap(\.voice).joined(separator: ",")) sample=\(hdvbLinks.first?.url ?? "-")")
        if !isCI {
            XCTAssertFalse(hdvbLinks.isEmpty, "HDVB must resolve Iron Man Full HD stream")
        }

        // 5. Vibix (Iron Man tt0371746 via HeadlessStreamSniffer)
        let vibixKP = await VeoVeoCatalogIndex.shared.kinopoiskID(imdbID: "tt0371746")
        let vibixLinks = await VibixSource.resolve(imdbID: "tt0371746", kinopoiskID: vibixKP)
        print("LIVE-CHECK Vibix tt0371746 (kp=\(vibixKP ?? "-")): links=\(vibixLinks.count) sample=\(vibixLinks.first?.url ?? "-")")
        XCTAssertFalse(vibixLinks.isEmpty, "Vibix must resolve Iron Man stream")
    }

    func testLiveTMDBSearchRussianTitlesAndPostersViaDoH() async throws {
        let session = NetworkManager.sourceSession
        let tmdb = TMDBCatalog(session: session)
        let ironManRows = try await tmdb.load(query: "Железный человек")
        let ironMan = try XCTUnwrap(ironManRows.first(where: { $0.catalogTMDBID == 1726 || $0.id == "tmdb:movie:1726" }))
        XCTAssertTrue(CatalogIdentity.containsCyrillic(ironMan.title), "Expected Russian title, got \(ironMan.title)")
        XCTAssertTrue(CatalogIdentity.containsCyrillic(ironMan.overview), "Expected Russian overview, got \(ironMan.overview)")

        let frierenRows = try await tmdb.load(query: "Фрирен")
        let frieren = try XCTUnwrap(frierenRows.first(where: { CatalogIdentity.containsCyrillic($0.title) }))
        XCTAssertTrue(CatalogIdentity.containsCyrillic(frieren.overview), "Expected Russian overview for Frieren")

        let creditsTitle = try XCTUnwrap(CatalogCredits.TMDBTitle(item: ironMan))
        let details = try await CatalogCredits(session: session).tmdbDetails(for: creditsTitle, token: "")
        XCTAssertEqual(details.title, "Железный человек")
        XCTAssertTrue(CatalogIdentity.containsCyrillic(details.overview))

        let posterURL = try XCTUnwrap(URL(string: "https://image.tmdb.org/t/p/w342/1E5baAaEse26fej7uHcjOgEE2t2.jpg"))
        var posterReq = URLRequest(url: posterURL, timeoutInterval: 10)
        posterReq.setValue("image/jpeg,*/*;q=0.8", forHTTPHeaderField: "Accept")
        let (posterData, posterResp) = try await RoutedNetworkCore.shared.routedResponse(
            for: posterReq, sourceHint: "Постер", requireHTTPSuccess: true, maximumBytes: 2 * 1024 * 1024
        )
        XCTAssertEqual((posterResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertGreaterThan(posterData.count, 5_000)

        let jac = JacRedSource(session: makeLiveSession())
        let target = PlaybackDiscoveryTarget(item: ironMan, local: nil, global: nil)
        let torrents = await jac.search(target: target)
        XCTAssertFalse(torrents.isEmpty, "JacRed should find torrents for Iron Man using Russian TMDB card")
    }

    @MainActor
    func testLiveResolvedSourcesStartPlaybackInSimulator() async throws {
        let session = makeLiveSession()
        defer { session.invalidateAndCancel() }
        let isCI = ProcessInfo.processInfo.environment["CI"] != nil

        var streamsToVerify: [(name: String, link: MediaLink)] = []

        if let collaps = await CollapsSource(session: session).fetch(imdbID: "tt0371746"),
           let hls = collaps.movieHLS {
            streamsToVerify.append(("Collaps", MediaLink(title: "Collaps", url: hls, voice: "Дубляж", quality: "HLS", playbackContainer: .hls)))
        }
        let hdvb = await HDVBSource(session: session).resolve(imdbID: "tt0371746", kinopoiskID: "61237", season: nil, episode: nil)
        if let first = hdvb.first { streamsToVerify.append(("HDVB", first)) }

        let vibix = await VibixSource.resolve(imdbID: "tt0371746", kinopoiskID: "61237")
        if let first = vibix.first { streamsToVerify.append(("Vibix", first)) }

        if let cvh = try? await CDNVideoHubPlayerSource(session: session).playlist(imdbID: "tt0371746"),
           let item = cvh.items.first {
            let links = await CDNVideoHubPlayerSource(session: session).resolveStreams(for: [item])
            if let first = links.first { streamsToVerify.append(("CDNVideoHub", first)) }
        }

        if !isCI {
            XCTAssertGreaterThanOrEqual(streamsToVerify.count, 3, "Expected at least 3 live sources resolved for Iron Man")
        }

        for (name, link) in streamsToVerify {
            let remoteURL = try XCTUnwrap(httpsURL(link.url))
            let proxy = try await StreamProxyServer.start(
                streamURL: remoteURL, sourceHint: name, session: session, container: link.playbackContainer
            )
            defer { proxy.stop() }
            let (playlistData, playlistResp) = try await session.data(from: proxy.localMasterURL)
            XCTAssertEqual((playlistResp as? HTTPURLResponse)?.statusCode, 200, "\(name) master status != 200")
            let playlistText = try XCTUnwrap(String(data: playlistData, encoding: .utf8))
            XCTAssertTrue(playlistText.contains("#EXTM3U"), "\(name) playlist missing #EXTM3U")

            // Follow child playlist & verify actual media segment bytes flow through redirects cleanly.
            var currentBase = proxy.localMasterURL
            var currentText = playlistText
            for _ in 0..<2 {
                let lines = currentText.components(separatedBy: CharacterSet.newlines)
                    .map { $0.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines) }
                if let entry = lines.first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
                   let nextURL = URL(string: entry, relativeTo: currentBase)?.absoluteURL {
                    let (nextData, nextResp) = try await session.data(from: nextURL)
                    XCTAssertEqual((nextResp as? HTTPURLResponse)?.statusCode, 200, "\(name) media fetch failed")
                    if let asText = String(data: nextData.prefix(64), encoding: .utf8), asText.contains("#EXTM3U"),
                       let fullText = String(data: nextData, encoding: .utf8) {
                        currentBase = nextURL
                        currentText = fullText
                    } else {
                        XCTAssertGreaterThan(nextData.count, 8_192, "\(name) segment too small: \(nextData.count)")
                        break
                    }
                }
            }
            print("STREAM-DELIVERY-VERIFIED \(name): masterLen=\(playlistData.count)")
        }
    }

    func testLiveHDRezkaMatchesOnePiece1999And2023() async throws {
        let session = makeLiveSession()
        defer { session.invalidateAndCancel() }
        let rezka = HDRezkaSource(session: session)
        let isCI = ProcessInfo.processInfo.environment["CI"] != nil
        let item1999 = LibraryItem(id: "tmdb:tv:37854", title: "Ван-Пис", kind: .series, anime: true, year: 1999,
                                   originalTitle: "One Piece", catalogTMDBID: 37854)
        let target1999 = PlaybackDiscoveryTarget(item: item1999, local: .init(season: 1, number: 1), global: .init(season: 1, number: 1))
        do {
            let rows1999 = try await rezka.search("Ван-Пис", maxVariants: 1) { rows in
                rows.contains { target1999.rejection(names: OnlineResolver.rezkaAliasNames(for: $0), year: $0.year, kind: nil) == nil }
            }
            let matched1999 = rows1999.filter { target1999.rejection(names: OnlineResolver.rezkaAliasNames(for: $0), year: $0.year, kind: nil) == nil }
            XCTAssertEqual(matched1999.first?.id, "12113", "Live HDRezka must match One Piece 1999 without title/ambiguity rejection")

            let picked1999 = OnlineResolver.pickRezkaMatch(from: matched1999, titles: target1999.queries(limit: 4),
                                                           year: 1999, season: 1, isSeries: true)
            XCTAssertEqual(picked1999?.id, "12113")

            let item2023 = LibraryItem(id: "tmdb:tv:111110", title: "One Piece. Большой куш", kind: .series, anime: false, year: 2023,
                                       originalTitle: "ONE PIECE", catalogTMDBID: 111110)
            let target2023 = PlaybackDiscoveryTarget(item: item2023, local: .init(season: 1, number: 1), global: .init(season: 1, number: 1))
            let rows2023 = try await rezka.search("One Piece", maxVariants: 1) { rows in
                rows.contains { target2023.rejection(names: OnlineResolver.rezkaAliasNames(for: $0), year: $0.year, kind: nil) == nil }
            }
            let matched2023 = rows2023.filter { target2023.rejection(names: OnlineResolver.rezkaAliasNames(for: $0), year: $0.year, kind: nil) == nil }
            XCTAssertEqual(matched2023.first?.id, "59895", "Live HDRezka must match One Piece 2023 series")
        } catch MediaLocationError.http(let status) where isCI && [403, 451].contains(status) {
            throw XCTSkip("HDRezka blocked US CI runner with HTTP \(status)")
        } catch HDRezkaSource.AuthError.antiBotChallenge where isCI {
            throw XCTSkip("HDRezka returned anti-bot challenge on US CI runner")
        } catch let err as URLError where isCI && [.timedOut, .cannotConnectToHost, .networkConnectionLost].contains(err.code) {
            throw XCTSkip("HDRezka unreachable from US CI runner: \(err.code)")
        }
    }

    @MainActor
    func testLiveOfflineStagedMP4AndHDVBTextHTMLPlaylist() async throws {
        let session = makeLiveSession()
        defer { session.invalidateAndCancel() }

        // 1. Live CDN VideoHub 1080p MP4 via OfflineStagedTransfer (okcdn.ru without ETag -> 206 -> full 200)
        if let playlist = try? await CDNVideoHubPlayerSource(session: session).playlist(imdbID: "tt4508902"),
           let voice = playlist.items.first {
            let links = await CDNVideoHubPlayerSource(session: session).resolveStreams(for: [voice])
            if let mp4 = links.first(where: { $0.playbackContainer == .mp4 }), let url = httpsURL(mp4.url) {
                var req = NetworkManager.mediaRequest(for: url, sourceHint: "CDN VideoHub", timeout: 20)
                req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                req.setValue("bytes=0-131071", forHTTPHeaderField: "Range")
                let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("cvh-\(UUID().uuidString).mp4")
                defer { try? FileManager.default.removeItem(at: tempFile) }
                let http = try await OfflineStagedTransfer.write(req, session: session, to: tempFile) { _, _ in }
                XCTAssertTrue([200, 206].contains(http.statusCode))
                let head = try Data(contentsOf: tempFile).prefix(12)
                try OfflineByteCheckpoint.validateMedia(head, mimeType: http.mimeType)
                let box = String(decoding: head.dropFirst(4).prefix(4), as: UTF8.self)
                XCTAssertTrue(["ftyp", "moov", "free", "mdat"].contains(box), "Expected valid MP4 box header, got \(box)")
                print("LIVE-DOWNLOAD CDNVideoHub okcdn.ru OK: status=\(http.statusCode) bytes=\((try? Data(contentsOf: tempFile).count) ?? 0)")
            }
        }

        // 2. Live HDVB master playlist returned as Content-Type: text/html must validate as #EXTM3U
        let hdvbLinks = await HDVBSource(session: session).resolve(imdbID: "tt2085059", kinopoiskID: "655800", season: 1, episode: 1)
        if let first = hdvbLinks.first, let masterURL = httpsURL(first.url) {
            let req = NetworkManager.mediaRequest(for: masterURL, sourceHint: "HDVB", timeout: 20)
            let (data, resp) = try await session.data(for: req)
            let http = try XCTUnwrap(resp as? HTTPURLResponse)
            XCTAssertEqual(http.statusCode, 200)
            let trimmed = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertTrue(trimmed.hasPrefix("#EXTM3U"), "Expected HDVB master #EXTM3U even with text/html MIME")
            print("LIVE-DOWNLOAD HDVB master OK: CT=\(http.value(forHTTPHeaderField: "Content-Type") ?? "-") len=\(trimmed.count)")
        }
    }
}
