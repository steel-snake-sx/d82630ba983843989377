import XCTest
@testable import NativeLite

final class ProviderTests: XCTestCase {
    func testConfiguredStremioEndpointRetainsItsPrefixAndEscapesSearch() throws {
        let addon = try StremioEndpoint("stremio://catalog.example/config/a%20b/manifest.json?key=fixture")
        let url = try addon.url(resource: "catalog", type: "movie", id: "popular", search: "A/B & C?")
        XCTAssertEqual(url.absoluteString,
                       "https://catalog.example/config/a%20b/catalog/movie/popular/search=A%2FB%20%26%20C%3F.json?key=fixture")
        XCTAssertThrowsError(try addon.url(resource: "stream", type: "series", id: "../foo"))
        XCTAssertThrowsError(try StremioEndpoint("https://catalog.example/plugin.js"))
        let episode = try addon.url(resource: "stream", type: "series", id: "tt123:2:4")
        XCTAssertTrue(episode.absoluteString.contains("/stream/series/tt123%3A2%3A4.json"))
    }

    func testManifestSearchAndStreamAreGatedByDeclaredCapabilities() throws {
        let data = Data("""
        {"id":"fixture","name":"Fixture","resources":["meta",{"name":"stream","types":["series"],"idPrefixes":["tt"]}],
        "types":["movie","series"],"catalogs":[
          {"type":"movie","id":"top","extraSupported":["search"]},
          {"type":"series","id":"filtered","extra":[{"name":"genre","isRequired":true},{"name":"search"}]},
          {"type":"movie","id":"find","extra":[{"name":"search","isRequired":true}]}]}
        """.utf8)
        let manifest = try JSONDecoder().decode(StremioManifest.self, from: data)
        XCTAssertTrue(manifest.provides("meta", item: .init(type: "movie", itemID: "custom")))
        XCTAssertFalse(manifest.provides("stream", item: .init(type: "movie", itemID: "tt123")))
        XCTAssertFalse(manifest.provides("stream", item: .init(type: "series", itemID: "custom")))
        XCTAssertTrue(manifest.provides("stream", item: .init(type: "series", itemID: "tt123")))
        XCTAssertEqual(manifest.catalogs?.filter { $0.supports(query: "") }.map(\.id), ["top"])
        XCTAssertEqual(manifest.catalogs?.filter { $0.supports(query: "film") }.map(\.id), ["top", "find"])
    }

    func testCinemetaBrowseOnlyUsesAnAdvertisedGenre() throws {
        let data = Data("""
        {"id":"fixture","name":"Fixture","resources":["catalog","meta"],"catalogs":[
          {"type":"movie","id":"top","extra":[{"name":"genre","options":["Action","Sci-Fi"]}]},
          {"type":"series","id":"top","extra":[{"name":"genre","options":["Drama"]},{"name":"search","isRequired":true}]},
          {"type":"movie","id":"unknown","extraSupported":["genre"]}]}
        """.utf8)
        let manifest = try JSONDecoder().decode(StremioManifest.self, from: data)
        let entries = try XCTUnwrap(manifest.catalogs)
        XCTAssertTrue(entries[0].supports(genre: "Action"))
        XCTAssertFalse(entries[0].supports(genre: "Drama"))
        XCTAssertFalse(entries[1].supports(genre: "Drama"))
        XCTAssertFalse(entries[2].supports(genre: "Action"))
        XCTAssertFalse(manifest.provides("stream", item: .init(type: "movie", itemID: "tt123")))
        let endpoint = CinemetaCatalog.endpoint
        XCTAssertEqual(try endpoint.url(resource: "catalog", type: "movie", id: "top", genre: "A/B & C").absoluteString,
                       "https://v3-cinemeta.strem.io/catalog/movie/top/genre=A%2FB%20%26%20C.json")
        XCTAssertThrowsError(try endpoint.url(resource: "stream", type: "movie", id: "tt123", genre: "Action"))
        XCTAssertThrowsError(try endpoint.url(resource: "catalog", type: "movie", id: "top", search: "Film", genre: "Action"))
    }

    func testStreamsDistinguishBrowserHeadersDirectVideoAndTorrentFileIndex() throws {
        let data = Data("""
        {"streams":[
          {"name":"1080p","url":"https://video.example/stream.m3u8"},
          {"name":"HD only","externalUrl":"https://video.example/movie"},
          {"url":"https://video.example/private.mp4","behaviorHints":{"proxyHeaders":{"request":{"Authorization":"fixture"}}}},
          {"name":"4K","infoHash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","fileIdx":0},
          {"infoHash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","fileIdx":-1},
          {"url":"http://video.example/insecure.mp4"}]}
        """.utf8)
        let links = try StremioSource.decodeStreams(data)
        XCTAssertEqual(links.count, 2)
        let first = try XCTUnwrap(links.first)
        let last = try XCTUnwrap(links.last)
        XCTAssertEqual(first.quality, "1080p")
        XCTAssertEqual(last.quality, "2160p")
        XCTAssertEqual(last.torrentFileIndex, 0)
        XCTAssertThrowsError(try PlaybackLocation(last.url).playableURL)
    }

