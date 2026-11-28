import Foundation
import XCTest
@testable import NativeLite

final class CatalogIdentityTests: XCTestCase {
    private typealias LibraryItem = NativeLite.LibraryItem

    private func movieDB(_ id: Int, type: MediaKind = .movie, title: String = "Оно", year: Int = 2017) -> LibraryItem {
        LibraryItem(id: "tmdb:\(type == .series ? "tv" : "movie"):\(id)", title: title,
                    overview: "Локализованное описание", kind: type, year: year, originalTitle: "It")
    }

    private func cinemeta(_ id: String, tmdbID: Int? = nil,
                          type: MediaKind = .movie, title: String = "It", year: Int = 2017) -> LibraryItem {
        let subtype = type == .series ? "series" : "movie"
        return LibraryItem(id: "stremio:\(subtype):\(id)", title: title,
                           poster: "https://images.example/poster.jpg", stremio: .init(type: subtype, itemID: id),
                           kind: type, year: year, catalogTMDBID: tmdbID)
    }

    func testTypedVerifiedIDMergesButSameNameRemakesAndSeriesStaySeparate() {
        let recent = cinemeta("tt1396484", tmdbID: 346364)
        let older = cinemeta("tt0099864", tmdbID: 346364, type: .series, year: 1990)
        let unrelated = cinemeta("tt0493464", title: "It", year: 2017)
        let films = movieDB(346364)
        let series = movieDB(346364, type: .series, year: 1990)
        let results = CatalogIdentity.merged([recent, older, unrelated, films, series])

        XCTAssertEqual(results.map(\.id), [recent.id, older.id, unrelated.id])
        XCTAssertEqual(results[0].title, "Оно")
        XCTAssertEqual(results[0].overview, films.overview)
        XCTAssertEqual(results[0].poster, recent.poster)
        XCTAssertEqual(results[0].stremio, recent.stremio)
        XCTAssertEqual(results[1].kind, .series)
        XCTAssertEqual(results[1].year, 1990)
        XCTAssertFalse(CatalogIdentity.matches(recent, series))
        XCTAssertFalse(CatalogIdentity.matches(films, unrelated))
        XCTAssertFalse(CatalogIdentity.matches(recent, movieDB(346364, year: 1990)))
        XCTAssertEqual(CatalogIdentity.merged([recent, movieDB(346364, year: 1990)]).count, 2)
        XCTAssertEqual(CatalogIdentity.merged([films, recent]).first?.id, recent.id)
    }

    func testAmbiguousExternalIDDoesNotMergeOrBecomeABookmarkAlias() {
        let first = cinemeta("tt1396484", tmdbID: 123)
        let second = cinemeta("tt1396485", tmdbID: 123)
        let tmdb = movieDB(123)
        let merged = CatalogIdentity.merged([first, second, tmdb])
        XCTAssertEqual(merged.map(\.id), [first.id, second.id, tmdb.id])
        XCTAssertNil(merged[0].catalogTMDBID)
        XCTAssertNil(merged[1].catalogTMDBID)

        var conflicting = first
        conflicting.catalogTMDBID = 124
        let groups = CatalogIdentity.merged([first, conflicting, tmdb, movieDB(124)])
        XCTAssertEqual(groups.count, 3)
        XCTAssertNil(groups.first?.catalogTMDBID)
    }

    func testExactIDMetadataEnrichmentKeepsLegacyBookmarkAndHistoryID() {
        let legacy = movieDB(346364)
        let current = CatalogIdentity.merged([cinemeta("tt1396484", tmdbID: 346364), legacy])
        let reopened = CatalogIdentity.enriched(legacy, from: current)
        XCTAssertEqual(reopened.id, legacy.id)
        XCTAssertEqual(reopened.stremio?.itemID, "tt1396484")
        XCTAssertEqual(reopened.catalogTMDBID, 346364)
        XCTAssertEqual(WatchContext(item: reopened, episodeID: "provider:2:4", episodeLabel: nil).target.itemID, legacy.id)
        XCTAssertEqual(WatchContext(item: reopened, episodeID: "provider:2:4", episodeLabel: nil).target.episodeID,
                       "provider:2:4")
    }

