import XCTest
@testable import NativeLite

final class PlaybackDiscoveryTests: XCTestCase {
    func testProviderDiagnosisDistinguishesTransportHTTPParsingAndFiltering() throws {
        func log() -> SourceDiscoveryLog {
            SourceDiscoveryLog(id: UUID(), provider: "Fixture", item: .init(id: "movie", title: "Fixture"),
                               season: nil, episode: nil)
        }
        let errors: [(Error, SourceDiscoveryLog.Outcome)] = [
            (URLError(.cannotFindHost), .dns),
            (URLError(.notConnectedToInternet), .network),
            (URLError(.timedOut), .timeout),
            (MediaLocationError.http(503), .unavailable),
            (MediaLocationError.http(403), .http),
            (MediaLocationError.invalidCatalog, .parsing)
        ]
        for (error, expected) in errors {
            let trace = log()
            trace.failure(error)
            XCTAssertEqual(trace.finish(), expected)
        }
        let absent = log()
        absent.results(0)
        XCTAssertEqual(absent.finish(), .notFound)

        let rejected = log()
        rejected.results(1)
        rejected.reject(.title)
        XCTAssertEqual(rejected.finish(), .rejected)

        let filtered = log()
        let data = Data(#"{"streams":[{"externalUrl":"https://example.com/unsupported"}]}"#.utf8)
        let streams = try SourceDiscoveryLog.$current.withValue(filtered) {
            try StremioSource.decodeStreams(data)
        }
        XCTAssertTrue(streams.isEmpty)
        XCTAssertEqual(filtered.finish(), .filtered)
    }

    func testRezkaFallsBackFromSuggestionTimeoutAndClassifiesBlockedEpisodePage() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SourceDiscoveryFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let rezka = HDRezkaSource(session: session, mirrorString: "https://rezka-fixture.example")
        let rows = try await rezka.search("Ван-Пис", maxVariants: 1)
        let work = try XCTUnwrap(rows.first)
        XCTAssertEqual(work.title, "Ван-Пис")
        XCTAssertEqual(work.year, 1999)
        do {
            _ = try await rezka.fetchDetails(pageURL: work.url)
            XCTFail("A browser challenge must not be parsed as an empty episode catalog.")
        } catch HDRezkaSource.AuthError.antiBotChallenge {
            // The work was found; the player page was not accessible.
        }
    }
    func testEpisodeMappingsUseNumberingOfEachCatalogAndRejectAmbiguity() throws {
        let index = try AnimePlaybackMappings.Index(ids: Data("""
        [
          {"anidb_id":1,"mal_id":100,"tvdb_id":10,"themoviedb_id":{"tv":20}},
          {"mal_id":999,"anilist_id":8000},
          {"anidb_id":2,"mal_id":200,"tvdb_id":10,"themoviedb_id":{"tv":20}},
          {"anidb_id":3,"mal_id":300,"tvdb_id":10,"themoviedb_id":{"tv":20}}
        ]
        """.utf8), episodes: Data("""
        <anime-list>
          <anime anidbid="1" tvdbid="10" defaulttvdbseason="1" tmdbtv="20" tmdbseason="1"/>
          <anime anidbid="2" tvdbid="10" defaulttvdbseason="2" tmdbtv="20" tmdbseason="1" tmdboffset="12">
            <mapping-list>
              <mapping anidbseason="1" tvdbseason="2" start="6" end="8" offset="3"/>
              <mapping anidbseason="1" tvdbseason="2">;6-15;7-0;8-17+18;</mapping>
              <mapping anidbseason="0" tvdbseason="0">;1-3;</mapping>
            </mapping-list>
          </anime>
          <anime anidbid="3" tvdbid="10" defaulttvdbseason="a"/>
        </anime-list>
        """.utf8))
        let second = try XCTUnwrap(index.byMAL[200]?.first)
        XCTAssertNil(index.byMAL[999])
        XCTAssertEqual(index.global(.init(season: 1, number: 2), for: second, order: .tmdb), .init(season: 1, number: 14))
        XCTAssertEqual(index.global(.init(season: 1, number: 2), for: second, order: .tvdb), .init(season: 2, number: 2))
        XCTAssertEqual(index.local(.init(season: 1, number: 14), for: second, order: .tmdb, count: 12),
                       .init(season: 1, number: 2))
        XCTAssertEqual(index.global(.init(season: 1, number: 6), for: second, order: .tvdb), .init(season: 2, number: 15))
        XCTAssertNil(index.global(.init(season: 1, number: 7), for: second, order: .tvdb))
        XCTAssertNil(index.global(.init(season: 1, number: 8), for: second, order: .tvdb))
        XCTAssertEqual(index.global(.init(season: 0, number: 1), for: second, order: .tvdb), .init(season: 0, number: 3))
        XCTAssertNil(index.global(.init(season: 1, number: 2), for: try XCTUnwrap(index.byMAL[300]?.first), order: .tvdb))
    }

