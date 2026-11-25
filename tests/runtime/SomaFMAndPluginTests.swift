import AVFoundation
import XCTest
@testable import iLampa

// MARK: - SomaFM PLS Parser Tests (unit-tested without network)

final class SomaFMServiceTests: XCTestCase {

    // Test that the PLS parser extracts File1=, File2= URLs correctly
    func testPLSParserExtractsFileURLs() async throws {
        let plsText = """
        [playlist]
        numberofentries=3
        File1=https://ice1.somafm.com/groovesalad-128-mp3
        Title1=Groove Salad from SomaFM
        Length1=-1
        File2=https://ice2.somafm.com/groovesalad-128-mp3
        Title2=Groove Salad from SomaFM
        Length2=-1
        File3=https://ice3.somafm.com/groovesalad-128-mp3
        Title3=Groove Salad from SomaFM
        Length3=-1
        Version=2
        """

        XCTAssertEqual(SomaFMService.parsePLS(text: plsText).map(\.absoluteString), [
            "https://ice1.somafm.com/groovesalad-128-mp3",
            "https://ice2.somafm.com/groovesalad-128-mp3",
            "https://ice3.somafm.com/groovesalad-128-mp3"
        ])
    }

    func testPLSParserHandlesCaseInsensitiveFileKeys() {
        let plsText = """
        file1=https://stream.example.com/channel-128.mp3
        FILE2=https://stream2.example.com/channel-128.mp3
        """
        let urls = SomaFMService.parsePLS(text: plsText)
        XCTAssertEqual(urls.count, 2)
    }

    func testPLSParserIgnoresNonStreamLines() {
        let plsText = """
        [playlist]
        numberofentries=1
        File1=https://ice1.somafm.com/channel-128.mp3
        Title1=Some Title
        Length1=-1
        """
        XCTAssertEqual(SomaFMService.parsePLS(text: plsText).map(\.absoluteString),
                       ["https://ice1.somafm.com/channel-128.mp3"])
    }

    func testPLSParserRejectsInvalidURLs() {
        let plsText = """
        File1=not-a-valid-url
        File2=ftp://wrong-scheme.com/stream
        File3=https://valid.example.com/stream.mp3
        File4=https:missing-host
        FileName=https://wrong.example.com/not-a-stream.mp3
        File0=https://wrong.example.com/not-a-stream.mp3
        """
        XCTAssertEqual(SomaFMService.parsePLS(text: plsText).map(\.absoluteString),
                       ["https://valid.example.com/stream.mp3"])
    }

    // MARK: - RadioStation JSON Decoding

    func testRadioStationDecodesFromJSON() throws {
        let json = """
        {
            "id": "groovesalad",
            "title": "Groove Salad",
            "description": "A nicely chilled plate of ambient beats and grooves.",
            "genre": "ambient|chill|music",
            "largeimage": "https://somafm.com/img/groovesalad512.jpg",
            "listeners": 1234,
            "playlists": [
                {"url": "https://somafm.com/groovesalad320.pls", "quality": "highest", "format": "mp3"},
                {"url": "https://somafm.com/groovesalad.pls", "quality": "highest", "format": "aac"}
            ]
        }
        """.data(using: .utf8)!

        let station = try JSONDecoder().decode(RadioStation.self, from: json)
        XCTAssertEqual(station.id, "groovesalad")
        XCTAssertEqual(station.title, "Groove Salad")
        XCTAssertEqual(station.listeners, 1234)
        XCTAssertEqual(station.playlists.count, 2)
    }

    func testRadioStationGenreDisplay() throws {
        let json = """
        {
            "id": "test",
            "title": "Test",
            "description": "Test",
            "genre": "ambient|chill|electronic",
            "largeimage": "https://example.com/img.jpg",
            "listeners": 100,
            "playlists": []
        }
        """.data(using: .utf8)!

        let station = try JSONDecoder().decode(RadioStation.self, from: json)
        XCTAssertEqual(station.genreDisplay, "Ambient • Chill • Electronic")
    }

