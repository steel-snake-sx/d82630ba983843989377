import Foundation
import XCTest
@testable import NativeLite

final class XrayLifecycleTests: XCTestCase {
    @MainActor
    func testImportAndRefreshKeepSavedSubscriptionAndExactNodeIdentity() async throws {
        let store = try Store()
        defer { store.cleanup() }
        let service = store.makeService()
        let session = Self.subscriptionSession()
        defer { session.invalidateAndCancel() }

        await service.importInput("https://subscription.example.test/nodes", session: session)
        XCTAssertNil(service.lastError)
        XCTAssertEqual(service.subscriptionURL, "https://subscription.example.test/nodes")
        XCTAssertEqual(service.nodes.count, 2)
        let choice = try XCTUnwrap(service.nodes.last)
        service.enabled = false
        service.selectedNodeID = choice.id
        await service.refreshSubscription(session: session)
        XCTAssertEqual(service.selectedNode?.id, choice.id)
        XCTAssertEqual(service.selectedNode?.rawLink, choice.rawLink)
        XCTAssertFalse(service.enabled)

        await service.importInput("https://subscription.example.test/error", session: session)
        XCTAssertNotNil(service.lastError)
        XCTAssertEqual(service.subscriptionURL, "https://subscription.example.test/nodes")
        let reopened = store.makeService()
        XCTAssertEqual(reopened.selectedNode?.id, choice.id)
        XCTAssertEqual(reopened.nodes, service.nodes)
        XCTAssertEqual(reopened.subscriptionURL, service.subscriptionURL)
    }

    @MainActor
    func testPastedBase64ReplacesOldSubscriptionAndKeychainFailureRollsBack() async throws {
        let store = try Store()
        defer { store.cleanup() }
        let service = store.makeService()
        let session = Self.subscriptionSession()
        defer { session.invalidateAndCancel() }
        await service.importInput("https://subscription.example.test/nodes", session: session)
        let saved = service.nodes
        XCTAssertFalse(saved.isEmpty)

        let base64 = Data(Self.secondLink.utf8).base64EncodedString()
        let wrapped = "\(base64.prefix(13))\n\(base64.dropFirst(13))"
        store.rejectSubscriptionWrites = true
        await service.importInput(wrapped, session: session)
        XCTAssertNotNil(service.lastError)
        XCTAssertEqual(service.nodes, saved)
        XCTAssertEqual(store.makeService().nodes, saved)
        XCTAssertEqual(service.subscriptionURL, "https://subscription.example.test/nodes")

        store.rejectSubscriptionWrites = false
        await service.importInput(wrapped, session: session)
        XCTAssertNil(service.lastError)
        XCTAssertEqual(service.nodes.map(\.rawLink), [Self.secondLink])
        XCTAssertEqual(store.makeService().subscriptionURL, "")
    }

    @MainActor
    func testDisableWhileXrayStartsStopsTheStaleCoreBeforePublishing() async throws {
        let store = try Store()
        defer { store.cleanup() }
        let core = RoutedNetworkCore()
        let runtime = RuntimeGate()
        let service = store.makeService(routingCore: core, start: { link, rules, preferIPv4 in
            await runtime.start(link: link, rules: rules, preferIPv4: preferIPv4)
        }, stop: {
            await runtime.stop()
        })
        let importing = Task { await service.importInput(Self.firstLink, session: .shared) }
        let first = await runtime.started(0)
        XCTAssertEqual(first.link, Self.firstLink)
        service.enabled = false
        XCTAssertNil(core.currentProxySession())
        await runtime.finish(0, http: 18080)
        await importing.value

        XCTAssertFalse(service.isRunning)
        XCTAssertFalse(service.isBusy)
        XCTAssertNil(service.activeHTTPPort)
        XCTAssertNil(core.currentProxySession())
        let events = await runtime.events
        XCTAssertEqual(events, ["stop", "start", "stop"])
        XCTAssertEqual(store.makeService().nodes.map(\.rawLink), [Self.firstLink])
    }

