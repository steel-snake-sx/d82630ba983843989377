import XCTest
@testable import NativeLite

final class CatalogCreditsTests: XCTestCase {
    func testTMDBRequestsUseTypedIDsAndAuthentication() throws {
        let movie = try XCTUnwrap(CatalogCredits.TMDBTitle(item: LibraryItem(id: "tmdb:movie:603", title: "Matrix")))
        let series = try XCTUnwrap(CatalogCredits.TMDBTitle(item: LibraryItem(
            id: "stremio:series:tt0903747", title: "Breaking Bad", kind: .series, catalogTMDBID: 1396
        )))
        XCTAssertNil(CatalogCredits.TMDBTitle(item: LibraryItem(id: "tmdb:tv:603", title: "Mismatch", kind: .movie)))
        XCTAssertNil(CatalogCredits.TMDBTitle(item: LibraryItem(id: "tmdb:movie:0", title: "Invalid")))
        XCTAssertNil(CatalogCredits.TMDBTitle(item: LibraryItem(id: "stremio:series:tt0903747", title: "Unmapped")))

        let movieRequest = CatalogCredits.tmdbRequest(for: movie, token: "  custom-token  ")
        XCTAssertEqual(movieRequest.url?.host, "api.themoviedb.org")
        XCTAssertEqual(movieRequest.url?.path, "/3/movie/603")
        XCTAssertTrue(movieRequest.url?.query?.contains("append_to_response=credits") == true)
        XCTAssertFalse(movieRequest.url?.query?.contains("api_key=") == true)
        XCTAssertEqual(movieRequest.value(forHTTPHeaderField: "Authorization"), "Bearer custom-token")

        let seriesRequest = CatalogCredits.tmdbRequest(for: series, token: "")
        XCTAssertEqual(seriesRequest.url?.path, "/3/tv/1396")
        XCTAssertTrue(seriesRequest.url?.query?.contains("append_to_response=aggregate_credits") == true)
        XCTAssertTrue(seriesRequest.url?.query?.contains("api_key=") == true)
        XCTAssertNil(seriesRequest.value(forHTTPHeaderField: "Authorization"))

        let v3Key = "b6d61c6d58c9a6bf329589dbaea607f6"
        let v3CreditReq = CatalogCredits.tmdbRequest(for: movie, token: "  \(v3Key) ")
        XCTAssertTrue(v3CreditReq.url?.query?.contains("api_key=\(v3Key)") == true)
        XCTAssertNil(v3CreditReq.value(forHTTPHeaderField: "Authorization"))

        let catalogParts = URLComponents(string: "https://api.themoviedb.org/3/movie/popular?language=ru-RU")!
        let v3CatalogReq = TMDBCatalog.authorizedRequest(for: catalogParts, token: v3Key)
        XCTAssertTrue(v3CatalogReq.url?.query?.contains("api_key=\(v3Key)") == true)
        XCTAssertNil(v3CatalogReq.value(forHTTPHeaderField: "Authorization"))

        let jwtReq = TMDBCatalog.authorizedRequest(for: catalogParts, token: "eyJhbGciOiJIUzI1NiJ9.eyJhdWQiOiIxIn0.sig")
        XCTAssertFalse(jwtReq.url?.query?.contains("api_key=") == true)
        XCTAssertEqual(jwtReq.value(forHTTPHeaderField: "Authorization"), "Bearer eyJhbGciOiJIUzI1NiJ9.eyJhdWQiOiIxIn0.sig")
    }