    func testRadioStationPreferredPlaylistSelectsHighest320k() throws {
        let json = """
        {
            "id": "test",
            "title": "Test",
            "description": "",
            "genre": "test",
            "largeimage": "",
            "listeners": 0,
            "playlists": [
                {"url": "https://somafm.com/test.pls", "quality": "high", "format": "mp3"},
                {"url": "https://somafm.com/test320.pls", "quality": "highest", "format": "mp3"},
                {"url": "https://somafm.com/test.pls", "quality": "highest", "format": "aac"}
            ]
        }
        """.data(using: .utf8)!

        let station = try JSONDecoder().decode(RadioStation.self, from: json)
        // Should prefer the 320.pls URL
        XCTAssertEqual(station.preferredPlaylist?.url, "https://somafm.com/test320.pls")
    }

    func testSomaFMChannelsResponseDecodes() throws {
        let json = """
        {
            "channels": [
                {
                    "id": "groovesalad",
                    "title": "Groove Salad",
                    "description": "Ambient beats",
                    "genre": "ambient",
                    "largeimage": "https://somafm.com/img/groovesalad512.jpg",
                    "listeners": 500,
                    "playlists": [
                        {"url": "https://somafm.com/groovesalad.pls", "quality": "highest", "format": "mp3"}
                    ]
                }
            ]
        }
        """.data(using: .utf8)!

        let response = try JSONDecoder().decode(SomaFMChannelsResponse.self, from: json)
        XCTAssertEqual(response.channels.count, 1)
        XCTAssertEqual(response.channels[0].id, "groovesalad")
    }

    func testLoadsCatalogFallbackAndResolvesOnlySuccessfulStationPlaylist() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SomaFMHTTPFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let service = SomaFMService(session: session)
        let channels = try await service.channels()
        XCTAssertEqual(channels.map(\.id), ["good", "unavailable"])
        let good = try XCTUnwrap(channels.first { $0.id == "good" })
        let urls = try await service.resolveStreamURLs(for: good)
        XCTAssertEqual(urls.map(\.absoluteString), ["https://fixture.invalid/selected.mp3"])
        let unavailable = try XCTUnwrap(channels.first { $0.id == "unavailable" })
        do {
            _ = try await service.resolveStreamURLs(for: unavailable)
            XCTFail("A failed HTTP response is not a playable station even if its body resembles PLS")
        } catch SomaFMError.plsParseFailure(let url) {
            XCTAssertEqual(url, "https://somafm.com/unavailable.pls")
        }
    }
}

