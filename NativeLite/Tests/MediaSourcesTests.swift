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
        XCTAssertEqual(item.id, MediaFeed.namespace(for: origin) + "42")
        XCTAssertEqual(item.overview, "Description")
        XCTAssertEqual(item.poster, "https://library.example/poster.png")
        XCTAssertEqual(item.sources.map(\.title), ["Watch"])
    }

    func testPrivateFeedAddressesAndSignedAssetsAreNotWrittenIntoMetadata() throws {
        let origin = try XCTUnwrap(URL(string: "https://library.example/private/test-secret/catalog.json?key=test-secret"))
        let legacy = NativeLite.LibraryItem(id: origin.absoluteString + "#42", title: "Private",
                                 poster: "https://library.example/poster.png?key=test-secret",
                                 sources: [.init(title: "Watch", url: "https://library.example/video.mp4?key=test-secret")])
        let bookmark = MediaFeed.migratedBookmark(legacy)
        XCTAssertEqual(bookmark.id, MediaFeed.namespace(for: origin) + "42")
        let encoded = try JSONEncoder().encode(bookmark)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("test-secret"))
        XCTAssertNil(bookmark.poster)
        XCTAssertTrue(bookmark.sources.isEmpty)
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

    func testWatchHistoryStoresEpisodeProgressWithoutPlaybackURLs() throws {
        let item = NativeLite.LibraryItem(id: "title", title: "Example",
                               sources: [MediaLink(title: "Source", url: "https://media.example/file.mp4?token=mock")])
        let first = WatchRecord.record(in: [], item: item, episodeID: "ep1", episodeLabel: "One",
                                       seconds: 24, duration: 120)
        let both = WatchRecord.record(in: first, item: item, episodeID: "ep2", episodeLabel: "Two",
                                      seconds: 54, duration: 120)
        let finished = WatchRecord.record(in: both, item: item, episodeID: "ep1", episodeLabel: "One",
                                          seconds: 120, duration: 120)
        XCTAssertEqual(finished.map(\.episodeID), ["ep1", "ep2"])
        XCTAssertEqual(finished.filter(\.canResume).map(\.episodeID), ["ep2"])
        let data = try JSONEncoder().encode(finished)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("token=mock"))
        XCTAssertEqual(try JSONDecoder().decode([WatchRecord].self, from: data).last?.seconds, 54)
    }

    func testTorrentResourceRangeUsesCurrentOffsetAndClampsEOF() throws {
        let range = try XCTUnwrap(TorrentByteRange(requestedOffset: 40, currentOffset: 49, requestedLength: 20,
                                                   toEnd: false, fileSize: 55))
        XCTAssertEqual(range.lower, 49)
        XCTAssertEqual(range.upper, 55)
        XCTAssertEqual(range.count, 6)
        XCTAssertNil(TorrentByteRange(requestedOffset: Int64.max - 1, currentOffset: 0, requestedLength: 3,
                                      toEnd: false, fileSize: .max))
        XCTAssertNil(TorrentByteRange(requestedOffset: 5, currentOffset: 9, requestedLength: 1, toEnd: false, fileSize: 20))
        XCTAssertEqual(TorrentByteRange(requestedOffset: 20, currentOffset: 0, requestedLength: 0,
                                        toEnd: true, fileSize: 20)?.count, 0)
    }

    func testContinueEpisodeOnlyKeepsSameNamedDirectVariant() {
        let previous = MediaLink(title: "Provider", url: "https://media.example/one.m3u8", voice: "Studio", quality: "720p")
        var candidate = MediaLink(title: "Provider", url: "https://media.example/two.m3u8", voice: "Studio", quality: "720p")
        XCTAssertTrue(candidate.continuesEpisode(from: previous))
        candidate.quality = "1080p"
        XCTAssertFalse(candidate.continuesEpisode(from: previous))
        candidate.quality = "720p"
        candidate.voice = "Different Studio"
        XCTAssertFalse(candidate.continuesEpisode(from: previous))
        candidate.voice = "Studio"
        candidate.opensExternally = true
        XCTAssertFalse(candidate.continuesEpisode(from: previous))
        let torrent = MediaLink(title: previous.title, url: "magnet:?xt=urn:btih:" + String(repeating: "f", count: 40),
                                voice: previous.voice, quality: previous.quality)
        XCTAssertFalse(torrent.continuesEpisode(from: previous))
    }
}
