import XCTest
@testable import NativeLite

final class CatalogFiltersTestsMetadata: XCTestCase {
    func testProviderFacetsAreNamespacedAndConjunctive() throws {
        let genre = CatalogFacet(id: .init(scope: .anime, value: 17), title: "Жанр из API", kind: .genre)
        let theme = CatalogFacet(id: .init(scope: .anime, value: 998), title: "Новая тема", kind: .theme)
        let movie = CatalogFacet(id: .init(scope: .movie, value: 17), title: "Кино", kind: .genre)
        let request = try ShikimoriCatalog.request(query: "Title", facets: [genre.id, theme.id], rating: "r_plus", censored: false)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let params = try XCTUnwrap(payload["variables"] as? [String: Any])
        XCTAssertEqual(params["genre"] as? String, "17,998")
        XCTAssertEqual(params["rating"] as? String, "r_plus")
        XCTAssertEqual(params["censored"] as? Bool, false)
        let films = [
            LibraryItem(id: "match", title: "Title", catalogClassification: .init(facets: [genre.id, theme.id])),
            LibraryItem(id: "wrong-provider", title: "Title", catalogClassification: .init(facets: [movie.id, theme.id])),
            LibraryItem(id: "missing-theme", title: "Title", catalogClassification: .init(facets: [genre.id]))
        ]
        let selection = CatalogFilters(providerFacets: [genre, theme])
        XCTAssertEqual(selection.apply(to: films).map(\.id), ["match"])
        XCTAssertEqual(try JSONDecoder().decode(CatalogFilters.self, from: JSONEncoder().encode(selection)), selection)
    }

    func testAgePolicyDistinguishesProviderAdultFlagFromClassificationAndFailedLookup() {
        let r = LibraryItem(id: "r", title: "R", catalogClassification: .init(ageRatings: [.init(system: .mal, code: "R")]))
        let adult = LibraryItem(id: "adult", title: "Adult", catalogClassification: .init(adult: true))
        let lookupFailed = LibraryItem(id: "tmdb:tv:1", title: "Failed", catalogTMDBID: 1)
        let unrated = LibraryItem(id: "tmdb:tv:2", title: "Unrated", catalogTMDBID: 2,
                                  catalogClassification: .init(regionalRatingChecked: true))
        let items = [r, adult, lookupFailed, unrated]
        XCTAssertEqual(items.filter(CatalogAgePolicy(showAdult: false, unknown: .include).matches).map(\.id),
                       ["r", lookupFailed.id, unrated.id])
        XCTAssertEqual(items.filter(CatalogAgePolicy(showAdult: true, unknown: .only).matches).map(\.id),
                       ["adult", unrated.id])
    }

    func testShikimoriRequestsAndDecodesExplicitMALRatingAndStatus() throws {
        let request = try ShikimoriCatalog.request(query: "Frieren")
        let body = try XCTUnwrap(request.httpBody)
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let query = try XCTUnwrap(document["query"] as? String)
        XCTAssertTrue(query.contains("score rating status"))
        let cards = try ShikimoriCatalog.decode(Data("""
        {"data":{"animes":[
          {"id":"52991","name":"Frieren","kind":"tv","score":9.25,"rating":"pg_13","status":"released","origin":"manga"},
          {"id":"2","name":"Upcoming","rating":"none","status":"anons"},
          {"id":"3","name":"Bad metadata","rating":8,"status":["ongoing"]},
          {"id":"4","name":"Current","rating":"r_plus","status":"ongoing"}
        ]}}
        """.utf8))
        XCTAssertEqual(cards.count, 4)
        XCTAssertEqual(cards[0].rating, 9.25)
        XCTAssertEqual(cards[0].catalogClassification?.ageRatings.map(\.title), ["PG-13 (MAL)"])
        XCTAssertEqual(cards[0].catalogClassification?.releaseStatus, .released)
        XCTAssertTrue(try XCTUnwrap(cards[0].catalogClassification).countries.isEmpty)
        XCTAssertEqual(cards[1].catalogClassification?.releaseStatus, .announced)
        XCTAssertTrue(try XCTUnwrap(cards[1].catalogClassification).ageRatings.isEmpty)
        XCTAssertNil(cards[2].catalogClassification)
        XCTAssertEqual(cards[3].catalogClassification?.releaseStatus, .ongoing)
        XCTAssertEqual(cards[3].catalogClassification?.ageRatings.first?.code, "R+")
    }