private final class SomaFMHTTPFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let status: Int
        let body: String
        switch url.absoluteString {
        case "https://somafm.com/channels.json":
            status = 200
            body = """
            {"channels":[
              {"id":"unavailable","listeners":10,"playlists":[{"url":"https://somafm.com/unavailable.pls","quality":"highest","format":"mp3"}]},
              {"id":"good","listeners":"20","playlists":[
                {"url":"https://somafm.com/good.pls","quality":"high","format":"mp3"},
                {"url":"https://somafm.com/good320.pls","quality":"highest","format":"mp3"}]}
            ]}
            """
        case "https://somafm.com/good320.pls":
            status = 200
            body = "[playlist]\r\nFile1=https://fixture.invalid/selected.mp3\r\n"
        case "https://somafm.com/unavailable.pls":
            status = 503
            body = "[playlist]\nFile1=https://fixture.invalid/should-not-play.mp3"
        default:
            status = 503
            body = ""
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
final class RadioStationPlaybackTests: XCTestCase {
    private func station(_ id: String) -> RadioStation {
        RadioStation(id: id, title: id, description: "", genre: "ambient", largeimage: "", listeners: 0, playlists: [])
    }

    func testSlowSelectionCannotReplaceLatestStationOrRestartAfterStop() async throws {
        let first = station("first")
        let second = station("second")
        let third = station("third")
        let url = URL(fileURLWithPath: "/unused-radio-selection-fixture.caf")
        let player = RadioPlayerModel(playbackController: PlayerPlaybackController(deactivateAudio: {}),
                                      installRemoteControls: false, activateAudio: {}, publishNowPlaying: { _ in })
        let started = ["first", "second", "third"].reduce(into: [String: XCTestExpectation]()) {
            $0[$1] = expectation(description: "\($1) requested")
        }
        var replies: [String: CheckedContinuation<[URL], Never>] = [:]
        let selection = RadioStationSelection { station in
            await withCheckedContinuation { continuation in
                replies[station.id] = continuation
                started[station.id]?.fulfill()
            }
        }
        defer {
            selection.cancel()
            for reply in replies.values { reply.resume(returning: [url]) }
            player.stop()
        }
        let older = try XCTUnwrap(selection.select(first, player: player))
        await fulfillment(of: [try XCTUnwrap(started[first.id])], timeout: 5)
        let newer = try XCTUnwrap(selection.select(second, player: player))
        await fulfillment(of: [try XCTUnwrap(started[second.id])], timeout: 5)
        XCTAssertTrue(older.isCancelled)
        XCTAssertEqual(selection.loadingStationID, second.id)
        try XCTUnwrap(replies.removeValue(forKey: second.id)).resume(returning: [url])
        await newer.value
        let selectedItem = try XCTUnwrap(player.playerItem)
        XCTAssertEqual(player.currentStation?.id, second.id)
        try XCTUnwrap(replies.removeValue(forKey: first.id)).resume(returning: [url])
        await older.value
        XCTAssertEqual(player.currentStation?.id, second.id)
        XCTAssertTrue(player.playerItem === selectedItem, "The obsolete result must not reinstall the player item")
        XCTAssertNil(selection.loadingStationID)

        let pending = try XCTUnwrap(selection.select(third, player: player))
        await fulfillment(of: [try XCTUnwrap(started[third.id])], timeout: 5)
        selection.cancel()
        player.stop()
        try XCTUnwrap(replies.removeValue(forKey: third.id)).resume(returning: [url])
        await pending.value
        XCTAssertNil(player.currentStation)
        XCTAssertNil(player.playerItem)
        XCTAssertNil(selection.loadingStationID)
        XCTAssertNil(selection.errorMessage)
    }

    func testResolutionFailureIsReportedWithoutInstallingPlayerItem() async throws {
        let player = RadioPlayerModel(installRemoteControls: false, publishNowPlaying: { _ in })
        let selection = RadioStationSelection { _ in throw URLError(.notConnectedToInternet) }
        let task = try XCTUnwrap(selection.select(station("offline"), player: player))
        await task.value
        XCTAssertNotNil(selection.errorMessage)
        XCTAssertNil(selection.loadingStationID)
        XCTAssertNil(player.playerItem)
        selection.dismissError()
        XCTAssertNil(selection.errorMessage)
    }

    func testRadioPlayerAdvancesBothSelectedTracksAndStops() async throws {
        let firstURL = try PlayerStateIntegrationTests.makeIndependentFixture()
        defer { try? FileManager.default.removeItem(at: firstURL) }
        let secondURL = try PlayerStateIntegrationTests.makeIndependentFixture()
        defer { try? FileManager.default.removeItem(at: secondURL) }
        let first = station("first")
        let second = station("second")
        let player = RadioPlayerModel(installRemoteControls: false, publishNowPlaying: { _ in })
        let selection = RadioStationSelection { [$0.id == first.id ? firstURL : secondURL] }
        defer { selection.cancel(); player.stop() }

        let initial = try await selectAndWaitForAudio(first, url: firstURL, selection: selection, radio: player)
        let replacement = try await selectAndWaitForAudio(second, url: secondURL, selection: selection, radio: player)
        XCTAssertFalse(initial === replacement)
        XCTAssertNil(initial.currentItem, "Switching stations tears down the previous player")
        player.stop()
        XCTAssertNil(replacement.currentItem)
        XCTAssertNil(player.currentStation)
        XCTAssertFalse(player.isPlaying)
    }

    private func selectAndWaitForAudio(_ station: RadioStation, url: URL, selection: RadioStationSelection,
                                       radio: RadioPlayerModel) async throws -> AVPlayer {
        let task = try XCTUnwrap(selection.select(station, player: radio))
        await task.value
        XCTAssertEqual(radio.currentStation?.id, station.id)
        let player = try XCTUnwrap(radio.player)
        XCTAssertEqual((player.currentItem?.asset as? AVURLAsset)?.url, url)
        let advanced = expectation(description: "\(station.title) audio clock advances")
        advanced.assertForOverFulfill = false
        let token = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) {
            if CMTimeGetSeconds($0) > 0.2 { advanced.fulfill() }
        }
        defer { player.removeTimeObserver(token) }
        await fulfillment(of: [advanced], timeout: 15)
        XCTAssertEqual(player.currentItem?.status, .readyToPlay)
        return player
    }
}

