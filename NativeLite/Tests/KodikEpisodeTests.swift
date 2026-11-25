import XCTest
@testable import NativeLite

final class KodikEpisodeTests: XCTestCase {
    func testSearchCanRequestDocumentedEpisodeLinksWithoutChangingURLHandling() throws {
        let url = KodikSource.searchURL(token: "fixture+token&title=wrong", query: "Аниме + друзья", withEpisodes: true)
        let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.scheme, "https")
        XCTAssertEqual(parts.host, "kodik-api.com")
        XCTAssertEqual(parts.path, "/search")
        XCTAssertTrue(url.absoluteString.contains("token=fixture%2Btoken%26title%3Dwrong"))
        XCTAssertEqual(parts.queryItems, [
            .init(name: "token", value: "fixture+token&title=wrong"),
            .init(name: "title", value: "Аниме + друзья"),
            .init(name: "limit", value: "30"),
            .init(name: "with_episodes", value: "true")
        ])
    }

    func testEpisodeMapPreservesSparseProviderKeysAcrossSeasons() throws {
        let data = Data("""
        {"results":[
          {"id":"serial-1","type":"anime-serial","title":"Title","link":"//kodik.example/serial/1","quality":"HDTVRip 720p",
           "translation":{"id":10,"title":"Studio","type":"voice"},
           "seasons":{
             "10":{"episodes":{"4":"//kodik.example/seria/804"}},
             "2":{"link":"//kodik.example/season/12","episodes":{
               "10":"https://kodik.example/seria/102",
               "2":"//kodik.example/seria/210",
               "02":{"link":"//kodik.example/seria/210","title":"Special","screenshots":[]}}},
             "0":{"episodes":{"1":"//kodik.example/seria/907"}}
           }}
        ]}
        """.utf8)
        let card = try XCTUnwrap(KodikSource.decode(data).first)
        let reference = try XCTUnwrap(card.kodik)
        XCTAssertEqual(reference.providerID, "serial-1")
        XCTAssertEqual(reference.translation?.id, 10)
        XCTAssertEqual(reference.translation?.type, "voice")
        XCTAssertEqual(card.kind, .series)
        XCTAssertEqual(reference.episodes.map(\.season), ["0", "2", "2", "2", "10"])
        XCTAssertEqual(Set(reference.episodes.filter { $0.season == "2" }.map(\.episode)), Set(["02", "2", "10"]))
        XCTAssertEqual(reference.episodes.filter { $0.season == "2" }.last?.episode, "10")
        XCTAssertEqual(reference.episodes.first { $0.episode == "02" }?.title, "Special")
        XCTAssertEqual(Set(reference.episodes.map(\.id)).count, 5)
        XCTAssertTrue(reference.episodes.allSatisfy { $0.link.opensExternally == true })
        XCTAssertEqual(reference.episodes.first?.link.url, "https://kodik.example/seria/907")
        XCTAssertEqual(reference.episodes.first?.link.voice, "Studio")
        XCTAssertEqual(reference.episodes.first?.link.quality, "720p")
        XCTAssertEqual(card.sources.first?.url, "https://kodik.example/serial/1")
        XCTAssertEqual(card.sources.first?.opensExternally, true)
    }

    func testTranslationsAndEpisodeIDsDoNotDependOnEmbedURLOrTitle() throws {
        let fixture = """
        {"results":[
          {"id":"serial-20","title":"Title","shikimori_id":"123","link":"//kodik.example/serial/20",
           "translation":{"id":10,"title":"Studio","type":"voice"},
           "seasons":{"1":{"episodes":{"3":"//kodik.example/seria/original-voice-embed"}}}},
          {"id":"serial-21","title":"Title","shikimori_id":"123","link":"//kodik.example/serial/21",
           "translation":{"id":11,"title":"Studio","type":"subtitles"},
           "seasons":{"1":{"episodes":{"3":"//kodik.example/seria/subtitles-embed"}}}}
        ]}
        """
        let cards = try KodikSource.decode(Data(fixture.utf8))
        let refreshed = try KodikSource.decode(Data(fixture
            .replacingOccurrences(of: "original-voice-embed", with: "refreshed-voice-embed")
            .replacingOccurrences(of: "\"title\":\"Title\"", with: "\"title\":\"New title\"").utf8))
        XCTAssertEqual(cards.map(\.id), ["kodik:serial-20", "kodik:serial-21"])
        XCTAssertEqual(cards.compactMap { $0.kodik?.translation?.id }, [10, 11])
        let episodes = cards.compactMap { $0.kodik?.episodes.first }
        XCTAssertEqual(episodes.map(\.episode), ["3", "3"])
        XCTAssertEqual(episodes.map(\.id), refreshed.compactMap { $0.kodik?.episodes.first?.id })
        XCTAssertEqual(Set(episodes.map(\.id)).count, 2)
        XCTAssertEqual(episodes.compactMap(\.link.voice), ["Studio", "Субтитры: Studio"])
    }

    func testMissingOrUnsafeEpisodeLinksNeverBecomeEpisodeRows() throws {
        let data = Data("""
        {"results":[
          {"id":"movie-1","title":"Movie","link":"//kodik.example/video/1","seasons":[]},
          {"id":"serial-1","type":"foreign-serial","title":"Series","link":"//kodik.example/serial/1",
           "last_episode":42,"seasons":{
             "1":{"link":"//kodik.example/season/1"},
             "2":{"episodes":{
               "1":null,"2":15,"3":"http://kodik.example/insecure","4":"javascript:alert(1)",
               "5":"https://user@kodik.example/credentials","6":{"title":"Missing link"},
               "7":"/relative","8":{"link":"//kodik.example/seria/8"},"":"//kodik.example/seria/unknown"}},
             "3":false,"4":{"episodes":[]}
           }},
          {"id":"serial-2","type":"foreign-serial","title":"No episode links","link":"//kodik.example/serial/2",
           "last_episode":42,"seasons":{"1":{"link":"//kodik.example/season/2"}}},
          {"id":"serial-3","type":"foreign-serial","title":"Episode only",
           "seasons":{"1":{"episodes":{"1":"//kodik.example/seria/300"}}}}
        ]}
        """.utf8)
        let cards = try KodikSource.decode(data)
        XCTAssertEqual(cards.map(\.id), ["kodik:movie-1", "kodik:serial-1", "kodik:serial-2", "kodik:serial-3"])
        XCTAssertEqual(cards.map { $0.kodik?.episodes.count }, [0, 1, 0, 1])
        XCTAssertEqual(cards.dropFirst().first?.kodik?.episodes.first?.episode, "8")
        XCTAssertEqual(cards.dropFirst().first?.kodik?.episodes.first?.link.url, "https://kodik.example/seria/8")
        XCTAssertTrue(cards.last?.sources.isEmpty == true)
    }

    func testMalformedCatalogRowsDoNotHideValidKodikReleases() throws {
        let data = Data("""
        {"results":[null,7,{"id":42,"title":"Missing ID","link":"//kodik.example/video/42"},
          {"id":" ","title":"Blank ID","link":"//kodik.example/video/1"},
          {"id":"movie-1","title":"  Movie  ","link":"//kodik.example/video/1","quality":720,"translation":[]},
          {"id":"serial-2","title":"Series","type":"anime-serial","link":[],"translation":{"title":"Studio"},
           "seasons":{"1":{"episodes":{"1":"//kodik.example/seria/2"}}}},
          {"id":"movie-3","title":"  ","link":"//kodik.example/video/3"}
        ]}
        """.utf8)
        let cards = try KodikSource.decode(data)
        XCTAssertEqual(cards.map(\.id), ["kodik:movie-1", "kodik:serial-2"])
        XCTAssertEqual(cards.map(\.title), ["Movie", "Series"])
        XCTAssertEqual(cards.first?.sources.first?.opensExternally, true)
        XCTAssertNil(cards.first?.sources.first?.quality)
        XCTAssertEqual(cards.last?.kodik?.episodes.first?.link.voice, "Studio")
        XCTAssertEqual(cards.last?.kodik?.episodes.first?.link.opensExternally, true)
    }

    func testMediaLookingKodikLinksAreStillExternal() throws {
        let data = Data("""
        {"results":[{"id":"serial-1","title":"Series","link":"https://kodik.example/movie.mp4",
         "seasons":{"1":{"episodes":{"1":"https://kodik.example/episode.m3u8"}}}}]}
        """.utf8)
        let card = try XCTUnwrap(KodikSource.decode(data).first)
        XCTAssertEqual(card.sources.first?.opensExternally, true)
        XCTAssertEqual(card.kodik?.episodes.first?.link.opensExternally, true)
    }
}