    func testAniLibriaRetainsItsOwnSchemeAndDoesNotTreatFalseAsCompleted() throws {
        let cards = try AniLibriaSource.decodeCatalog(Data("""
        [
          {"id":1,"name":{"main":"Current"},"type":{"value":"TV"},"is_ongoing":true,
           "age_rating":{"value":"R16_PLUS","label":"16+","is_adult":false},"genres":[{"name":"Анимация"}]},
          {"id":2,"name":{"main":"Not marked ongoing"},"is_ongoing":false,
           "age_rating":{"value":"R18_PLUS","label":"18+","is_adult":true}},
          {"id":3,"name":{"main":"Malformatted"},"is_ongoing":"yes","age_rating":{"label":"Unknown"},"genres":{}}
        ]
        """.utf8), root: "https://anilibria.top")
        XCTAssertEqual(cards.count, 3)
        XCTAssertEqual(cards[0].catalogClassification?.ageRatings.map(\.title), ["16+ (AniLibria)"])
        XCTAssertEqual(cards[0].catalogClassification?.releaseStatus, .aniLibriaOngoing)
        XCTAssertEqual(cards[0].genres, ["Анимация"])
        XCTAssertNil(cards[1].catalogClassification?.releaseStatus)
        XCTAssertNil(cards[2].catalogClassification)
        XCTAssertTrue(CatalogFilters(releaseStatus: .released).apply(to: cards).isEmpty)
    }

    func testTMDBOnlyUsesExplicitOriginCountryAndDoesNotTreatAdultFlagAsRating() throws {
        let cards = try TMDBCatalog.decode(Data("""
        {"results":[
          {"id":1,"media_type":"tv","name":"A","origin_country":["GB", "us", "GB", "EN", "ZZ"]},
          {"id":2,"media_type":"movie","title":"B","original_language":"ja","adult":false},
          {"id":3,"media_type":"tv","name":"C","origin_country":"JP","adult":true},
          {"id":4,"media_type":"tv","name":"D","origin_country":["JP"]}
        ]}
        """.utf8))
        XCTAssertEqual(cards.count, 4)
        XCTAssertEqual(cards[0].catalogClassification?.countries.map(\.code), ["GB", "US"])
        XCTAssertEqual(cards[1].catalogClassification?.adult, false)
        XCTAssertEqual(cards[2].catalogClassification?.adult, true)
        let options = CatalogFilters.Options(items: cards)
        XCTAssertEqual(Set(options.countries.map(\.code)), ["US", "GB", "JP"])
        XCTAssertTrue(options.ageRatings.isEmpty)
        XCTAssertTrue(options.releaseStatuses.isEmpty)
        let japan = try XCTUnwrap(CatalogClassification.Country("JP"))
        XCTAssertEqual(CatalogFilters(country: japan).apply(to: cards).map(\.id), ["tmdb:tv:4"])
    }

    func testClassificationSurvivesMetadataCacheAndMergesByScheme() throws {
        let mal = try XCTUnwrap(CatalogClassification.AgeRating.shikimori("pg_13"))
        let newerMAL = try XCTUnwrap(CatalogClassification.AgeRating.shikimori("r"))
        let ani = try XCTUnwrap(CatalogClassification.AgeRating.aniLibria("16+"))
        let japan = try XCTUnwrap(CatalogClassification.Country("JP"))
        let legacy = try JSONDecoder().decode(LibraryItem.self, from: Data(#"{"id":"legacy","title":"Old","overview":"","sources":[]}"#.utf8))
        XCTAssertNil(legacy.catalogClassification)

        let saved = LibraryItem(id: "mal:anime:1", title: "Old", kind: .series, year: 2022,
                                catalogClassification: CatalogClassification(ageRatings: [mal, ani], shikimoriStatus: .announced,
                                                                             aniLibriaOngoing: true))
        let current = LibraryItem(id: saved.id, title: "New", kind: .series, year: 2022,
                                  catalogClassification: CatalogClassification(countries: [japan], ageRatings: [newerMAL],
                                                                               shikimoriStatus: .released,
                                                                               aniLibriaOngoing: false))
        let merged = try XCTUnwrap(LibraryItem.merged([saved, current]).first)
        XCTAssertEqual(merged.catalogClassification?.releaseStatus, .released)
        XCTAssertEqual(merged.catalogClassification?.aniLibriaOngoing, false)
        XCTAssertEqual(merged.catalogClassification?.ageRatings, [ani, newerMAL])
        let roundtrip = try JSONDecoder().decode(LibraryItem.self, from: JSONEncoder().encode(merged.metadataOnly))
        XCTAssertEqual(roundtrip.catalogClassification, merged.catalogClassification)
        let filters = CatalogFilters(years: .init(from: 2020), country: japan, ageRating: ani, releaseStatus: .released)
        XCTAssertEqual(filters.apply(to: [legacy, saved, roundtrip]).map(\.id), [saved.id])
        XCTAssertTrue(CatalogFilters(ageRating: mal).apply(to: [roundtrip]).isEmpty)
    }

    func testUnavailableStoredSelectionsRemainEditableWithoutClaimingCoverage() throws {
        let age = try XCTUnwrap(CatalogClassification.AgeRating.shikimori("pg"))
        let country = try XCTUnwrap(CatalogClassification.Country("US"))
        let options = CatalogFilters.Options(items: OpenCinemaSource.items,
                                             including: CatalogFilters(country: country, ageRating: age, releaseStatus: .ongoing))
        XCTAssertEqual(options.countries, [country])
        XCTAssertEqual(options.ageRatings, [age])
        XCTAssertEqual(options.releaseStatuses, [.ongoing])
        XCTAssertEqual(options.unavailableClassificationFields.count, 3)
    }
}