// MARK: - Plugin Collision Tests

final class PluginCollisionTests: XCTestCase {

    func testNoDuplicatesReturnsEmptyReport() {
        let policy = PluginCollisionPolicy.self
        let result = policy.resolveCollisions(in: [])
        XCTAssertTrue(result.isEmpty)
    }

    func testSameComponentIdDetected() {
        let bundled = LampaPluginRecord(url: URL(string: "bundled://plugins/online_mod.js")!,
                                        name: "Онлайн-мод (встроенный)", origin: .bundled, lifecycleState: .active)
        let remote = LampaPluginRecord(url: URL(string: "https://nb557.github.io/plugins/online_mod.js")!,
                                       name: "Online Mod Remote", origin: .communityRemote, lifecycleState: .active)

        let reports = PluginCollisionPolicy.resolveCollisions(in: [bundled, remote])

        // Should report a collision
        XCTAssertFalse(reports.isEmpty, "Expected collision between bundled and remote online_mod")

        if let report = reports.first {
            // Bundled should win
            XCTAssertEqual(report.winner.origin, .bundled, "Bundled plugin should win")
            XCTAssertEqual(report.loser.urlString, "https://nb557.github.io/plugins/online_mod.js")
        }
    }

    func testNoCollisionWithDistinctPlugins() {
        let somaFM = LampaPluginRecord(url: URL(string: "bundled://plugins/soma.js")!, name: "SomaFM", origin: .bundled)
        let anilibria = LampaPluginRecord(url: URL(string: "https://example.com/anilibria.js")!, name: "AniLibria Plugin", origin: .communityRemote)

        let reports = PluginCollisionPolicy.resolveCollisions(in: [somaFM, anilibria])
        XCTAssertTrue(reports.isEmpty, "No collision expected between distinct plugins")
    }

    func testSimilarNamesAndQueryStringsDoNotClaimNativeAdaptersOrDisablePlugins() {
        let urls = [
            "https://soma.example.test/plugins/catalog.js",
            "https://example.test/online.js",
            "https://example.test/radio.js?next=online_mod",
            "https://tsynik.github.io/lampa/soma.js?variant=unreviewed"
        ]
        let plugins = (urls + [PluginAdapterIdentity.bundledOnlineModURL, PluginAdapterIdentity.bundledSomaURL])
            .map { LampaPluginRecord(url: URL(string: $0)!, name: "Soma or Online Mod", lifecycleState: .active) }
        for url in urls {
            XCTAssertFalse(PluginAdapterIdentity.isSomaFM(url))
            XCTAssertFalse(PluginAdapterIdentity.isOnlineMod(url))
        }
        XCTAssertTrue(PluginCollisionPolicy.resolveCollisions(in: plugins).isEmpty)
    }
}

// MARK: - OnlineMod Status & Headless Bridge Gate Tests

@MainActor
final class OnlineModStatusTests: XCTestCase {