    func testHLSMaximumRequiresMasterVariantsWithResolution() {
        let master = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360
        low.m3u8
        #EXT-X-STREAM-INF:RESOLUTION=1920x1080,BANDWIDTH=7020000
        hd.m3u8
        #EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=9999999,RESOLUTION=7680x4320,URI="preview.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=9000000,RESOLUTION=3840x2160
        """
        XCTAssertEqual(StreamQuality.hlsMaximum(from: master), 1080)
        XCTAssertEqual(StreamQuality.hlsResolutions(from: master), [
            .init(width: 640, height: 360), .init(width: 1920, height: 1080)
        ])
        XCTAssertNil(StreamQuality.hlsMaximum(from: "#EXTM3U\n#EXTINF:10,\nseg.ts"))
        XCTAssertNil(StreamQuality.hlsMaximum(from: "#EXTM3U\n#EXT-X-STREAM-INF:CODECS=\"avc1,RESOLUTION=3840x2160,aac\"\nstream.m3u8"))
        XCTAssertNil(StreamQuality.declared(in: "HDTVRip x264"))
    }

    func testKodikKeepsSeparateTranslationsAndNeverTreatsEmbedAsDirectVideo() throws {
        let data = Data("""
        {"results":[
          {"id":"serial-1","title":"Title","link":"//kodik.example/serial/1/720p","quality":"DVDRip","translation":{"title":"Voice","type":"voice"}},
          {"id":"serial-2","title":"Title","link":"https://kodik.example/serial/2/720p","quality":"HDTVRip 720p","translation":{"title":"Subs","type":"subtitles"}},
          {"id":"bad","title":"Title","link":"javascript:alert(1)"}]}
        """.utf8)
        let cards = try KodikSource.decode(data)
        XCTAssertEqual(cards.map(\.id), ["kodik:serial-1", "kodik:serial-2"])
        let links = cards.flatMap(\.sources)
        XCTAssertTrue(links.allSatisfy { $0.opensExternally == true })
        XCTAssertEqual(links.map(\.voice), ["Voice", "Субтитры: Subs"])
        XCTAssertEqual(links.map(\.quality), ["DVDRip", "720p"])
        XCTAssertThrowsError(try KodikSource.decode(Data(#"{"error":"Invalid token"}"#.utf8)))
    }

    func testKodikSearchUsesFixedHTTPSHostAndEncodesQueryValues() throws {
        let url = KodikSource.searchURL(token: "fixture+token&title=wrong", query: "Наруто & друзья")
        let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.scheme, "https")
        XCTAssertEqual(parts.host, "kodik-api.com")
        XCTAssertEqual(parts.path, "/search")
        XCTAssertTrue(url.absoluteString.contains("token=fixture%2Btoken%26title%3Dwrong"))
        XCTAssertEqual(parts.queryItems, [
            .init(name: "token", value: "fixture+token&title=wrong"),
            .init(name: "title", value: "Наруто & друзья"),
            .init(name: "limit", value: "30")
        ])
    }

    func testStremioTrailerUsesAnExplicitHTTPSURLOrYoutubeID() throws {
        let data = Data("""
        {"id":"tt123","imdbRating":7.8,"releaseInfo":2019,
         "trailers":[{"source":"javascript:alert(1)","type":"Trailer"},
        {"source":"abcdefghijk","type":"Trailer"}]}
        """.utf8)
        let meta = try JSONDecoder().decode(StremioMetadata.self, from: data)
        XCTAssertEqual(meta.trailerURL, "https://www.youtube.com/watch?v=abcdefghijk")
        XCTAssertEqual(meta.imdbRating?.value, "7.8")
        XCTAssertEqual(meta.releaseInfo?.value, "2019")
    }

    func testAnimeCatalogsJoinByDeclaredMALIDButKeepMovieSeparate() throws {
        let catalog = Data("""
        {"data":{"animes":[
         {"id":"10","malId":"34572","name":"Black Clover","russian":"Чёрный клевер","kind":"tv","episodes":170,
          "videos":[{"kind":"op","url":"https://video.example/opening"},{"kind":"pv","url":"https://video.example/promo"}]},
         {"id":"11","malId":"48585","name":"Black Clover","kind":"movie"}]}}
        """.utf8)
        let releases = Data("""
        [{"id":42,"name":{"main":"Black Clover"},"poster":{"src":"/images/poster.jpg"},"mal":{"id":34572},
          "type":{"value":"TV"}},
         {"id":43,"name":{"main":"Black Clover"},"mal":{"id":34572},"is_blocked_by_geo":true,
          "type":{"value":"TV"}}]
        """.utf8)
        let cards = try NativeLite.LibraryItem.merged(ShikimoriCatalog.decode(catalog) + AniLibriaSource.decodeCatalog(releases))
        XCTAssertEqual(cards.count, 2)
        XCTAssertEqual(cards.map(\.id), ["mal:anime:34572", "mal:anime:48585"])
        XCTAssertEqual(cards.first?.title, "Чёрный клевер")
        XCTAssertEqual(cards.first?.episodeCount, 170)
        XCTAssertEqual(cards.first?.trailer, "https://video.example/promo")
        XCTAssertEqual(cards.first?.poster, "https://anilibria.top/images/poster.jpg")
        XCTAssertEqual(cards.first?.aniLibriaIDs, [42])
        XCTAssertNil(cards.last?.aniLibriaIDs)
    }

    func testAniLibriaNeverUsesWrongReleaseOrNonHTTPSVideo() throws {
        let episodes = Data("""
        {"episodes":[
         {"id":"ep2","ordinal":2,"release_id":42,"hls_720":"https://video.example/two.m3u8?t=fixture"},
         {"id":"ep1","ordinal":1,"release_id":42,"hls_1080":"http://video.example/insecure.m3u8",
          "hls_480":"https://video.example/one.m3u8"},
         {"id":"wrong","ordinal":1,"release_id":43,"hls_1080":"https://video.example/wrong.m3u8"}]}
        """.utf8)
        let rows = try AniLibriaSource.decodeEpisodes(episodes, release: 42)
        XCTAssertEqual(rows.map(\.id), ["ep1", "ep2"])
        XCTAssertEqual(rows.flatMap(\.links).compactMap(\.quality), ["480p", "720p"])
    }
}
