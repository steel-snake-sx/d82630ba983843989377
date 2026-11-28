import AVFoundation
import Metal
import SwiftUI
import UIKit
import XCTest
@testable import NativeLite

final class PlayerGeometryMediaTests: XCTestCase {
    @MainActor
    func testRealMP4PresentationKeepsPortraitStandardAndWideAspectRatios() async throws {
        // Pre-encoded H.264 Baseline frames keep simulator encoder timing out of the playback check.
        for size in [
            CGSize(width: 90, height: 160), CGSize(width: 160, height: 120),
            CGSize(width: 160, height: 90), CGSize(width: 192, height: 80)
        ] {
            try await checkPlayer(url: Self.clip(size), size: size)
        }
    }

    @MainActor
    func testLocalEpisodeAdvancesAfterVideoEndsAndPreservesSpeed() async throws {
        try await checkLocalEpisodeAdvance(immediate: false)
    }

    @MainActor
    func testZeroSecondCountdownAdvancesAtNaturalEndWithoutWaiting() async throws {
        try await checkLocalEpisodeAdvance(immediate: true)
    }

    @MainActor
    private func checkLocalEpisodeAdvance(immediate: Bool) async throws {
        let firstSize = CGSize(width: 160, height: 90)
        let secondSize = CGSize(width: 160, height: 120)
        let first = try Self.clip(firstSize)
        let second = try Self.clip(secondSize)
        let suite = "NativeLiteTests.local-episode-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: "auto_next_episode")
        defaults.set(immediate ? 0 : 1, forKey: "auto_next_duration")
        defer { defaults.removePersistentDomain(forName: suite) }

        let fixture = LocalEpisodes()
        let series = LibraryItem(id: "test:local-episode-transition", title: "Local playback", kind: .series)
        var firstContext = WatchContext(item: series, episodeID: "1", episodeLabel: "Episode 1", startingSpeed: 125)
        firstContext.nextEpisodeWithVariant = { [weak fixture] transition in
            guard let fixture else { return }
            fixture.transitions.append(transition)
            fixture.transitionStarted = .now
            transition.request?.finish()
            let context = WatchContext(item: series, episodeID: "2", episodeLabel: "Episode 2",
                                       startingSpeed: transition.speed)
            fixture.item = PlayerLaunchItem(url: second, title: series.title, subtitle: "Episode 2", position: 0, context: context)
        }
        fixture.item = PlayerLaunchItem(url: first, title: series.title, subtitle: "Episode 1", position: 0, context: firstContext)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        // The hosted XCTest window is outside the app's SwiftUI Scene.
        window.rootViewController = UIHostingController(rootView: LocalEpisodePresentation(fixture: fixture)
            .environment(\.scenePhase, .active)
            .defaultAppStorage(defaults))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
        }

