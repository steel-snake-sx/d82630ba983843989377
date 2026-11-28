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
        app.buttons["Изменить"].tap()
        XCTAssertTrue(app.staticTexts["Озвучка"].waitForExistence(timeout: 5))
        capture("19-source-picker")
        app.buttons["Закрыть"].tap()
        let leadingEdge = app.coordinate(withNormalizedOffset: .init(dx: 0.005, dy: 0.47))
        let middle = app.coordinate(withNormalizedOffset: .init(dx: 0.72, dy: 0.47))
        leadingEdge.press(forDuration: 0.10, thenDragTo: middle)
        XCTAssertTrue(app.staticTexts["Синтел"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["Назад: Каталог"].exists)
        tab("Поиск", in: app)
        capture("03-search-dark")
        tab("Моё", in: app)
        capture("04-my-library-dark")
        app.buttons["uxMyDownloads"].tap()
        XCTAssertEqual(app.staticTexts["ux-navigation-title"].label, "Загрузки")
        capture("05-downloads-dark")
        tab("Настройки", in: app)
        capture("06-settings-dark")
        app.staticTexts["Предпочтения просмотра"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Отображаемые разрешения"].waitForExistence(timeout: 6))
        let navigationTitle = app.staticTexts["ux-navigation-title"]
        XCTAssertTrue(navigationTitle.exists)
        XCTAssertEqual(navigationTitle.frame.midX, app.frame.midX, accuracy: 8)
        capture("07-preferences-dark")
        app.staticTexts["Исключения для источников"].tap()
        XCTAssertTrue(app.staticTexts["Kodik"].waitForExistence(timeout: 5))
        capture("08-quality-exceptions-dark")
        tab("Моё", in: app)
        XCTAssertEqual(app.staticTexts["ux-navigation-title"].label, "Загрузки")
        tab("Настройки", in: app)
        XCTAssertEqual(app.staticTexts["ux-navigation-title"].label, "Исключения для источников")
        app.buttons["ux-navigation-back"].tap()
        app.buttons["ux-navigation-back"].tap()
        app.staticTexts["Загрузки и хранилище"].tap()
        let storageTitle = app.staticTexts["ux-navigation-title"]
        XCTAssertTrue(storageTitle.waitForExistence(timeout: 5))
        let settled = expectation(for: NSPredicate { _, _ in
            storageTitle.label == "Хранилище" && abs(storageTitle.frame.midX - app.frame.midX) < 3
        }, evaluatedWith: nil)
        wait(for: [settled], timeout: 5)
        capture("20-storage-dark")
    }

    func testNarrowNavigationWithLargeText() {
        let app = launch(theme: "light", largeText: true)
        tab("Настройки", in: app)
        app.staticTexts["Предпочтения просмотра"].firstMatch.tap()
        let title = app.staticTexts["ux-navigation-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 6))
        XCTAssertEqual(title.label, "Предпочтения просмотра")
        XCTAssertEqual(title.frame.midX, app.frame.midX, accuracy: 8)
        let back = app.buttons["ux-navigation-back"]
        XCTAssertTrue(back.isHittable)
        XCTAssertLessThan(back.frame.width, 60)
        capture("22-narrow-navigation-large-text")
        back.tap()
        XCTAssertTrue(app.staticTexts["Персонализируйте просмотр"].waitForExistence(timeout: 5))
    }

    func testLightThemeAndSettingsOrientation() {
        let app = launch(theme: "light")
        XCTAssertTrue(app.staticTexts["Синтел"].waitForExistence(timeout: 20))
        capture("09-catalog-light")
        tab("Настройки", in: app)
        capture("10-settings-light")
        app.staticTexts["Оформление"].tap()
        let rotation = app.switches["ux-rotation-lock"].firstMatch
        XCTAssertTrue(rotation.waitForExistence(timeout: 5))
        XCTAssertEqual(rotation.value as? String, "1")
        capture("11-appearance-light")
    }

    func testSettingsSurviveRelaunchWithSavedPreferences() {
        let app = XCUIApplication()
        tabAfterLaunch(in: app)
        let settings = app.staticTexts["Персонализируйте просмотр"]
        XCTAssertTrue(settings.waitForExistence(timeout: 8))

        app.staticTexts["Оформление"].tap()
        let rotation = app.switches["ux-rotation-lock"].firstMatch
        XCTAssertTrue(rotation.waitForExistence(timeout: 6))
        XCTAssertEqual(rotation.value as? String, "1")
        rotation.tap()
        XCTAssertEqual(rotation.value as? String, "0")
        app.buttons["ux-navigation-back"].tap()

        app.terminate()
        tabAfterLaunch(in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        tab("Моё", in: app)
        tab("Настройки", in: app)
        XCTAssertTrue(settings.exists)
        app.staticTexts["Оформление"].tap()
        XCTAssertTrue(rotation.waitForExistence(timeout: 6))
        XCTAssertEqual(rotation.value as? String, "0")
        app.buttons["ux-navigation-back"].tap()
        let network = app.staticTexts["Сеть"].firstMatch
        if !network.isHittable { app.swipeUp() }
        network.tap()
        let title = app.staticTexts["ux-navigation-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 6))
        XCTAssertEqual(title.label, "Сеть")
        capture("23-settings-after-relaunch")
    }

    func testSettingsSurviveRelaunchWithSavedAPIKey() {
        let app = XCUIApplication()
        tabAfterLaunch(in: app)
        app.staticTexts["Каталоги"].tap()
        let key = app.secureTextFields["Read Access Token"]
        if !key.isHittable { app.swipeUp() }
        XCTAssertTrue(key.isHittable)
        key.tap()
        key.typeText("ilampa-alpha-test-token")
        let save = app.buttons["Сохранить токен"]
        if !save.isHittable { app.swipeUp() }
        save.tap()
        let remove = app.buttons["Отключить токен"]
        XCTAssertTrue(remove.waitForExistence(timeout: 6))

        app.terminate()
        tabAfterLaunch(in: app)
        app.staticTexts["Каталоги"].tap()
        if !remove.isHittable { app.swipeUp() }
        XCTAssertTrue(remove.isHittable)
        capture("26-settings-saved-credentials")
    }

    private func tabAfterLaunch(in app: XCUIApplication) {
        app.launch()
        tab("Настройки", in: app)
    }

    func testScrollRealTitleWhileSourcesResolve() {
        let app = XCUIApplication()
        app.launchArguments = ["-open-cinema-enabled", "YES"]
        app.launch()
        let title = app.staticTexts["Синтел"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 25))
        title.tap()
        let back = app.buttons["Назад: Каталог"]
        XCTAssertTrue(back.waitForExistence(timeout: 8))
        let detail = app.scrollViews.firstMatch
        for _ in 0..<4 {
            detail.swipeUp(velocity: .fast)
            detail.swipeDown(velocity: .fast)
        }
        XCTAssertTrue(back.isHittable)
        XCTAssertTrue(app.buttons["ux-detail-play"].exists)
        capture("24-scroll-real-title")
    }

    func testEpisodeSearchAndDownloadDraft() {
        let app = launch(theme: "dark")
        let series = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Кам")).firstMatch
        XCTAssertTrue(series.waitForExistence(timeout: 20))
        series.tap()
        let episodes = app.buttons["ux-detail-episodes"]
        XCTAssertTrue(episodes.waitForExistence(timeout: 12))
        if !episodes.isHittable { app.swipeUp() }
        episodes.tap()
        let query = app.textFields["ux-episodes-search"]
        XCTAssertTrue(query.waitForExistence(timeout: 5))
        capture("21-episodes-before-search")
        query.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "Episode search did not open the keyboard")
        query.typeText("2")
        XCTAssertTrue(app.staticTexts["Найдено: 1"].waitForExistence(timeout: 5))
        capture("15-episode-search")
        let second = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Gran Dillama")).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        second.tap()
        let download = app.buttons["ux-detail-download"]
        XCTAssertTrue(download.waitForExistence(timeout: 10))
        if !download.isHittable { app.swipeDown() }
        XCTAssertTrue(download.isEnabled)
        download.tap()
        XCTAssertTrue(app.staticTexts["Параметры загрузки"].waitForExistence(timeout: 6))
        capture("16-download-sheet")
        let range = app.buttons["Диапазон"].firstMatch
        XCTAssertTrue(range.waitForExistence(timeout: 5))
        if !range.isHittable { app.swipeUp() }
        range.tap()
        XCTAssertTrue(app.staticTexts["Серий: 2"].waitForExistence(timeout: 5))
        capture("17-download-range")
    }

    func testSeekToEndAdvancesRealEpisodeOnceAndPreservesSpeed() {
        let app = launch(theme: "dark", extraArguments: ["-auto_next_episode", "YES", "-auto_next_duration", "1",
                                                         "-player-hide-controls-v1", "NO",
                                                         "-player-side-button-action-v1", "seek"])
        let series = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Кам")).firstMatch
        XCTAssertTrue(series.waitForExistence(timeout: 20))
        series.tap()
        let play = app.buttons["ux-detail-play"]
        let playable = expectation(for: NSPredicate { _, _ in play.isHittable && play.isEnabled }, evaluatedWith: nil)
        wait(for: [playable], timeout: 12)
        play.tap()
        let scrubber = app.descendants(matching: .any)["ux-player-scrubber"].firstMatch
        let seekable = expectation(for: NSPredicate { _, _ in
            scrubber.isHittable && (scrubber.value as? String)?.hasSuffix("из 0:00") == false
        }, evaluatedWith: nil)
        wait(for: [seekable], timeout: 25)
        pausePlayer(in: app)
        let faster = app.buttons["ux-speed-rail-plus"]
        XCTAssertTrue(faster.isHittable)
        faster.tap()
        scrubber.coordinate(withNormalizedOffset: .init(dx: 0.995, dy: 0.5)).tap()

        let second = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Gran Dillama")).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 25))
        let rate = app.buttons["ux-speed-rail-value"]
        if !rate.isHittable { revealPlayerControls(in: app) }
        XCTAssertTrue(rate.waitForExistence(timeout: 6))
        XCTAssertTrue(rate.label.contains("25"))
        XCTAssertFalse(play.isHittable)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Llamigos")).firstMatch.exists)
        let clock = app.staticTexts["ux-player-clock"]
        func displayedSeconds() -> Int? {
            guard clock.exists, let position = clock.label.split(separator: " ").first else { return nil }
            return position.split(separator: ":").compactMap { Int($0) }.reduce(0) { $0 * 60 + $1 }
        }
        let opened = expectation(for: NSPredicate { _, _ in
            guard let seconds = displayedSeconds() else { return false }
            return (2...35).contains(seconds)
        }, evaluatedWith: nil)
        wait(for: [opened], timeout: 22)
        let startedAt = displayedSeconds() ?? 0
        let advancing = expectation(for: NSPredicate { _, _ in
            second.exists && (displayedSeconds() ?? 0) >= startedAt + 2
        }, evaluatedWith: nil)
        wait(for: [advancing], timeout: 10)
        capture("25-player-auto-next")
    }

    func testEpisodeSideButtonsSwitchImmediatelyAndDisableMissingNeighbor() {
        let app = launch(theme: "dark", extraArguments: [
            "-player-side-button-action-v1", "episodes", "-player-episode-advance-v1", "countdown",
            "-auto_next_duration", "15", "-player-hide-controls-v1", "NO"
        ])
        let series = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Кам")).firstMatch
        XCTAssertTrue(series.waitForExistence(timeout: 20))
        series.tap()
        let episodes = app.buttons["ux-detail-episodes"]
        XCTAssertTrue(episodes.waitForExistence(timeout: 12))
        if !episodes.isHittable { app.swipeUp() }
        episodes.tap()
        let firstChoice = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Llama Drama")).firstMatch
        XCTAssertTrue(firstChoice.waitForExistence(timeout: 5))
        firstChoice.tap()
        let play = app.buttons["ux-detail-play"]
        wait(for: [expectation(for: NSPredicate { _, _ in play.isHittable && play.isEnabled }, evaluatedWith: nil)], timeout: 12)
        play.tap()
        let first = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Llama Drama")).firstMatch
        let second = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Gran Dillama")).firstMatch
        let last = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Llamigos")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 12))
        let previous = app.buttons["ux-player-side-previous"]
        let next = app.buttons["ux-player-side-next"]
        XCTAssertTrue(previous.exists)
        XCTAssertFalse(previous.isEnabled)
        XCTAssertTrue(next.isEnabled)
        XCTAssertFalse(app.buttons["ux-player-side-forward"].exists)
        next.tap()
        XCTAssertTrue(second.waitForExistence(timeout: 14))
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Следующая серия через")).firstMatch.exists)
        XCTAssertTrue(previous.isEnabled)
        next.tap()
        XCTAssertTrue(last.waitForExistence(timeout: 14))
        XCTAssertFalse(next.isEnabled)
        previous.tap()
        XCTAssertTrue(second.waitForExistence(timeout: 14))
    }

    private func revealPlayerControls(in app: XCUIApplication) {
        app.coordinate(withNormalizedOffset: .init(dx: 0.76, dy: 0.34)).tap()
    }

    private func pausePlayer(in app: XCUIApplication) {
        let toggle = app.buttons["ux-player-toggle-playback"]
        for _ in 0..<3 {
            if !toggle.exists { revealPlayerControls(in: app) }
            let playing = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                toggle.exists && toggle.label == "Пауза"
            }, object: nil)
            if XCTWaiter.wait(for: [playing], timeout: 6) == .completed {
                toggle.tap()
                let paused = expectation(for: NSPredicate { _, _ in
                    toggle.exists && toggle.label == "Воспроизвести"
                }, evaluatedWith: nil)
                wait(for: [paused], timeout: 6)
                return
            }
        }
        XCTFail("Не удалось поставить воспроизведение на паузу")
    }

    func testSharedStreamPickerCommitsOnlyAfterOpeningPausedRendition() {
        let app = launch(theme: "dark", extraArguments: ["-player-hide-controls-v1", "NO"])
        let series = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Кам")).firstMatch
        XCTAssertTrue(series.waitForExistence(timeout: 20))
        series.tap()
        let play = app.buttons["ux-detail-play"]
        let playable = expectation(for: NSPredicate { _, _ in play.isHittable && play.isEnabled }, evaluatedWith: nil)
        wait(for: [playable], timeout: 12)
        play.tap()

        pausePlayer(in: app)
        let source = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Источник:")).firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 8))
        source.tap()
        XCTAssertTrue(app.staticTexts["Озвучка"].waitForExistence(timeout: 6))
        let draft = app.buttons["360p"]
        XCTAssertTrue(draft.exists)
        draft.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Сейчас:"))
            .firstMatch.label.contains("1080p"))
        capture("27-shared-stream-picker")
        app.buttons["Переключить"].tap()
        let committed = expectation(for: NSPredicate { _, _ in
            source.exists && source.label.contains("360p")
        }, evaluatedWith: nil)
        wait(for: [committed], timeout: 36)
        XCTAssertEqual(app.buttons["ux-player-toggle-playback"].label, "Воспроизвести")

        let quality = app.buttons["ux-player-quality"]
        XCTAssertTrue(quality.waitForExistence(timeout: 6))
        quality.tap()
        let fullHD = app.buttons["ux-player-quality-1080"]
        XCTAssertTrue(fullHD.waitForExistence(timeout: 6))
        capture("30-player-quality-portrait")
        fullHD.tap()
        let fullHDCommitted = expectation(for: NSPredicate { _, _ in
            source.exists && source.label.contains("1080p")
        }, evaluatedWith: nil)
        wait(for: [fullHDCommitted], timeout: 36)
        XCTAssertEqual(app.buttons["ux-player-toggle-playback"].label, "Воспроизвести")
    }

    func testManualLandscapeAndSpeed() throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "TransportFixture", withExtension: "mp4"))
        let bytes = try Data(contentsOf: fixture)
        let app = launch(theme: "dark",
                         extraArguments: ["-player-hide-controls-v1", "NO", "-player-side-button-action-v1", "episodes"],
                         environment: ["NATIVELITE_UX_TRANSPORT_FIXTURE": bytes.base64EncodedString()])
        tab("Настройки", in: app)
        app.staticTexts["Воспроизведение"].tap()
        let field = app.textFields["HTTPS-видео или magnet"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("https://transport-fixture.invalid/video.mp4")
        app.buttons["Открыть"].tap()

        let rotate = app.buttons["ux-player-rotate"]
        XCTAssertTrue(rotate.waitForExistence(timeout: 12))
        let clock = app.staticTexts["ux-player-clock"]
        let playableFrame = expectation(for: NSPredicate { _, _ in
            guard clock.exists, let time = clock.label.split(separator: " ").first else { return false }
            let seconds = time.split(separator: ":").compactMap { Int($0) }
            return seconds.reduce(0) { $0 * 60 + $1 } >= 2
        }, evaluatedWith: nil)
        playableFrame.expectationDescription = "Local MP4 playing before gesture tests"
        wait(for: [playableFrame], timeout: 20)
        pausePlayer(in: app)
        XCTAssertTrue(app.buttons["ux-player-side-back"].isEnabled)
        XCTAssertTrue(app.buttons["ux-player-side-forward"].isEnabled)
        XCTAssertFalse(app.buttons["ux-player-side-next"].exists)
        checkPlaybackTaps(in: app, orientation: "portrait")
        capture("12-player-portrait")
        let quality = app.buttons["ux-player-quality"]
        XCTAssertTrue(quality.isHittable)
        quality.tap()
        let currentQuality = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "ux-player-quality-"))
            .firstMatch
        XCTAssertTrue(currentQuality.waitForExistence(timeout: 6))
        currentQuality.tap()
        app.buttons["ux-speed-open"].tap()
        let speedReset = app.buttons["ux-speed-reset"]
        XCTAssertTrue(speedReset.waitForExistence(timeout: 6))
        XCTAssertTrue(speedReset.label.contains("1×"))
        app.buttons["ux-speed-close"].tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        if !rotate.isHittable { revealPlayerControls(in: app) }
        rotate.tap()
        let plus = app.buttons["ux-speed-rail-plus"]
        XCTAssertTrue(plus.waitForExistence(timeout: 6))
        checkPlaybackTaps(in: app, orientation: "landscape")
        plus.tap()
        XCTAssertTrue(app.buttons["ux-speed-rail-value"].label.contains("25"))
        capture("13-player-landscape")
        app.buttons["ux-speed-open"].tap()
        let fine = app.buttons["ux-speed-fine-plus"]
        XCTAssertTrue(fine.waitForExistence(timeout: 6))
        fine.tap()
        capture("14-player-fine-speed")
        app.buttons["ux-speed-close"].tap()
        let rail = app.buttons["ux-speed-rail-value"]
        XCTAssertTrue(rail.label.contains("30") || rail.label.contains(",3") || rail.label.contains(".3"))
        rail.tap()
        XCTAssertTrue(rail.label.contains("1×"))
        app.buttons["Параметры плеера"].tap()
        let fill = app.buttons["Заполнить кадр"]
        XCTAssertTrue(fill.waitForExistence(timeout: 6))
        fill.tap()
        capture("28-player-fill")
        app.pinch(withScale: 1.4, velocity: 1)
        capture("29-player-zoom")
        app.buttons["Параметры плеера"].tap()
        let fit = app.buttons["Вписать видео"]
        XCTAssertTrue(fit.waitForExistence(timeout: 6))
        fit.tap()
        app.pinch(withScale: 1.15, velocity: 1)
        app.buttons["Параметры плеера"].tap()
        XCTAssertTrue(fit.waitForExistence(timeout: 6))
        XCTAssertEqual(fit.value as? String, "Заполнен экран")
        app.buttons["Готово"].tap()
        app.pinch(withScale: 0.80, velocity: -1)
        app.buttons["Параметры плеера"].tap()
        XCTAssertTrue(fill.waitForExistence(timeout: 6))
        XCTAssertEqual(fill.value as? String, "Исходный размер")
        app.buttons["Готово"].tap()
        rotate.tap()
        XCUIDevice.shared.orientation = .landscapeRight
        rotate.tap()
        capture("18-player-opposite-landscape")
    }

    private func checkPlaybackTaps(in app: XCUIApplication, orientation: String) {
        let toggle = app.buttons["ux-player-toggle-playback"]
        let controls = app.buttons["ux-player-rotate"]
        XCTAssertEqual(toggle.label, "Воспроизвести")
        XCTAssertEqual(toggle.frame.width, 64, accuracy: 1)
        XCTAssertEqual(toggle.frame.height, 64, accuracy: 1)
        let center = app.coordinate(withNormalizedOffset: CGVector(
            dx: (toggle.frame.midX - app.frame.minX) / app.frame.width,
            dy: (toggle.frame.midY - app.frame.minY) / app.frame.height
        ))

        func expect(_ description: String, _ predicate: @escaping () -> Bool) {
            let assertion = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in predicate() }, object: nil)
            assertion.expectationDescription = "\(orientation): \(description)"
            wait(for: [assertion], timeout: 6)
        }

        center.tap()
        expect("visible center starts playback") { controls.exists && toggle.label == "Пауза" }
        capture("transport-\(orientation)-visible-playing")
        revealPlayerControls(in: app)
        expect("controls hide while playing") { !controls.exists }
        capture("transport-\(orientation)-hidden-playing")
        center.tap()
        expect("hidden center pauses playback and reveals controls") { controls.exists && toggle.label == "Воспроизвести" }
        capture("transport-\(orientation)-visible-paused")
        revealPlayerControls(in: app)
        expect("controls hide while paused") { !controls.exists }
        capture("transport-\(orientation)-hidden-paused")
        center.tap()
        expect("hidden center resumes playback without revealing controls") { !controls.exists && toggle.label == "Пауза" }
        revealPlayerControls(in: app)
        expect("surrounding controls are visible again") { controls.exists }
        center.tap()
        expect("visible center pauses playback") { controls.exists && toggle.label == "Воспроизвести" }
    }

    private func launch(theme: String, largeText: Bool = false, extraArguments: [String] = [],
                        environment: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment = environment
        // Public Blender catalog and real Sintel media, with unrelated catalog
        // providers disabled to keep screenshot tests independent of credentials.
        app.launchArguments = [
            "-lite-appearance-v1", theme,
            "-open-cinema-enabled", "YES",
            "-tmdb-enabled", "NO", "-cinemeta-enabled", "NO",
            "-shikimori-enabled", "NO", "-anilibria-enabled", "NO",
            "-default-addons-seeded-v1", "YES", "-ux-rotation-locked-v1", "YES",
            "-cdnvideohub-enabled", "NO", "-collaps-enabled", "NO",
            "-hdrezka-enabled", "NO", "-filmix-enabled", "NO", "-anixart-kodik-enabled", "NO",
            "-jacred-enabled", "NO"
        ]
        if largeText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"]
        }
        app.launchArguments += extraArguments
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
