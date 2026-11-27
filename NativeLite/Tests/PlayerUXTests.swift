import SwiftUI
import XCTest
@testable import NativeLite

final class PlayerUXTests: XCTestCase {
    func testEpisodeTransportFallsBackToSeekingForStandaloneMovies() {
        XCTAssertEqual(PlayerSideButtonAction.seek.forPlayback(hasEpisodes: true), .seek)
        XCTAssertEqual(PlayerSideButtonAction.episodes.forPlayback(hasEpisodes: false), .seek)
        XCTAssertEqual(PlayerSideButtonAction.episodes.forPlayback(hasEpisodes: true), .episodes)
    }

    func testHiddenTransportUsesTheVisibleTargetWithRotatedSafeArea() {
        let portrait = PlayerUXRules.transportTarget(in: CGRect(x: 0, y: 44, width: 414, height: 818))
        XCTAssertEqual(portrait, CGRect(x: 175, y: 421, width: 64, height: 64))
        let landscape = PlayerUXRules.transportTarget(in: CGRect(x: 44, y: 0, width: 818, height: 414))
        XCTAssertEqual(landscape, CGRect(x: 421, y: 175, width: 64, height: 64))
        XCTAssertFalse(landscape.contains(CGPoint(x: landscape.midX + 56, y: landscape.midY)))
        XCTAssertTrue(landscape.contains(CGPoint(x: landscape.midX, y: landscape.midY)))
    }

    @MainActor
    func testDeclaredProviderContainersKeepExtensionlessVideoOnAVPlayer() throws {
        let url = try XCTUnwrap(URL(string: "https://media.example.org/video"))
        XCTAssertFalse(PlayerPlaybackSession.prefersFFmpeg(url, container: .mp4))
        XCTAssertFalse(PlayerPlaybackSession.prefersFFmpeg(url, container: .hls))
        XCTAssertTrue(PlayerPlaybackSession.prefersFFmpeg(url))

        let torrent = try XCTUnwrap(URL(string: "http://127.0.0.1:9010/video.mkv"))
        XCTAssertTrue(PlayerPlaybackSession.prefersFFmpeg(torrent, container: .mp4))
        XCTAssertFalse(PlayerPlaybackSession.prefersFFmpeg(URL(string: "http://127.0.0.1:9010/master.mp4")!, container: .mp4))
        XCTAssertTrue(PlayerPlaybackSession.prefersFFmpeg(URL(fileURLWithPath: "/offline/index.m3u8"), container: .hls))
    }

    @MainActor
    func testClosingBeforePreparationReleasesTransportOnlyOnce() throws {
        var releases = 0
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:9010/video.mkv"))
        let player = PlayerPlaybackSession(item: PlayerLaunchItem(
            url: url, title: "Видео", subtitle: nil, position: 0, context: nil, stop: { releases += 1 }
        ))
        player.close()
        player.start()
        player.close()
        XCTAssertEqual(releases, 1)
        XCTAssertNil(player.videoView)
        XCTAssertFalse(player.isReady)
    }

