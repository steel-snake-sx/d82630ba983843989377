import XCTest
@testable import NativeLite

final class CatalogTitleSearchTests: XCTestCase {
    func testNetworkFallbackRecoversTypoAndRanksExactFirst() async throws {
        let mentalist = LibraryItem(id: "5920", title: "Менталист", kind: .series, originalTitle: "The Mentalist")
        let other = LibraryItem(id: "other", title: "Ментал")
        let results = try await CatalogTitleSearch.load(query: "Минталист", recovery: true) { term in
            term == "менталист" ? [other, mentalist] : []
        }
        XCTAssertEqual(CatalogTitleSearch.rank(results, query: "Минталист").map(\.id), ["5920"])
        let exact = LibraryItem(id: "exact", title: "Минталист")
        XCTAssertEqual(CatalogTitleSearch.rank([mentalist, exact], query: "Минталист").map(\.id), ["exact", "5920"])
        XCTAssertEqual(CatalogTitleSearch.rank([mentalist], query: "Ментлаист").map(\.id), ["5920"])
        XCTAssertEqual(CatalogTitleSearch.rank([mentalist], query: "Mentalist").map(\.id), ["5920"])
    }

    func testPunctuationSpacingAndTransliteration() {
        let anime = LibraryItem(id: "anime", title: "Коносуба!", anime: true, alternateTitles: ["Kono Suba!"])
        XCTAssertEqual(CatalogTitleSearch.rank([anime], query: "KonoSuba").map(\.id), ["anime"])
        XCTAssertEqual(CatalogTitleSearch.rank([anime], query: "  коносуба  ").map(\.id), ["anime"])
        let film = LibraryItem(id: "film", title: "Брат")
        XCTAssertEqual(CatalogTitleSearch.rank([film], query: "Brat").map(\.id), ["film"])
    }

    func testRomanizedProviderFallbackStillMatchesAnOfficialLongerAnimeTitle() async throws {
        let anime = LibraryItem(id: "mal:anime:30831", title: "Этот замечательный мир!", anime: true,
                                originalTitle: "KonoSuba: God's Blessing on This Wonderful World!")
        let rows = try await CatalogTitleSearch.load(query: "Коносуба", recovery: true) { term in
            term == "konosuba" ? [anime] : []
        }
        XCTAssertEqual(CatalogTitleSearch.rank(rows, query: "Коносуба").map(\.id), [anime.id])
    }
    func testHyphensAndAliasesWithAllQueryWordsRequired() {
        let movie = LibraryItem(id: "movie", title: "Человек-паук", originalTitle: "Spider-Man")
        let sequel = LibraryItem(id: "sequel", title: "Человек-паук: Новый день", originalTitle: "Spider-Man: Brand New Day")
        let noise = [
            LibraryItem(id: "1", title: "Человек-линза"),
            LibraryItem(id: "2", title: "Человек, выбранный богами"),
            LibraryItem(id: "3", title: "Человек-паукоподобный"),
            LibraryItem(id: "4", title: "Takoyaki Capeman"),
            LibraryItem(id: "5", title: "Iron Man")
        ]
        for query in ["Человек-паук", "Человек паук", "Spider-Man", "Spider Man"] {
            XCTAssertEqual(CatalogTitleSearch.rank([sequel] + noise + [movie], query: query).map(\.id), ["movie", "sequel"])
        }
    }

    func testAnimeTitlesWithoutSingleWordFalsePositives() {
        let frieren = LibraryItem(id: "frieren", title: "Провожающая в последний путь Фрирен",
                                  originalTitle: "Frieren: Beyond Journey’s End", alternateTitles: ["Sousou no Frieren"])
        let clover = LibraryItem(id: "clover", title: "Черный клевер", originalTitle: "Black Clover")
        let rows = [LibraryItem(id: "unrelated", title: "Чёрный призыватель"), clover, frieren]
        XCTAssertEqual(CatalogTitleSearch.rank(rows, query: "Фрирен").map(\.id), ["frieren"])
        XCTAssertEqual(CatalogTitleSearch.rank(rows, query: "Чёрный клевер").map(\.id), ["clover"])
        XCTAssertEqual(CatalogTitleSearch.rank(rows, query: "Sousou no Frieren").map(\.id), ["frieren"])
    }

    func testPartTimerSearchKeepsSeparateSeasonsAndFiltersNoisyProviderHits() {
        let first = LibraryItem(id: "mal:anime:15809", title: "Повелитель тьмы на подработке!",
                                kind: .series, year: 2013, alternateTitles: ["Сатана на подработке!"])
        let second = LibraryItem(id: "mal:anime:48413", title: "Повелитель тьмы на подработке!!",
                                 kind: .series, year: 2022, alternateTitles: ["Сатана на подработке! 2"])
        let secondPart = LibraryItem(id: "mal:anime:53200", title: "Повелитель тьмы на подработке!! 2",
                                     kind: .series, year: 2023, alternateTitles: ["Сатана на подработке! 3"])
        let unrelated = LibraryItem(id: "mal:anime:36784", title: "Братец на подработке!")
        let rows = CatalogIdentity.merged([unrelated, first, second, first, secondPart])
        for term in ["Страна на подработке", "Сатана на подработке!", "Сатана на подработ"] {
            XCTAssertEqual(CatalogTitleSearch.rank(rows, query: term).map(\.id),
                           [first.id, second.id, secondPart.id], term)
        }
    }