    func testTMDBDecodesRealCastAndIndependentBackdrop() throws {
        let title = try XCTUnwrap(CatalogCredits.TMDBTitle(item: LibraryItem(id: "tmdb:movie:603", title: "Matrix")))
        let details = try CatalogCredits.decodeTMDB(Data("""
            {
              "id": 603,
              "poster_path": "/matrix-poster.jpg",
              "backdrop_path": "/matrix-bg.jpg",
              "credits": { "cast": [
                null,
                { "id": 6384, "name": " Keanu Reeves ", "character": "Neo", "profile_path": "/reeves.jpg" },
                { "id": 6384, "name": "Duplicate" },
                { "id": "invalid", "name": "Invalid" },
                { "id": 2975, "original_name": "Laurence Fishburne", "character": "Morpheus",
                  "profile_path": "https://untrusted.example/photo.jpg" }
              ] }
            }
            """.utf8), for: title)
        XCTAssertEqual(details.backdrop, "https://image.tmdb.org/t/p/w780/matrix-bg.jpg")
        XCTAssertEqual(details.cast, [
            CatalogCredit(id: 6384, name: "Keanu Reeves", role: "Neo", portrait: "https://image.tmdb.org/t/p/w185/reeves.jpg"),
            CatalogCredit(id: 2975, name: "Laurence Fishburne", role: "Morpheus", portrait: nil)
        ])

        let withoutCast = try CatalogCredits.decodeTMDB(Data(#"""
            {"id":603,"backdrop_path":"/matrix-bg.jpg","credits":{"status_code":34}}
            """#.utf8), for: title)
        XCTAssertEqual(withoutCast.backdrop, details.backdrop)
        XCTAssertTrue(withoutCast.cast.isEmpty)
        XCTAssertThrowsError(try CatalogCredits.decodeTMDB(Data(#"{"id":604}"#.utf8), for: title))
    }

    func testTMDBTVUsesAggregateCastAndNeverUsesPosterAsBackdrop() throws {
        let title = try XCTUnwrap(CatalogCredits.TMDBTitle(item: LibraryItem(id: "tmdb:tv:1396", title: "Breaking Bad")))
        let details = try CatalogCredits.decodeTMDB(Data("""
            {
              "id": 1396,
              "poster_path": "/poster.jpg",
              "aggregate_credits": { "cast": [
                { "id": 17419, "name": "Bryan Cranston", "roles": [{"character":" "},{"character":"Walter White"}] }
              ] }
            }
            """.utf8), for: title)
        XCTAssertNil(details.backdrop)
        XCTAssertEqual(details.cast.first?.role, "Walter White")
    }

    func testShikimoriPrioritizesMainCharactersAndRequiresMatchingIdentity() throws {
        let title = try XCTUnwrap(CatalogCredits.ShikimoriTitle(item: LibraryItem(id: "mal:anime:5114", title: "Alchemist")))
        let request = try CatalogCredits.shikimoriRequest(for: title)
        XCTAssertEqual(request.url?.absoluteString, "https://shikimori.io/api/graphql")
        XCTAssertEqual(request.httpMethod, "POST")
        let requestBody = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: requestBody) as? [String: Any])
        XCTAssertEqual(body["variables"] as? [String: String], ["ids": "5114"])
        XCTAssertTrue((body["query"] as? String)?.contains("animes(ids: $ids") == true)

        let payload = Data("""
            { "data": { "animes": [{
              "id": "5114", "malId": "5114", "characterRoles": [
                { "rolesEn": ["Supporting"], "character": { "id": "68", "name": "Roy Mustang",
                  "poster": { "mainUrl": "http://example.invalid/roy.jpg" } } },
                null,
                { "rolesEn": ["Main"], "character": { "id": "11", "name": "Edward Elric", "russian": " Эдвард Элрик ",
                  "poster": { "mainUrl": "https://shikimori.io/edward.webp" } } },
                { "rolesEn": ["Supporting"], "character": { "id": "11", "name": "Edward Elric" } }
              ]
            }] } }
            """.utf8)
        let characters = try CatalogCredits.decodeShikimori(payload, for: title)
        XCTAssertEqual(characters, [
            CatalogCredit(id: 11, name: "Эдвард Элрик", role: "Главный персонаж", portrait: "https://shikimori.io/edward.webp"),
            CatalogCredit(id: 68, name: "Roy Mustang", role: "Второстепенный персонаж", portrait: nil)
        ])
        XCTAssertEqual(try CatalogCredits.decodeShikimori(payload, for: .shikimori(5114)), characters)
        XCTAssertTrue(try CatalogCredits.decodeShikimori(payload, for: .myAnimeList(5123)).isEmpty)
        XCTAssertNil(CatalogCredits.ShikimoriTitle(item: LibraryItem(id: "anilibria:5114", title: "Different ID space")))
    }

    func testDetailHeroUsesOnlyDistinctLandscapeBackdrop() {
        let poster = "https://example.org/poster.jpg"
        let background = "https://example.org/backdrop.jpg"
        XCTAssertNil(DetailHeroArtwork.backdrop(catalog: nil, tmdb: nil, poster: poster, hasPersonalArtwork: false))
        XCTAssertNil(DetailHeroArtwork.backdrop(catalog: poster, tmdb: nil, poster: poster, hasPersonalArtwork: false))
        XCTAssertNil(DetailHeroArtwork.backdrop(catalog: background, tmdb: nil, poster: poster, hasPersonalArtwork: true))
        let fallback = DetailHeroArtwork.backdrop(catalog: poster, tmdb: background, poster: poster, hasPersonalArtwork: false)
        XCTAssertEqual(fallback?.absoluteString, background)
        XCTAssertFalse(DetailHeroArtwork.isLandscape(CGSize(width: 300, height: 450)))
        XCTAssertTrue(DetailHeroArtwork.isLandscape(CGSize(width: 800, height: 450)))
    }
}