    func testOnlineModMapsStableNavigationIdentityAndPreservesFolders() {
        let item = MediaItem(id: 1, title: "Film", name: nil, originalTitle: nil, originalName: nil,
                             overview: nil, posterPath: nil, backdropPath: nil, mediaType: "movie",
                             releaseDate: nil, firstAirDate: nil, voteAverage: nil, voteCount: nil, genreIds: nil)
        let request = UUID()
        let row = DiscoveredLampaSource(index: 1, title: "Edition", quality: "1080p", isFolder: false, rowToken: "42", voice: "Dub")
        let folder = DiscoveredLampaSource(index: 0, title: "Alternative", quality: "2024", isFolder: true, rowToken: "41", isAlternative: true)
        let unknown = DiscoveredLampaSource(index: 2, title: "Unknown", quality: "", isFolder: false)
        let mapped = OnlineModSourceProvider.mapDiscoveredSources([folder, row, unknown], item: item, season: nil, episode: nil, balancer: "Test", requestId: request)
        XCTAssertEqual(mapped.count, 2)
        XCTAssertTrue(mapped[0].isNavigationFolder)
        XCTAssertTrue(mapped[0].isAlternativeTitle)
        XCTAssertEqual(mapped[0].title, "Alternative")
        XCTAssertEqual(mapped[0].quality, "2024")
        XCTAssertEqual(mapped[0].discoveryRowToken, "41")
        XCTAssertFalse(mapped[1].isNavigationFolder)
        XCTAssertEqual(mapped[1].studioName, "Dub")
        XCTAssertEqual(mapped[1].title, "Edition")
        XCTAssertEqual(mapped[1].discoveryRowIndex, 1)
        XCTAssertTrue(mapped[1].streamUrl.isEmpty)
        let moved = DiscoveredLampaSource(index: 0, title: "Edition", quality: "1080p", isFolder: false, rowToken: "42", voice: "Dub")
        let remapped = OnlineModSourceProvider.mapDiscoveredSources([moved], item: item, season: nil, episode: nil, balancer: "Test", requestId: request)
        XCTAssertEqual(mapped[1].id, remapped[0].id)
        XCTAssertNotEqual(mapped[1].id, OnlineModSourceProvider.mapDiscoveredSources([moved], item: item, season: nil, episode: nil, balancer: "Test", requestId: UUID())[0].id)
    }

    func testOnlineModReturnsEmptySourcesWhenNoBridgeAvailable() async throws {
        let provider = OnlineModSourceProvider()
        let item = MediaItem(id: 1, title: "Black Doves", name: nil, originalTitle: nil, originalName: nil,
                             overview: nil, posterPath: nil, backdropPath: nil, mediaType: "movie",
                             releaseDate: nil, firstAirDate: nil, voteAverage: nil, voteCount: nil, genreIds: nil)
        // Host has not executed search or bridge is idle
        let sources = try await provider.resolveSources(for: item, season: nil, episode: nil)
        XCTAssertTrue(sources.isEmpty, "OnlineMod must not invent results when bridge is idle")
    }

    func testOnlineModCannotResolveDirectly() {
        let provider = OnlineModSourceProvider()
        XCTAssertFalse(provider.canResolveDirectly,
                        "Online Mod requires headless source discovery; canResolveDirectly must be false")
    }

    func testVerificationTestReturnsHonestMessage() async {
        let provider = OnlineModSourceProvider()
        let (_, message, _) = await provider.runVerificationTest()
        // The message must not instruct user to open Lampa web UI
        XCTAssertFalse(message.contains("Выберите источник в Lampa"),
                       "Message must not direct user to Lampa as primary path")
    }

    func testHeadlessSelectionGateAllowsBackgroundBridge() {
        var gate = PlaybackSelectionGate()
        let selected = PlaybackSelectionGate.Selection(
            requestID: "req-headless-1",
            canonicalID: "tmdb:movie:550",
            mediaType: "movie",
            pluginID: "online_mod",
            context: "headless_native_bridge",
            generation: 1,
            createdAt: Date()
        )
        // In background (isVisible == false)
        gate.select(selected, isVisible: false)
        XCTAssertNotNil(gate.pending, "Headless selection must be accepted even when host is not visible")

        let play = PlayPayload(
            url: "https://media.example.test/stream.m3u8",
            title: "Fight Club",
            canonicalId: "tmdb:movie:550",
            mediaType: "movie",
            season: nil,
            episode: nil,
            currentStudio: nil,
            pluginId: "online_mod",
            requestId: "req-headless-1",
            selectionContext: "headless_native_bridge"
        )

        let consumed = gate.consume(play, generation: 1, isVisible: false, now: Date())
        XCTAssertTrue(consumed, "PlaybackSelectionGate must consume headless_native_bridge selection")
        XCTAssertNil(gate.pending)
    }
}