    func testExactReleaseIDRecoversRenamedSeasonAndRejectsOtherWorks() {
        typealias Release = AniLibriaSource.SearchRelease
        let item = LibraryItem(id: "mal:anime:54918", title: "Tokyo Revengers: Tenjiku Arc", kind: .series,
                               anime: true, year: 2023, episodeCount: 13)
        let target = PlaybackDiscoveryTarget(item: item, local: .init(season: 1, number: 2),
                                              global: .init(season: 3, number: 2))
        let right = Release(id: 9545, year: 2023, name: .init(main: "Токийские мстители: Поднебесье", english: nil),
                            type: .init(value: "tv"), episodes_total: 13, is_blocked_by_geo: nil,
                            is_blocked_by_copyrights: nil, mal: .init(id: 54918, rating: nil))
        var misleading = Release(id: 9331, year: 2023, name: .init(main: item.title, english: nil),
                                 type: .init(value: "tv"), episodes_total: 13, is_blocked_by_geo: nil,
                                 is_blocked_by_copyrights: nil, mal: .init(id: 50608, rating: nil))
        XCTAssertNil(AniLibriaSource.rejection(right, for: target))
        XCTAssertEqual(AniLibriaSource.rejection(misleading, for: target), .identity)
        var seasonTarget = target
        seasonTarget.adjacentMALIDs = [50608]
        misleading.mal = .init(id: 50608, rating: nil)
        XCTAssertEqual(AniLibriaSource.rejection(misleading, for: seasonTarget), .season)

        let frieren = LibraryItem(id: "mal:anime:59978", title: "Sousou no Frieren 2nd Season", kind: .series, year: 2026)
        let frierenTarget = PlaybackDiscoveryTarget(item: frieren, local: .init(season: 1, number: 1),
                                                      global: .init(season: 2, number: 1))
        XCTAssertNil(frierenTarget.rejection(names: ["Sousou no Frieren 2"], year: 2026, kind: .series))
        XCTAssertEqual(frierenTarget.rejection(names: ["Sousou no Frieren"], year: 2023, kind: .series), .year)
        let movie = LibraryItem(id: "tmdb:movie:1", title: "Dune", kind: .movie, year: 2021)
        let film = PlaybackDiscoveryTarget(item: movie, local: nil, global: nil)
        XCTAssertEqual(film.rejection(names: ["Dune"], year: 1984, kind: .movie), .year)
        XCTAssertEqual(film.rejection(names: ["Dune"], year: 2021, kind: .series), .kind)
        XCTAssertEqual(film.rejection(names: ["Dune: Part Two"], year: 2021, kind: .movie), .title)
        XCTAssertNil(film.rejection(names: ["Dune"], year: 2021, kind: .movie))
        var timed = film
        timed.durationMinutes = 155
        XCTAssertEqual(timed.rejection(names: ["Dune"], year: 2021, kind: .movie, candidateDuration: 27), .duration)
    }

