import XCTest
@testable import NativeLite

final class CatalogFiltersTests: XCTestCase {
    func testCombinedFiltersIntersectAndKeepInputOrder() throws {
        let rows = [
            LibraryItem(id: "first", title: "First", kind: .movie, year: 2024, rating: 8, genres: ["Sci-Fi"]),
            LibraryItem(id: "series", title: "Series", kind: .series, year: 2024, rating: 9, genres: ["Фантастика"]),
            LibraryItem(id: "year", title: "Older", kind: .movie, year: 2005, rating: 9, genres: ["Фантастика"]),
            LibraryItem(id: "genre", title: "Drama", kind: .movie, year: 2024, rating: 9, genres: ["Драма"]),
            LibraryItem(id: "score", title: "Lower score", kind: .movie, year: 2024, rating: 7.99, genres: ["Фантастика"]),
            LibraryItem(id: "last", title: "Last", kind: .movie, year: 2024, rating: 9, genres: ["Анимация", " ФАНТАСТИКА "]),
            LibraryItem(id: "legacy", title: "Legacy")
        ]
        let filters = CatalogFilters(format: .movie, year: 2024, genre: try XCTUnwrap(CatalogFilters.Genre("Science Fiction")),
                                     rating: .atLeast(8))
        XCTAssertEqual(filters.apply(to: rows).map(\.id), ["first", "last"])
        XCTAssertEqual(CatalogFilters().apply(to: rows), rows)
    }

    func testAnimeFlagIsIndependentOfMediaKindAndGenre() {
        let rows = [
            LibraryItem(id: "film", title: "Anime film", kind: .movie, anime: true),
            LibraryItem(id: "unknown", title: "Anime of unknown type", anime: true),
            LibraryItem(id: "animation", title: "Animation", kind: .series, genres: ["Анимация"]),
            LibraryItem(id: "special", title: "Special", kind: .special)
        ]
        XCTAssertEqual(CatalogFilters(format: .anime).apply(to: rows).map(\.id), ["film", "unknown"])
        XCTAssertEqual(CatalogFilters(format: .movie).apply(to: rows).map(\.id), ["film"])
        XCTAssertEqual(CatalogFilters(format: .series).apply(to: rows).map(\.id), ["animation"])
        XCTAssertEqual(CatalogFilters(format: .special).apply(to: rows).map(\.id), ["special"])
    }

    func testSearchKeepsTitleRelevanceAndDoesNotAdmitUnrelatedGenreMatches() {
        let rows = [
            LibraryItem(id: "sequel", title: "Синтел: продолжение", originalTitle: "Sintel Returns", genres: ["Fantasy"]),
            LibraryItem(id: "noise", title: "Другой фильм", genres: ["Фэнтези"]),
            LibraryItem(id: "exact", title: "Синтел", originalTitle: "Sintel", genres: ["Фэнтези"])
        ]
        let ranked = CatalogTitleSearch.rank(rows, query: "Sintel")
        let filters = CatalogFilters(genre: CatalogFilters.Genre("Fantasy"))
        XCTAssertEqual(filters.apply(to: ranked).map(\.id), ["exact", "sequel"])
    }

    func testRatingsNeverInferMissingOrInvalidScores() {
        let ratings: [Double?] = [nil, -.infinity, .infinity, .nan, -1, 0, 10.1, 0.01, 4, 8, 10]
        let rows = ratings.enumerated().map { LibraryItem(id: String($0.offset), title: "Title", year: 2020, rating: $0.element) }
        XCTAssertEqual(CatalogFilters(year: 2020).apply(to: rows).map(\.id), rows.map(\.id))
        XCTAssertEqual(CatalogFilters(rating: .rated).apply(to: rows).map(\.id), ["7", "8", "9", "10"])
        XCTAssertEqual(CatalogFilters(rating: .atLeast(8)).apply(to: rows).map(\.id), ["9", "10"])
        XCTAssertEqual(CatalogFilters.Options(items: Array(rows.prefix(7))).ratings, [])
        XCTAssertEqual(CatalogFilters.Options(items: Array(rows.prefix(9))).ratings, [.rated])
    }

    func testOptionsUseOnlyAvailableMetadataAndKeepUnavailableSelectionEditable() throws {
        let rows = [
            LibraryItem(id: "movie", title: "Movie", kind: .movie, year: 2010, genres: [" Fantasy ", "  "]),
            LibraryItem(id: "series", title: "Series", kind: .series, year: 2024, rating: 7.1,
                        genres: ["ФЭНТЕЗИ", "Local   Genre", "Action & Adventure"]),
            LibraryItem(id: "old", title: "Old", year: 0, genres: [" local genre ", "Action"])
        ]
        let options = CatalogFilters.Options(items: rows)
        XCTAssertEqual(options.formats, [.movie, .series])
        XCTAssertEqual(options.years, [2024, 2010])
        XCTAssertEqual(Set(options.genres.map(\.title)), ["Фэнтези", "Local Genre", "Action & Adventure", "Боевик"])
        XCTAssertEqual(options.ratings, [.rated, .atLeast(6), .atLeast(7)])
        XCTAssertEqual(CatalogFilters(genre: CatalogFilters.Genre("Action")).apply(to: rows).map(\.id), ["old"])

        let active = CatalogFilters(format: .anime, year: 1999, genre: CatalogFilters.Genre("Comedy"), rating: .atLeast(9))
        let emptyOptions = CatalogFilters.Options(items: [], including: active)
        XCTAssertEqual(emptyOptions.formats, [.anime])
        XCTAssertEqual(emptyOptions.years, [1999])
        XCTAssertEqual(emptyOptions.genres, [try XCTUnwrap(active.genre)])
        XCTAssertEqual(emptyOptions.ratings, [.atLeast(9)])
    }

    func testOpenCinemaShowsRealFacetsWithoutAnyRatingOption() {
        let options = CatalogFilters.Options(items: OpenCinemaSource.items)
        XCTAssertEqual(options.years, [2013, 2012, 2010, 2006])
        XCTAssertEqual(options.formats, [.movie, .series])
        XCTAssertTrue(options.ratings.isEmpty)
        XCTAssertTrue(CatalogFilters(rating: .rated).apply(to: OpenCinemaSource.items).isEmpty)
    }
}