    @MainActor
    func testSettingsAndNodeChangesDuringStartApplyLatestConfiguration() async throws {
        let store = try Store()
        defer { store.cleanup() }
        let core = RoutedNetworkCore()
        let runtime = RuntimeGate()
        let service = store.makeService(routingCore: core, start: { link, rules, preferIPv4 in
            await runtime.start(link: link, rules: rules, preferIPv4: preferIPv4)
        }, stop: {
            await runtime.stop()
        })
        let importing = Task {
            await service.importInput("\(Self.firstLink)\n\(Self.secondLink)", session: .shared)
        }
        let first = await runtime.started(0)
        XCTAssertTrue(first.preferIPv4)
        store.setPreferIPv4(false)
        service.selectedNodeID = service.nodes.last?.id
        core.updateManualRouting(ManualRoutingSettings(serviceOverrides: ["kodik": .proxy]))
        service.applyManualRoutingUpdate()
        await runtime.finish(0, http: 18080)
        let newest = await runtime.started(1)
        XCTAssertEqual(newest.link, Self.secondLink)
        XCTAssertEqual(newest.rules.first { $0.domain == "kodikplayer.com" }?.route, .proxy)
        XCTAssertFalse(newest.preferIPv4)
        XCTAssertNil(core.currentProxySession())
        await runtime.finish(1, http: 18082)
        await importing.value
        XCTAssertTrue(service.isRunning)
        XCTAssertEqual(service.activeHTTPPort, 18082)
        let events = await runtime.events
        XCTAssertEqual(events, ["stop", "start", "stop", "start"])
    }

