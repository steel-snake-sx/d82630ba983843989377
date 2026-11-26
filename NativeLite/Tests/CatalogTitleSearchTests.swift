import XCTest
@testable import NativeLite

final class CatalogTitleSearchTests: XCTestCase {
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
}
