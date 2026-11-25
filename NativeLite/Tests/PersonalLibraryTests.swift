import XCTest
@testable import NativeLite

final class PersonalLibraryTests: XCTestCase {
    func testConnectionRejectsUnsafeOriginsAndRouteSegments() throws {
        for value in ["http://home.example", "https://user:pass@home.example",
                      "https://home.example?token=fixture", "https://home.example/#section"] {
            XCTAssertThrowsError(try PersonalConnection(provider: .jellyfin, address: value, token: "fixture", userID: ""))
        }
        let connection = try make(.jellyfin)
        XCTAssertNil(connection.url("library/../secret", playback: true))
        XCTAssertNil(connection.url("library/%2e%2e/secret", playback: true))
        XCTAssertNil(connection.url("//foreign.example/path", playback: true))
        XCTAssertNil(connection.url("Videos/item/stream.mp4")?.query)
    }

    func testJellyfinAndEmbyDecodeFilmsWithoutPersistingAccess() throws {
        let catalog = Data("""
        {"Items":[{"Id":"movie1","Name":"Example","Type":"Movie","ProductionYear":2021},
                  {"Id":"series1","Name":"Example","Type":"Series"},
                  {"Id":"../wrong","Name":"Bad","Type":"Movie"}]}
        """.utf8)
        let playback = Data("""
        {"MediaSources":[
          {"Id":"good","Container":"mp4","MediaStreams":[{"Type":"Video","Height":720}]},
          {"Id":"remote","Container":"mp4","IsRemote":true},
          {"Id":"incompatible","Container":"mkv"},
          {"Id":"indirect","Container":"mp4","SupportsDirectPlay":false}]}
        """.utf8)
        for provider in [PersonalProvider.jellyfin, .emby] {
            let source = PersonalLibrarySource(session: .shared, connection: try make(provider))
            let items = try source.decodeCatalog(catalog)
            XCTAssertEqual(items.map(\.kind), [.movie, .series])
            XCTAssertEqual(items.first?.personal?.itemID, "movie1")
            XCTAssertTrue(items.allSatisfy { $0.sources.isEmpty })
            XCTAssertFalse(String(decoding: try JSONEncoder().encode(items), as: UTF8.self).contains("local+secret"))

            let streams = try source.decodeStreams(playback, id: "movie1", episode: false)
            XCTAssertEqual(streams.count, 1)
            XCTAssertEqual(streams.first?.quality, "720p")
            let url = try XCTUnwrap(streams.first?.url)
            XCTAssertTrue(url.contains("api_key=local%2Bsecret%26fixture"))
            XCTAssertTrue(url.contains(provider == .emby ? "/media/emby/Videos/" : "/media/Videos/"))
        }
    }

    func testPlexUsesOnlyMatchingMetadataAndLocalSinglePartVideo() throws {
        let source = PersonalLibrarySource(session: .shared, connection: try make(.plex))
        let playback = Data("""
        {"MediaContainer":{"Metadata":[{"ratingKey":"42","type":"episode","title":"Episode","Media":[
          {"container":"mp4","height":1080,"Part":[{"key":"/library/parts/52/file.mp4"}]},
          {"container":"mp4","Part":[{"key":"https://external.example/library/parts/52/file.mp4"}]},
          {"container":"mp4","Part":[{"key":"/library/parts/52/file.mp4?external=1"}]},
          {"container":"mp4","Part":[{"key":"/library/parts/52/file.mp4"},{"key":"/library/parts/53/file.mp4"}]}]}]}}
        """.utf8)
        XCTAssertTrue(try source.decodeStreams(playback, id: "42", episode: false).isEmpty)
        XCTAssertTrue(try source.decodeStreams(playback, id: "wrong", episode: true).isEmpty)
        let streams = try source.decodeStreams(playback, id: "42", episode: true)
        XCTAssertEqual(streams.count, 1)
        XCTAssertEqual(streams.first?.url, "https://home.example/media/library/parts/52/file.mp4?X-Plex-Token=local%2Bsecret%26fixture")
        XCTAssertEqual(streams.first?.quality, "1080p")
    }

    private func make(_ provider: PersonalProvider) throws -> PersonalConnection {
        try PersonalConnection(provider: provider, address: "https://home.example/media/", token: "local+secret&fixture", userID: "")
    }
}
