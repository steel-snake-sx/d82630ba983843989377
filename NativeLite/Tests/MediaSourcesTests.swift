import XCTest
@testable import NativeLite

final class MediaSourcesTests: XCTestCase {
    func testFeedKeepsOnlySupportedLinksAndNamespacesItsIDs() throws {
        let origin = try XCTUnwrap(URL(string: "https://library.example/catalog.json"))
        let data = Data("""
        {"version":1,"items":[{"id":"42","title":"Open film","overview":"Description",
        "poster":"https://library.example/poster.png","sources":[
        {"title":"Watch","url":"https://media.example/film.m3u8"},
        {"title":"Not a link","url":"javascript:alert(1)"},
        {"title":"Insecure","url":"http://media.example/film.m3u8"}]}]}
        """.utf8)
        let item = try XCTUnwrap(MediaFeed.decode(data, origin: origin).first)
        XCTAssertEqual(item.id, "https://library.example/catalog.json#42")
        XCTAssertEqual(item.overview, "Description")
        XCTAssertEqual(item.poster, "https://library.example/poster.png")
        XCTAssertEqual(item.sources.map(\.title), ["Watch"])
    }

    func testFeedRejectsDuplicateIDs() throws {
        let origin = try XCTUnwrap(URL(string: "https://library.example/catalog.json"))
        let data = Data(#"{"version":1,"items":[{"id":"1","title":"First"},{"id":"1","title":"Second"}]}"#.utf8)
        XCTAssertThrowsError(try MediaFeed.decode(data, origin: origin))
    }

    func testTorrentIsRecognizedButNeverSentToAVPlayer() throws {
        let magnet = "magnet:?xt=urn:btih:" + String(repeating: "a", count: 40)
        XCTAssertThrowsError(try PlaybackLocation(magnet).playableURL)
        XCTAssertThrowsError(try PlaybackLocation("https://library.example/Example.TORRENT?token=mock").playableURL)
        XCTAssertThrowsError(try PlaybackLocation("magnet:?dn=NoHash"))
        let stream = try PlaybackLocation("https://library.example/stream.m3u8")
        XCTAssertEqual(try stream.playableURL.host, "library.example")
        XCTAssertNil(httpsURL("https://user:pass@library.example/stream.mp4"))
    }

    func testTMDBDoesNotInventPlaybackOrMixMediaIdentity() throws {
        let cards = try TMDBCatalog.decode(Data("""
        {"results":[{"id":7,"media_type":"movie","title":"Film","poster_path":"/film.jpg"},
        {"id":7,"media_type":"tv","name":"Show"},{"id":7,"media_type":"person","name":"Person"}]}
        """.utf8))
        XCTAssertEqual(cards.map(\.id), ["tmdb:movie:7", "tmdb:tv:7"])
        XCTAssertEqual(cards.first?.poster, "https://image.tmdb.org/t/p/w342/film.jpg")
        XCTAssertTrue(cards.allSatisfy { $0.sources.isEmpty })
    }
}