    func testExplicitShikimoriBridgeRetainsCanonicalIDAndDoesNotMergeSplitRelease() {
        let legacy = LibraryItem(id: "shiki:100", title: "Localized show", kind: .series, anime: true,
                                 year: 2023, episodeCount: 24)
        let mapped = LibraryItem(id: "mal:anime:101", title: "Original show", kind: .series, anime: true,
                                 year: 2023, episodeCount: 24, catalogShikimoriID: 100)
        let split = LibraryItem(id: "mal:anime:102", title: "Original show", kind: .series, anime: true,
                                year: 2023, episodeCount: 12, catalogShikimoriID: 102)
        let rows = CatalogIdentity.merged([legacy, mapped, split])
        XCTAssertEqual(rows.map(\.id), [mapped.id, split.id])
        XCTAssertEqual(rows.first?.alternateTitles, [legacy.title])
        XCTAssertTrue(CatalogIdentity.matches(legacy, mapped))
        XCTAssertFalse(CatalogIdentity.matches(legacy, split))
        XCTAssertEqual(CatalogIdentity.merged([legacy, mapped, LibraryItem(
            id: "mal:anime:103", title: "Unverified claim", kind: .series, anime: true,
            year: 2023, episodeCount: 24, catalogShikimoriID: 100
        )]).count, 3)
    }

    func testSearchReconcilesPartTimerReleaseWithConflictingMALButDoesNotJoinOtherPart() {
        let partOne = LibraryItem(id: "mal:anime:48413", title: "Повелитель тьмы на подработке!!",
                                  kind: .series, anime: true, year: 2022, episodeCount: 12,
                                  alternateTitles: ["Сатана на подработке! 2"], catalogShikimoriID: 48413)
        let partTwo = LibraryItem(id: "mal:anime:53200", title: "Повелитель тьмы на подработке!! 2",
                                  kind: .series, anime: true, year: 2023, episodeCount: 12,
                                  alternateTitles: ["Сатана на подработке! 3"], catalogShikimoriID: 53200)
        let incorrect = LibraryItem(id: partTwo.id, title: "Сатана на подработке! 2",
                                    kind: .series, anime: true, year: 2022, episodeCount: 12, aniLibriaIDs: [9210])
        let input = [partOne, partTwo, incorrect]
        let output = CatalogIdentity.merged(CatalogIdentity.alignAnimeSearchReleases(input))
        XCTAssertEqual(output.map(\.id), [partOne.id, partTwo.id])
        XCTAssertEqual(output.first?.aniLibriaIDs, [9210])
        XCTAssertNil(output.last?.aniLibriaIDs)
    }