    @MainActor
    func testSubtitlePreferenceSurvivesRelaunchWithoutSavingSignedURL() throws {
        let suite = "subtitle-preference-tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        PlayerSubtitlePreferences.save(.external(.init(label: "Русский", url: "https://example.com/private?token=secret")),
                                       for: "title-a", to: defaults)
        PlayerSubtitlePreferences.save(.off, for: "title-b", to: defaults)
        let reloaded = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertEqual(PlayerSubtitlePreferences.load(for: "title-a", from: reloaded), .externalLabel("Русский"))
        XCTAssertEqual(PlayerSubtitlePreferences.load(for: "title-b", from: reloaded), .off)
        XCTAssertFalse(reloaded.dictionaryRepresentation().values.compactMap { $0 as? Data }
            .contains { String(decoding: $0, as: UTF8.self).contains("secret") })
    }

    func testLandscapeViewportUsesFullWindowAndRotatesControlInsets() {
        let screen = CGSize(width: 414, height: 896)
        let safe = EdgeInsets(top: 44, leading: 0, bottom: 34, trailing: 0)
        XCTAssertEqual(PlayerViewport.size(screen, rotatedBy: 1), CGSize(width: 896, height: 414))
        XCTAssertEqual(PlayerViewport.size(screen, rotatedBy: -1), CGSize(width: 896, height: 414))
        XCTAssertEqual(PlayerViewport.insets(safe, rotatedBy: 1),
                       EdgeInsets(top: 0, leading: 44, bottom: 0, trailing: 34))
        XCTAssertEqual(PlayerViewport.insets(safe, rotatedBy: -1),
                       EdgeInsets(top: 0, leading: 34, bottom: 0, trailing: 44))
    }

    func testLandscapePinchSnapsToTheScreenAndReverseRestoresFit() {
        let geometry = PlayerZoom.Geometry(viewport: CGSize(width: 896, height: 414),
                                           video: CGSize(width: 1920, height: 1080), landscape: true)
        let center = CGPoint(x: 0.5, y: 0.5)
        let magnifications: [CGFloat] = [1.04, 1.15, 1.8]
        for amount in magnifications {
            let outward = geometry.magnify(PlayerZoom(), by: amount, at: center)
            XCTAssertEqual(geometry.settled(outward, by: amount, wasFit: true, wasFill: false), .fill)
        }
        XCTAssertEqual(geometry.fitted.width * geometry.fillScale, 896, accuracy: 0.01)
        XCTAssertEqual(geometry.fitted.height * geometry.fillScale, 504, accuracy: 0.01)

        let filled = PlayerZoom(scale: geometry.fillScale)
        let detail = geometry.magnify(filled, by: 1.4, at: center)
        XCTAssertEqual(geometry.settled(detail, by: 1.4, wasFit: false, wasFill: true), .detail(detail))
        let inward = geometry.magnify(filled, by: 0.90, at: center)
        XCTAssertEqual(geometry.settled(inward, by: 0.90, wasFit: false, wasFill: true), .fit)
    }

    func testPortraitWideVideoFitsFullWidthAndCanZoomTowardAPoint() {
        let geometry = PlayerZoom.Geometry(viewport: CGSize(width: 414, height: 896),
                                           video: CGSize(width: 1920, height: 1080), landscape: false)
        XCTAssertEqual(geometry.fitted.width, 414, accuracy: 0.01)
        XCTAssertEqual(geometry.fitted.height, 232.875, accuracy: 0.01)
        XCTAssertEqual(geometry.fillScale, 1, accuracy: 0.01)

        let anchor = CGPoint(x: 0.8, y: 0.5)
        let detail = geometry.magnify(PlayerZoom(), by: 2, at: anchor)
        XCTAssertLessThan(detail.offset.width, 0)
        XCTAssertEqual(geometry.settled(detail, by: 2, wasFit: true, wasFill: false), .detail(detail))
        let deeper = geometry.magnify(detail, by: 2, at: anchor)
        XCTAssertEqual(deeper.scale, 4)
        let restored = geometry.magnify(deeper, by: 0.25, at: anchor)
        XCTAssertEqual(restored, PlayerZoom())
        XCTAssertEqual(geometry.settled(restored, by: 0.25, wasFit: false, wasFill: false), .fit)
    }

    func testRailAndFineSpeedUseTheSameUnsnappedRate() {
        let quick = PlayerUXRules.speed(100, adding: 25)
        let fine = PlayerUXRules.speed(quick, adding: 5)
        XCTAssertEqual(quick, 125)
        XCTAssertEqual(fine, 130)
        XCTAssertEqual(PlayerUXRules.speed(fine, adding: 25), 155)
        XCTAssertEqual(PlayerUXRules.speed(190, adding: 25), 200)
        XCTAssertEqual(PlayerUXRules.speed(55, adding: -25), 50)
        XCTAssertEqual(PlayerUXRules.quickSpeeds, [50, 75, 100, 125, 150, 175, 200])
        XCTAssertEqual(speedText(130), "1,30×")
    }

    func testSwitchPositionIsAbsoluteAndClampedToTheNewCut() {
        XCTAssertEqual(PlayerUXRules.absoluteTime(743.25, duration: 1_200), 743.25)
        XCTAssertEqual(PlayerUXRules.absoluteTime(743.25, duration: 600), 600)
        XCTAssertEqual(PlayerUXRules.absoluteTime(743.25, duration: 0), 743.25)
        XCTAssertEqual(PlayerUXRules.absoluteTime(.nan, duration: 600), 0)
        XCTAssertEqual(PlayerUXRules.absoluteTime(-10, duration: 600), 0)
    }

    func testPreparationSeeksInsideShorterCutAndKeepsAbsolutePositionForOtherCuts() {
        XCTAssertEqual(PlayerResumeRecovery.seekTime(743.25, duration: 600), 599.9, accuracy: 0.0001)
        XCTAssertEqual(PlayerResumeRecovery.seekTime(743.25, duration: 900), 743.25)
        XCTAssertEqual(PlayerResumeRecovery.seekTime(743.25, duration: 0), 743.25)
        XCTAssertEqual(PlayerResumeRecovery.seekTime(.nan, duration: 900), 0)
        XCTAssertEqual(PlayerResumeRecovery.seekTime(0, duration: 900), 0)
    }

    func testResumeConfirmationIgnoresNearZeroStartupTicks() {
        XCTAssertFalse(PlayerResumeRecovery.confirmsTick(0, target: 1))
        XCTAssertFalse(PlayerResumeRecovery.confirmsTick(3, target: 743.25))
        XCTAssertFalse(PlayerResumeRecovery.confirmsTick(.nan, target: 743.25))
        XCTAssertTrue(PlayerResumeRecovery.confirmsTick(743, target: 743.25))
        XCTAssertTrue(PlayerResumeRecovery.confirmsTick(744, target: 743.25))
    }

    func testLongEpisodeSearchIsExactForNumbersAndMatchesNames() {
        let episodes = Array(1...1_100)
        let query = "1049"
        XCTAssertEqual(episodes.filter {
            PlayerUXRules.episodeMatches(query, number: String($0), name: nil, label: "Серия \($0)")
        }, [1_049])
        XCTAssertEqual(PlayerUXRules.episodePages(episodes.count), 11)
        XCTAssertTrue(PlayerUXRules.episodeMatches(" 049,5 ", number: "49.5", name: nil, label: "Спецвыпуск"))
        XCTAssertTrue(PlayerUXRules.episodeMatches("1049", number: nil, name: nil, label: "Серия 1049 · Письмо"))
        XCTAssertTrue(PlayerUXRules.episodeMatches("письмо", number: "1049", name: "Письмо", label: "Спецвыпуск"))
        XCTAssertFalse(PlayerUXRules.episodeMatches("1049", number: "10490", name: nil, label: "Серия 10490"))
    }

    func testGravityPicksOneSideAndUsesLastOnAmbiguity() {
        typealias Direction = PlayerScreenDirection
        XCTAssertEqual(Direction.resolveLandscape(x: 0.92, y: 0.16, z: 0.08), .landscapeLeft)
        XCTAssertEqual(Direction.resolveLandscape(x: -0.94, y: -0.17, z: 0.10), .landscapeRight)
        XCTAssertEqual(Direction.resolveLandscape(x: 0.10, y: -0.98, z: 0), .landscapeRight)
        XCTAssertEqual(Direction.resolveLandscape(x: -0.41, y: 0.12, z: -0.90, otherwise: .landscapeLeft), .landscapeLeft)
        XCTAssertEqual(Direction.resolveLandscape(x: 0.71, y: 0.69, z: 0.08, otherwise: .landscapeRight), .landscapeRight)
        XCTAssertEqual(Direction.landscapeLeft.quarterTurns(relativeTo: .portrait), -1)
        XCTAssertEqual(Direction.landscapeRight.quarterTurns(relativeTo: .portrait), 1)
        XCTAssertEqual(Direction.portrait.quarterTurns(relativeTo: .landscapeLeft), 1)
        XCTAssertEqual(Direction.landscapeRight.quarterTurns(relativeTo: .landscapeRight), 0)
    }

    func testLandscapeFallbackSurvivesPreferenceReloadAndIgnoresPortrait() throws {
        let suite = "playback-orientation-tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preference = PlayerLandscapePreference(defaults: defaults)
        XCTAssertEqual(preference.last, .landscapeRight)

        preference.remember(.landscapeLeft)
        preference.remember(.portrait)
        let reloaded = PlayerLandscapePreference(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertEqual(reloaded.last, .landscapeLeft)
        XCTAssertEqual(PlayerScreenDirection.resolveLandscape(x: 0, y: 0, z: -1, otherwise: reloaded.last), .landscapeLeft)

        defaults.set("unrecognized", forKey: PlayerLandscapePreference.key)
        XCTAssertEqual(reloaded.last, .landscapeRight)
    }

    func testAutoNextCanKeepNamedVariantWithoutAnIdenticalURL() {
        let transition = EpisodePlaybackTransition(preference: nil, source: "HDRezka", voice: "StudioBand",
                                                   quality: "1080p Ultra", speed: 130)
        func stream(_ source: String, _ voice: String, _ quality: String) -> DetailVariant {
            DetailVariant(source: .online(name: source),
                          link: MediaLink(title: "Новый URL", url: "https://example.com/episode2.mp4",
                                          voice: voice, quality: quality))
        }
        XCTAssertTrue(transition.permits(stream("HDRezka", "studioband", "1080p Ultra")))
        XCTAssertFalse(transition.permits(stream("HDRezka", "studioband", "1080p")))
        XCTAssertFalse(transition.permits(stream("HDRezka", "Another dub", "1080p Ultra")))
        XCTAssertFalse(transition.permits(stream("Kodik", "studioband", "1080p Ultra")))
        XCTAssertEqual(transition.speed, 130)
    }

    func testLaunchRetainsOriginalStreamIdentityThroughLoopbackURL() {
        let original = URL(string: "https://media.example/movie.m3u8")!
        let local = URL(string: "http://127.0.0.1:10900/master.m3u8")!
        let subs = [ExternalSubtitle(label: "Русский", url: "https://media.example/subs.vtt")]
        let alternate = PlaybackAlternative(id: "720p", title: "Provider", url: original, voice: "Studio", quality: "720p",
                                            subtitles: subs, source: "Kodik", headers: ["Referer": "https://provider.example"])
        let item = PlayerLaunchItem(url: local, title: "Фильм", subtitle: nil, position: 145, context: nil,
                                    subtitles: subs, alternatives: [alternate], currentVoice: "Studio", currentQuality: "720p",
                                    headers: alternate.headers, originalURL: original, currentSource: "Kodik")
        XCTAssertEqual(item.url, local)
        XCTAssertEqual(item.initialVariant.url, original)
        XCTAssertEqual(item.initialVariant.headers, alternate.headers)
        XCTAssertEqual(item.initialVariant.subtitles, subs)
        XCTAssertTrue(item.initialVariant.sameVariant(as: alternate))
        var changed = alternate
        changed.source = "Another provider"
        XCTAssertFalse(item.initialVariant.sameVariant(as: changed))
    }
}
