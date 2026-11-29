import Foundation
import XCTest
@testable import NativeLite

final class NetworkRoutingRegressionTests: XCTestCase {
    func testLANAddressesStayDirectWhileNumericHostnameLabelsDoNot() throws {
        let core = RoutedNetworkCore()
        core.configureXrayRouting(httpPort: 18080, routingMode: .proxyAllExceptDirect)
        for host in ["127.0.0.2", "172.31.1.2", "[::1]", "[fd00::1]", "[fe80::1]", "printer.local."] {
            let url = try XCTUnwrap(URL(string: "http://\(host)/"))
            XCTAssertTrue(core.routePlan(for: url).primary === RoutedNetworkCore.directSession, host)
        }
        let publicURL = try XCTUnwrap(URL(string: "https://10.example.test/"))
        XCTAssertTrue(core.shouldProxyPlayback(url: publicURL))
    }

    func testSmartFallbackLearnsOnlyInTheCurrentRoutingRevision() async throws {
        let core = RoutedNetworkCore()
        core.configureXrayRouting(httpPort: 18080, routingMode: .smart)
        let proxy = try XCTUnwrap(core.currentProxySession())
        let url = try XCTUnwrap(URL(string: "https://origin.example.test/"))

        let value = try await core.fetchRouted(for: url, sourceHint: nil) { session in
            if session === RoutedNetworkCore.directSession { throw URLError(.cannotConnectToHost) }
            XCTAssertTrue(session === proxy)
            return 200
        }
        XCTAssertEqual(value, 200)
        XCTAssertTrue(core.shouldProxyPlayback(url: url))

        core.configureXrayRouting(httpPort: 18080, routingMode: .proxyBlockedAndCatalogs)
        XCTAssertTrue(core.currentProxySession() === proxy, "Changing the policy must not invalidate the live proxy session")
        XCTAssertFalse(core.shouldProxyPlayback(url: url))
        core.configureXrayRouting(httpPort: 18080, routingMode: .smart)

        _ = try await core.fetchRouted(for: url, sourceHint: nil) { session in
            if session === RoutedNetworkCore.directSession { throw URLError(.cannotConnectToHost) }
            core.resetLearnedProxyHosts()
            return 200
        }
        XCTAssertFalse(core.shouldProxyPlayback(url: url), "Old traffic must not repopulate cleared route memory")
    }

    func testSettingsChangeAndCancellationSuppressObsoleteFallback() async throws {
        let core = RoutedNetworkCore()
        core.configureXrayRouting(httpPort: 18080, routingMode: .smart)
        let url = try XCTUnwrap(URL(string: "https://origin.example.test/"))
        do {
            _ = try await core.fetchRouted(for: url, sourceHint: nil) { session -> Int in
                XCTAssertTrue(session === RoutedNetworkCore.directSession)
                core.configureXrayRouting(httpPort: 18080, routingMode: .proxyBlockedAndCatalogs)
                throw URLError(.cannotConnectToHost)
            }
            XCTFail("The direct error should propagate after the routing policy changed")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cannotConnectToHost)
        }

