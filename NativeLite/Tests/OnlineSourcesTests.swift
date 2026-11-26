import Foundation
import XCTest
@testable import NativeLite

final class OnlineSourcesTests: XCTestCase {
    func testCDNVideoHubURLsAndPlaylistDecoding() throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let source = CDNVideoHubPlayerSource(session: session)
        let playlistURL = try XCTUnwrap(source.playlistURL(aggr: "imdb", id: "tt0120689"))
        XCTAssertEqual(playlistURL.absoluteString, "https://plapi.cdnvideohub.com/api/v1/player/sv/playlist?pub=12&aggr=imdb&id=tt0120689")
        let videoURL = try XCTUnwrap(source.videoURL(vkID: "10130620439235"))
        XCTAssertEqual(videoURL.absoluteString, "https://plapi.cdnvideohub.com/api/v1/player/sv/video/10130620439235")

        let json = Data("""
        {"titleName":"Зеленая миля","isSerial":false,"items":[{"vkId":"10130620439235","voiceStudio":"Мосфильм-Мастер","voiceType":"Дубляж"}]}
        """.utf8)
        let playlist = try JSONDecoder().decode(CDNVideoHubPlayerSource.Playlist.self, from: json)
        XCTAssertEqual(playlist.items.first?.voiceLabel, "Мосфильм-Мастер (Дубляж)")
    }

    func testKodikROT18Base64Decoder() throws {
        // "//example.com/hls.m3u8" -> base64 "Ly9leGFtcGxlLmNvbS9obHMubTN1OA==" -> ROT18(+18)
        let plain = "https://example.com/stream.m3u8"
        let b64 = Data(plain.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        func rotMinus18(_ s: String) -> String {
            String(s.unicodeScalars.map { sc in
                let v = sc.value
                if (65...90).contains(v) { return Character(UnicodeScalar(((v - 65 + 8) % 26) + 65)!) }
                if (97...122).contains(v) { return Character(UnicodeScalar(((v - 97 + 8) % 26) + 97)!) }
                return Character(sc)
            })
        }
        let encoded = rotMinus18(b64)
        XCTAssertEqual(KodikStreamResolver.decodeSrc(encoded), plain)
    }

    func testCollapsMakePlayerParsingMovieAndSeries() throws {
        let movieHTML = """
        <script>makePlayer({ title: "Film", source: { hls: "https://cdn.example/master.m3u8", audio: { names: ["Дубляж", "delete"] }, cc: [{ url: "https://cdn.example/ru.vtt", name: "Русский" }] } });</script>
        """
        let movie = try XCTUnwrap(CollapsSource.parseHTML(movieHTML))
        XCTAssertEqual(movie.movieHLS, "https://cdn.example/master.m3u8")
        XCTAssertEqual(movie.movieAudioNames, ["Дубляж"])
        XCTAssertEqual(movie.movieSubtitles.first?.label, "Русский")

        let seriesHTML = """
        <script>makePlayer({ playlist: { seasons: [{"season": 1, "episodes": [{"episode": "2", "title": "Ep 2", "hls": "https://cdn.example/s1e2.m3u8", "audio": {"names": ["LostFilm"]}, "cc": []}]}] } });</script>
        """
        let series = try XCTUnwrap(CollapsSource.parseHTML(seriesHTML))
        XCTAssertEqual(series.episodes.count, 1)
        XCTAssertEqual(series.episodes.first?.season, 1)
        XCTAssertEqual(series.episodes.first?.episode, 2)
        XCTAssertEqual(series.episodes.first?.hlsURL, "https://cdn.example/s1e2.m3u8")
    }

    func testHDRezkaStreamDecodeAndPlaylistParse() throws {
        let payload = "[720p]https://cdn.example/720.mp4 or https://cdn.example/720.m3u8,[1080p]https://cdn.example/1080.m3u8"
        let b64 = Data(payload.utf8).base64EncodedString()
        let trash = Data("$$!!@$$@^!@#$$@".utf8).base64EncodedString()
        let mid = b64.index(b64.startIndex, offsetBy: b64.count / 2)
        let obfuscated = "#h" + b64[..<mid] + "//_//" + trash + b64[mid...]
        let decoded = HDRezkaSource.decodeStreamString(obfuscated)
        XCTAssertEqual(decoded, payload)

        let parsed = HDRezkaSource.parseQualityPlaylist(decoded)
        XCTAssertEqual(parsed.first?.quality, "1080p")
        XCTAssertEqual(parsed.first?.url, "https://cdn.example/1080.m3u8")
        XCTAssertEqual(parsed.last?.quality, "720p")
        XCTAssertEqual(parsed.last?.url, "https://cdn.example/720.m3u8")
    }

    func testHDRezkaMirrorRewriteAndSearchParsers() throws {
        let mirror = URL(string: "https://hdrzk.org")!
        let html = """
        <div class="b-content__inline_item" data-id="825" data-url="https://rezka.ag/films/drama/825-zelenaya-milya-1999.html">
          <div class="b-content__inline_item-cover"><a href="https://rezka.ag/films/drama/825-zelenaya-milya-1999.html"><img src="/i/p.jpg"/></a></div>
          <div class="b-content__inline_item-link"><a href="https://rezka.ag/films/drama/825-zelenaya-milya-1999.html">Зеленая миля</a><div>1999, США</div></div>
        </div>
        """
        let parsed = HDRezkaSource.parseSearchHTML(html, mirror: mirror)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?.title, "Зеленая миля")
        XCTAssertEqual(parsed.first?.year, 1999)
        XCTAssertEqual(parsed.first?.url.absoluteString, "https://hdrzk.org/films/drama/825-zelenaya-milya-1999.html")

        let ajaxHTML = """
        <ul class="b-search__section_list"><li><a href="https://rezka.ag/films/fiction/981-matrica.html"><span class="enty">Матрица</span> (The Matrix, 1999)</a></li></ul>
        """
        let ajaxParsed = HDRezkaSource.parseAjaxSearchHTML(ajaxHTML, mirror: mirror)
        XCTAssertEqual(ajaxParsed.count, 1)
        XCTAssertEqual(ajaxParsed.first?.title, "Матрица")
        XCTAssertEqual(ajaxParsed.first?.year, 1999)
        XCTAssertEqual(ajaxParsed.first?.url.host, "hdrzk.org")

        XCTAssertEqual(HDRezkaSource.queryVariants(for: "Зелёная миля"), ["Зелёная миля", "Зеленая миля"])
    }
}
