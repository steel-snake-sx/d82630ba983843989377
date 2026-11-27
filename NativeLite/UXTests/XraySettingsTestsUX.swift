import XCTest

final class XraySettingsTestsUX: XCTestCase {
    func testNetworkDNSModeHasVisibleLabelAndReachableMenuAtLargeTextSize() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
            "-default-addons-seeded-v1", "YES",
            "-tmdb-enabled", "NO", "-cinemeta-enabled", "NO",
            "-shikimori-enabled", "NO", "-anilibria-enabled", "NO"
        ]
        app.launch()

        let settings = app.tabBars.buttons["Настройки"]
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        settings.tap()

        let network = app.staticTexts["Сеть"]
        for _ in 0..<8 where !network.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(network.isHittable)
        network.tap()

        let label = app.staticTexts["Режим DNS"]
        let picker = app.descendants(matching: .any)["ux-network-dns-mode"].firstMatch
        XCTAssertTrue(label.waitForExistence(timeout: 5))
        XCTAssertTrue(label.isHittable)
        XCTAssertTrue(picker.isHittable)
        XCTAssertLessThan(label.frame.minY, picker.frame.minY)
        capture("network-dns-large-text")

        picker.tap()
        XCTAssertTrue(app.buttons["Системный DNS"].waitForExistence(timeout: 5))
    }

    func testXrayAndManualRoutingUseTheSettingsNavigationStack() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-lite-appearance-v1", "dark", "-default-addons-seeded-v1", "YES",
            "-tmdb-enabled", "NO", "-cinemeta-enabled", "NO",
            "-shikimori-enabled", "NO", "-anilibria-enabled", "NO"
        ]
        app.launch()
        let settings = app.tabBars.buttons["Настройки"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        tapRow("Сеть", in: app)
        tapRow("Xray и маршрутизация", in: app)
        let title = app.staticTexts["ux-navigation-title"].firstMatch
        let xray = expectation(for: NSPredicate { _, _ in title.exists && title.label == "Xray и маршрутизация" },
                               evaluatedWith: nil)
        wait(for: [xray], timeout: 6)
        capture("xray-settings-dark")
        tapRow("Ручная маршрутизация", in: app)
        let rules = expectation(for: NSPredicate { _, _ in title.exists && title.label == "Ручная маршрутизация" },
                                evaluatedWith: nil)
        wait(for: [rules], timeout: 6)
        capture("xray-manual-routing-dark")
        app.buttons["ux-navigation-back"].tap()
        let back = expectation(for: NSPredicate { _, _ in title.exists && title.label == "Xray и маршрутизация" },
                               evaluatedWith: nil)
        wait(for: [back], timeout: 6)
    }

    private func tapRow(_ title: String, in app: XCUIApplication) {
        let row = app.staticTexts[title].firstMatch
        for _ in 0..<6 where !row.isHittable { app.swipeUp() }
        XCTAssertTrue(row.isHittable)
        row.tap()
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