        core.configureXrayRouting(httpPort: 18080, routingMode: .smart)
        let cancelled = Task {
            try await core.fetchRouted(for: url, sourceHint: nil) { session -> Int in
                XCTAssertTrue(session === RoutedNetworkCore.directSession)
                withUnsafeCurrentTask { $0?.cancel() }
                throw URLError(.cannotConnectToHost)
            }
        }
        do {
            _ = try await cancelled.value
            XCTFail("A cancelled request must not try Xray")
        } catch is CancellationError {}
    }

    @MainActor
    func testModeChangeAndResetIgnoreObsoleteDoHProbeResults() async throws {
        let suite = "NetworkRoutingRegressionTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        NetworkSettings(dnsMode: .system).save(to: defaults)
        let probes = DoHProbeGate()
        let manager = NetworkManager(defaults: defaults, routingCore: RoutedNetworkCore(), configureResolver: { _ in }) {
            await probes.select(hosts: $0, excluded: $1)
        }

        manager.settings.dnsMode = .automatic
        let original = try XCTUnwrap(manager.beginAutoDoH(reason: "joined"))
        _ = await probes.request(0)
        manager.settings.dnsMode = .system
        XCTAssertEqual(manager.activeDoHStatus, "Системный DNS")
        manager.settings.dnsMode = .automatic
        let reenabled = try XCTUnwrap(manager.beginAutoDoH(reason: "joined"))
        _ = await probes.request(1)
        manager.resetRouteMemory()
        let reset = try XCTUnwrap(manager.beginAutoDoH(reason: "joined"))
        _ = await probes.request(2)

        await probes.finish(0, with: .googleDoH)
        await probes.finish(1, with: .cloudflareDoH)
        let originalSelection = await original.value
        let reenabledSelection = await reenabled.value
        XCTAssertNil(originalSelection)
        XCTAssertNil(reenabledSelection)
        XCTAssertNil(manager.settings.cachedDoHProvider)
        await probes.finish(2, with: .adGuardDoH)
        let resetSelection = await reset.value
        XCTAssertEqual(resetSelection, .adGuardDoH)
        XCTAssertEqual(NetworkSettings.load(from: defaults).cachedDoHProvider, .adGuardDoH)
    }

    @MainActor
    func testDNSFailureProbesTheActualHostAndExcludesDefaultProvider() async throws {
        let suite = "NetworkRoutingRegressionTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let probes = DoHProbeGate()
        let manager = NetworkManager(defaults: defaults, routingCore: RoutedNetworkCore(), configureResolver: { _ in }) {
            await probes.select(hosts: $0, excluded: $1)
        }
        let initial = try XCTUnwrap(manager.beginAutoDoH(reason: "startup"))
        _ = await probes.request(0)
        let failover = try XCTUnwrap(manager.beginAutoDoH(reason: "dns-error", failingHost: "affected.example.test"))
        let request = await probes.request(1)
        XCTAssertTrue(request.hosts.contains("affected.example.test"))
        XCTAssertEqual(request.excluded, [.cloudflareDoH])
        await probes.finish(0, with: .cloudflareDoH)
        await probes.finish(1, with: .googleDoH)
        _ = await initial.value
        let selected = await failover.value
        XCTAssertEqual(selected, .googleDoH)
        XCTAssertEqual(manager.settings.cachedDoHProvider, .googleDoH)
    }

    func testKodikAPIFallsBackToXrayWhileKodikVideoCDNsStayDirect() async throws {
        let core = RoutedNetworkCore()
        core.configureXrayRouting(httpPort: 18080, routingMode: .smart)
        let proxy = try XCTUnwrap(core.currentProxySession())

        let apiURL = try XCTUnwrap(URL(string: "https://kodik-api.com/search?shikimori_id=36474"))
        XCTAssertEqual(RoutedNetworkCore.classifyRoute(for: apiURL, sourceHint: "Kodik / API"), .directWithProxyFallback)
        let apiPlan = core.routePlan(for: apiURL, sourceHint: "Kodik / API")
        XCTAssertTrue(apiPlan.primary === RoutedNetworkCore.directSession)
        XCTAssertTrue(apiPlan.fallback === proxy)

        let proxiedResult = try await core.fetchRouted(for: apiURL, sourceHint: "Kodik / API") { session in
            if session === RoutedNetworkCore.directSession { throw URLError(.timedOut) }
            XCTAssertTrue(session === proxy)
            return "ok"
        }
        XCTAssertEqual(proxiedResult, "ok")

        for cdn in ["https://kodikplayer.com/video/123", "https://solodcdn.com/hls/master.m3u8"] {
            let url = try XCTUnwrap(URL(string: cdn))
            XCTAssertEqual(RoutedNetworkCore.classifyRoute(for: url, sourceHint: "Kodik"), .alwaysDirect)
            let plan = core.routePlan(for: url, sourceHint: "Kodik")
            XCTAssertTrue(plan.primary === RoutedNetworkCore.directSession)
            XCTAssertNil(plan.fallback)
        }
    }
}

private actor DoHProbeGate {
    struct Request: Sendable {
        let hosts: [String]
        let excluded: Set<NetworkDNSMode>
    }

    private var requests: [Request] = []
    private var waiting: [Int: CheckedContinuation<Request, Never>] = [:]
    private var pending: [Int: CheckedContinuation<NetworkDNSMode?, Never>] = [:]

    func select(hosts: [String], excluded: Set<NetworkDNSMode>) async -> NetworkDNSMode? {
        let index = requests.count
        let request = Request(hosts: hosts, excluded: excluded)
        requests.append(request)
        return await withCheckedContinuation { continuation in
            pending[index] = continuation
            waiting.removeValue(forKey: index)?.resume(returning: request)
        }
    }

    func request(_ index: Int) async -> Request {
        if requests.indices.contains(index) { return requests[index] }
        return await withCheckedContinuation { waiting[index] = $0 }
    }

    func finish(_ index: Int, with provider: NetworkDNSMode) {
        pending.removeValue(forKey: index)?.resume(returning: provider)
    }
}