    func testKodikDoesNotBorrowTheSameEpisodeNumberFromAnotherSeason() throws {
        let items = try KodikSource.decode(Data("""
        {"results":[{"id":"serial-123","title":"Caminandes","title_orig":"Caminandes",
          "type":"foreign-serial","year":"2013","shikimori_id":"410","imdb_id":"tt1234567",
          "seasons":{"1":{"episodes":{"2":"https://kodik.info/serial/123"}},
                     "3":{"episodes":{"2":"https://kodik.info/serial/125"}}}}]}
        """.utf8))
        let row = try XCTUnwrap(items.first)
        let kodik = try XCTUnwrap(row.kodik)
        XCTAssertEqual(kodik.shikimoriID, 410)
        XCTAssertEqual(kodik.imdbID, "tt1234567")
        XCTAssertEqual(row.year, 2013)
        XCTAssertEqual(row.originalTitle, "Caminandes")
        let target = PlaybackDiscoveryTarget(item: row, local: .init(season: 3, number: 2), global: nil)
        XCTAssertEqual(target.shikimoriID, 410)
        XCTAssertTrue(OnlineResolver.kodikLinks(in: kodik, fallbackSources: row.sources,
                                               selected: .init(season: 2, number: 2)).isEmpty)
        XCTAssertEqual(OnlineResolver.kodikLinks(in: kodik, fallbackSources: row.sources,
                                                selected: .init(season: 3, number: 2)).map(\.url),
                       ["https://kodik.info/serial/125"])
    }

    func testRejectsUpstreamMALIDMistakenlyAttachedToARemake() {
        let item = LibraryItem(id: "mal:anime:136", title: "Hunter x Hunter", kind: .series, year: 1999)
        let target = PlaybackDiscoveryTarget(item: item, local: .init(season: 1, number: 1), global: nil)
        let remake = AniLibriaSource.SearchRelease(id: 10294, year: 2011,
                                                   name: .init(main: "Hunter x Hunter", english: "Hunter x Hunter (2011)"),
                                                   type: .init(value: "tv"), episodes_total: 148,
                                                   is_blocked_by_geo: nil, is_blocked_by_copyrights: nil,
                                                   mal: .init(id: 136, rating: nil))
        XCTAssertEqual(AniLibriaSource.rejection(remake, for: target), .year)
    }

