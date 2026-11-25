import XCTest
@testable import NativeLite

final class StremioStreamIntegrationTests: XCTestCase {
    func testUnrelatedMalformedRowsDoNotDiscardPlayableStreams() throws {
        let links = try StremioSource.decodeStreams(Data("""
        {"streams":[
          null,
          {"url":"https://video.example/opaque-url?signature=fixture","behaviorHints":{"notWebReady":true,"bingeGroup":"test"}},
          {"url":"https://video.example/requires-headers.mp4","behaviorHints":{"proxyHeaders":"malformed"}},
          {"url":"https://video.example/also-requires-headers.mp4","behaviorHints":{"proxyHeaders":{"request":{"Authorization":"fixture"}}}},
          {"url":"file:///private/fixture.torrent"},
          {"ytId":"fixture"},
          {"externalUrl":"https://video.example/watch"},
          {"name":3,"description":"1080p","url":"https://video.example/other.m3u8","fileIdx":"not used for HTTPS"}
        ]}
        """.utf8))
        XCTAssertEqual(links.map(\.url), ["https://video.example/opaque-url?signature=fixture",
                                         "https://video.example/other.m3u8"])
        XCTAssertEqual(links.last?.quality, "1080p")
        XCTAssertThrowsError(try StremioSource.decodeStreams(Data(#"{"streams":{}}"#.utf8)))
    }

    func testTorrentLocationsKeepExactOriginalIndex() throws {
        let hash = String(repeating: "a", count: 40)
        let links = try StremioSource.decodeStreams(Data("""
        {"streams":[
          {"url":"magnet:?xt=urn:btih:\(hash)","fileIdx":3},
          {"url":"https://video.example/film.TORRENT?auth=fixture","fileIdx":0},
          {"url":"https://video.example/invalid.torrent","fileIdx":-1},
          {"infoHash":"\(hash)","fileIdx":"0"},
          {"infoHash":"\(hash)","fileIdx":2147483648},
          {"infoHash":"\(hash)","fileIdx":null}
        ]}
        """.utf8))
        XCTAssertEqual(links.map(\.torrentFileIndex), [3, 0, nil])
        for link in links {
            guard case .torrent = try PlaybackLocation(link.url) else { return XCTFail("Expected a local engine URL") }
        }
    }

    func testHashStreamTranslatesSupportedTrackersWithoutInjectingMagnetOptions() throws {
        let hash = String(repeating: "AB", count: 20)
        let otherHash = String(repeating: "cd", count: 20)
        let links = try StremioSource.decodeStreams(Data("""
        {"streams":[{"infoHash":"\(hash)","fileIdx":1,"sources":[
          "tracker:udp://tracker.example:6969/announce",
          "tracker:http://tracker.example/announce?pass=fixture%2Fa&xt=urn:btih:\(otherHash)",
          "tracker:udp://tracker.example:6969/announce",
          "tracker:https://tracker.example/announce",
          "tracker:http://user:pass@tracker.example/announce",
          "tracker:udp://tracker.example/announce",
          "tracker:ftp://tracker.example/announce",
          "dht:\(hash)",null
        ]}]}
        """.utf8))
        let link = try XCTUnwrap(links.first)
        let items = try XCTUnwrap(URLComponents(string: link.url)?.queryItems)
        XCTAssertEqual(items.map(\.name), ["xt", "tr", "tr"])
        XCTAssertEqual(items.compactMap(\.value), [
            "urn:btih:\(hash.lowercased())", "udp://tracker.example:6969/announce",
            "http://tracker.example/announce?pass=fixture%2Fa&xt=urn:btih:\(otherHash)"
        ])
        XCTAssertEqual(link.torrentFileIndex, 1)
    }

    func testInlineSubtitlesUseHTTPSAndLabelsForDirectAndTorrentStreams() throws {
        let hash = String(repeating: "a", count: 40)
        let links = try StremioSource.decodeStreams(Data("""
        {"streams":[
          {"url":"https://video.example/fixture.mp4","subtitles":[
            {"url":"https://video.example/eng.vtt","lang":"eng","label":" English [CC] "},
            {"url":"https://video.example/eng.vtt","lang":"eng"},
            {"url":"http://video.example/no.srt","lang":"eng"},
            {"url":"file:///tmp/no.srt","lang":"eng"},
            null,
            {"url":"https://video.example/rus.srt","lang":"rus"}
          ]},
          {"infoHash":"\(hash)","subtitles":[{"url":"https://video.example/eng.srt","lang":"eng"}]},
          {"url":"https://video.example/other.mp4","subtitles":{}}
        ]}
        """.utf8))
        guard links.count == 3 else { return XCTFail("Expected three playable streams") }
        XCTAssertEqual(links[0].externalSubtitles, [
            ExternalSubtitle(label: "English [CC]", url: "https://video.example/eng.vtt"),
            ExternalSubtitle(label: "rus", url: "https://video.example/rus.srt")
        ])
        XCTAssertEqual(links[1].externalSubtitles, [ExternalSubtitle(label: "eng", url: "https://video.example/eng.srt")])
        XCTAssertNil(links[2].externalSubtitles)
    }
}
