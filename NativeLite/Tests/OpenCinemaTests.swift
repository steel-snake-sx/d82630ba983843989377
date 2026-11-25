import XCTest
@testable import NativeLite

final class OpenCinemaTests: XCTestCase {
    func testCatalogIsAvailableWithoutAnAccountAndSearchesBothTitles() {
        let items = OpenCinemaSource.catalog(query: "")
        XCTAssertTrue(items.contains { $0.kind == .movie && !$0.sources.isEmpty })
        XCTAssertTrue(items.contains { $0.kind == .series && $0.episodeCount == 3 })
        XCTAssertEqual(OpenCinemaSource.catalog(query: "Tears of Steel").map(\.id), ["open-cinema:tears-of-steel"])
        XCTAssertEqual(OpenCinemaSource.catalog(query: "Слезы стали").map(\.id), ["open-cinema:tears-of-steel"])
        XCTAssertEqual(OpenCinemaSource.catalog(query: "Gran Dillama").map(\.id), ["open-cinema:caminandes"])
        XCTAssertTrue(OpenCinemaSource.catalog(query: "no such title").isEmpty)
    }

    func testEpisodesUseExactIDsAndExposeNativeRenditions() throws {
        let id = "open-cinema:caminandes"
        let episodes = OpenCinemaSource.episodes(for: id)
        XCTAssertEqual(episodes.map(\.season), [1, 1, 1])
        XCTAssertEqual(episodes.map(\.number), [1, 2, 3])
        XCTAssertEqual(Set(episodes.map(\.id)).count, 3)
        XCTAssertTrue(OpenCinemaSource.streams(for: id, episodeID: nil).isEmpty)
        XCTAssertTrue(OpenCinemaSource.streams(for: id, episodeID: "caminandes:99").isEmpty)
        XCTAssertTrue(OpenCinemaSource.streams(for: "open-cinema:sintel", episodeID: "caminandes:1").isEmpty)
        for episode in episodes {
            let streams = OpenCinemaSource.streams(for: id, episodeID: episode.id)
            XCTAssertEqual(streams.compactMap(\.quality), ["1080p", "360p"])
            for stream in streams {
                let url = try PlaybackLocation(stream.url).playableURL
                XCTAssertTrue(["mp4", "mov"].contains(url.pathExtension))
                XCTAssertNotEqual(stream.opensExternally, true)
            }
        }
        XCTAssertNotEqual(OpenCinemaSource.streams(for: id, episodeID: episodes[0].id),
                          OpenCinemaSource.streams(for: id, episodeID: episodes[1].id))
    }
}