    func testIPv4PreferenceOnlyChangesTheDirectXrayOutbound() throws {
        func outbounds(preferIPv4: Bool) throws -> [[String: Any]] {
            let config = try XrayCoreService.buildRuntimeConfig(
                for: #"{"outbounds":[{"protocol":"freedom","settings":{"domainStrategy":"UseIPv6"}}]}"#,
                httpPort: 18080,
                socksPort: 18081,
                preferIPv4: preferIPv4
            )
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(config.utf8)) as? [String: Any])
            return try XCTUnwrap(json["outbounds"] as? [[String: Any]])
        }
        func strategy(_ outbounds: [[String: Any]], tag: String) -> String? {
            let settings = outbounds.first { $0["tag"] as? String == tag }?["settings"] as? [String: Any]
            return settings?["domainStrategy"] as? String
        }

        let enabled = try outbounds(preferIPv4: true)
        let disabled = try outbounds(preferIPv4: false)
        XCTAssertEqual(strategy(enabled, tag: "direct"), "UseIPv4")
        XCTAssertEqual(strategy(disabled, tag: "direct"), "AsIs")
        XCTAssertEqual(strategy(enabled, tag: "proxy"), "UseIPv6")
        XCTAssertEqual(strategy(disabled, tag: "proxy"), "UseIPv6")
    }

    @MainActor
    func testCancellingInFlightRefreshPreservesSavedConfiguration() async throws {
        let store = try Store()
        defer { store.cleanup() }
        let service = store.makeService()
        let session = Self.subscriptionSession()
        defer { session.invalidateAndCancel() }
        await service.importInput("https://subscription.example.test/nodes", session: session)
        let saved = service.nodes
        XCTAssertFalse(saved.isEmpty)

        let paused = expectation(description: "refresh reached its URLSession transport")
        let observer = NotificationCenter.default.addObserver(
            forName: PausedSubscriptionProtocol.started, object: nil, queue: nil
        ) { _ in paused.fulfill() }
        defer { NotificationCenter.default.removeObserver(observer) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PausedSubscriptionProtocol.self]
        let blockedSession = URLSession(configuration: config)
        defer { blockedSession.invalidateAndCancel() }
        let refresh = Task { await service.refreshSubscription(session: blockedSession) }
        await fulfillment(of: [paused], timeout: 3)
        refresh.cancel()
        await refresh.value

        XCTAssertNil(service.lastError)
        XCTAssertFalse(service.isBusy)
        XCTAssertEqual(service.nodes, saved)
        XCTAssertEqual(store.makeService().subscriptionURL, "https://subscription.example.test/nodes")
        XCTAssertEqual(store.makeService().nodes, saved)
    }

    @MainActor
    func testClearingDoesNotRestoreAStaleLegacyNodeBackup() async throws {
        let store = try Store()
        defer { store.cleanup() }
        let service = store.makeService()
        let session = Self.subscriptionSession()
        defer { session.invalidateAndCancel() }
        await service.importInput("https://subscription.example.test/nodes", session: session)
        XCTAssertFalse(service.nodes.isEmpty)

        store.rejectLegacyNodeWrites = true
        service.clearAllConfigurations()
        XCTAssertNil(service.lastError)
        let reopened = store.makeService()
        XCTAssertTrue(reopened.nodes.isEmpty)
        XCTAssertNil(reopened.selectedNodeID)
        XCTAssertEqual(reopened.subscriptionURL, "")
        XCTAssertFalse(reopened.enabled)
    }

    private static let firstLink = "vless://00000000-0000-4000-8000-000000000001@first.example.test:443#Same"
    private static let secondLink = "vless://00000000-0000-4000-8000-000000000002@second.example.test:443#Same"

    private static func subscriptionSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SubscriptionProtocol.self]
        return URLSession(configuration: configuration)
    }

    private final class SubscriptionProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let ok = url.path == "/nodes"
            let body = ok ? "\(firstLink)\n\(secondLink)" : ""
            let response = HTTPURLResponse(url: url, statusCode: ok ? 200 : 500, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private final class PausedSubscriptionProtocol: URLProtocol {
        static let started = Notification.Name("XrayLifecycleTests.started")

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            NotificationCenter.default.post(name: Self.started, object: self)
        }

        override func stopLoading() {}
    }

    @MainActor
    private final class Store {
        private let suite = "XrayLifecycleTests.\(UUID())"
        private let defaults: UserDefaults
        private let directory: URL
        private var secrets: [String: [String]] = [:]
        var rejectSubscriptionWrites = false
        var rejectLegacyNodeWrites = false

        init() throws {
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }

        func makeService(
            routingCore: RoutedNetworkCore = RoutedNetworkCore(),
            start: @escaping @Sendable (String, XrayCoreService.DomainRules, Bool) async -> Result<XrayCoreService.RuntimePorts, Error>
                = { _, _, _ in .success((18080, 18081)) },
            stop: @escaping @Sendable () async -> Void = {}
        ) -> XrayCoreService {
            XrayCoreService(defaults: defaults, nodesFileURL: directory.appendingPathComponent("nodes.json"),
                            routingCore: routingCore, loadSecret: { self.secrets[$0] ?? [] }, saveSecret: { values, key in
                                if self.rejectSubscriptionWrites && key == "xray-subscription-v1" { return false }
                                if self.rejectLegacyNodeWrites && key == "xray-nodes-v1" { return false }
                                self.secrets[key] = values
                                return true
                            }, startRuntime: start, stopRuntime: stop)
        }

        func setPreferIPv4(_ enabled: Bool) {
            var settings = NetworkSettings.load(from: defaults)
            settings.preferIPv4 = enabled
            settings.save(to: defaults)
        }

        func cleanup() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }
}

private actor RuntimeGate {
    struct Start: Sendable {
        let link: String
        let rules: XrayCoreService.DomainRules
        let preferIPv4: Bool
    }

    private(set) var events: [String] = []
    private var starts: [Start] = []
    private var waiting: [Int: CheckedContinuation<Start, Never>] = [:]
    private var pending: [Int: CheckedContinuation<UInt16, Never>] = [:]

    func start(link: String, rules: XrayCoreService.DomainRules, preferIPv4: Bool) async -> Result<XrayCoreService.RuntimePorts, Error> {
        let index = starts.count
        let start = Start(link: link, rules: rules, preferIPv4: preferIPv4)
        starts.append(start)
        events.append("start")
        let http = await withCheckedContinuation { continuation in
            pending[index] = continuation
            waiting.removeValue(forKey: index)?.resume(returning: start)
        }
        return .success((http, http + 1))
    }

    func started(_ index: Int) async -> Start {
        if starts.indices.contains(index) { return starts[index] }
        return await withCheckedContinuation { waiting[index] = $0 }
    }

    func finish(_ index: Int, http: UInt16) {
        pending.removeValue(forKey: index)?.resume(returning: http)
    }

    func stop() {
        events.append("stop")
    }
}