    func testVerifiedDuplicatesKeepNamesAndRemakesRemainDistinct() {
        let localized = LibraryItem(id: "tmdb:movie:557", title: "Человек-паук", kind: .movie, year: 2002)
        let reference = StremioReference(type: "movie", itemID: "tt0145487")
        let verified = LibraryItem(id: "stremio:movie:tt0145487", title: "Spider-Man", stremio: reference,
                                   kind: .movie, year: 2002, catalogTMDBID: 557)
        let remake = LibraryItem(id: "tmdb:movie:1930", title: "Человек-паук", kind: .movie, year: 2012,
                                 originalTitle: "The Amazing Spider-Man")
        let items = CatalogIdentity.merged([localized, verified, remake])
        XCTAssertEqual(CatalogTitleSearch.rank(items, query: "Spider-Man").map(\.id), [verified.id, remake.id])
    }

    func testTokyoRevengersQualifiedSearchMatchesTheVerifiedArc() {
        // MAL 59088, AniLibria 10303. Cinemeta/TVDB number this arc season 4.
        let arc = LibraryItem(id: "mal:anime:59088", title: "Токийские мстители: Арка Трёх Небожителей",
                              kind: .series, anime: true, year: 2026)
        let earlier = LibraryItem(id: "mal:anime:54918", title: "Tokyo Revengers: Tenjiku-hen",
                                  kind: .series, anime: true, year: 2023)
        let crossover = LibraryItem(id: "shiki:65232", title: "Garou Densetsu: CotW x Tokyo Revengers",
                                    anime: true, year: 2026)
        let franchise = LibraryItem(id: "stremio:series:tt13196080", title: "Tokyo Revengers",
                                    kind: .series, year: 2021, catalogTMDBID: 105009)
        let rows = [crossover, franchise, earlier, arc]
        for query in [
            "Tokyo Revengers 2026", "Токийские мстители (2026)", "Токийские мстители 2026 года",
            "Tokyo Revengers Season 4", "Токийские мстители 4-й сезон", "Tokyo Revengers S4 (2026)",
            "Tokyo Revengers (2026) 4th Season", "Tokyo Revengers: War of the Three Titans Arc",
            "Tokyo Revengers: Season 4!", "Tokyo Revengers (Season 4)"
        ] {
            XCTAssertEqual(CatalogTitleSearch.rank(rows, query: query).map(\.id), [arc.id], query)
        }
        XCTAssertEqual(CatalogTitleSearch.rank(rows, query: "Tokyo Revengers 3rd Season").map(\.id), [earlier.id])
        XCTAssertTrue(CatalogTitleSearch.rank(rows, query: "Tokyo Revengers 4th Season 2023").isEmpty)
        XCTAssertTrue(CatalogTitleSearch.rank(rows, query: "Tokyo Revengers 5th Season").isEmpty)
    }

    func testYearQualifierKeepsNumberedLiteralTitlesAndNeedsAConfirmedYearOtherwise() {
        let film = LibraryItem(id: "blade-runner-2049", title: "Blade Runner 2049", kind: .movie, year: 2017)
        let missingYear = LibraryItem(id: "unknown", title: "Blade Runner 2049: Extra", kind: .movie)
        let original = LibraryItem(id: "blade-runner", title: "Blade Runner", kind: .movie, year: 1982)
        let rows = [missingYear, original, film]
        XCTAssertEqual(CatalogTitleSearch.rank(rows, query: "Blade Runner 2049").map(\.id), [film.id])
        XCTAssertEqual(CatalogTitleSearch.rank(rows, query: "Blade Runner 2049 (2017)").map(\.id), [film.id])
        XCTAssertTrue(CatalogTitleSearch.rank(rows, query: "Blade Runner 2018").isEmpty)
    }

    func testQualifiedProviderLookupPreservesLiteralAndQueriesBase() async throws {
        let literal = LibraryItem(id: "literal", title: "Tokyo Revengers")
        let base = LibraryItem(id: "arc", title: "Tokyo Revengers: Santen Sensou-hen")
        let rows = try await CatalogTitleSearch.load(query: "Tokyo Revengers season 4") { term in
            switch term {
            case "Tokyo Revengers season 4": return [literal]
            case "Tokyo Revengers": return [literal, base]
            default: throw MediaLocationError.invalidCatalog
            }
        }
        XCTAssertEqual(rows.map(\.id), [literal.id, base.id])
        let recovered = try await CatalogTitleSearch.load(query: "Tokyo Revengers 2026") { term in
            guard term == "Tokyo Revengers" else { throw MediaLocationError.invalidCatalog }
            return [base]
        }
        XCTAssertEqual(recovered.map(\.id), [base.id])
    }
}
