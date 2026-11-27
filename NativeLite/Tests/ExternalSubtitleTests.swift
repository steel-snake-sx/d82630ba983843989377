import Foundation
import XCTest
@testable import NativeLite

final class ExternalSubtitleTests: XCTestCase {
    func testStremioSubtitleLookupsRejectIDOnlyAndWrongReleaseResults() throws {
        let media = Data(#"{"streams":[{"url":"https://test.example/file.mp4","behaviorHints":{"videoHash":"ABCDEF1234567890","videoSize":123456}}]}"#.utf8)
        let file = try XCTUnwrap(StremioSource.decodeStreams(media).first?.subtitleFile)
        let endpoint = try StremioEndpoint("https://subtitles.example/settings/manifest.json")
        let url = try endpoint.url(resource: "subtitles", type: "series", id: "kitsu:123:2", subtitleFile: file)
        XCTAssertEqual(url.absoluteString, "https://subtitles.example/settings/subtitles/series/kitsu%3A123%3A2/videoHash=abcdef1234567890&videoSize=123456.json")
        let data = Data("""
        {"subtitles":[
          {"lang":"rus","url":"https://subtitles.example/one","moviehash":"ABCDEF1234567890"},
          {"lang":"rus","url":"https://subtitles.example/one","moviehash":"abcdef1234567890"},
          {"lang":"eng","url":"https://subtitles.example/english","moviehash":"abcdef1234567890"},
          {"lang":"rus","url":"https://subtitles.example/unknown","moviehash":null},
          {"lang":"rus","url":"https://subtitles.example/wrong","moviehash":"0000000000000001"},
          {"lang":"rus","url":"http://subtitles.example/insecure","moviehash":"abcdef1234567890"},{}]}
        """.utf8)
        XCTAssertEqual(try StremioSource.decodeMatchingSubtitles(data, file: file, language: .russian).map(\.url),
                       ["https://subtitles.example/one"])
        XCTAssertEqual(try StremioSource.decodeMatchingSubtitles(data, file: file, language: .any).count, 2)
    }

    func testVTTParsesCueIdentifiersSettingsAndOverlapsAsPlainText() throws {
        let vtt = """
        WEBVTT

        NOTE not a cue
        00:00:00.000 --> 00:00:10.000
        Ignore

        episode-1
        00:00:02.125 --> 00:00:05.000 align:start
        <i>Hello</i> &amp; goodbye

        00:04.000 --> 00:06.000
        Two
        """
        let timeline = try ExternalSubtitleTimeline(data: Data(vtt.utf8))
        XCTAssertNil(timeline.text(at: 0))
        XCTAssertEqual(timeline.text(at: 2.125), "Hello & goodbye")
        XCTAssertEqual(timeline.text(at: 4), "Hello & goodbye\nTwo")
        XCTAssertEqual(timeline.text(at: 5), "Two")
        XCTAssertNil(timeline.text(at: 6))
        XCTAssertNil(timeline.text(at: .nan))
    }

    func testSRTParsesCommaTimestampsAndRejectsInvalidInput() throws {
        let srt = "\u{FEFF}1\r\n00:01:02,250 --> 00:01:03,000\r\nСерия\r\n"
        let timeline = try ExternalSubtitleTimeline(data: Data(srt.utf8))
        XCTAssertEqual(timeline.text(at: 62.5), "Серия")
        XCTAssertNil(timeline.text(at: 63))
        XCTAssertThrowsError(try ExternalSubtitleTimeline(data: Data("<html>Error</html>".utf8)))
        XCTAssertThrowsError(try ExternalSubtitleTimeline(data: Data(repeating: 0, count: 1024 * 1024 + 1)))
    }

    func testPlaybackOnlyExposesHTTPSSubtitlesOnce() {
        let reliable = ExternalSubtitle(label: "en", url: "https://test.example/dialog.vtt")
        let link = MediaLink(title: "Source", url: "https://test.example/media.mp4", externalSubtitles: [
            reliable, reliable, .init(label: "es", url: "http://test.example/insecure.srt"),
            .init(label: "  ", url: "https://test.example/missing-language.vtt")
        ])
        XCTAssertEqual(link.nativeSubtitles, [reliable])
    }

    func testASSLoadsDialogueAndIgnoresVectorDrawings() throws {
        let ass = #"""
        [Script Info]
        Title: Fixture
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:02.25,0:00:04.50,Default,,0,0,0,,{\i1}Привет, мир\NВторая строка
        Dialogue: 0,0:00:02.00,0:00:05.00,Default,,0,0,0,,{\p1}m 0 0 l 50 50
        """#
        let timeline = try ExternalSubtitleTimeline(data: Data(ass.utf8))
        XCTAssertNil(timeline.text(at: 2))
        XCTAssertEqual(timeline.text(at: 2.25), "Привет, мир\nВторая строка")
        XCTAssertNil(timeline.text(at: 4.5))
        XCTAssertThrowsError(try ExternalSubtitleTimeline(data: Data("[Script Info]".utf8)))
    }

    func testStremioCustomIDsAndContinuityStayScopedToOneEndpoint() throws {
        let a = try StremioEndpoint("https://test.example/personal-a/manifest.json")
        let b = try StremioEndpoint("https://test.example/personal-b/manifest.json")
        let first = StremioReference(type: "series", itemID: "custom:same", scope: a.identity)
        let second = StremioReference(type: "series", itemID: "custom:same", scope: b.identity)
        XCTAssertNotEqual(first.catalogID, second.catalogID)
        XCTAssertEqual(first.allowedEndpoints([b, a]), [a])
        XCTAssertTrue(StremioReference(type: "series", itemID: "custom:same").allowedEndpoints([a, b]).isEmpty)
        XCTAssertEqual(StremioReference(type: "series", itemID: "tt1234567").allowedEndpoints([a, b]), [a, b])

        let data = Data(#"{"streams":[{"url":"https://test.example/episode1.mp4","title":"Episode 1","behaviorHints":{"bingeGroup":"cut-a"}}]}"#.utf8)
        let link = try XCTUnwrap(StremioSource.decodeStreams(data).first)
        XCTAssertEqual(link.continuityID, "cut-a")
        XCTAssertNotNil(PlaybackVariantPreference(source: .addon(manifestDigest: a.identity), link: link,
                                                   continuityID: link.continuityID))
    }
}
