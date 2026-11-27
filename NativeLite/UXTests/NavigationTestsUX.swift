import XCTest

final class NavigationTestsUX: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    func testClosingPlayerKeepsTheSelectedCardWhenHistoryReorders() {
        let app = launch()
        tab("Поиск", in: app)
        openSearchResult("Синтел", id: "open-cinema:sintel", in: app)
        closeAfterPlayback(in: app)
        XCTAssertTrue(app.staticTexts["Синтел"].waitForExistence(timeout: 8))
        app.buttons["ux-navigation-back"].tap()

        openSearchResult("Caminandes", id: "open-cinema:caminandes", in: app)
        closeAfterPlayback(in: app)
        tab("Моё", in: app)
        let history = row("История просмотров", in: app)
        for _ in 0..<4 where !history.isHittable { app.swipeUp() }
        XCTAssertTrue(history.isHittable)
        history.tap()

        let movieRow = row("Синтел", in: app)
        let seriesRow = row("Камина́ндес", in: app)
        XCTAssertTrue(movieRow.waitForExistence(timeout: 8))
        XCTAssertTrue(seriesRow.isHittable)
        XCTAssertLessThan(seriesRow.frame.minY, movieRow.frame.minY)
        movieRow.tap()
        closeAfterPlayback(in: app)

        let title = app.staticTexts["ux-navigation-title"]
        let movie = app.staticTexts["Синтел"]
        let onMovie = expectation(for: NSPredicate { _, _ in
            title.exists && title.label == "Фильм" && movie.isHittable
        }, evaluatedWith: nil)
        wait(for: [onMovie], timeout: 8)
        capture("31-player-return-card")
        app.buttons["ux-navigation-back"].tap()

        let reordered = expectation(for: NSPredicate { _, _ in
            title.exists && title.label == "История"
                && movieRow.isHittable && seriesRow.isHittable && movieRow.frame.minY < seriesRow.frame.minY
        }, evaluatedWith: nil)
        wait(for: [reordered], timeout: 8)
    }

    func testPushedSettingsHaveOneTitleAndKeepTheSubtitle() {
        let app = launch()
        tab("Настройки", in: app)
        XCTAssertTrue(app.staticTexts["Персонализируйте просмотр"].waitForExistence(timeout: 6))
        app.staticTexts["Предпочтения просмотра"].tap()
        assertSingleNavigationTitle("Предпочтения просмотра", in: app)
        app.staticTexts["Исключения для источников"].tap()
        assertSingleNavigationTitle("Исключения для источников", in: app)
        XCTAssertTrue(app.staticTexts["Разрешение ниже не меняет указанный общий фильтр"].exists)
        capture("32-settings-single-title")
    }

    func testSettingsShortcutOpensDownloadsAndKeepsBothTabStacks() {
        let app = launch()
        tab("Настройки", in: app)
        let storageRow = app.staticTexts["Загрузки и хранилище"]
        if !storageRow.isHittable { app.swipeUp() }
        XCTAssertTrue(storageRow.isHittable)
        storageRow.tap()
        let open = app.staticTexts["Открыть загрузки"]
        for _ in 0..<4 where !open.isHittable { app.swipeUp() }
        XCTAssertTrue(open.isHittable)
        open.tap()

        assertNavigationTitle("Загрузки", in: app)
        tab("Настройки", in: app)
        assertNavigationTitle("Хранилище", in: app)
        open.tap()
        assertNavigationTitle("Загрузки", in: app)
        app.buttons["ux-navigation-back"].tap()
        XCTAssertTrue(app.buttons["uxMyDownloads"].waitForExistence(timeout: 6))
        capture("33-downloads-return-dashboard")
    }

    private func openSearchResult(_ query: String, id: String, in app: XCUIApplication) {
        let input = app.textFields["catalogSearchInput"]
        XCTAssertTrue(input.waitForExistence(timeout: 6))
        let clear = app.buttons["Очистить запрос"]
        if clear.isHittable { clear.tap() } else { input.tap() }
        input.typeText(query)
        let result = app.descendants(matching: .any)["catalogSearchResult-\(id)"].firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 15))
        result.tap()
    }

    private func closeAfterPlayback(in app: XCUIApplication) {
        let play = app.buttons["ux-detail-play"]
        let playable = expectation(for: NSPredicate { _, _ in play.isHittable && play.isEnabled }, evaluatedWith: nil)
        wait(for: [playable], timeout: 12)
        play.tap()

        let clock = app.staticTexts["ux-player-clock"]
        let playing = expectation(for: NSPredicate { _, _ in
            guard clock.exists, let time = clock.label.split(separator: " ").first else { return false }
            let units = time.split(separator: ":").compactMap { Int($0) }
            return units.reduce(0) { $0 * 60 + $1 } >= 4
        }, evaluatedWith: nil)
        wait(for: [playing], timeout: 30)
        let close = app.buttons["Закрыть плеер"]
        XCTAssertTrue(close.isHittable)
        close.tap()
        let closed = expectation(for: NSPredicate { _, _ in !close.exists }, evaluatedWith: nil)
        wait(for: [closed], timeout: 8)
    }

    private func assertSingleNavigationTitle(_ title: String, in app: XCUIApplication) {
        assertNavigationTitle(title, in: app)
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", title)).count, 1)
    }

    private func assertNavigationTitle(_ title: String, in app: XCUIApplication) {
        let navigation = app.staticTexts["ux-navigation-title"]
        let appeared = expectation(for: NSPredicate { _, _ in
            navigation.exists && navigation.label == title
        }, evaluatedWith: nil)
        wait(for: [appeared], timeout: 6)
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-open-cinema-enabled", "YES", "-default-addons-seeded-v1", "YES",
            "-tmdb-enabled", "NO", "-cinemeta-enabled", "NO", "-shikimori-enabled", "NO", "-anilibria-enabled", "NO",
            "-cdnvideohub-enabled", "NO", "-collaps-enabled", "NO", "-hdrezka-enabled", "NO", "-filmix-enabled", "NO",
            "-anixart-kodik-enabled", "NO", "-jacred-enabled", "NO",
            "-ux-rotation-locked-v1", "YES", "-player-hide-controls-v1", "NO", "-auto_next_episode", "NO"
        ]
        app.launch()
        return app
    }

    private func tab(_ name: String, in app: XCUIApplication) {
        let tab = app.tabBars.buttons[name]
        XCTAssertTrue(tab.waitForExistence(timeout: 8))
        tab.tap()
    }

    private func row(_ title: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
