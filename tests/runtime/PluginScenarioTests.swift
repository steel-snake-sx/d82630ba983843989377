import Combine
import WebKit
import XCTest
@testable import iLampa

/// Synthetic plugins, actual installer/approved bytes, ByLampa APIs and WKWebView.
/// A programmed DOM event verifies the handler's result, not a real iPhone tap.
@MainActor
final class PluginScenarioTests: XCTestCase {
    private var host: LampaHeadlessHost { .shared }
    private var manager: PluginManager { .shared }

    func testCatalogOpensSelectedSectionRendersResultsAndReturns() async throws {
        try await withFixture("catalog", script: """
        Lampa.Component.add('ilampa_lab_catalog', function (params) {
            var screen = $('<section class="ilampa-lab-catalog"></section>');
            this.create = function () {
                if (params.section === 'documentary') {
                    screen.append('<h2>Documentaries</h2><ul><li>Ocean</li><li>Forests</li></ul>');
                } else {
                    $('<button class="selector">Documentaries</button>').on('hover:enter', function () {
                        Lampa.Activity.push({component:'ilampa_lab_catalog', section:'documentary', title:'Documentaries'});
                    }).appendTo(screen);
                }
            };
            this.render = function () { return screen; };
            this.start = this.destroy = function () {};
        });
        """) { web, _ in
            try await step("catalog", "open plugin catalog and render menu", in: web, """
            Lampa.Activity.push({component:'ilampa_lab_catalog', title:'Catalog'});
            return $('.activity--active .ilampa-lab-catalog button').text() === 'Documentaries';
            """)
            try await step("catalog", "activate section and verify exact cards", in: web, """
            $('.activity--active .ilampa-lab-catalog button').trigger('hover:enter');
            var rows = $('.activity--active .ilampa-lab-catalog li').toArray().map(function(r) { return r.textContent; });
            return Lampa.Activity.active().section === 'documentary' && rows.join(',') === 'Ocean,Forests';
            """)
            try await step("catalog", "back restores previous catalog screen", in: web, """
            Lampa.Activity.backward();
            return Lampa.Activity.active().component === 'ilampa_lab_catalog' &&
                   !Lampa.Activity.active().section && $('.activity--active .ilampa-lab-catalog button').length === 1;
            """)
        }
    }

    func testMockAccountSessionPersistsAcrossReloadAndLogoutClearsIt() async throws {
        let key = "ilampa_fixture_session_\(UUID().uuidString)"
        try await withFixture("account", script: """
        var key = '\(key)';
        Lampa.Component.add('ilampa_lab_account', function () {
            var screen = $('<section class="ilampa-lab-account"><p></p></section>');
            function renderState() { screen.find('p').text(Lampa.Storage.value(key) === 'true' ? 'Signed in' : 'Signed out'); }
            this.create = function () {
                $('<button class="ilampa-sign-in">Simulate sign in</button>').on('hover:enter', function () {
                    Lampa.Storage.set(key, true); renderState();
                }).appendTo(screen);
                $('<button class="ilampa-sign-out">Simulate sign out</button>').on('hover:enter', function () {
                    Lampa.Storage.set(key, false); renderState();
                }).appendTo(screen);
                renderState();
            };
            this.render = function () { return screen; };
            this.start = this.destroy = function () {};
        });
        """) { web, owner in
            let open = "Lampa.Activity.push({component:'ilampa_lab_account', title:'Local account fixture'});"
            try await step("account", "signed out before mock action", in: web, """
            \(open)
            return $('.activity--active .ilampa-lab-account p').text() === 'Signed out';
            """)
            try await step("account", "mock sign in updates storage and screen", in: web, """
            $('.activity--active .ilampa-sign-in').trigger('hover:enter');
            return Lampa.Storage.get('\(key)', false) === true &&
                   $('.activity--active .ilampa-lab-account p').text() === 'Signed in';
            """)
            let previousGeneration = host.currentGeneration
            host.bootstrap()
            let reloaded = try await readyWeb(owner: owner)
            XCTAssertGreaterThan(host.currentGeneration, previousGeneration)
            try await step("account", "fresh WebKit document restores local mock session", in: reloaded, """
            \(open)
            return $('.activity--active .ilampa-lab-account p').text() === 'Signed in';
            """)
            try await step("account", "mock logout clears the session marker and updates screen", in: reloaded, """
            $('.activity--active .ilampa-sign-out').trigger('hover:enter');
            var signedOut = Lampa.Storage.value('\(key)') === 'false' &&
                $('.activity--active .ilampa-lab-account p').text() === 'Signed out';
            localStorage.removeItem('\(key)');
            return signedOut;
            """)
        }
    }

