import SwiftUI
import XCTest
@testable import NativeLite

final class PlayerUXTests: XCTestCase {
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

    func testResumeRetriesTheSameEngineBeforeOneAlternate() throws {
        let primary = try XCTUnwrap(PlayerResumeRecovery(position: 743.25))
        XCTAssertEqual(primary.retry(afterSeekFailure: true), .reopenSameEngine)
        XCTAssertEqual(primary.retry(afterSeekFailure: false), .useAlternateEngine)
        XCTAssertEqual(primary.target(duration: 600), 600)

        let reopened = try XCTUnwrap(PlayerResumeRecovery(position: primary.position, stage: .sameEngineRetry))
        XCTAssertEqual(reopened.target(duration: 900), 743.25)
        XCTAssertEqual(reopened.retry(afterSeekFailure: true), .useAlternateEngine)
        XCTAssertEqual(reopened.retry(afterSeekFailure: false), .useAlternateEngine)

        let alternate = try XCTUnwrap(PlayerResumeRecovery(position: reopened.position, stage: .alternateEngine))
        XCTAssertEqual(alternate.position, 743.25)
        XCTAssertNil(alternate.retry(afterSeekFailure: true))
        XCTAssertNil(alternate.retry(afterSeekFailure: false))
        XCTAssertNil(PlayerResumeRecovery(position: 0))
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
