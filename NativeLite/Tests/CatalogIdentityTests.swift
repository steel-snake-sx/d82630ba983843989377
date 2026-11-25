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
        XCTAssertEqual(payload["variables"] as? [String: String], ["order": "popularity", "season": "2026"])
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
