import XCTest

final class CatalogFiltersTestsUX: XCTestCase {
    func testCatalogCombinesAvailableFacetsAndResetsAnEmptyGrid() {
        let app = launchOpenCinema()
        let sintel = app.staticTexts["Синтел"]
        XCTAssertTrue(sintel.waitForExistence(timeout: 10))
        app.buttons["catalogFilters"].tap()
        XCTAssertTrue(app.navigationBars["Фильтры"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["filterRating"].firstMatch.exists)
        select("2010", facet: "filterYear", in: app)
        select("Фантастика", facet: "filterGenre", in: app)
        app.buttons["Готово"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["catalogFiltersEmpty"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(sintel.exists)
        app.buttons["Сбросить фильтры"].tap()
        XCTAssertTrue(sintel.waitForExistence(timeout: 5))
    }

    func testSearchFiltersEnglishAliasesLocallyAndKeepsQueryWhenReset() {
        let app = launchOpenCinema()
        app.tabBars.buttons["Поиск"].tap()
        let query = app.textFields["catalogSearchInput"]
        XCTAssertTrue(query.waitForExistence(timeout: 5))
        query.tap()
        query.typeText("Sintel\n")
        let sintel = searchTitle("Синтел", in: app)
        XCTAssertTrue(sintel.waitForExistence(timeout: 10))
        app.buttons["searchFilters"].tap()
        select("Фэнтези", facet: "filterGenre", in: app)
        app.buttons["Готово"].tap()
        XCTAssertTrue(sintel.waitForExistence(timeout: 5))

        app.buttons["Очистить запрос"].tap()
        query.typeText("Tears of Steel\n")
        XCTAssertTrue(app.descendants(matching: .any)["catalogFiltersEmpty"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["Сбросить фильтры"].tap()
        XCTAssertTrue(searchTitle("Слёзы стали", in: app).waitForExistence(timeout: 5))
        XCTAssertEqual(query.value as? String, "Tears of Steel")
    }

    private func launchOpenCinema() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-open-cinema-enabled", "YES", "-prelinger-enabled", "NO",
            "-tmdb-enabled", "NO", "-cinemeta-enabled", "NO",
            "-shikimori-enabled", "NO", "-anilibria-enabled", "NO",
            "-default-addons-seeded-v1", "YES", "-ux-rotation-locked-v1", "YES"
        ]
        app.launch()
        return app
    }

    private func searchTitle(_ title: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
    }

    private func select(_ value: String, facet: String, in app: XCUIApplication) {
        let row = app.descendants(matching: .any)[facet].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        let option = app.staticTexts[value].firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 5))
        option.tap()
        let filters = app.navigationBars["Фильтры"]
        if !filters.waitForExistence(timeout: 2) {
            app.navigationBars.buttons.firstMatch.tap()
            XCTAssertTrue(filters.waitForExistence(timeout: 5))
        }
    }
}
