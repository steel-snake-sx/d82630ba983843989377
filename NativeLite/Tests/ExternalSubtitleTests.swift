import Foundation
import XCTest
@testable import NativeLite

final class ExternalSubtitleTests: XCTestCase {
    func testTorrentHashReadsOnlyVerifiedBoundariesAndUsesLittleEndianWrappingSum() async throws {
        var reads: [Int64] = []
        let file = try await StremioSubtitleFile.fromVerifiedTorrentBytes(length: 200_000) { offset in
            reads.append(offset)
            var bytes = Data(repeating: 0, count: 65_536)
            if offset == 0 {
                bytes.replaceSubrange(0..<8, with: repeatElement(UInt8.max, count: 8))
            } else {
                bytes[1] = 1
            }
            return bytes
        }
        XCTAssertEqual(reads, [0, 134_464])
        XCTAssertEqual(file, StremioSubtitleFile(hash: "0000000000030e3f", bytes: 200_000))

        do {
            _ = try await StremioSubtitleFile.fromVerifiedTorrentBytes(length: 200_000) { offset in
                // Only the beginning is already verified. The lookup must fail
                // rather than substituting bytes from the middle of the file.
                if offset == 0 { return Data(repeating: 0, count: 65_536) }
                throw URLError(.resourceUnavailable)
            }
            XCTFail("Accepted a torrent without verified tail bytes")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .resourceUnavailable)
        }
    }

    func testHTTPMovieHashCancelsFullResponseBeforeReadingItsBody() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SubtitleRangeFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "https://no-range-stream.example/video.mp4"))
        let stopped = expectation(description: "Full response cancelled before it could send its body")
        SubtitleRangeFixture.observeCancellation { stopped.fulfill() }
        defer { SubtitleRangeFixture.observeCancellation(nil) }
        do {
            _ = try await StremioSubtitleFile.probe(url, headers: ["Referer": "https://provider.example/"],
                                                   sourceHint: "Fixture", session: session)
            XCTFail("A response with status 200 was accepted")
        } catch MediaLocationError.http(200) {
            await fulfillment(of: [stopped], timeout: 2)
        }
    }

    func testHTTPMovieHashUsesOnlyTwoExactRangesAndRejectsInvalidResponses() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SubtitleRangeFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let url = try XCTUnwrap(URL(string: "https://valid.example/video.mp4"))
        let file = try await StremioSubtitleFile.probe(url, headers: ["Referer": "https://provider.example/"],
                                                      sourceHint: "Fixture", session: session)
        XCTAssertEqual(file, StremioSubtitleFile(hash: "0000000000030d43", bytes: 200_000))

        for host in ["full-response", "wrong-range", "changed-file"] {
            let invalid = try XCTUnwrap(URL(string: "https://\(host).example/video.mp4"))
            do {
                _ = try await StremioSubtitleFile.probe(invalid, headers: ["Referer": "https://provider.example/"],
                                                       sourceHint: "Fixture", session: session)
                XCTFail("Accepted an invalid byte-range response: \(host)")
            } catch {
                XCTAssertTrue(error is MediaLocationError)
            }
        }
    }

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

    func testSubtitleIDFallbackRanksVerifiedHashAndFiltersConflictingEpisode() throws {
        let video = StremioReference(type: "series", itemID: "tt1234567:2:4")
        let endpoint = try StremioEndpoint("https://subtitles.example/settings/manifest.json")
        XCTAssertEqual(try endpoint.url(resource: "subtitles", type: video.type, id: video.itemID).absoluteString,
                       "https://subtitles.example/settings/subtitles/series/tt1234567%3A2%3A4.json")
        let data = Data(#"""
        {"subtitles":[
          {"id":"id","lang":"rus","episode":4,"season":2,"title":"Release.WEB","url":"https://subtitles.example/candidate"},
          {"id":"en","lang":"eng","url":"https://subtitles.example/english"},
          {"id":"wrong","lang":"rus","episode":4,"season":1,"url":"https://subtitles.example/wrong"},
          {"id":"hash","lang":"rus","moviehash":"abcdef1234567890","url":"https://subtitles.example/exact"}]}
        """#.utf8)
        let file = StremioSubtitleFile(hash: "abcdef1234567890", bytes: nil)
        let results = try StremioSource.decodeSubtitleResults(data, video: video, file: file, language: .any,
                                                              releaseName: "Release.WEB.mkv")
        let ranked = SubtitleSearchResult.tracks(from: results + results, excluding: [])
        XCTAssertEqual(ranked.map(\.url), ["https://subtitles.example/exact", "https://subtitles.example/candidate",
                                           "https://subtitles.example/english"])
        XCTAssertTrue(ranked[0].label.contains("Точный хеш"))
        XCTAssertTrue(ranked[1].label.contains("По ID"))
        let withoutFile = try StremioSource.decodeSubtitleResults(data, video: video, file: nil, language: .russian)
        XCTAssertEqual(withoutFile.map(\.match), [.identifier, .identifier])
    }

    func testRegionalLanguageAndLaterHashForSameSubtitleURL() throws {
        let data = Data(#"""
        {"subtitles":[
          {"id":"same","lang_code":"unknown","lang":"ru-RU","url":"https://subtitles.example/ru"},
          {"id":"same","lang_code":"RUS","url":"https://subtitles.example/ru","moviehash":"abcdef1234567890"},
          {"id":"uk","lang":"en_GB","url":"https://subtitles.example/en"}]}
        """#.utf8)
        let tracks = try StremioSource.decodeSubtitleResults(
            data, video: .init(type: "movie", itemID: "tt1234567"),
            file: .init(hash: "abcdef1234567890", bytes: nil), language: .any)
        XCTAssertEqual(tracks.map(\.language), [.russian, .russian, .english])
        let ranked = SubtitleSearchResult.tracks(from: tracks, excluding: [])
        XCTAssertEqual(ranked.map(\.language), [.russian, .english])
        XCTAssertTrue(ranked[0].label.contains("Точный хеш"))
    }

    func testUnhashedEpisodeOneRejectsEpisode101EvenWhenEndpointReturnedIt() throws {
        let data = Data(#"""
        {"subtitles":[
          {"lang":"eng","title":"101","url":"https://example.com/bare"},
          {"lang":"eng","movieReleaseName":"One Piece - 101 - Showdown","url":"https://example.com/wrong"},
          {"lang":"eng","movieReleaseName":"One Piece - 01 720p WEB-DL x264","url":"https://example.com/matching"},
          {"lang":"ru","subtitleFileName":"One.Piece.S01E101.ass","url":"https://example.com/wrong-explicit"},
          {"lang":"ru","subtitleFileName":"One.Piece.S01E01.ass","url":"https://example.com/matching-explicit"}]}
        """#.utf8)
        for id in ["kitsu:12:1", "tt1234567:1:1"] {
            let tracks = try StremioSource.decodeSubtitleResults(data, video: .init(type: "series", itemID: id),
                                                                  file: nil, language: .any)
            XCTAssertEqual(tracks.map(\.url), ["https://example.com/matching", "https://example.com/matching-explicit"])
        }
    }

    func testMetadataResultsDoNotWaitForTheHashProbeAndCancellingStopsIt() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SubtitleSearchFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let endpoint = try StremioEndpoint("https://subtitle-fixture.example/manifest.json")
        let search = ExternalSubtitleSearch(session: session, endpoints: [endpoint],
                                            directVideo: .init(type: "series", itemID: "tt1234567:2:4"), metadata: nil,
                                            language: .any, releaseName: nil, duration: 1400, suppliedHash: nil)
        let found = expectation(description: "ID results arrive before hash")
        let stopped = expectation(description: "Probe stops when caller leaves")
        let task = Task {
            for await update in search.updates(probe: {
                do { try await Task.sleep(for: .seconds(60)) } catch { stopped.fulfill() }
                return nil
            }) {
                guard case .tracks(let results) = update, !results.isEmpty else { continue }
                XCTAssertEqual(results.map(\.match), [.identifier, .identifier])
                XCTAssertEqual(results.map(\.language), [.russian, .english])
                found.fulfill()
            }
        }
        await fulfillment(of: [found], timeout: 4)
        task.cancel()
        await fulfillment(of: [stopped], timeout: 4)
        await task.value
    }

    func testAnime365RejectsConflictingSeasonIDAndAmbiguousText() throws {
        let data = Data(#"""
        [
          {"id":1,"myAnimeListId":10,"anilistId":20,"isActive":1,"year":2020,"type":"tv","numberOfEpisodes":12,"allTitles":["Local Part 2"]},
          {"id":2,"myAnimeListId":11,"anilistId":21,"isActive":1,"year":2020,"type":"tv","numberOfEpisodes":12,"allTitles":["Local Part 2"]},
          {"id":3,"isActive":1,"year":2020,"type":"tv","numberOfEpisodes":12,"allTitles":["Local Part 2"]},
          {"id":4,"isActive":1,"year":2020,"type":"tv","numberOfEpisodes":12,"allTitles":["Local Part 2"]}
        ]
        """#.utf8)
        let rows = try JSONDecoder().decode([Anime365SubtitleSource.Series].self, from: data)
        let release = PlaybackDiscoveryTarget(item: .init(id: "mal:anime:11", title: "Local Part 2", kind: .series,
                                                          year: 2020, episodeCount: 12),
                                               local: .init(season: 1, number: 4), global: .init(season: 2, number: 16))
        XCTAssertEqual(release.verifiedReleaseEpisode, 4)
        XCTAssertEqual(Anime365SubtitleSource.series(in: rows, release: release, anilistID: 21)?.series.id, 2)
        XCTAssertNil(Anime365SubtitleSource.series(in: [rows[0]], release: release, anilistID: 21))
        XCTAssertNil(Anime365SubtitleSource.series(in: Array(rows.suffix(2)), release: release, anilistID: 21))
        XCTAssertEqual(Anime365SubtitleSource.series(in: [rows[2]], release: release, anilistID: 21)?.match, .metadata)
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

    @MainActor
    func testASSRendererDrawsCyrillicAtAuthoredPositionsAndClearsBetweenCues() throws {
        let ass = #"""
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 640
        PlayResY: 360
        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Arial,28,&H0000FFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,1,0,2,10,10,10,1
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,{\an7\pos(40,30)}Привет
        Dialogue: 1,0:00:02.00,0:00:03.00,Default,,0,0,0,,{\an1\pos(80,320)}Мир
        """#
        let renderer = try ASSSubtitleRenderer(text: ass)
        let size = CGSize(width: 640, height: 360)
        XCTAssertNil(renderer.frame(at: 0, size: size))
        let top = try XCTUnwrap(renderer.frame(at: 1.25, size: size))
        let bottom = try XCTUnwrap(renderer.frame(at: 2.25, size: size))
        XCTAssertLessThan(top.rect.midY, 0.25)
        XCTAssertGreaterThan(bottom.rect.midY, 0.75)
        XCTAssertGreaterThan(top.image.width, 1)
        XCTAssertNil(renderer.frame(at: 3, size: size))
        XCTAssertNotNil(renderer.frame(at: 1.25, size: CGSize(width: 360, height: 203)))
    }

    func testSubtitleDecodingSupportsBOMAndWindowsCyrillic() throws {
        let srt = "1\n00:00:01,000 --> 00:00:02,000\nПривет\n"
        let wide = try XCTUnwrap(srt.data(using: .utf16))
        XCTAssertEqual(try ExternalSubtitleTimeline(data: wide).text(at: 1.1), "Привет")
        let legacy = try XCTUnwrap(srt.data(using: .windowsCP1251))
        XCTAssertEqual(try ExternalSubtitleTimeline(data: legacy, language: .russian).text(at: 1.1), "Привет")
    }

    @MainActor
    func testLegacySSAStyleAndPositionRenderWithLibass() throws {
        let ssa = #"""
        [Script Info]
        ScriptType: v4.00
        PlayResX: 640
        PlayResY: 360
        [V4 Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, TertiaryColour, BackColour, Bold, Italic, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, AlphaLevel, Encoding
        Style: Default,Arial,30,16777215,0,0,0,-1,0,1,2,1,10,10,10,10,0,1
        [Events]
        Format: Marked, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: Marked=0,0:00:01.00,0:00:02.00,Default,,0,0,0,,{\pos(320,40)}Субтитры
        """#
        XCTAssertTrue(ASSSubtitleRenderer.recognizes(ssa))
        let renderer = try ASSSubtitleRenderer(text: ssa)
        let size = CGSize(width: 640, height: 360)
        let frame = try XCTUnwrap(renderer.frame(at: 1.5, size: size))
        XCTAssertLessThan(frame.rect.midY, 0.3)
        XCTAssertGreaterThan(frame.image.width, 20)
        XCTAssertNil(renderer.frame(at: 2, size: size))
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

private final class SubtitleSearchFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "subtitle-fixture.example" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let json: String
        switch url.path {
        case "/manifest.json":
            json = #"{"id":"fixture","name":"Fixture","resources":["subtitles"],"types":["series"],"idPrefixes":["tt"]}"#
        case "/subtitles/series/tt1234567:2:4.json":
            json = #"{"subtitles":[{"lang":"rus","url":"https://tracks.example/ru.srt"},{"lang":"eng","url":"https://tracks.example/en.srt"}]}"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class SubtitleRangeFixture: URLProtocol {
    private static let lock = NSLock()
    private static var cancellation: (() -> Void)?

    static func observeCancellation(_ action: (() -> Void)?) {
        lock.withLock { cancellation = action }
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix(".example") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let range = request.value(forHTTPHeaderField: "Range")
        let first = range == "bytes=0-65535"
        guard request.value(forHTTPHeaderField: "Referer") == "https://provider.example/",
              first || (range == "bytes=134464-199999" && request.value(forHTTPHeaderField: "If-Range") == "\"v1\"") else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        if url.host == "no-range-stream.example" {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Length": "2000000000", "Content-Type": "video/mp4"
            ])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            return // Hold the body indefinitely; the reader must cancel at headers.
        }
        let wrongRange = url.host == "wrong-range.example"
        let tag = !first && url.host == "changed-file.example" ? "\"v2\"" : "\"v1\""
        let status = url.host == "full-response.example" ? 200 : 206
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Range": first || wrongRange ? "bytes 0-65535/200000" : "bytes 134464-199999/200000",
            "Content-Length": "65536", "Content-Type": "video/mp4", "ETag": tag
        ])!
        var data = Data(repeating: 0, count: 65_536)
        data[0] = first ? 1 : 2
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        if request.url?.host == "no-range-stream.example" {
            Self.lock.withLock { Self.cancellation }?()
        }
    }
}
