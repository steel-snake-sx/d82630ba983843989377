import XCTest
@testable import NativeLite

final class CatalogFiltersTests: XCTestCase {
    func testCombinedFiltersIntersectAndKeepInputOrder() throws {
        let rows = [
            LibraryItem(id: "first", title: "First", kind: .movie, year: 2024, rating: 8, genres: ["Фантастика"]),
            LibraryItem(id: "series", title: "Series", kind: .series, year: 2024, rating: 9, genres: ["Фантастика"]),
            LibraryItem(id: "year", title: "Older", kind: .movie, year: 2005, rating: 9, genres: ["Фантастика"]),
            LibraryItem(id: "genre", title: "Drama", kind: .movie, year: 2024, rating: 9, genres: ["Драма"]),
            LibraryItem(id: "score", title: "Lower score", kind: .movie, year: 2024, rating: 7.99, genres: ["Фантастика"]),
            LibraryItem(id: "last", title: "Last", kind: .movie, year: 2024, rating: 9, genres: ["Анимация", " ФАНТАСТИКА "]),
            LibraryItem(id: "legacy", title: "Legacy")
        ]
        let filters = CatalogFilters(format: .movie, years: .init(from: 2024, through: 2024),
                                     genres: [try XCTUnwrap(CatalogFilters.Genre("Фантастика"))], rating: .atLeast(8))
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

    func testSearchKeepsTitleRelevanceAndDoesNotAdmitUnrelatedGenreMatches() throws {
        let rows = [
            LibraryItem(id: "sequel", title: "Синтел: продолжение", year: 2024, originalTitle: "Sintel Returns", genres: ["Фэнтези"]),
            LibraryItem(id: "noise", title: "Другой фильм", genres: ["Фэнтези"]),
            LibraryItem(id: "exact", title: "Синтел", year: 2010, originalTitle: "Sintel", genres: ["Фэнтези"])
        ]
        let ranked = CatalogTitleSearch.rank(rows, query: "Sintel")
        let filters = CatalogFilters(genres: [try XCTUnwrap(CatalogFilters.Genre("Фэнтези"))])
        XCTAssertEqual(filters.apply(to: ranked).map(\.id), ["exact", "sequel"])
        XCTAssertEqual(CatalogFilters(genres: filters.genres, sortOrder: .newest).apply(to: ranked).map(\.id), ["sequel", "exact"])
    }

    func testSeveralGenresRequireAllCanonicalMatchesWithoutSplittingCompoundGenres() throws {
        let rows = [
            LibraryItem(id: "both", title: "Both", genres: ["Фантастика", "ДРАМА", "Драма"]),
            LibraryItem(id: "one", title: "One", genres: ["Фантастика"]),
            LibraryItem(id: "compound", title: "Compound", genres: ["Фантастика и драма"]),
            LibraryItem(id: "missing", title: "Missing"),
            LibraryItem(id: "alsoBoth", title: "Also both", genres: ["Драма", "Фантастика"])
        ]
        let sciFi = try XCTUnwrap(CatalogFilters.Genre("ФАНТАСТИКА"))
        let russianSciFi = try XCTUnwrap(CatalogFilters.Genre("Фантастика"))
        let drama = try XCTUnwrap(CatalogFilters.Genre("Драма"))
        let genres: Set<CatalogFilters.Genre> = [sciFi, russianSciFi, drama]
        XCTAssertEqual(genres.count, 2)
        XCTAssertEqual(CatalogFilters(genres: genres).apply(to: rows).map(\.id), ["both", "alsoBoth"])
    }

    func testInclusiveYearRangesOpenBoundsAndEditableChoices() {
        let years: [Int?] = [1999, 2000, 2001, 2002, 2003, nil, 0]
        let rows = years.enumerated().map { LibraryItem(id: String($0.offset), title: "Title", year: $0.element) }
        let inclusive = CatalogFilters.YearRange(from: 2000, through: 2002)
        XCTAssertEqual(CatalogFilters(years: inclusive).apply(to: rows).map(\.id), ["1", "2", "3"])
        XCTAssertEqual(CatalogFilters(years: .init(from: 2002)).apply(to: rows).map(\.id), ["3", "4"])
        XCTAssertEqual(CatalogFilters(years: .init(through: 2000)).apply(to: rows).map(\.id), ["0", "1"])
        XCTAssertEqual(CatalogFilters(years: .init(from: 2002, through: 2000)).apply(to: rows).map(\.id), [])
        let choices = CatalogFilters.Options(items: rows).years
        XCTAssertEqual(inclusive.startOptions(in: choices), [2002, 2001, 2000, 1999])
        XCTAssertEqual(inclusive.endOptions(in: choices), [2003, 2002, 2001, 2000])
    }

    func testSortsPreserveOriginalOrderForTiesAndKeepUnknownValuesLast() {
        let rows = [
            LibraryItem(id: "unknown", title: "Part 2"),
            LibraryItem(id: "later", title: "Part 10", year: 2010, rating: 8),
            LibraryItem(id: "earliest", title: "Part 1", year: 2000, rating: 7),
            LibraryItem(id: "laterTie", title: "Part 2", year: 2010, rating: 8),
            LibraryItem(id: "invalid", title: "Part 3", year: 0, rating: .nan)
        ]
        XCTAssertEqual(CatalogFilters(sortOrder: .original).apply(to: rows).map(\.id), rows.map(\.id))
        XCTAssertEqual(CatalogFilters(sortOrder: .newest).apply(to: rows).map(\.id),
                       ["later", "laterTie", "earliest", "unknown", "invalid"])
        XCTAssertEqual(CatalogFilters(sortOrder: .oldest).apply(to: rows).map(\.id),
                       ["earliest", "later", "laterTie", "unknown", "invalid"])
        XCTAssertEqual(CatalogFilters(sortOrder: .rating).apply(to: rows).map(\.id),
                       ["later", "laterTie", "earliest", "unknown", "invalid"])
        XCTAssertEqual(CatalogFilters(sortOrder: .title).apply(to: rows).map(\.id),
                       ["earliest", "unknown", "laterTie", "invalid", "later"])
        XCTAssertEqual(CatalogFilters(years: .init(from: 2000), sortOrder: .newest).apply(to: rows).map(\.id),
                       ["later", "laterTie", "earliest"])
    }

    func testRatingsNeverInferMissingOrInvalidScores() {
        let ratings: [Double?] = [nil, -.infinity, .infinity, .nan, -1, 0, 10.1, 0.01, 4, 8, 10]
        let rows = ratings.enumerated().map { LibraryItem(id: String($0.offset), title: "Title", year: 2020, rating: $0.element) }
        XCTAssertEqual(CatalogFilters(years: .init(from: 2020, through: 2020)).apply(to: rows).map(\.id), rows.map(\.id))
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
        XCTAssertEqual(Set(options.genres.map(\.title)), ["Fantasy", "ФЭНТЕЗИ", "Local Genre", "Action & Adventure", "Action"])
        XCTAssertEqual(options.ratings, [.rated, .atLeast(6), .atLeast(7)])
        let action = try XCTUnwrap(CatalogFilters.Genre("Action"))
        XCTAssertEqual(CatalogFilters(genres: [action]).apply(to: rows).map(\.id), ["old"])
        XCTAssertEqual(options.sortOrders, [.original, .newest, .oldest, .rating, .title])

        let comedy = try XCTUnwrap(CatalogFilters.Genre("Comedy"))
        let active = CatalogFilters(format: .anime, years: .init(from: 1999, through: 2001), genres: [comedy, action],
                                    rating: .atLeast(9), sortOrder: .rating)
        let emptyOptions = CatalogFilters.Options(items: [], including: active)
        XCTAssertEqual(emptyOptions.formats, [.anime])
        XCTAssertEqual(emptyOptions.years, [2001, 1999])
        XCTAssertEqual(Set(emptyOptions.genres), [comedy, action])
        XCTAssertEqual(emptyOptions.ratings, [.atLeast(9)])
        XCTAssertEqual(emptyOptions.sortOrders, [.original, .rating])
        XCTAssertFalse(emptyOptions.hasRatings)
    }

    func testOpenCinemaShowsRealFacetsWithoutAnyRatingOption() {
        let options = CatalogFilters.Options(items: OpenCinemaSource.items)
        XCTAssertEqual(options.years, [2013, 2012, 2010, 2006])
        XCTAssertEqual(options.formats, [.movie, .series])
        XCTAssertTrue(options.ratings.isEmpty)
        XCTAssertFalse(options.hasRatings)
        XCTAssertEqual(options.sortOrders, [.original, .newest, .oldest, .title])
        XCTAssertTrue(CatalogFilters(rating: .rated).apply(to: OpenCinemaSource.items).isEmpty)
    }
}