    func testFilmixMovieCannotSatisfyEpisodeLookup() throws {
        let data = Data(#"{"id":2,"player_links":{"movie":[{"link":"https://media.example/movie.mp4"}]}}"#.utf8)
        let post = try JSONDecoder().decode(FilmixSource.PostResponse.self, from: data)
        XCTAssertTrue(FilmixSource.links(from: post, season: 2, episode: 3).isEmpty)
        XCTAssertEqual(FilmixSource.links(from: post, season: nil, episode: nil).count, 1)
    }

    func testJacRedChecksAllDeclaredTitlesAndRejectsTheWrongEpisode() {
        let item = LibraryItem(id: "fixture", title: "Маршрут", kind: .series, year: 2026,
                               originalTitle: "Verified title")
        let target = PlaybackDiscoveryTarget(item: item, local: nil, global: .init(season: 2, number: 3))
        func rejected(_ title: String) -> PlaybackDiscoveryTarget.Rejection? {
            let row = JacRedSource.Entry(tracker: nil, title: title, size: nil, sizeName: nil, sid: nil, pir: nil,
                                        magnet: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567")
            return JacRedSource.rejection(row, target: target)
        }

        XCTAssertNil(rejected("Локализованное название / Verified title [02x01-04] (2026) WEBRip"))
        XCTAssertNil(rejected("Локализованное название (ТВ-2) | Verified title (2nd Season) (2026) [1-4]"))
        XCTAssertEqual(rejected("Verified title [S02E04] (2026)"), .episode)
        XCTAssertEqual(rejected("Verified title [02x01-02] (2026)"), .episode)
        XCTAssertEqual(rejected("Verified title [02x04-01] (2026)"), .episode)
        XCTAssertEqual(rejected("Verified title [S01] (2026)"), .season)
        XCTAssertEqual(rejected("Verified title [S01] / Verified title [S02] (2026)"), .season)
        XCTAssertEqual(rejected("Verified title [S02] (2015)"), .year)
    }

    func testCanonicalIdentityProducesSameSourceSetAcrossCatalogEntryPoints() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SourceDiscoveryFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        await OnlineSessionCache.shared.clearAll()
        var options = OnlineResolver.Configuration()
        options.cdnVideoHubEnabled = false
        options.hdRezkaEnabled = false
        options.anixartKodikEnabled = false
        options.jacRedEnabled = false
        options.aniLibriaEnabled = false
        let resolver = OnlineResolver(session: session, config: options)
        let cards = [
            LibraryItem(id: "tmdb:tv:570001", title: "Заголовок в поиске", kind: .series, year: 2024),
            LibraryItem(id: "tmdb:tv:570001", title: "Другой вариант названия", kind: .series, year: 2023,
                        originalTitle: "Another rendering", alternateTitles: ["An unrelated user query"]),
            LibraryItem(id: "stremio:series:tt1234507", title: "Different label on the home shelf", kind: .series,
                        year: 2023, alternateTitles: ["A misleading synonym"])
        ]
        for card in cards {
            let result = await resolver.resolveStreams(for: card, imdbID: cards.first?.id == card.id ? nil : "tt1234507",
                                                       season: 2, episode: 3)
            XCTAssertEqual(Set(result.variants.map(\.sourceName)), ["Filmix"])
            XCTAssertEqual(result.variants.map(\.link.url), ["https://media.example/confirmed-720.mp4"])
            XCTAssertTrue(result.warnings.contains { $0.contains("Collaps") })
        }
    }

    func testCompletedFastProviderArrivesWhileAnotherProviderIsPending() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SourceDiscoveryFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        await OnlineSessionCache.shared.clearAll()
        var options = OnlineResolver.Configuration()
        options.cdnVideoHubEnabled = false
        options.hdRezkaEnabled = false
        options.anixartKodikEnabled = false
        options.jacRedEnabled = false
        options.aniLibriaEnabled = false
        let resolver = OnlineResolver(session: session, config: options)
        let card = LibraryItem(id: "tmdb:tv:570001", title: "Metadata", kind: .series, year: 2024)
        var events: [String] = []
        for await update in resolver.streamResolve(for: card, imdbID: "tt1234508", season: 2, episode: 3) {
            if !update.links.isEmpty { events.append(update.sourceName) }
            if update.phase == .finished { events.append("\(update.sourceName)-finished") }
        }
        let first = try XCTUnwrap(events.firstIndex(of: "Filmix"))
        let slow = try XCTUnwrap(events.firstIndex(of: "Collaps-finished"))
        XCTAssertLessThan(first, slow)
        XCTAssertTrue(events.contains("Collaps"))
    }

