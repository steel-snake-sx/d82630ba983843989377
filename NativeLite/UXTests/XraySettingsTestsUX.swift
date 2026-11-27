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

        picker.tap()
        XCTAssertTrue(app.buttons["Системный DNS"].waitForExistence(timeout: 5))
    }
}