    func testThemeControlChangesActualComputedStyleAndRestoresDefault() async throws {
        try await withFixture("theme", script: """
        Lampa.Component.add('ilampa_lab_theme', function () {
            var screen = $('<section class="ilampa-lab-theme"><p style="color:rgb(32, 32, 32)">Theme sample</p></section>');
            this.create = function () {
                var style = $('<style>.ilampa-lab-theme.accent p {color:rgb(0, 120, 220) !important}</style>');
                screen.append(style);
                $('<button class="selector">Toggle accent</button>').on('hover:enter', function () {
                    screen.toggleClass('accent');
                }).appendTo(screen);
            };
            this.render = function () { return screen; };
            this.start = this.destroy = function () {};
        });
        """) { web, _ in
            try await step("theme", "read default computed color in WebKit", in: web, """
            Lampa.Activity.push({component:'ilampa_lab_theme', title:'Theme fixture'});
            return getComputedStyle(document.querySelector('.activity--active .ilampa-lab-theme p')).color === 'rgb(32, 32, 32)';
            """)
            try await step("theme", "toggle applies CSS, second toggle restores default", in: web, """
            var node = document.querySelector('.activity--active .ilampa-lab-theme p');
            var control = $('.activity--active .ilampa-lab-theme button');
            control.trigger('hover:enter');
            var applied = getComputedStyle(node).color === 'rgb(0, 120, 220)';
            control.trigger('hover:enter');
            return applied && getComputedStyle(node).color === 'rgb(32, 32, 32)';
            """)
        }
    }

    private func withFixture(_ scenario: String, script: String,
                             exercise: (WKWebView, String) async throws -> Void) async throws {
        let owner = "https://fixture.invalid/plugin-scenario-\(scenario)-\(UUID().uuidString).js"
        defer {
            if let record = manager.installedPlugins.first(where: { $0.urlString == owner }) {
                manager.remove(plugin: record)
            }
        }
        manager.installPreparedScript("(function(){\n\(script)\n})();", url: owner, name: "Simulator scenario: \(scenario)")
        let record = try XCTUnwrap(manager.installedPlugins.first { $0.urlString == owner })
        let hash = try XCTUnwrap(manager.cachedScriptSHA256(for: owner))
        let approved = manager.approveCachedScript(pluginID: record.id, expectedSHA256: hash)
        print("[PluginScenario] \(scenario) fixture-approved=\(approved) sha256=\(hash)")
        _ = try XCTUnwrap(approved ? record : nil)
        let web = try await readyWeb(owner: owner)
        print("[PluginScenario] \(scenario) webkit-ready generation=\(host.currentGeneration)")
        try await exercise(web, owner)
    }

    private func readyWeb(owner: String) async throws -> WKWebView {
        let ready = expectation(description: "Real WebKit runtime restored the approved fixture")
        let sub = Publishers.CombineLatest(host.$isAppReady, host.$runningPlugins)
            .filter { $0.0 && $0.1.contains(owner) }.prefix(1).sink { _ in ready.fulfill() }
        defer { sub.cancel() }
        await fulfillment(of: [ready], timeout: 75)
        return try XCTUnwrap(host.webView)
    }

    private func step(_ scenario: String, _ title: String, in web: WKWebView, _ js: String) async throws {
        print("[PluginScenario] \(scenario) START \(title)")
        let started = Date()
        do {
            let result = try await web.evaluateJavaScript("(function(){\(js)})()") as? Bool
            let elapsed = Int(Date().timeIntervalSince(started) * 1000)
            print("[PluginScenario] \(scenario) \(result == true ? "PASS" : "FAIL") \(title) elapsed-ms=\(elapsed)")
            _ = try XCTUnwrap(result == true ? result : nil, title)
        } catch {
            // Log the stable step name here; XCTest retains the detailed failure and stack.
            print("[PluginScenario] \(scenario) ERROR \(title)")
            throw error
        }
    }
}
