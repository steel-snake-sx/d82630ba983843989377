import XCTest

final class CatalogFiltersTestsUX: XCTestCase {
    func testCatalogCombinesAvailableFacetsAndResetsAnEmptyGrid() {
        let app = launchOpenCinema()
        let sintel = app.staticTexts["Синтел"]
        XCTAssertTrue(sintel.waitForExistence(timeout: 10))
        app.buttons["catalogFilters"].tap()
        XCTAssertTrue(app.navigationBars["Фильтры"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["filterRating"].firstMatch.exists)
        XCTAssertFalse(app.descendants(matching: .any)["filterAgeRating"].firstMatch.exists)
        let noMetadata = app.staticTexts["catalogFiltersUnavailableMetadata"]
        XCTAssertTrue(noMetadata.exists)
        XCTAssertTrue(noMetadata.label.contains("возрастная маркировка"))
        selectYears(from: "2006", through: "2012", in: app)
        toggleGenres(["Анимация", "Фантастика"], in: app)
        app.buttons["Готово"].tap()
        XCTAssertTrue(app.staticTexts["Слоновий сон"].waitForExistence(timeout: 5))
        XCTAssertFalse(sintel.exists)
        XCTAssertFalse(app.staticTexts["Слёзы стали"].exists)

        app.buttons["catalogFilters"].tap()
        toggleGenres(["Фэнтези"], in: app)
        app.buttons["Готово"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["catalogFiltersEmpty"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(sintel.exists)
        app.buttons["Сбросить фильтры"].tap()
        XCTAssertTrue(sintel.waitForExistence(timeout: 5))
    }

    func testRangeAndSortingControlsRemainReachableAtAccessibilityTextSize() {
        let app = launchOpenCinema(largeText: true)
        let filters = app.buttons["catalogFilters"]
        tapReachable(filters, in: app)
        XCTAssertTrue(app.navigationBars["Фильтры"].waitForExistence(timeout: 5))
        capture("catalog-filters-dark-accessibility")
        selectYears(from: "2010", through: "2012", in: app)
        select("Сначала старые", facet: "catalogSortOrder", parent: "Фильтры", in: app)
        tapReachable(app.buttons["Готово"], in: app)
        let summary = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "2010–2012")).firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertTrue(summary.label.contains("Сначала старые"))
    }

    func testSearchFiltersEnglishAliasesLocallyAndKeepsQueryWhenReset() {
        let app = launchOpenCinema()
        app.tabBars.buttons["Поиск"].tap()
        let query = app.textFields["catalogSearchInput"]
        XCTAssertTrue(query.waitForExistence(timeout: 5))
        capture("search-prompt-dark")
        query.tap()
        query.typeText("Sintel\n")
        let sintel = searchTitle("Синтел", in: app)
        XCTAssertTrue(sintel.waitForExistence(timeout: 10))
        app.buttons["searchFilters"].tap()
        toggleGenres(["Фэнтези"], in: app)
        app.buttons["Готово"].tap()
        XCTAssertTrue(sintel.waitForExistence(timeout: 5))

        app.buttons["Очистить запрос"].tap()
        query.typeText("Tears of Steel\n")
        XCTAssertTrue(app.descendants(matching: .any)["catalogFiltersEmpty"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["Сбросить фильтры"].tap()
        XCTAssertTrue(searchTitle("Слёзы стали", in: app).waitForExistence(timeout: 5))
        XCTAssertEqual(query.value as? String, "Tears of Steel")
    }

    private func launchOpenCinema(largeText: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-lite-appearance-v1", "dark",
            "-open-cinema-enabled", "YES", "-prelinger-enabled", "NO",
            "-tmdb-enabled", "NO", "-cinemeta-enabled", "NO",
            "-shikimori-enabled", "NO", "-anilibria-enabled", "NO",
            "-default-addons-seeded-v1", "YES", "-ux-rotation-locked-v1", "YES"
        ]
        if largeText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch()
        return app
    }

    private func searchTitle(_ title: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
    }

    private func selectYears(from: String, through: String, in app: XCUIApplication) {
        tapReachable(app.descendants(matching: .any)["filterYear"].firstMatch, in: app)
        select(from, facet: "filterStartYear", parent: "Годы выпуска", in: app)
        select(through, facet: "filterEndYear", parent: "Годы выпуска", in: app)
        returnTo("Фильтры", in: app)
    }

    private func toggleGenres(_ genres: [String], in app: XCUIApplication) {
        tapReachable(app.descendants(matching: .any)["filterGenre"].firstMatch, in: app)
        for genre in genres {
            tapReachable(app.buttons[genre].firstMatch, in: app)
        }
        returnTo("Фильтры", in: app)
    }

    private func select(_ value: String, facet: String, parent: String, in app: XCUIApplication) {
        tapReachable(app.descendants(matching: .any)[facet].firstMatch, in: app)
        tapReachable(app.staticTexts[value].firstMatch, in: app)
        returnTo(parent, in: app)
    }

    private func returnTo(_ title: String, in app: XCUIApplication) {
        let bar = app.navigationBars[title]
        if !bar.waitForExistence(timeout: 2) {
            app.navigationBars.buttons.firstMatch.tap()
            XCTAssertTrue(bar.waitForExistence(timeout: 5))
        }
    }

    private func tapReachable(_ element: XCUIElement, in app: XCUIApplication) {
        _ = element.waitForExistence(timeout: 5)
        for _ in 0..<3 where !element.isHittable { app.swipeUp() }
        XCTAssertTrue(element.isHittable)
        element.tap()
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
