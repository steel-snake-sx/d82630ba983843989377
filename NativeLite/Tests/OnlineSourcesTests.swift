import Foundation
import LibXray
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

        XCTAssertEqual(HDRezkaSource.queryVariants(for: "Зелёная миля").prefix(2), ["Зелёная миля", "Зеленая миля"])
    }

    func testMetadataTextCleanerStripsBBCodeHTMLAndPreservesUltraQuality() throws {
        let dirty = "[character=186854]Химмель[/character] отправился в [b]путь[/b].<br>Новая &laquo;глава&raquo; &mdash; [spoiler]секрет[/spoiler]&#33;"
        let clean = MetadataTextCleaner.clean(dirty)
        XCTAssertEqual(clean, "Химмель отправился в путь.\nНовая «глава» — секрет!")

        let decoded = "[1080p <span class=\"hd-tooltip-crutch\">Ultra</span> <img src=\"/vip.png\" alt=\"\"/>]https://cdn.example/ultra.m3u8,[720p]https://cdn.example/720.m3u8"
        let playlist = HDRezkaSource.parseQualityPlaylist(decoded)
        XCTAssertEqual(playlist.count, 2)
        XCTAssertEqual(playlist.last?.quality, "1080p Ultra")
        XCTAssertEqual(DisplayQualityFilter.height(from: "1080p Ultra"), 1080)

        let link = MediaLink(title: "HDRezka · Дубляж · 1080p Ultra", url: "https://cdn.example/ultra.m3u8", voice: "Дубляж", quality: "1080p Ultra")
        XCTAssertEqual(StreamQuality.declaredLabel(for: link), "1080p Ultra")
    }

    func testHDRezkaTranslatorsMultiTagParsing() {
        let html = """
        <ul id="translators-list">
          <li class="b-translator__item active" data-translator_id="56" title="Дубляж">Дубляж</li>
          <a class="b-translator__item b-prem_translator" data-translator_id='3' href="#t:3">Кравец &amp; Co <img src="/flag.png"/></a>
          <li class="b-translator__item" data-translator_id="238" data-director="1"><span>Оригинал (+субтитры)</span></li>
        </ul>
        """
        let parsed = HDRezkaSource.parseTranslators(in: html)
        XCTAssertEqual(parsed.map(\.id), ["56", "3", "238"])
        XCTAssertEqual(parsed.map(\.name), ["Дубляж", "Кравец & Co", "Оригинал (+субтитры)"])
        XCTAssertEqual(parsed[2].isDirector, "1")
    }

    func testRezkaPreservesTranslatorVariantsAndEncodedUltra() throws {
        let html = """
        <script>sof.tv.initCDNMoviesEvents(3, 15, 0, 0, 0, {});</script>
        <div class='b-translator__item' data-translator_id='6' title='Дубляж > версия 1'>
          <span>Дубляж</span><img title='Украинский'/>
        </div>
        <button data-translator_id='6' data-director='1'>Другая версия <img alt='Казахский'></button>
        """
        let details = try XCTUnwrap(HDRezkaSource.parsePageHTML(html))
        XCTAssertEqual(details.translators.map(\.id), ["15", "6", "6"])
        XCTAssertEqual(details.translators.map(\.name), ["По умолчанию", "Дубляж > версия 1 (Украинский)", "Другая версия (Казахский)"])
        XCTAssertEqual(details.translators.last?.isDirector, "1")
        let playlist = #"[720p]https://cdn.example/720.mp4,[1080p &amp;lt;span data-test=&quot;a,b]c&quot;&amp;gt;Ultra&amp;lt;/span&amp;gt;]https://cdn.example/ultra.m3u8"#
        XCTAssertEqual(HDRezkaSource.parseQualityPlaylist(playlist).map(\.quality), ["1080p Ultra", "720p"])
    }

    func testAnixartEpisodePositionsNeverSubstituteMissingEpisode() {
        let oneBased = [AnixartSource.EpisodeEntry(position: 1, url: "first"), .init(position: 3, url: "third")]
        XCTAssertEqual(AnixartSource.episode(in: oneBased, number: 3)?.url, "third")
        XCTAssertNil(AnixartSource.episode(in: oneBased, number: 2))
        let zeroBased = [AnixartSource.EpisodeEntry(position: 0, url: "first"), .init(position: 1, url: "second")]
        XCTAssertEqual(AnixartSource.episode(in: zeroBased, number: 2)?.url, "second")
        XCTAssertNil(AnixartSource.episode(in: zeroBased, number: 3))
    }

    func testKodikUsesItsOwnHeadersRegardlessOfAniLibriaDub() throws {
        let media = try XCTUnwrap(URL(string: "https://falcon.cloud2.solodcdn.com/episode/720.m3u8"))
        XCTAssertEqual(NetworkManager.playbackHeaders(for: media, hint: "AniLibria")["Referer"], "https://kodikplayer.com/")
        XCTAssertNil(NetworkManager.playbackHeaders(for: media, hint: "AniLibria")["Origin"])
        XCTAssertFalse(StreamProxyServer.shouldProxy(url: media, sourceHint: "Kodik · AniLibria · 720p"))
        XCTAssertTrue(KodikStreamResolver.isRegionDenial("<p>Видео запрещено к просмотру в данной стране</p>"))
        XCTAssertFalse(KodikStreamResolver.isRegionDenial("<p>Ошибка сервера</p>"))
    }

    func testRezkaUsesTranslatorSpecificEpisodeIDsOnlyForConfirmedSeason() {
        let entry = HDRezkaSource.EpisodeItem(season: "1", episode: "29", title: "Серия 1")
        let lineup = (seasons: [(id: "1", name: "Сезон 1")], episodes: [entry])
        XCTAssertNil(HDRezkaSource.advertisedEpisode(lineup: lineup, season: 2, episode: 1, standalone: false))
        XCTAssertEqual(HDRezkaSource.advertisedEpisode(lineup: lineup, season: 2, episode: 1, standalone: true), entry)
        XCTAssertNil(HDRezkaSource.advertisedEpisode(lineup: lineup, season: 2, episode: 2, standalone: true))
    }

    func testRezkaReadsPlayerTabIDsAndDistinguishesLoginFromTransportFailure() throws {
        let html = """
        <script>sof.tv.initCDNSeriesEvents(540, 7, 2, 1, {});</script>
        <li class='b-simple_season__item' data-tab_id='4'>Сезон 2</li>
        <li class='b-simple_episode__item' data-season_id='4' data-episode_id='13'>
          Серия 3
        </li>
        """
        let page = try XCTUnwrap(HDRezkaSource.parsePageHTML(html))
        let entry = HDRezkaSource.advertisedEpisode(lineup: (page.seasons, page.episodes), season: 2, episode: 3, standalone: false)
        XCTAssertEqual(entry?.season, "4")
        XCTAssertEqual(entry?.episode, "13")
        XCTAssertThrowsError(try HDRezkaSource.checkHTMLAccess("<title>Вход на HDRezka</title>")) {
            guard case HDRezkaSource.AuthError.sessionRequired = $0 else { return XCTFail("Expected login wall") }
        }
        XCTAssertTrue(HDRezkaSource.stopsSearchOnMirror(URLError(.timedOut)))
        XCTAssertFalse(HDRezkaSource.stopsSearchOnMirror(MediaLocationError.http(404)))
        XCTAssertEqual(HDRezkaSource.origin(of: try XCTUnwrap(URL(string: "https://REZKA.ag:443/films"))), "https://rezka.ag")
        XCTAssertNotEqual(HDRezkaSource.origin(of: try XCTUnwrap(URL(string: "https://hdrzk.org/films"))), "https://rezka.ag")
    }

    func testSequelSeasonInferenceAndRezkaMatch() throws {
        XCTAssertEqual(TitleMatching.extractedSeason(from: "Провожающая в последний путь Фрирен 2"), 2)
        XCTAssertEqual(TitleMatching.extractedSeason(from: "Sousou no Frieren 2nd Season"), 2)
        XCTAssertEqual(TitleMatching.extractedSeason(from: "Frieren: Beyond Journey's End Season 2"), 2)
        XCTAssertEqual(TitleMatching.extractedSeason(from: "Фрирен, провожающая в последний путь [ТВ-2]"), 2)

        let frieren2 = LibraryItem(
            id: "shiki:59978",
            title: "Провожающая в последний путь Фрирен 2",
            kind: .series,
            anime: true,
            year: 2026,
            episodeCount: 10,
            originalTitle: "Sousou no Frieren 2nd Season"
        )
        XCTAssertEqual(TitleMatching.effectiveSeason(for: frieren2, selectedSeason: 1), 2)

        let ironMan2 = LibraryItem(id: "tmdb:movie:10138", title: "Железный человек 2", kind: .movie, year: 2010)
        XCTAssertNil(TitleMatching.effectiveSeason(for: ironMan2, selectedSeason: nil))

        let mirror = URL(string: "https://hdrzk.org")!
        let r1 = HDRezkaSource.SearchResult(
            id: "62195",
            title: "Фрирен, провожающая в последний путь [ТВ-1]",
            originalTitle: "Sousou no Frieren",
            year: 2023,
            url: mirror.appendingPathComponent("animation/fantasy/62195.html"),
            posterURL: nil
        )
        let r2 = HDRezkaSource.SearchResult(
            id: "85860",
            title: "Фрирен, провожающая в последний путь [ТВ-2]",
            originalTitle: "Sousou no Frieren 2",
            year: 2026,
            url: mirror.appendingPathComponent("animation/fantasy/85860.html"),
            posterURL: nil
        )
        let queries = OnlineResolver.titleCandidates(for: frieren2)
        let picked = try XCTUnwrap(OnlineResolver.pickRezkaMatch(from: [r1, r2], titles: queries, year: 2026, season: 2))
        XCTAssertEqual(picked.id, "85860")
    }

    func testShikimoriDecodeCleansBBCodeAndPrefersLatinOriginalTitle() throws {
        let json = Data("""
        {
          "data": {
            "animes": [
              {
                "id": "59978",
                "malId": "59978",
                "name": "Sousou no Frieren 2nd Season",
                "russian": "Провожающая в последний путь Фрирен 2",
                "english": "Frieren: Beyond Journey's End Season 2",
                "japanese": "葬送のフリーレン 第2期",
                "kind": "tv",
                "description": "[character=186854]Химмель[/character] и команда продолжают путь.",
                "episodes": 10,
                "score": 9.1,
                "airedOn": { "year": 2026 },
                "genres": [{ "name": "Fantasy", "russian": "Фэнтези", "kind": "genre" }]
              }
            ]
          }
        }
        """.utf8)
        let items = try ShikimoriCatalog.decode(json)
        let first = try XCTUnwrap(items.first)
        XCTAssertEqual(first.overview, "Химмель и команда продолжают путь.")
        XCTAssertEqual(first.originalTitle, "Frieren: Beyond Journey's End Season 2")
    }

    func testRoutedNetworkSplitClassificationAndFailoverPlan() throws {
        // Direct-only: Kodik, dynamic solodcdn CDNs, Anixsekai, CDNVideoHub, loopback/LAN
        XCTAssertEqual(RoutedNetworkCore.classifyRoute(for: URL(string: "https://kodikplayer.com/seria/1/abc")!), .alwaysDirect)
        XCTAssertEqual(RoutedNetworkCore.classifyRoute(for: URL(string: "https://cloud-01.solodcdn.com/hls/720.m3u8")!), .alwaysDirect)
        XCTAssertEqual(RoutedNetworkCore.classifyRoute(for: URL(string: "https://api-s.anixsekai.com/search/releases/0")!), .alwaysDirect)
        XCTAssertEqual(RoutedNetworkCore.classifyRoute(for: URL(string: "https://plapi.cdnvideohub.com/api/v1/player/sv/playlist")!), .alwaysDirect)
        XCTAssertEqual(RoutedNetworkCore.classifyRoute(for: URL(string: "http://192.168.1.2:2424/api/files")!), .alwaysDirect)

        // Proxy-preferred when Xray is active: TMDB, posters, Comet, Torrentio, Cinemeta, AniLibria
        XCTAssertEqual(RoutedNetworkCore.classifyRoute(for: URL(string: "https://api.themoviedb.org/3/trending/all/week")!), .proxyWhenAvailable)
        XCTAssertEqual(RoutedNetworkCore.classifyRoute(for: URL(string: "https://image.tmdb.org/t/p/w342/poster.jpg")!), .proxyWhenAvailable)
        XCTAssertEqual(RoutedNetworkCore.classifyRoute(for: URL(string: "https://torrentio.strem.fun/manifest.json")!), .proxyWhenAvailable)
        XCTAssertEqual(RoutedNetworkCore.classifyRoute(for: URL(string: "https://comet.feels.legal/manifest.json")!), .proxyWhenAvailable)
        XCTAssertEqual(RoutedNetworkCore.classifyRoute(for: URL(string: "https://v3-cinemeta.strem.io/manifest.json")!), .proxyWhenAvailable)
        XCTAssertEqual(RoutedNetworkCore.classifyRoute(for: URL(string: "https://anilibria.top/api/v1/anime/releases/latest")!), .proxyWhenAvailable)

        // Direct with Xray fallback in .smart mode
        XCTAssertEqual(RoutedNetworkCore.classifyRoute(for: URL(string: "https://hdrzk.org/")!), .directWithProxyFallback)
        XCTAssertEqual(RoutedNetworkCore.classifyRoute(for: URL(string: "https://shikimori.io/api/graphql")!), .directWithProxyFallback)

        // Verify active routing plan keeps Kodik direct while sending TMDB/Comet/posters through Xray
        let core = RoutedNetworkCore.shared
        core.configureXrayRouting(httpPort: 18080, routingMode: .smart)
        defer { core.configureXrayRouting(httpPort: nil, routingMode: .smart) }

        XCTAssertEqual(core.routePlan(for: URL(string: "https://cloud.solodcdn.com/video.m3u8")!, sourceHint: "Kodik").primaryLabel, "Прямой")
        XCTAssertFalse(StreamProxyServer.shouldProxy(url: URL(string: "https://cloud.solodcdn.com/video.m3u8")!, sourceHint: "Kodik"))
        XCTAssertEqual(core.routePlan(for: URL(string: "https://image.tmdb.org/t/p/w342/poster.jpg")!).primaryLabel, "Xray")
        XCTAssertEqual(core.routePlan(for: URL(string: "https://comet.feels.legal/manifest.json")!).primaryLabel, "Xray")
        XCTAssertTrue(core.shouldProxyPlayback(url: URL(string: "https://anilibria.top/video.m3u8")!, sourceHint: "AniLibria"))
    }

    func testXraySubscriptionRepeatedQueryFieldsDoNotTrap() throws {
        let link = "vless://00000000-0000-4000-8000-000000000001@example.test:443?type=xhttp&TYPE=tcp&security=tls&security=none#Saved"
        let nodes = try XrayCoreService.parseNodes(fromSubscriptionText: link)
        XCTAssertEqual(nodes.count, 1)
        XCTAssertEqual(nodes.first?.transport, "xhttp")
        XCTAssertEqual(nodes.first?.security, "tls")
        XCTAssertEqual(nodes.first?.rawLink, link)
    }

    func testSavedXrayNodesRestoreFromOldKeychainPayloadWithoutChangingIdentity() throws {
        let uuid = UUID()
        let oldPayload = """
        [{"id":"\(uuid.uuidString)","name":"Saved","rawLink":"vless://sample@example.test:443",
        "scheme":"vless","transport":"xhttp","security":"tls","host":"example.test","port":"443","latencyMs":142}]
        """
        let legacy = Data(oldPayload.utf8).base64EncodedString()
        let restored = XrayCoreService.restoreNodes(file: Data("broken file".utf8), legacy: { legacy })
        XCTAssertEqual(restored.nodes.first?.id, uuid)
        XCTAssertEqual(restored.nodes.first?.connectLatencyMs, 142)
        XCTAssertEqual(restored.nodes.first?.rawLink, "vless://sample@example.test:443")
        let persisted = XrayCoreService.restoreNodes(file: try XCTUnwrap(restored.migration), legacy: {
            XCTFail("An existing migrated file should avoid loading legacy secrets again")
            return nil
        })
        XCTAssertEqual(persisted.nodes, restored.nodes)
        XCTAssertNil(persisted.migration)
    }

    func testXraySubscriptionXHTTPAndTCPValidation() throws {
        let vlessXHTTP = "vless://11111111-1111-4111-8111-111111111111@example.com:443?encryption=none&security=reality&sni=www.yahoo.com&fp=chrome&pbk=4mN7X8k9rQ0yP2wS5tU7vW9xY1zA3bC5dE7fG9hJ1kM&sid=ab12&type=xhttp&path=%2Fxhttp&mode=auto#NL%20XHTTP"
        let vlessTCP = "vless://22222222-2222-4222-8222-222222222222@example.org:443?encryption=none&security=tls&sni=example.org&type=tcp&flow=xtls-rprx-vision#FI%20TCP"
        let subText = Data("\(vlessXHTTP)\n\(vlessTCP)\n".utf8).base64EncodedString()

        let nodes = try XrayCoreService.parseNodes(fromSubscriptionText: subText)
        XCTAssertEqual(nodes.count, 2)
        XCTAssertEqual(nodes[0].name, "NL XHTTP")
        XCTAssertEqual(nodes[0].transport, "xhttp")
        XCTAssertEqual(nodes[0].security, "reality")
        XCTAssertEqual(nodes[1].name, "FI TCP")
        XCTAssertEqual(nodes[1].transport, "tcp")
        XCTAssertEqual(nodes[1].security, "tls")

        for node in nodes {
            let runtimeJSON = try XrayCoreService.buildRuntimeConfig(for: node.rawLink, httpPort: 28080, socksPort: 28081)
            XCTAssertTrue(runtimeJSON.contains("kodikplayer.com"))
            XCTAssertTrue(runtimeJSON.contains("solodcdn.com"))
            XCTAssertFalse(runtimeJSON.contains("geoip:private"))

            let envelope: [String: Any] = [
                "apiVersion": 3,
                "method": "testXray",
                "payload": ["xrayJson": runtimeJSON]
            ]
            let reqData = try JSONSerialization.data(withJSONObject: envelope)
            let reqStr = try XCTUnwrap(String(data: reqData, encoding: .utf8))
            let rawResp = LibXrayInvoke(reqStr)
            let respObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(rawResp.utf8)) as? [String: Any])
            XCTAssertEqual(respObj["success"] as? Bool, true, "LibXray testXray failed for \(node.name): \(rawResp)")
        }

        let portsReq = #"{"apiVersion":3,"method":"getFreePorts","payload":{"count":2}}"#
        let portsResp = LibXrayInvoke(portsReq)
        let portsObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(portsResp.utf8)) as? [String: Any])
        XCTAssertEqual(portsObj["success"] as? Bool, true)
    }

    func testManualRoutingOverridesAndXrayDomainRulesAndTCPPing() async throws {
        let core = RoutedNetworkCore.shared
        core.configureXrayRouting(httpPort: 18080, routingMode: .smart)
        defer {
            core.updateManualRouting(ManualRoutingSettings())
            core.configureXrayRouting(httpPort: nil, routingMode: .smart)
        }

        var manual = ManualRoutingSettings()
        manual.serviceOverrides["kodik"] = .proxy
        manual.serviceOverrides["tmdb-api"] = .direct
        manual.customRules.append(CustomDomainRule(id: UUID(), domain: "custom-tracker.example", route: .proxy))
        manual.customRules.append(CustomDomainRule(id: UUID(), domain: "private.solodcdn.com", route: .direct))
        core.updateManualRouting(manual)

        let kodikURL = URL(string: "https://cloud.solodcdn.com/video.m3u8")!
        XCTAssertEqual(core.routePlan(for: kodikURL, sourceHint: "Kodik").primaryLabel, "Xray (ручн.)")
        XCTAssertTrue(StreamProxyServer.shouldProxy(url: kodikURL, sourceHint: "Kodik"))

        let tmdbURL = URL(string: "https://api.themoviedb.org/3/movie/550")!
        XCTAssertEqual(core.routePlan(for: tmdbURL).primaryLabel, "Прямой (ручн.)")

        let customURL = URL(string: "https://sub.custom-tracker.example/announce")!
        XCTAssertEqual(core.routePlan(for: customURL).primaryLabel, "Xray (ручн.)")

        let runtimeJSON = try XrayCoreService.buildRuntimeConfig(
            for: #"{"outbounds":[{"protocol":"freedom"}]}"#,
            httpPort: 18080,
            socksPort: 18081,
            domainRules: core.xrayDomainRoutingRules()
        )
        let config = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(runtimeJSON.utf8)) as? [String: Any])
        let routing = try XCTUnwrap(config["routing"] as? [String: Any])
        let rules = try XCTUnwrap(routing["rules"] as? [[String: Any]])
        func firstOutbound(for host: String) -> String? {
            rules.first { rule in
                (rule["domain"] as? [String])?.contains { pattern in
                    let suffix = String(pattern.dropFirst("domain:".count))
                    return host == suffix || host.hasSuffix("." + suffix)
                } == true
            }?["outboundTag"] as? String
        }
        XCTAssertEqual(firstOutbound(for: "kodikplayer.com"), "proxy")
        XCTAssertEqual(firstOutbound(for: "private.solodcdn.com"), "direct")
        XCTAssertEqual(core.routePlan(for: URL(string: "https://private.solodcdn.com/")!).primaryLabel, "Прямой (ручн.)")
        XCTAssertEqual(firstOutbound(for: "sub.custom-tracker.example"), "proxy")
        XCTAssertEqual(firstOutbound(for: "api.themoviedb.org"), "direct")
        XCTAssertEqual(firstOutbound(for: "image.tmdb.org"), "proxy")

        XCTAssertEqual(CustomDomainRule.normalizedDomain(from: "https://Example.ORG/path?q=1"), "example.org")
        XCTAssertNil(CustomDomainRule.normalizedDomain(from: "notadomain"))

        // Verify TCP ping executes cleanly without mutating or clearing nodes
        let unreachableNode = XrayNode(
            id: UUID(),
            name: "Closed Port",
            rawLink: "vless://11111111-1111-4111-8111-111111111111@127.0.0.1:1?type=tcp#Closed",
            scheme: "vless",
            transport: "tcp",
            security: "",
            host: "127.0.0.1",
            port: "1"
        )
        let tcpResults = await XrayCoreService.measureTCPBatch(for: [unreachableNode])
        XCTAssertEqual(tcpResults.count, 1)
        XCTAssertEqual(tcpResults[unreachableNode.id], -1)
    }

    func testAutoDoHParallelProbeRejectsTMDBLoopbackAndSkipsHTTPErrors() async throws {
        // 1. JSON answer with 127.0.0.1 for TMDB must be rejected; valid public A record passes.
        let poisonedJSON = Data(#"{"Status":0,"Answer":[{"type":1,"data":"127.0.0.1"}]}"#.utf8)
        XCTAssertTrue(NetworkManager.validResolvedIPv4s(fromDoHJSON: poisonedJSON).isEmpty)

        let validJSON = Data(#"{"Status":0,"Answer":[{"type":1,"data":"54.192.138.23"}]}"#.utf8)
        XCTAssertEqual(NetworkManager.validResolvedIPv4s(fromDoHJSON: validJSON), ["54.192.138.23"])

        let nxdomainJSON = Data(#"{"Status":3,"Answer":[{"type":1,"data":"54.192.138.23"}]}"#.utf8)
        XCTAssertTrue(NetworkManager.validResolvedIPv4s(fromDoHJSON: nxdomainJSON).isEmpty)
        let truncatedJSON = Data(#"{"Status":0,"TC":true,"Answer":[{"type":1,"data":"54.192.138.23"}]}"#.utf8)
        XCTAssertTrue(NetworkManager.validResolvedIPv4s(fromDoHJSON: truncatedJSON).isEmpty)

        // 2. Parallel probe across Cloudflare / Google / AdGuard:
        //    - Google returns 127.0.0.1 for api.themoviedb.org -> MUST be rejected even with HTTP 200.
        //    - Cloudflare returns HTTP 500 -> rejected.
        //    - AdGuard returns valid public IPs for all source probe hosts -> selected!
        let selected = await NetworkManager.selectHealthyDoHProvider { request in
            let url = try XCTUnwrap(request.url)
            let okResp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let failResp = HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!
            let host = url.host ?? ""
            let queryName = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "name" })?.value ?? ""

            if host.contains("dns.google") {
                if queryName == "api.themoviedb.org" {
                    return (Data(#"{"Status":0,"Answer":[{"type":1,"data":"127.0.0.1"}]}"#.utf8), okResp)
                }
                return (Data(#"{"Status":0,"Answer":[{"type":1,"data":"104.21.10.1"}]}"#.utf8), okResp)
            }
            if host.contains("cloudflare-dns.com") {
                return (Data(), failResp)
            }
            return (Data(#"{"Status":0,"Answer":[{"type":1,"data":"54.240.184.10"}]}"#.utf8), okResp)
        }
        XCTAssertEqual(selected?.provider, .adGuardDoH)

        // 3. Excluding current provider prefers healthy alternative when one exists.
        let alternative = await NetworkManager.selectHealthyDoHProvider(excluding: [.cloudflareDoH]) { request in
            let url = try XCTUnwrap(request.url)
            let okResp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"Status":0,"Answer":[{"type":1,"data":"104.21.10.1"}]}"#.utf8), okResp)
        }
        XCTAssertNotNil(alternative)
        XCTAssertNotEqual(alternative?.provider, .cloudflareDoH)

        // 4. Confirmed DNS error classifier ignores HTTP 403/500, TLS timeouts, and local URLs; triggers only on DNS errors.
        let tmdbURL = URL(string: "https://api.themoviedb.org/3/configuration")!
        XCTAssertFalse(NetworkManager.isConfirmedDNSTransportError(MediaLocationError.http(403), for: tmdbURL))
        XCTAssertFalse(NetworkManager.isConfirmedDNSTransportError(MediaLocationError.http(500), for: tmdbURL))
        XCTAssertFalse(NetworkManager.isConfirmedDNSTransportError(URLError(.secureConnectionFailed), for: tmdbURL))
        XCTAssertFalse(NetworkManager.isConfirmedDNSTransportError(URLError(.timedOut), for: tmdbURL))
        XCTAssertFalse(NetworkManager.isConfirmedDNSTransportError(URLError(.cannotConnectToHost), for: tmdbURL))
        XCTAssertFalse(NetworkManager.isConfirmedDNSTransportError(URLError(.cancelled), for: tmdbURL))
        for address in ["localhost.", "127.2.1.1", "172.16.1.2", "[::1]", "[fd00::1]", "printer.local.", "1.1.1.1"] {
            XCTAssertFalse(NetworkManager.isConfirmedDNSTransportError(URLError(.cannotFindHost), for: URL(string: "http://\(address)/")!))
        }
        let localRedirectError = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost, userInfo: [
            NSURLErrorFailingURLErrorKey: URL(string: "http://printer.local/")!
        ])
        XCTAssertFalse(NetworkManager.isConfirmedDNSTransportError(localRedirectError, for: tmdbURL))
        XCTAssertTrue(NetworkManager.isConfirmedDNSTransportError(URLError(.cannotFindHost), for: tmdbURL))
        XCTAssertTrue(NetworkManager.isConfirmedDNSTransportError(URLError(.dnsLookupFailed), for: tmdbURL))
    }

    func testAnimeLibDecodingAndVoiceLabels() throws {
        let searchJSON = Data("""
        {"data":[{"id":21371,"name":"Sousou no Frieren","rus_name":"Провожающая в последний путь Фрирен","eng_name":"Frieren: Beyond Journey's End","slug_url":"21371--sousou-no-frieren-anime","releaseDateString":"29 сентября 2023 г.","shikimori_href":"https://shiki.one/animes/52991"}]}
        """.utf8)
        struct SearchEnvelope: Decodable { let data: [AnimeLibSource.SearchEntry] }
        let search = try JSONDecoder().decode(SearchEnvelope.self, from: searchJSON)
        let entry = try XCTUnwrap(search.data.first)
        XCTAssertEqual(entry.shikimoriID, 52991)
        XCTAssertEqual(entry.year, 2023)
        XCTAssertEqual(entry.slug_url, "21371--sousou-no-frieren-anime")

        let playerJSON = Data("""
        [
          {"id":1,"player":"Kodik","translation_type":{"id":2,"label":"Озвучка"},"team":{"name":"AniLibria.TV"},"src":"//kodikplayer.com/seria/1211977/hash/720p"},
          {"id":2,"player":"Kodik","translation_type":{"id":1,"label":"Субтитры"},"team":{"name":"JAM"},"src":"//kodikplayer.com/seria/1211978/hash/720p"}
        ]
        """.utf8)
        let players = try JSONDecoder().decode([AnimeLibSource.PlayerEntry].self, from: playerJSON)
        XCTAssertEqual(players[0].voiceLabel, "AniLibria.TV")
        XCTAssertEqual(players[1].voiceLabel, "Субтитры: JAM")
    }

    func testVeoVeoEpisodeParsingForMovieAndSeries() async throws {
        let seriesJSON = Data("""
        [
          {
            "id": 1082668,
            "title": "1 серия",
            "order": 1,
            "season": {"id": 207538, "order": 1},
            "episodeVariants": [
              {"id": 1, "filepath": "https://api.rstprgapipt.com/content-router/r/1/88774.m3u8", "title": "LostFilm", "streamQuality": "1080p"},
              {"id": 2, "filepath": "https://api.rstprgapipt.com/content-router/r/2/88775.mp4", "title": "Default", "streamQuality": null}
            ]
          }
        ]
        """.utf8)
        let episodes = try JSONDecoder().decode([VeoVeoSource.EpisodeItem].self, from: seriesJSON)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let source = VeoVeoSource(session: session)
        let links = await source.links(from: episodes, season: 1, episode: 1)
        XCTAssertEqual(links.count, 2)
        XCTAssertEqual(links[0].voice, "LostFilm")
        XCTAssertEqual(links[0].quality, "1080p")
        XCTAssertEqual(links[1].voice, "VeoVeo")
        XCTAssertEqual(links[1].quality, "MP4")

        let emptyForOtherEp = await source.links(from: episodes, season: 1, episode: 2)
        XCTAssertTrue(emptyForOtherEp.isEmpty)
    }

    func testOnlineResolverConfigDefaultsIncludeNewSources() {
        let config = OnlineResolver.Configuration()
        XCTAssertTrue(config.animeLibEnabled)
        XCTAssertTrue(config.veoVeoEnabled)
        XCTAssertTrue(config.hdvbEnabled)
        XCTAssertTrue(config.vibixEnabled)
        XCTAssertFalse(config.zetflixDBEnabled)
        XCTAssertFalse(config.vidSrcEnabled)
        XCTAssertFalse(config.vidLinkEnabled)
        XCTAssertFalse(config.videasyEnabled)
    }

    func testVeoVeoCatalogIndexAndHDVBDecoding() async throws {
        let veoID = await VeoVeoCatalogIndex.shared.veoVeoID(imdbID: "tt0371746", kinopoiskID: nil)
        XCTAssertEqual(veoID, 1577)
        let kpID = await VeoVeoCatalogIndex.shared.kinopoiskID(imdbID: "tt0371746")
        XCTAssertEqual(kpID, "61237")

        let hdvbJSON = Data("""
        [{"translator":"Дубляж [Лицензия]","quality":"HDRip","type":"movie","iframe_url":"https://vid1.example/movie/abc/iframe","block":false}]
        """.utf8)
        let entries = try JSONDecoder().decode([HDVBSource.VideoEntry].self, from: hdvbJSON)
        XCTAssertEqual(entries.first?.translator, "Дубляж [Лицензия]")
        XCTAssertEqual(entries.first?.block, false)
    }

    func testZetflixDBKinopoiskEncoding() {
        XCTAssertEqual(ZetflixDBSource.encodeKinopoiskID("301"), "xAzM")
        XCTAssertNil(ZetflixDBSource.encodeKinopoiskID("abc"))
    }

    func testRussianTitleAndSummaryAreNeverOverwrittenByEnglishMetadata() throws {
        // 1. CatalogCredits.decodeTMDB extracts Russian title & overview alongside cast.
        let tmdbJSON = Data("""
        {
          "id": 1726,
          "title": "Железный человек",
          "overview": "Миллиардер-изобретатель Тони Старк попадает в плен.",
          "backdrop_path": "/bg.jpg",
          "credits": { "cast": [{ "id": 3223, "name": "Роберт Дауни мл.", "character": "Tony Stark" }] }
        }
        """.utf8)
        let title = try XCTUnwrap(CatalogCredits.TMDBTitle(item: LibraryItem(id: "tmdb:movie:1726", title: "Iron Man", kind: .movie)))
        let details = try CatalogCredits.decodeTMDB(tmdbJSON, for: title)
        XCTAssertEqual(details.title, "Железный человек")
        XCTAssertEqual(details.overview, "Миллиардер-изобретатель Тони Старк попадает в плен.")

        // 2. MediaDetailScreen helpers preserve Cyrillic synopsis & upgrade English WatchHistory/Cinemeta cards.
        XCTAssertEqual(
            MediaDetailScreen.preferredRussianTitle(itemTitle: "Iron Man", tmdbTitle: details.title),
            "Железный человек"
        )
        XCTAssertEqual(
            MediaDetailScreen.preferredRussianTitle(itemTitle: "Железный человек", tmdbTitle: "Iron Man"),
            "Железный человек"
        )
        XCTAssertEqual(
            MediaDetailScreen.preferredRussianText([nil, "Русское описание из карточки.", nil, "After being held captive in an Afghan cave..."]),
            "Русское описание из карточки."
        )
        XCTAssertEqual(
            MediaDetailScreen.preferredRussianText([details.overview, "After being held captive in an Afghan cave..."]),
            "Миллиардер-изобретатель Тони Старк попадает в плен."
        )

        // 3. CatalogIdentity.enriched upgrades an English WatchHistory card when Russian TMDB card exists in pool.
        let englishHistory = LibraryItem(
            id: "stremio:movie:tt0371746",
            title: "Iron Man",
            overview: "After being held captive in an Afghan cave...",
            stremio: .init(type: "movie", itemID: "tt0371746"),
            kind: .movie,
            year: 2008,
            catalogTMDBID: 1726
        )
        let russianCatalog = LibraryItem(
            id: "stremio:movie:tt0371746",
            title: "Железный человек",
            overview: "Миллиардер-изобретатель Тони Старк попадает в плен.",
            stremio: .init(type: "movie", itemID: "tt0371746"),
            kind: .movie,
            year: 2008,
            genres: ["боевик", "фантастика", "приключения"],
            catalogTMDBID: 1726
        )
        let enriched = CatalogIdentity.enriched(englishHistory, from: [russianCatalog])
        XCTAssertEqual(enriched.title, "Железный человек")
        XCTAssertEqual(enriched.overview, "Миллиардер-изобретатель Тони Старк попадает в плен.")
        XCTAssertEqual(enriched.genres, ["боевик", "фантастика", "приключения"])
    }

    @MainActor
    func testAutoDoHFallsBackToSystemDNSWhenAllDoHProbesFail() async throws {
        let suite = "NetworkDoHFallback.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var appliedURLs: [URL?] = []
        let manager = NetworkManager(
            defaults: defaults,
            routingCore: RoutedNetworkCore(),
            configureResolver: { appliedURLs.append($0) },
            selectDoHProvider: { _, _ in nil }
        )
        XCTAssertNotNil(appliedURLs.last ?? nil)
        let picked = await manager.beginAutoDoH(reason: "all-blocked")?.value
        XCTAssertNil(picked)
        XCTAssertEqual(manager.activeDoHStatus, "Системный DNS")
        XCTAssertNil(appliedURLs.last ?? URL(string: "https://unexpected.invalid"))
    }

    func testDoHDirectTransportHTTPParsingAndEligibilityChecks() throws {
        let url = URL(string: "https://api.themoviedb.org/3/configuration")!
        XCTAssertTrue(DoHDirectTransport.canFallback(for: URLError(.cannotConnectToHost), url: url))
        XCTAssertTrue(DoHDirectTransport.canFallback(for: URLError(.cannotFindHost), url: url))
        XCTAssertFalse(DoHDirectTransport.canFallback(for: URLError(.timedOut), url: url))
        XCTAssertFalse(DoHDirectTransport.canFallback(for: URLError(.cannotConnectToHost), url: URL(string: "http://127.0.0.1:8080/a")!))
        XCTAssertFalse(DoHDirectTransport.canFallback(for: URLError(.cannotConnectToHost), url: URL(string: "https://localhost/a")!))

        let chunkedPayload = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Type: application/json\r\n\r\n5\r\n{\"a\":\r\n2\r\n1}\r\n0\r\n\r\n".utf8)
        let parsedChunked = try XCTUnwrap(DoHDirectTransport.tryParseHTTPResponse(chunkedPayload, url: url, eof: false, maximumBytes: 1024))
        let (chunkData, chunkHTTP) = try parsedChunked.get()
        XCTAssertEqual(chunkHTTP.statusCode, 200)
        XCTAssertEqual(String(data: chunkData, encoding: .utf8), "{\"a\":1}")

        let fixedPayload = Data("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\ntest".utf8)
        let parsedFixed = try XCTUnwrap(DoHDirectTransport.tryParseHTTPResponse(fixedPayload, url: url, eof: false, maximumBytes: 1024))
        let (fixedData, _) = try parsedFixed.get()
        XCTAssertEqual(String(data: fixedData, encoding: .utf8), "test")
    }

    func testHDRezkaOnePieceSlashAliasesAndHtmlSearch403Fallback() async throws {
        let mirror = URL(string: "https://hdrzk.org")!
        let ajaxHTML = """
        <div class="b-search__live_section">
        <ul class="b-search__section_list">
          <li><a href="https://hdrzk.org/animation/adventures/12113-van-pis-1999.html"><span class="enty">Ван-Пис / Большой куш</span> (One Piece: Wan pîsu / One Piece, аниме, 1999 - ...)</a></li>
          <li><a href="https://hdrzk.org/series/fantasy/59895-one-piece-bolshoy-kush-2023-latest.html"><span class="enty">One Piece. Большой куш</span> (One Piece, сериал, 2023 - ...)</a></li>
          <li><a href="https://hdrzk.org/animation/comedy/8847-van-pis-film-pervyy-2000.html"><span class="enty">Ван-Пис: Фильм первый / Ван-Пис: Великий Золотой Пират</span> (One Piece: The Movie / One Piece: The Great Gold Pirate, аниме, 2000)</a></li>
        </ul>
        </div>
        """
        let parsed = HDRezkaSource.parseAjaxSearchHTML(ajaxHTML, mirror: mirror)
        XCTAssertEqual(parsed.count, 3)
        XCTAssertEqual(parsed[0].id, "12113")
        XCTAssertEqual(parsed[0].originalTitle, "One Piece: Wan pîsu / One Piece")
        let aliases = OnlineResolver.rezkaAliasNames(for: parsed[0])
        XCTAssertTrue(aliases.contains("Ван-Пис"))
        XCTAssertTrue(aliases.contains("Большой куш"))
        XCTAssertTrue(aliases.contains("One Piece"))

        // Target from TMDB (Russian "Ван-Пис") or English/Shikimori ("One Piece", year 1999)
        let tmdbItem = LibraryItem(id: "tmdb:tv:37854", title: "Ван-Пис", kind: .series, anime: true, year: 1999,
                                   originalTitle: "One Piece", catalogTMDBID: 37854)
        let target = PlaybackDiscoveryTarget(item: tmdbItem, local: .init(season: 1, number: 1), global: .init(season: 1, number: 1))
        let accepted = parsed.filter { r in
            target.rejection(names: OnlineResolver.rezkaAliasNames(for: r), year: r.year, kind: nil) == nil
        }
        XCTAssertEqual(accepted.map(\.id), ["12113"])

        let picked = OnlineResolver.pickRezkaMatch(
            from: [parsed[1], parsed[0], parsed[2]],
            titles: ["Ван-Пис", "One Piece"],
            year: 1999,
            season: 1,
            isSeries: true
        )
        XCTAssertEqual(picked?.id, "12113")

        // If AJAX succeeded for "One Piece" (returning only non-1999 results) and /search/ returns 403,
        // search() must return without throwing 403 so the next query ("Ван-Пис") can run.
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RezkaAjaxOnlyMockProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        let rezka = HDRezkaSource(session: session, mirrorString: "https://hdrzk.org")
        let enRows = try await rezka.search("One Piece", maxVariants: 1) { rows in
            rows.contains { target.rejection(names: OnlineResolver.rezkaAliasNames(for: $0), year: $0.year, kind: nil) == nil }
        }
        XCTAssertEqual(enRows.map(\.id), ["59895"])
        let ruRows = try await rezka.search("Ван-Пис", maxVariants: 1) { rows in
            rows.contains { target.rejection(names: OnlineResolver.rezkaAliasNames(for: $0), year: $0.year, kind: nil) == nil }
        }
        XCTAssertEqual(ruRows.first?.id, "12113")
    }

    func testKodikAPIStopsAfterTransportTimeoutWithoutLoopingRemainingTitles() async throws {
        await OnlineSessionCache.shared.clearRouteFailures()
        KodikTimeoutCountingProtocol.reset()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [KodikTimeoutCountingProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        var options = OnlineResolver.Configuration()
        options.cdnVideoHubEnabled = false
        options.collapsEnabled = false
        options.veoVeoEnabled = false
        options.hdvbEnabled = false
        options.vibixEnabled = false
        options.zetflixDBEnabled = false
        options.hdRezkaEnabled = false
        options.filmixEnabled = false
        options.anixartKodikEnabled = false
        options.aniLibriaEnabled = false
        options.animeLibEnabled = false
        options.vidSrcEnabled = false
        options.vidLinkEnabled = false
        options.videasyEnabled = false
        options.jacRedEnabled = false
        options.kodikToken = "test-token"
        let item = LibraryItem(
            id: "shiki:30276", title: "Ванпанчмен", kind: .series, anime: true, year: 2015,
            originalTitle: "One Punch Man", alternateTitles: ["One-Punch Man", "Wanpanman"]
        )
        _ = await OnlineResolver(session: session, config: options).resolveStreams(for: item, imdbID: "tt4508902", season: 1, episode: 1)
        XCTAssertEqual(KodikTimeoutCountingProtocol.kodikRequestCount(), 1, "Kodik / API must stop after first transport timeout instead of trying 10 aliases")
        await OnlineSessionCache.shared.clearRouteFailures()
    }
}

private final class KodikTimeoutCountingProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var count = 0
    static func reset() { lock.withLock { count = 0 } }
    static func kodikRequestCount() -> Int { lock.withLock { count } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        if url.host == "kodik-api.com" {
            Self.lock.withLock { Self.count += 1 }
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class RezkaAjaxOnlyMockProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private static func bodyString(for request: URLRequest) -> String {
        if let body = request.httpBody, !body.isEmpty {
            return String(decoding: body, as: UTF8.self)
        }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return String(decoding: data, as: UTF8.self)
    }

    override func startLoading() {
        guard let url = request.url else { return }
        if url.path == "/engine/ajax/search.php" {
            let bodyStr = Self.bodyString(for: request)
            let html: String
            if bodyStr.contains("One") {
                html = #"<ul class="b-search__section_list"><li><a href="https://hdrzk.org/series/fantasy/59895-one-piece-bolshoy-kush-2023-latest.html"><span class="enty">One Piece. Большой куш</span> (One Piece, сериал, 2023 - ...)</a></li></ul>"#
            } else {
                html = #"<ul class="b-search__section_list"><li><a href="https://hdrzk.org/animation/adventures/12113-van-pis-1999.html"><span class="enty">Ван-Пис / Большой куш</span> (One Piece: Wan pîsu / One Piece, аниме, 1999 - ...)</a></li></ul>"#
            }
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(html.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } else {
            let resp = HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}