    func testCinemetaAcceptsOnlyExplicitTypedAliasAndKeepsMetadataSeparateFromPlayback() throws {
        let feed = Data("""
            {"metas":[
              {"id":"tt7441658","imdb_id":"tt7441658","type":"series","name":"Black Clover",
               "moviedb_id":73223,"releaseInfo":"2017–2021","background":"https://images.example/background.jpg",
               "genres":["Animation",""],"poster":"http://images.example/insecure.jpg","imdbRating":"8.2"},
              {"id":"tt13173130","imdb_id":"tt13173130","type":"series","name":"Mugyutto! Black Clover","moviedb_id":{}},
              {"id":"tt13377755","imdb_id":"tt11111111","type":"series","name":"No matching IMDb","moviedb_id":100},
              {"id":"tt22868844","imdb_id":"tt22868844","type":"movie","name":"Black Clover Movie","moviedb_id":"812225"},
              {"id":"tt7441658:2","imdb_id":"tt7441658:2","type":"series","name":"A season","moviedb_id":73223},
              {"id":"tt14072211","imdb_id":"tt14072211","name":"No type","moviedb_id":73223}]}
            """.utf8)
        let series = try CinemetaCatalog.decodeCards(feed, type: "series")
        let films = try CinemetaCatalog.decodeCards(feed, type: "movie")
        XCTAssertEqual(series.count, 3)
        XCTAssertEqual(series.map(\.catalogTMDBID), [73223, nil, nil])
        XCTAssertEqual(films.map(\.catalogTMDBID), [812225])
        XCTAssertEqual(series.first?.year, 2017)
        XCTAssertNil(series.first?.poster)
        XCTAssertEqual(series.first?.backdrop, "https://images.example/background.jpg")
        XCTAssertEqual(series.first?.genres, ["Animation"])
        XCTAssertTrue((series + films).allSatisfy { $0.sources.isEmpty && $0.aniLibriaIDs == nil })
        let exact = Data(#"{"meta":{"id":"tt7441658","imdb_id":"tt7441658","type":"series","moviedb_id":73223}}"#.utf8)
        XCTAssertEqual(try CinemetaCatalog.decodeVerifiedTMDBID(exact, reference: .init(type: "series", itemID: "tt7441658")),
                       73223)
        XCTAssertNil(try CinemetaCatalog.decodeVerifiedTMDBID(exact, reference: .init(type: "movie", itemID: "tt7441658")))
        XCTAssertNil(try CinemetaCatalog.decodeVerifiedTMDBID(exact, reference: .init(type: "series", itemID: "tt22868844")))
    }

    func testMALSharesOnlySameWorkNotUnknownKindOrConflictingSeason() throws {
        let metadata = try ShikimoriCatalog.decode(Data("""
            {"data":{"animes":[
              {"id":"34572","malId":"34572","name":"Black Clover","kind":"tv","episodes":170,"airedOn":{"year":2017}},
              {"id":"48585","malId":"48585","name":"Black Clover","kind":"movie","episodes":1},
              {"id":"61967","malId":"61967","name":"Black Clover","kind":"tv","airedOn":{"year":2026}}]}}
            """.utf8))
        let releases = try AniLibriaSource.decodeCatalog(Data("""
            [
              {"id":10,"name":{"main":"Black Clover"},"mal":{"id":34572},"type":{"value":"TV"},"year":2017,"episodes_total":170},
              {"id":11,"name":{"main":"Black Clover"},"mal":{"id":34572},"type":{"value":"TV"},"year":2017,"episodes_total":12},
              {"id":12,"name":{"main":"Black Clover"},"mal":{"id":34572},"type":{"value":"WEB"},"year":2017},
              {"id":13,"name":{"main":"Black Clover"},"mal":{"id":34572},"type":{"value":"MOVIE"},"year":2017}
            ]
            """.utf8))
        let items = CatalogIdentity.merged(metadata + releases)
        XCTAssertEqual(items.count, 6)
        XCTAssertEqual(Set(items.map(\.id)).count, items.count)
        XCTAssertEqual(items.first?.aniLibriaIDs, [10])
        XCTAssertEqual(items.first { $0.id == "anilibria:12" }?.aniLibriaIDs, [12])
        XCTAssertFalse(CatalogIdentity.matches(metadata[0], metadata[2]))
        XCTAssertNil(items.first { $0.id == "mal:anime:48585" }?.aniLibriaIDs)
        XCTAssertEqual(items.first { $0.aniLibriaIDs == [11] }?.episodeCount, 12)
        XCTAssertEqual(items.first { $0.aniLibriaIDs == [13] }?.kind, .movie)
        let orderReversed = CatalogIdentity.merged([releases[1], metadata[0], releases[0]])
        XCTAssertEqual(orderReversed.map(\.id), ["anilibria:11", "mal:anime:34572"])
        XCTAssertEqual(orderReversed.last?.aniLibriaIDs, [10])

        let oldUnknown = LibraryItem(id: "mal:anime:34572", title: "Old", kind: nil,
                                     anime: true, year: 2017, aniLibriaIDs: [12])
        XCTAssertFalse(CatalogIdentity.matches(oldUnknown, metadata[0]))
        XCTAssertTrue(CatalogIdentity.matches(oldUnknown, releases[2]))
        let refreshed = CatalogIdentity.enriched(oldUnknown, from: items)
        XCTAssertEqual(refreshed.id, oldUnknown.id)
        XCTAssertEqual(refreshed.aniLibriaIDs, [12])
        XCTAssertNil(refreshed.kind)
    }

    func testTwoAniLibriaReleasesClaimingSameMALWithoutSeasonEvidenceRemainSeparate() {
        let catalog = LibraryItem(id: "mal:anime:34572", title: "Black Clover",
                                  kind: .series, anime: true, year: 2017)
        let first = LibraryItem(id: catalog.id, title: catalog.title, kind: .series, anime: true, aniLibriaIDs: [1])
        let second = LibraryItem(id: catalog.id, title: catalog.title, kind: .series, anime: true, aniLibriaIDs: [2])
        let cards = CatalogIdentity.merged([catalog, first, second])
        XCTAssertEqual(cards.map(\.id), [catalog.id, "anilibria:1", "anilibria:2"])
        XCTAssertNil(cards.first?.aniLibriaIDs)
        XCTAssertEqual(cards.dropFirst().compactMap(\.aniLibriaIDs), [[1], [2]])
    }

    func testTokyoRevengersArcSharesMALAcrossAnimeProvidersAndKeepsSeriesScopeSeparate() throws {
        // Shikimori /api/animes/59088, AniLibria /api/v1/anime/releases/10303
        // and Cinemeta /meta/series/tt13196080.json.
        let shiki = try ShikimoriCatalog.decode(Data("""
            {"data":{"animes":[
              {"id":"59088","malId":"59088","name":"Tokyo Revengers: Santen Sensou-hen",
               "russian":"Токийские мстители: Битва трёх небожителей",
               "english":"Tokyo Revengers: War of the Three Titans Arc","kind":"tv","episodes":13,
               "synonyms":[],"airedOn":{"year":2026}},
              {"id":"54918","malId":"54918","name":"Tokyo Revengers: Tenjiku-hen",
               "kind":"tv","episodes":13,"synonyms":["Tokyo Revengers Third Season"],"airedOn":{"year":2023}}
            ]}}
            """.utf8))
        let ani = try AniLibriaSource.decodeCatalog(Data("""
            [{"id":10303,"year":2026,"type":{"value":"TV"},"episodes_total":13,
              "mal":{"id":59088},"name":{"main":"Токийские мстители: Арка Трёх Небожителей",
              "english":"Tokyo Revengers: Santen Sensou-hen"}}]
            """.utf8))
        let franchise = cinemeta("tt13196080", tmdbID: 105009, type: .series, title: "Tokyo Revengers", year: 2021)
        let tmdb = movieDB(105009, type: .series, title: "Токийские мстители", year: 2021)
        let cards = CatalogIdentity.merged(shiki + [franchise] + ani + [tmdb])
        XCTAssertEqual(cards.map(\.id), ["mal:anime:59088", "mal:anime:54918", franchise.id])
        XCTAssertEqual(cards.first?.aniLibriaIDs, [10303])
        XCTAssertTrue(cards.first?.alternateTitles?.contains("Токийские мстители: Арка Трёх Небожителей") == true)
        XCTAssertEqual(cards[1].alternateTitles, ["Tokyo Revengers Third Season"])
        XCTAssertNil(cards.first?.stremio)
        XCTAssertNil(cards.last?.aniLibriaIDs)
        XCTAssertFalse(CatalogIdentity.matches(shiki[0], franchise))
        XCTAssertFalse(CatalogIdentity.matches(shiki[0], tmdb))

        var unverified = ani[0]
        unverified.aniLibriaIDs = [10000]
        let resolved = CatalogIdentity.merged(shiki + [unverified] + ani)
        XCTAssertEqual(resolved.map(\.id), ["mal:anime:59088", "mal:anime:54918", "anilibria:10000"])
        XCTAssertEqual(resolved.first?.aniLibriaIDs, [10303])
        XCTAssertFalse(CatalogIdentity.matches(shiki[0], unverified))
    }

    func testAniLibriaUsesVerifiedArcSeasonAndDoesNotPickTheFirstFranchiseRelease() throws {
        let feed = Data("""
            [
              {"id":8965,"year":2021,"type":{"value":"TV"},"mal":{"id":42249},
               "name":{"main":"Токийские мстители","english":"Tokyo Revengers"}},
              {"id":9331,"year":2023,"type":{"value":"TV"},"mal":{"id":50608},
               "name":{"english":"Tokyo Revengers: Seiya Kessen-hen",
               "alternative":"Токийские мстители [ТВ-2] 2 сезон"}},
              {"id":9545,"year":2023,"type":{"value":"TV"},"mal":{"id":54918},
               "name":{"english":"Tokyo Revengers: Tenjiku-hen"}},
              {"id":10303,"year":2026,"type":{"value":"TV"},"mal":{"id":59088},
               "name":{"main":"Токийские мстители: Арка Трёх Небожителей","english":"Tokyo Revengers: Santen Sensou-hen"}}
            ]
            """.utf8)
        let releases = try JSONDecoder().decode([AniLibriaSource.SearchRelease].self, from: feed)
        func pick(_ season: Int, _ rows: [AniLibriaSource.SearchRelease]? = nil) -> Int? {
            AniLibriaSource.pickBestRelease(from: rows ?? releases, queries: ["Tokyo Revengers"], year: 2021,
                                           season: season, kind: .series)?.id
        }
        XCTAssertEqual((1...4).map { pick($0) }, [8965, 9331, 9545, 10303])
        XCTAssertNil(pick(5))
        XCTAssertNil(pick(4, Array(releases.dropLast())))
        XCTAssertEqual(AniLibriaSource.pickBestRelease(
            from: releases, queries: ["Tokyo Revengers: War of the Three Titans Arc"], year: 2026, season: 1, kind: .series
        )?.id, 10303)
        let unrelated = AniLibriaSource.SearchRelease(id: 50, year: 2026, name: .init(main: "Tokyo Ravens", english: nil),
                                                    type: .init(value: "TV"), episodes_total: nil,
                                                    is_blocked_by_geo: false, is_blocked_by_copyrights: false)
        XCTAssertNil(pick(4, [unrelated]))
        var conflictingID = releases[3]
        conflictingID.mal = .init(id: 54918, rating: nil)
        XCTAssertNil(pick(4, [conflictingID]))
        XCTAssertNil(pick(3, [conflictingID]))

        let details = Data(#"{"type":{"value":"TV"},"mal":{"id":59088},"episodes":[]}"#.utf8)
        XCTAssertEqual(try AniLibriaSource.decodeEpisodeList(details, release: 10303).season, 4)
    }

    func testHomeShelvesKeepFirstPlacementAndUseManifestParametersNotFreeFormQueries() throws {
        let films = CatalogIdentityShelf(id: "films", title: "Films", items: [cinemeta("tt1396484", tmdbID: 346364)])
        let mixed = CatalogIdentityShelf(id: "recent", title: "Recent",
                                        items: [movieDB(346364), movieDB(234)])
        let curated = CatalogIdentity.shelves([films, mixed])
        XCTAssertEqual(curated.map(\.id), ["films", "recent"])
        XCTAssertEqual(curated[0].items.map(\.id), [films.items[0].id])
        XCTAssertEqual(curated[0].items.first?.title, "Оно")
        XCTAssertEqual(curated[1].items.map(\.id), [mixed.items[1].id])

        let requests = CinemetaCatalog.homeRequests(year: 2026)
        XCTAssertEqual(requests.map(\.catalogID), ["top", "top", "year", "year"])
        XCTAssertEqual(requests.map(\.genre), [nil, nil, "2026", "2026"])
        let request = try ShikimoriCatalog.request(shelf: .season, year: 2026)
        let body = try XCTUnwrap(request.httpBody)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let variables = try XCTUnwrap(payload["variables"] as? [String: Any])
        XCTAssertEqual(variables["order"] as? String, "popularity")
        XCTAssertEqual(variables["season"] as? String, "2026")
        XCTAssertEqual(variables["censored"] as? Bool, true)
        XCTAssertEqual(request.url?.host, "shikimori.io")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testVideoHubStaysMetadataOnlyAndIgnoresConflictingTypesAndAdvertisedQuality() throws {
        let cards = try VideoHubCatalog.decodeSearch(Data("""
            {"items":[
              {"id":"bad","name":"Not a series","type":"tv","is_series":false},
              {"id":"movie","name":"Film","type":"movie","is_series":false,"imdb_rating":100,
               "source_qualities":["1080p"],"external_ids":{"imdb":"tt1396484"}}]}
            """.utf8))
        XCTAssertEqual(cards.map(\.id), ["cdnvideohub:movie"])
        XCTAssertNil(cards.first?.rating)
        XCTAssertNil(cards.first?.stremio)
        XCTAssertTrue(cards.first?.sources.isEmpty == true)
    }
}
