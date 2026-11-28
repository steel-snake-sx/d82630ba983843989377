import XCTest

final class CatalogFiltersTestsUX: XCTestCase {
    func testCatalogCombinesAvailableFacetsAndResetsAnEmptyGrid() {
        let app = launchOpenCinema()
        let sintel = app.staticTexts["Синтел"]
        XCTAssertTrue(sintel.waitForExistence(timeout: 10))
        tapReachable(app.buttons["catalogFilters"], in: app)
        XCTAssertTrue(app.navigationBars["Фильтры"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["filterRating"].firstMatch.exists)
        XCTAssertFalse(app.descendants(matching: .any)["filterAgeRating"].firstMatch.exists)
        let noMetadata = app.staticTexts["catalogFiltersUnavailableMetadata"]
        XCTAssertTrue(noMetadata.exists)
        XCTAssertTrue(noMetadata.label.contains("возрастная маркировка"))
        selectYears(from: 2006, through: 2012, in: app)
        toggleGenres(["анимация", "фантастика"], in: app)
        applyFilters(in: app)
        XCTAssertTrue(app.staticTexts["Слоновий сон"].waitForExistence(timeout: 5))
        XCTAssertFalse(sintel.exists)
        XCTAssertFalse(app.staticTexts["Слёзы стали"].exists)

        tapReachable(app.buttons["catalogFilters"], in: app)
        toggleGenres(["фэнтези"], in: app)
        applyFilters(in: app)
        XCTAssertTrue(app.descendants(matching: .any)["catalogFiltersEmpty"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(sintel.exists)
        tapReachable(app.buttons["catalogFiltersReset"], in: app)
        XCTAssertTrue(sintel.waitForExistence(timeout: 5))
    }

    func testRangeAndSortingControlsRemainReachableAtAccessibilityTextSize() {
        let app = launchOpenCinema(largeText: true)
        let filters = app.buttons["catalogFilters"]
        tapReachable(filters, in: app)
        XCTAssertTrue(app.navigationBars["Фильтры"].waitForExistence(timeout: 5))
        capture("catalog-filters-dark-accessibility")
        selectYears(from: 2010, through: 2012, in: app)
        select("oldest", facet: "catalogSortOrder", title: "Сортировка", parent: "Фильтры", in: app)
        applyFilters(in: app)
        let summary = app.staticTexts["catalogFiltersSelection"]
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertTrue(summary.label.contains("2010–2012"))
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
        let sintel = searchResult("open-cinema:sintel", in: app)
        XCTAssertTrue(sintel.waitForExistence(timeout: 10))
        tapReachable(app.buttons["searchFilters"], in: app)
        toggleGenres(["фэнтези"], in: app)
        applyFilters(in: app)
        XCTAssertTrue(sintel.waitForExistence(timeout: 5))

        tapReachable(app.buttons["Очистить запрос"], in: app)
        query.typeText("Tears of Steel\n")
        let empty = app.descendants(matching: .any)["catalogFiltersEmpty"].firstMatch
        let tearsOfSteel = searchResult("open-cinema:tears-of-steel", in: app)
        XCTAssertTrue(empty.waitForExistence(timeout: 10))
        XCTAssertFalse(tearsOfSteel.exists)
        tapReachable(app.buttons["catalogFiltersReset"], in: app)
        guard tearsOfSteel.waitForExistence(timeout: 5) else {
            capture("search-after-reset-missing-result")
            return XCTFail("Сброс не вернул карточку «Слёзы стали»")
        }
        XCTAssertFalse(empty.exists)
        XCTAssertEqual(query.value as? String, "Tears of Steel")
    }

    func testSearchShowsGenreFiltersBeforeTypingAndReturnsMatches() {
        let app = launchOpenCinema()
        XCTAssertTrue(app.staticTexts["Синтел"].waitForExistence(timeout: 10))
        app.tabBars.buttons["Поиск"].tap()
        let query = app.textFields["catalogSearchInput"]
        XCTAssertTrue(query.waitForExistence(timeout: 5))
        let initialValue = query.value as? String
        tapReachable(app.buttons["searchFilters"], in: app)
        toggleGenres(["фэнтези"], in: app)
        applyFilters(in: app)
        XCTAssertTrue(searchResult("open-cinema:sintel", in: app).waitForExistence(timeout: 10))
        XCTAssertFalse(searchResult("open-cinema:tears-of-steel", in: app).exists)
        XCTAssertEqual(query.value as? String, initialValue)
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

    private func searchResult(_ id: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["catalogSearchResult-\(id)"].firstMatch
    }

    private func selectYears(from: Int, through: Int, in app: XCUIApplication) {
        tapReachable(app.descendants(matching: .any)["filterYear"].firstMatch, in: app)
        XCTAssertTrue(app.navigationBars["Годы выпуска"].waitForExistence(timeout: 5))
        select(String(from), facet: "filterStartYear", title: "Начальный год", parent: "Годы выпуска", in: app)
        select(String(through), facet: "filterEndYear", title: "Конечный год", parent: "Годы выпуска", in: app)
        goBack(from: "Годы выпуска", to: "Фильтры", in: app)
    }

    private func toggleGenres(_ keys: [String], in app: XCUIApplication) {
        tapReachable(app.descendants(matching: .any)["filterGenre"].firstMatch, in: app)
        XCTAssertTrue(app.navigationBars["Жанры"].waitForExistence(timeout: 5))
        for key in keys {
            tapReachable(app.buttons["filterGenre-option-\(key)"], in: app)
        }
        goBack(from: "Жанры", to: "Фильтры", in: app)
    }

    private func select(_ value: String, facet: String, title: String, parent: String, in app: XCUIApplication) {
        tapReachable(app.descendants(matching: .any)[facet].firstMatch, in: app)
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 5))
        tapReachable(app.buttons["\(facet)-option-\(value)"], in: app)
        XCTAssertTrue(app.navigationBars[parent].waitForExistence(timeout: 5))
    }

    private func goBack(from title: String, to parent: String, in app: XCUIApplication) {
        let buttons = app.navigationBars[title].buttons
        let back = buttons[parent]
        tapReachable(back.exists ? back : buttons.firstMatch, in: app)
        XCTAssertTrue(app.navigationBars[parent].waitForExistence(timeout: 5))
    }

    private func applyFilters(in app: XCUIApplication) {
        let done = app.buttons["catalogFiltersDone"]
        tapReachable(done, in: app)
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !done.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
    }

    private func tapReachable(_ element: XCUIElement, in app: XCUIApplication,
                              file: StaticString = #filePath, line: UInt = #line) {
        _ = element.waitForExistence(timeout: 2)
        for _ in 0..<4 where !element.exists || !element.isHittable {
            let scroller = [app.collectionViews, app.tables, app.scrollViews].lazy
                .compactMap { $0.allElementsBoundByIndex.first(where: \.isHittable) }.first
            if let scroller { scroller.swipeUp() }
            else { app.swipeUp() }
        }
        guard element.exists, element.isHittable else {
            capture("catalog-filter-control-not-hittable")
            return XCTFail("Недоступный элемент: \(element)", file: file, line: line)
        }
        element.tap()
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