        // Starting the engine on a cold simulator is separate from the
        // countdown. Measure the transition from the observed end of video.
        let playbackDeadline = ContinuousClock.now + .seconds(20)
        while fixture.firstEpisodeEnded == nil, ContinuousClock.now < playbackDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        let end = try XCTUnwrap(fixture.firstEpisodeEnded, "First episode did not reach the end")
        let transitionDeadline = end + .seconds(8)
        while fixture.transitionStarted == nil, ContinuousClock.now < transitionDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        let change = try XCTUnwrap(fixture.transitionStarted, "Countdown did not request the next episode")
        if immediate { XCTAssertLessThan(end.duration(to: change), .milliseconds(500)) }
        else { XCTAssertGreaterThanOrEqual(end.duration(to: change), .seconds(1)) }
        let transition = try XCTUnwrap(fixture.transitions.first, "First episode did not request the next episode")
        XCTAssertTrue(transition.automaticAdvance)
        XCTAssertEqual(transition.speed, 125)
        try await requireAdvancingVideo(in: window, size: secondSize)
        XCTAssertEqual(fixture.transitions.count, 1)
    }

    @MainActor
    func testLoopbackResumeAndSwitchRetainTheOldLaneUntilCommit() async throws {
        #if targetEnvironment(simulator)
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "KSPlayer's FFmpeg renderer requires Metal.")
        #endif
        let original = try Data(contentsOf: Self.clip(CGSize(width: 160, height: 90)))
        let replacement = try Data(contentsOf: Self.clip(CGSize(width: 160, height: 120)))
        let originalServer = TorrentHTTPServer(loader: RangeFixture(data: original),
                                               fileSize: Int64(original.count), fileExtension: "mp4")
        let originalURL = try await originalServer.start()
        defer { originalServer.stop() }
        let reachedCandidate = expectation(description: "Candidate FFmpeg reached the loopback route")
        let candidateSource = RangeFixture(data: replacement, blocked: true) { reachedCandidate.fulfill() }
        let replacementServer = TorrentHTTPServer(loader: candidateSource, fileSize: Int64(replacement.count), fileExtension: "mp4")
        let replacementURL = try await replacementServer.start()
        defer { replacementServer.stop() }

        let alternative = PlaybackAlternative(id: "replacement", title: "Replacement", url: replacementURL,
                                              voice: nil, quality: nil, subtitles: [])
        var releases = 0
        let playback = PlayerPlaybackSession(item: PlayerLaunchItem(
            url: originalURL, title: "Original", subtitle: nil, position: 0.7, context: nil,
            stop: { releases += 1; originalServer.stop() }
        ))
        playback.start()
        defer { playback.close() }
        try await requirePlayback("FFmpeg advances beyond the saved position") {
            playback.isReady && playback.times.current > 1
        }
        XCTAssertNil(playback.activePlayerItem, "The resume must succeed in the primary FFmpeg engine")
        let originalView = try XCTUnwrap(playback.videoView)
        playback.togglePlayback()
        try await requirePlayback("Original playback is paused") { !playback.isPlaying }
        playback.setSpeed(130)
        playback.setFill(true)
        playback.beginSwitch(to: alternative)
        await fulfillment(of: [reachedCandidate], timeout: 8)
        XCTAssertTrue(playback.videoView === originalView)
        XCTAssertEqual(releases, 0)
        playback.cancelSwitch()
        XCTAssertFalse(playback.isSwitching)
        await candidateSource.unblock()
        XCTAssertNil(playback.failure)
        XCTAssertTrue(playback.videoView === originalView)

        playback.seek(to: 1.4)
        playback.beginSwitch(to: alternative)
        try await requirePlayback("The second attempt commits the new stream") { !playback.isSwitching }
        XCTAssertEqual(playback.variant.url, replacementURL)
        XCTAssertFalse(playback.videoView === originalView)
        XCTAssertNil(playback.failure)
        XCTAssertFalse(playback.isPlaying)
        XCTAssertEqual(playback.times.current, 1.4, accuracy: 0.25)
        XCTAssertEqual(playback.speed, 130)
        XCTAssertTrue(playback.isFilling)
        XCTAssertEqual(releases, 1)
        playback.close()
        XCTAssertEqual(releases, 1)
    }

    @MainActor
    private func requirePlayback(_ description: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        guard condition() else {
            XCTFail(description)
            throw URLError(.timedOut)
        }
    }

    private static func clip(_ size: CGSize) throws -> URL {
        let name = "\(Int(size.width))x\(Int(size.height))"
        return try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "mp4", subdirectory: "GeometryFixtures"))
    }

    @MainActor
    private func requireAdvancingVideo(in window: UIWindow, size: CGSize) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        var firstItem: AVPlayerItem?
        var firstTime = 0.0
        while ContinuousClock.now < deadline {
            if let player = Self.displayedPlayer(in: window.layer, size: size),
               let item = player.currentItem, player.rate > 0 {
                let time = player.currentTime().seconds
                if time.isFinite {
                    if item !== firstItem {
                        firstItem = item
                        firstTime = time
                    } else if time >= firstTime + 0.25 {
                        XCTAssertEqual(player.rate, 1.25, accuracy: 0.025)
                        return
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTFail("No advancing AVPlayer video of size \(size)")
    }

    @MainActor
    private static func displayedPlayer(in layer: CALayer, size: CGSize) -> AVPlayer? {
        if let video = layer as? AVPlayerLayer, video.isReadyForDisplay,
           video.player?.currentItem?.presentationSize == size {
            return video.player
        }
        for child in layer.sublayers ?? [] {
            if let player = displayedPlayer(in: child, size: size) { return player }
        }
        return nil
    }

    @MainActor
    private func checkPlayer(url: URL, size: CGSize) async throws {
        let play = PlayerPlaybackSession(item: PlayerLaunchItem(url: url, title: "Пропорции", subtitle: nil, position: 0, context: nil))
        play.start()
        defer { play.close() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: PlayerVideoSurface(video: play.videoView)
            .frame(width: 320, height: 180))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
        }
        let layer = try XCTUnwrap(play.videoView?.layer as? AVPlayerLayer
            ?? play.videoView?.layer.sublayers?.compactMap { $0 as? AVPlayerLayer }.first)
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !(play.isReady && layer.isReadyForDisplay), play.failure == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        let failure = play.failure.map { String(describing: $0) } ?? "no playback error"
        XCTAssertTrue(play.isReady, "Could not prepare \(size): \(failure)")
        XCTAssertTrue(layer.isReadyForDisplay, "No visible frame for \(size)")
        XCTAssertEqual(layer.player?.currentItem?.presentationSize, size)
        XCTAssertEqual(layer.videoGravity, .resizeAspect)
        let viewport = CGRect(x: 0, y: 0, width: 320, height: 180)
        let fitted = AVMakeRect(aspectRatio: size, insideRect: viewport)
        XCTAssertEqual(layer.videoRect.width, fitted.width, accuracy: 1)
        XCTAssertEqual(layer.videoRect.height, fitted.height, accuracy: 1)
        XCTAssertEqual(layer.videoRect.midX, viewport.midX, accuracy: 1)
        XCTAssertEqual(layer.videoRect.midY, viewport.midY, accuracy: 1)
        play.setFill(true)
        XCTAssertEqual(layer.videoGravity, .resizeAspectFill)
        play.setFill(false)
        XCTAssertEqual(layer.videoGravity, .resizeAspect)
    }
}

private actor RangeFixture: TorrentChunkSource {
    let data: Data
    var blocked: Bool
    var onRead: (@Sendable () -> Void)?

    init(data: Data, blocked: Bool = false, onRead: (@Sendable () -> Void)? = nil) {
        self.data = data
        self.blocked = blocked
        self.onRead = onRead
    }

    func readChunk(offset: Int64, length: Int32, transfer _: UUID) async -> TorrentChunk {
        onRead?()
        onRead = nil
        guard !blocked else { return .pending }
        let start = Int(offset)
        guard start < data.count else { return .eof }
        return .data(data.subdata(in: start..<min(start + Int(length), data.count)))
    }

    nonisolated func endRead(_: UUID) {}

    func unblock() { blocked = false }
}

@MainActor
private final class LocalEpisodes: ObservableObject {
    @Published var item: PlayerLaunchItem?
    var transitions: [EpisodePlaybackTransition] = []
    var firstEpisodeEnded: ContinuousClock.Instant?
    var transitionStarted: ContinuousClock.Instant?
}

@MainActor
private struct LocalEpisodePresentation: View {
    @ObservedObject var fixture: LocalEpisodes

    var body: some View {
        ContinuousPlayerPresentation(item: $fixture.item, session: .shared, switchEpisode: { _ in
            XCTFail("Playback left the continuous player to replace the episode")
        }, reportProgress: { context, position, duration, _ in
            if context?.episodeID == "1", duration > 0, position >= duration, fixture.firstEpisodeEnded == nil {
                fixture.firstEpisodeEnded = .now
            }
        })
    }
}