    func testCollapsAcceptsMixedEpisodeNumberFormatsAndNeverTreatsASeriesAsAMovie() throws {
        let html = #"""
        function makePlayer(opts) { if (opts) { return opts; } }
        setTimeout(() => makePlayer(opts), 10)
        makePlayer({title:"Verified title",seasons:[{"season":2,"episodes":[
          {"episode":3,"hls":"https://media.example/series-3.m3u8"},
          {"episode":"4","hls":"https://media.example/series-4.m3u8"},
          {"episode":"not a number","hls":"https://media.example/invalid.m3u8"}
        ]}]})
        """#
        let parsed = try XCTUnwrap(CollapsSource.parseHTML(html))
        XCTAssertEqual(parsed.episodes.map(\.episode), [3, 4])
        XCTAssertNil(parsed.movieHLS)
        XCTAssertNil(CollapsSource.parseHTML(#"makePlayer({seasons:[{hls:"https://media.example/episode.m3u8"}]})"#))
    }

    func testAlicizationMatchesHDRezkaTV3AndAnixartTV1AndParsesMultiDivOtherParts() throws {
        let alicization = LibraryItem(
            id: "mal:anime:36474",
            title: "Мастера Меча Онлайн: Алисизация",
            kind: .series,
            anime: true,
            year: 2018,
            episodeCount: 24,
            originalTitle: "Sword Art Online: Alicization"
        )
        let releaseTarget = PlaybackDiscoveryTarget(
            item: alicization,
            local: .init(season: 1, number: 1),
            global: .init(season: 3, number: 1)
        )

        // HDRezka 28555 ([ТВ-3], 2018) and Anixart 2625 (ТВ-1, 2018) must match, while War of Underworld / spin-offs / wrong years must not.
        XCTAssertNil(releaseTarget.rejection(
            names: ["Мастера меча онлайн: Алисизация [ТВ-3]", "Sword Art Online: Alicization TV-3"],
            year: 2018, kind: nil
        ))
        XCTAssertNil(releaseTarget.rejection(
            names: ["Мастера меча онлайн: Алисизация ТВ-1", "Sword Art Online: Alicization TV-1"],
            year: 2018, kind: .series, expectedEpisodeCount: 24, candidateEpisodeCount: 24
        ))
        XCTAssertEqual(releaseTarget.rejection(
            names: ["Мастера меча онлайн: Алисизация — Война в Подмирье [ТВ-4]"],
            year: 2019, kind: .series
        ), .title)
        XCTAssertEqual(releaseTarget.rejection(
            names: ["Мастера Меча Онлайн: Альтернативная «Призрачная пуля» [ТВ-1]"],
            year: 2018, kind: .series
        ), .title)

        // Explicit sequel titles ("Фрирен 2") must never accept [ТВ-1] even without year mismatch.
        let frieren2 = LibraryItem(id: "mal:anime:59978", title: "Фрирен 2", kind: .series, year: 2026)
        let frieren2Target = PlaybackDiscoveryTarget(item: frieren2, local: .init(season: 1, number: 1), global: .init(season: 2, number: 1))
        XCTAssertEqual(frieren2Target.rejection(names: ["Фрирен [ТВ-1]"], year: 2026, kind: .series), .title)

        // pickRezkaMatch in release scope (season=1, globalSeason=3) must keep [ТВ-3] instead of rejecting it as non-season-1.
        let alicizationRezka = HDRezkaSource.SearchResult(
            id: "28555",
            title: "Мастера меча онлайн: Алисизация [ТВ-3]",
            originalTitle: "Sword Art Online: Alicization TV-3",
            year: 2018,
            url: URL(string: "https://rezka.fi/animation/fantasy/28555-mastera-mecha-onlayn-alisizaciya-tv-3-2018.html")!,
            posterURL: nil
        )
        let wrongTV = HDRezkaSource.SearchResult(
            id: "2038",
            title: "Мастера меча онлайн [ТВ-1]",
            originalTitle: "Sword Art Online",
            year: 2012,
            url: URL(string: "https://rezka.fi/animation/drama/2038-mastera-mecha-onlayn-tv-1-2012.html")!,
            posterURL: nil
        )
        XCTAssertEqual(
            OnlineResolver.pickRezkaMatch(
                from: [wrongTV, alicizationRezka],
                titles: releaseTarget.queries(limit: 4),
                year: 2018,
                season: 1,
                globalSeason: 3,
                isSeries: true
            )?.id,
            "28555"
        )

        // Multi-div HDRezka otherParts HTML must preserve full part title rather than stopping at "<div class=\"td num\">6</div>".
        let html = #"""
        <div class="b-post__partcontent">
          <div class="b-post__partcontent_item" data-url="https://rezka.fi/animation/fantasy/28555-mastera-mecha-onlayn-alisizaciya-tv-3-2018.html">
            <div class="td num">6</div>
            <div class="td title"><a href="https://rezka.fi/animation/fantasy/28555-mastera-mecha-onlayn-alisizaciya-tv-3-2018.html">Мастера меча онлайн: Алисизация [ТВ-3]</a></div>
            <div class="td year">2018 год</div>
          </div>
          <div class="b-post__partcontent_item current">
            <div class="td num">1</div>
            <div class="td title">Мастера меча онлайн [ТВ-1]</div>
          </div>
        </div>
        <div class="b-simple_season__item" data-tab_id="1">Сезон 1</div>
        <li class="b-simple_season__item" data-tab_id="1">Сезон 1</li>
        <a data-translator_id="105" title="StudioBand">StudioBand</a>
        <script>initCDNSeriesEvents(2038, 105, 1, 1);</script>
        """#
        let parsed = try XCTUnwrap(HDRezkaSource.parsePageHTML(
            html,
            pageURL: URL(string: "https://rezka.fi/animation/drama/2038-mastera-mecha-onlayn-tv-1-2012.html")!,
            mirror: URL(string: "https://rezka.fi")!
        ))
        XCTAssertEqual(parsed.otherParts.count, 1)
        XCTAssertEqual(parsed.otherParts.first?.title, "Мастера меча онлайн: Алисизация [ТВ-3]")
        XCTAssertEqual(parsed.otherParts.first?.url.path, "/animation/fantasy/28555-mastera-mecha-onlayn-alisizaciya-tv-3-2018.html")
    }
}

private final class SourceDiscoveryFixture: URLProtocol, @unchecked Sendable {
    private var pending: DispatchWorkItem?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let status: Int
        let body: String
        let delay: TimeInterval
        switch url.host {
        case "rezka-fixture.example":
            if url.path == "/engine/ajax/search.php" {
                client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
                return
            }
            status = 200
            delay = 0
            if url.path.hasPrefix("/search") {
                body = #"""
                <div class="b-content__inline_item" data-id="12113" data-url="https://rezka-fixture.example/animation/adventures/12113-van-pis-1999.html">
                <div class="b-content__inline_item-link"><a>Ван-Пис</a><div>1999, Япония</div></div></div>
                """#
            } else {
                body = #"<html><title>Проверяем, что вы не бот!</title><link href="/.within.website/challenge.css"></html>"#
            }
        case "api.themoviedb.org":
            status = 200
            delay = 0
            if url.path.hasPrefix("/3/find/") {
                body = #"{"movie_results":[],"tv_results":[{"id":570001}]}"#
            } else {
                body = #"{"id":570001,"name":"Verified title","first_air_date":"2024-02-01","external_ids":{"imdb_id":"tt1234507"}}"#
            }
        case "filmixapp.cyou":
            status = 200
            delay = 0
            if url.path.hasSuffix("/search"),
               URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(.init(name: "story", value: "Verified title")) == true {
                body = #"[{"id":1,"title":"Wrong result","year":2024},{"id":2,"title":"Verified title","year":2024}]"#
            } else if url.path.hasSuffix("/post/2") {
                body = #"{"id":2,"player_links":{"playlist":{"2":{"Dub":{"3":{"link":"https://media.example/confirmed-%s.mp4","qualities":[720]}}}}}}"#
            } else {
                body = "[]"
            }
        case "api.nextembed.ws" where url.path.hasSuffix("/tt1234508"):
            status = 200
            delay = 0.35
            body = #"makePlayer({title:"Verified title",seasons:[{"season":2,"episodes":[{"episode":3,"hls":"https://media.example/confirmed.m3u8"}]}]})"#
        default:
            status = 503
            delay = 0.35
            body = ""
        }
        if delay == 0 {
            send(status: status, body: body, url: url)
        } else {
            let work = DispatchWorkItem { [weak self] in self?.send(status: status, body: body, url: url) }
            pending = work
            DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    override func stopLoading() { pending?.cancel() }

    private func send(status: Int, body: String, url: URL) {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
