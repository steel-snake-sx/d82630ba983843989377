import XCTest

final class UXScreenTests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    func testDarkSettingsCatalogAndLibrary() {
        let app = launch(theme: "dark")
        XCTAssertTrue(app.tabBars.buttons["Каталог"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Синтел"].waitForExistence(timeout: 20))
        capture("01-catalog-dark")
        app.staticTexts["Синтел"].tap()
        XCTAssertTrue(app.buttons["Назад: Каталог"].waitForExistence(timeout: 8))
        capture("02-title-dark")
        app.buttons["Назад: Каталог"].tap()
        tab("Поиск", in: app)
        capture("03-search-dark")
        tab("Моё", in: app)
        capture("04-my-library-dark")
        app.staticTexts["Загрузки"].firstMatch.tap()
        capture("05-downloads-dark")
        tab("Настройки", in: app)
        capture("06-settings-dark")
        app.staticTexts["Предпочтения просмотра"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Отображаемые разрешения"].waitForExistence(timeout: 6))
        capture("07-preferences-dark")
        app.staticTexts["Исключения для источников"].tap()
        XCTAssertTrue(app.staticTexts["Kodik"].waitForExistence(timeout: 5))
        capture("08-quality-exceptions-dark")
    }

    func testLightThemeAndSettingsOrientation() {
        let app = launch(theme: "light")
        XCTAssertTrue(app.staticTexts["Синтел"].waitForExistence(timeout: 20))
        capture("09-catalog-light")
        tab("Настройки", in: app)
        capture("10-settings-light")
        app.staticTexts["Оформление"].tap()
        XCTAssertTrue(app.switches["Блокировка поворота"].waitForExistence(timeout: 5))
        capture("11-appearance-light")
    }

    func testManualLandscapeAndSpeed() {
        let app = launch(theme: "dark")
        tab("Настройки", in: app)
        app.staticTexts["Воспроизведение"].tap()
        let field = app.textFields["HTTPS-видео или magnet"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("https://download.blender.org/durian/trailer/sintel_trailer-480p.mp4")
        app.buttons["Открыть"].tap()

        let rotate = app.buttons["ux-player-rotate"]
        XCTAssertTrue(rotate.waitForExistence(timeout: 12))
        capture("12-player-portrait")
        XCUIDevice.shared.orientation = .landscapeLeft
        if !rotate.isHittable { app.coordinate(withNormalizedOffset: .init(dx: 0.48, dy: 0.45)).tap() }
        rotate.tap()
        let plus = app.buttons["ux-speed-rail-plus"]
        XCTAssertTrue(plus.waitForExistence(timeout: 6))
        plus.tap()
        capture("13-player-landscape")
        app.buttons["ux-speed-open"].tap()
        let fine = app.buttons["ux-speed-fine-plus"]
        XCTAssertTrue(fine.waitForExistence(timeout: 6))
        fine.tap()
        capture("14-player-fine-speed")
    }

    private func launch(theme: String) -> XCUIApplication {
        let app = XCUIApplication()
        // Public Blender catalog and real Sintel media, with unrelated catalog
        // providers disabled to keep screenshot tests independent of credentials.
        app.launchArguments = [
            "-lite-appearance-v1", theme,
            "-open-cinema-enabled", "YES",
            "-tmdb-enabled", "NO", "-cinemeta-enabled", "NO",
            "-shikimori-enabled", "NO", "-anilibria-enabled", "NO",
            "-default-addons-seeded-v1", "YES", "-ux-rotation-locked-v1", "YES",
            "-cdnvideohub-enabled", "NO", "-collaps-enabled", "NO",
            "-hdrezka-enabled", "NO", "-filmix-enabled", "NO", "-anixart-kodik-enabled", "NO"
        ]
        app.launch()
        return app
    }

    private func tab(_ name: String, in app: XCUIApplication) {
        let tab = app.tabBars.buttons[name]
        XCTAssertTrue(tab.waitForExistence(timeout: 8))
        tab.tap()
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
