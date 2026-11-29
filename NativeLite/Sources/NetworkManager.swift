import Foundation
import Network
import SwiftUI

enum NetworkDNSMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case automatic = "auto"
    case cloudflareDoH = "cloudflare"
    case googleDoH = "google"
    case adGuardDoH = "adguard"
    case system = "system"

    static let dohProviders: [NetworkDNSMode] = [.cloudflareDoH, .googleDoH, .adGuardDoH]

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: return "Автоматически (рекомендуется)"
        case .cloudflareDoH: return "Cloudflare DoH (1.1.1.1)"
        case .googleDoH: return "Google DoH (dns.google)"
        case .adGuardDoH: return "AdGuard DoH"
        case .system: return "Системный DNS"
        }
    }

    var dohEndpoint: String? {
        switch self {
        case .automatic, .system: return nil
        case .cloudflareDoH: return "https://cloudflare-dns.com/dns-query"
        case .googleDoH: return "https://dns.google/dns-query"
        case .adGuardDoH: return "https://dns.adguard-dns.com/dns-query"
        }
    }

    var dohJSONEndpoint: String? {
        switch self {
        case .automatic, .system: return nil
        case .cloudflareDoH: return "https://cloudflare-dns.com/dns-query"
        case .googleDoH: return "https://dns.google/resolve"
        case .adGuardDoH: return "https://dns.adguard-dns.com/resolve"
        }
    }
}

enum NetworkFailureKind: Equatable, Sendable {
    case ok
    case dnsBlocked
    case tlsTimeout
    case connectionReset
    case antiBotOrGeo
    case timeout
    case httpError(Int)
    case other(String)

    var shortLabel: String {
        switch self {
        case .ok: return "OK"
        case .dnsBlocked: return "DNS-блокировка / 127.0.0.1"
        case .tlsTimeout: return "TLS таймаут (DPI/Cloudflare)"
        case .connectionReset: return "Сбой соединения (TCP/TLS)"
        case .antiBotOrGeo: return "Антибот / гео-ограничение"
        case .timeout: return "Таймаут сети"
        case .httpError(let code): return "HTTP \(code)"
        case .other(let msg): return msg
        }
    }

    static func classify(_ error: Error) -> NetworkFailureKind {
        if case MediaLocationError.http(let code) = error {
            if code == 403 || code == 451 { return .antiBotOrGeo }
            return .httpError(code)
        }
        if case HDRezkaSource.AuthError.antiBotChallenge = error {
            return .antiBotOrGeo
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                return .dnsBlocked
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted,
                 NSURLErrorServerCertificateHasBadDate, NSURLErrorClientCertificateRejected:
                return .tlsTimeout
            case NSURLErrorNetworkConnectionLost, NSURLErrorCannotConnectToHost:
                return .connectionReset
            case NSURLErrorTimedOut:
                return .tlsTimeout
            default:
                break
            }
        }
        return .other(error.localizedDescription)
    }
}

enum NetworkRouteDecision: Equatable, Sendable {
    case alwaysDirect
    case proxyWhenAvailable
    case directWithProxyFallback
}

enum DomainRouteOverride: String, CaseIterable, Codable, Identifiable, Sendable {
    case auto = "auto"
    case direct = "direct"
    case proxy = "proxy"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "Авто"
        case .direct: return "Напрямую"
        case .proxy: return "Через Xray"
        }
    }
}

struct ManualServiceRoute: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let suffixes: [String]

    static let builtIn: [ManualServiceRoute] = [
        .init(id: "tmdb-api", title: "TMDB (Каталог и описания)", subtitle: "api.themoviedb.org", suffixes: ["api.themoviedb.org", "themoviedb.org", "tmdb.org"]),
        .init(id: "tmdb-images", title: "TMDB Постеры и фоны", subtitle: "image.tmdb.org", suffixes: ["image.tmdb.org"]),
        .init(id: "cinemeta", title: "Cinemeta и Metahub", subtitle: "v3-cinemeta.strem.io, images.metahub.space", suffixes: ["v3-cinemeta.strem.io", "images.metahub.space", "strem.io", "stremio.com"]),
        .init(id: "kodik", title: "Kodik и видеопотоки", subtitle: "kodikplayer.com, solodcdn.com, aniqit.com", suffixes: ["kodikplayer.com", "aniqit.com", "kodik.info", "kodik.cc", "kodik.biz", "kodik.online", "solodcdn.com"]),
        .init(id: "kodik-api", title: "Kodik API (поиск по токену)", subtitle: "kodik-api.com", suffixes: ["kodik-api.com"]),
        .init(id: "anixsekai", title: "Anixart (RU-зеркала Anixsekai)", subtitle: "api-s.anixsekai.com", suffixes: ["anixsekai.com"]),
        .init(id: "anixart", title: "Anixart (.tv)", subtitle: "api.anixart.tv", suffixes: ["api.anixart.tv"]),
        .init(id: "cdnvideohub", title: "CDN VideoHub", subtitle: "plapi.cdnvideohub.com", suffixes: ["cdnvideohub.com"]),
        .init(id: "hdrezka-primary", title: "HDRezka (hdrzk.org)", subtitle: "hdrzk.org", suffixes: ["hdrzk.org"]),
        .init(id: "hdrezka-mirrors", title: "HDRezka (резервные зеркала)", subtitle: "rezka.ag, hdrezka.ag, hdrezka.me", suffixes: ["rezka.ag", "hdrezka.ag", "hdrezka.me", "hdrezka.co", "hdrezka.cm", "rezka.fi", "hdrezka-home.tv"]),
        .init(id: "anilibria-api", title: "AniLibria API", subtitle: "anilibria.top, aniliberty.top", suffixes: ["anilibria.top", "aniliberty.top"]),
        .init(id: "anilibria-cdn", title: "AniLibria CDN стримы", subtitle: "cache*.libria.fun", suffixes: ["libria.fun"]),
        .init(id: "shikimori", title: "Shikimori", subtitle: "shikimori.io", suffixes: ["shikimori.io"]),
        .init(id: "torrentio", title: "Torrentio (Stremio)", subtitle: "torrentio.strem.fun", suffixes: ["torrentio.strem.fun"]),
        .init(id: "comet", title: "Comet (Stremio)", subtitle: "comet.feels.legal", suffixes: ["comet.feels.legal"]),
        .init(id: "opensubtitles", title: "OpenSubtitles (Stremio)", subtitle: "opensubtitles.strem.homes", suffixes: ["opensubtitles.strem.homes"]),
        .init(id: "jacred", title: "JacRed (Торренты)", subtitle: "jr.maxvol.pro, jac.red", suffixes: ["jr.maxvol.pro", "jac.red"]),
        .init(id: "filmix", title: "Filmix", subtitle: "filmixapp.cyou", suffixes: ["filmixapp.cyou"])
    ]

    func matches(host: String) -> Bool {
        suffixes.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}

struct CustomDomainRule: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var domain: String
    var route: DomainRouteOverride

    static func normalizedDomain(from raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty else { return nil }
        if text.contains("://"), let host = URL(string: text)?.host {
            text = host.lowercased()
        }
        if let slash = text.firstIndex(of: "/") {
            text = String(text[..<slash])
        }
        if let colon = text.firstIndex(of: ":") {
            text = String(text[..<colon])
        }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        guard !text.isEmpty, text.contains("."), !text.contains(" ") else { return nil }
        return text
    }
}

struct ManualRoutingSettings: Codable, Equatable, Sendable {
    static let storageKey = "manual-routing-v1"
    var serviceOverrides: [String: DomainRouteOverride] = [:]
    var customRules: [CustomDomainRule] = []

    var activeRuleCount: Int {
        serviceOverrides.values.filter { $0 != .auto }.count + customRules.filter { $0.route != .auto }.count
    }

    var orderedDomainRules: [(domain: String, route: DomainRouteOverride)] {
        let custom = customRules.filter { $0.route != .auto }.map { ($0.domain, $0.route) }
        let services = ManualServiceRoute.builtIn.flatMap { service in
            service.suffixes.map { ($0, serviceOverrides[service.id] ?? .auto) }
        }.sorted { $0.0.count > $1.0.count }
        return custom + services
    }

    static func load(from defaults: UserDefaults = .standard) -> ManualRoutingSettings {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(ManualRoutingSettings.self, from: data) else {
            return ManualRoutingSettings()
        }
        return decoded
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}

struct NetworkSettings: Codable, Equatable, Sendable {
    static let storageKey = "network-settings-v1"
    var dnsMode: NetworkDNSMode = .automatic
    var preferIPv4: Bool = true
    var sourcePreferredHosts: [String: String] = [:]
    var cachedDoHProvider: NetworkDNSMode? = nil

    var activeDoHProvider: NetworkDNSMode? {
        if dnsMode == .automatic {
            if let cachedDoHProvider, cachedDoHProvider.dohEndpoint != nil { return cachedDoHProvider }
            return .cloudflareDoH
        }
        return dnsMode.dohEndpoint == nil ? nil : dnsMode
    }

    static func load(from defaults: UserDefaults = .standard) -> NetworkSettings {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(NetworkSettings.self, from: data) else {
            return NetworkSettings()
        }
        return decoded
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}

struct SourceDiagnosticProbe: Identifiable, Sendable {
    let id = UUID()
    let sourceName: String
    let host: String
    let status: NetworkFailureKind
    let latencyMs: Int
    let note: String
}

/// Thread-safe direct/Xray split-routing core shared across `URLSession` callers,
/// poster loaders, `StreamProxyServer`, and `DownloadManager` without `@MainActor` hops.
final class RoutedNetworkCore: @unchecked Sendable {
    static let shared = RoutedNetworkCore()

    static let directSession: URLSession = {
        NetworkManager.bootstrapSystemPrivacyContext()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 25
        return URLSession(configuration: configuration)
    }()

    private struct RoutingState: Sendable {
        var httpPort: UInt16?
        var routingMode: XrayRoutingMode = .smart
        var proxySession: URLSession?
        var hostsRequiringProxy: Set<String> = []
        var manualRouting = ManualRoutingSettings()
        var manualRules = ManualRoutingSettings().orderedDomainRules
        var revision: UInt64 = 0
    }

    private let stateLock = NSLock()
    private var state = RoutingState()

    static let alwaysDirectSuffixes = [
        "kodikplayer.com", "aniqit.com", "kodik.info", "kodik.cc", "kodik.biz", "kodik.online",
        "solodcdn.com", "anixsekai.com", "cdnvideohub.com"
    ]

    private static let proxyPreferredSuffixes = [
        "themoviedb.org", "tmdb.org",
        "strem.io", "stremio.com", "metahub.space",
        "torrentio.strem.fun", "comet.feels.legal", "opensubtitles.strem.homes", "anilibria-stremio.online",
        "anilibria.top", "aniliberty.top", "api.anixart.tv",
        "rezka.ag", "hdrezka.ag", "hdrezka.me", "hdrezka.co", "hdrezka.cm", "rezka.fi", "hdrezka-home.tv",
        "filmixapp.cyou", "jac.red",
        "rstprgapipt.com", "obrut.show", "vidsrc.pm", "vidsrc.xyz", "vidsrc.in", "vidlink.pro", "videasy.to"
    ]

    init() {}

    deinit {
        state.proxySession?.invalidateAndCancel()
    }

    func configureXrayRouting(httpPort: UInt16?, routingMode: XrayRoutingMode) {
        stateLock.lock()
        guard state.httpPort != httpPort || state.routingMode != routingMode else {
            stateLock.unlock()
            return
        }
        var oldSession: URLSession?
        if state.httpPort != httpPort {
            oldSession = state.proxySession
            state.proxySession = nil
        }
        if state.proxySession == nil, let httpPort, httpPort > 0 {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 12
            cfg.timeoutIntervalForResource = 30
            cfg.connectionProxyDictionary = [
                "HTTPEnable": 1,
                "HTTPProxy": "127.0.0.1",
                "HTTPPort": Int(httpPort),
                "HTTPSEnable": 1,
                "HTTPSProxy": "127.0.0.1",
                "HTTPSPort": Int(httpPort),
                "ProxyAutoConfigEnable": 0
            ]
            state.proxySession = URLSession(configuration: cfg)
        }
        state.httpPort = httpPort
        state.routingMode = routingMode
        forgetLearnedRoutes()
        stateLock.unlock()

        oldSession?.invalidateAndCancel()
        Task { await OnlineSessionCache.shared.clearRouteFailures() }
    }

    func updateManualRouting(_ manualRouting: ManualRoutingSettings) {
        stateLock.lock()
        guard state.manualRouting != manualRouting else {
            stateLock.unlock()
            return
        }
        state.manualRouting = manualRouting
        state.manualRules = manualRouting.orderedDomainRules
        forgetLearnedRoutes()
        stateLock.unlock()
        Task { await OnlineSessionCache.shared.clearRouteFailures() }
    }

    func effectiveOverride(for url: URL) -> DomainRouteOverride {
        Self.effectiveOverride(host: Self.routingHost(for: url), rules: routingSnapshot().manualRules)
    }

    private static func effectiveOverride(
        host: String, rules: [(domain: String, route: DomainRouteOverride)]
    ) -> DomainRouteOverride {
        if isLocalHost(host) { return .direct }
        return rules.first { matches(host, suffix: $0.domain) }?.route ?? .auto
    }

    func xrayDomainRoutingRules() -> [(domain: String, route: DomainRouteOverride)] {
        routingSnapshot().manualRules.map { rule in
            guard rule.route == .auto else { return rule }
            let direct = Self.alwaysDirectSuffixes.contains { Self.matches(rule.domain, suffix: $0) }
            return (rule.domain, direct ? .direct : .proxy)
        }
    }

    func resetLearnedProxyHosts() {
        stateLock.lock()
        forgetLearnedRoutes()
        stateLock.unlock()
    }

    /// Call only while holding `stateLock`.
    private func forgetLearnedRoutes() {
        state.hostsRequiringProxy.removeAll()
        state.revision &+= 1
    }

    private func routingSnapshot() -> RoutingState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state
    }

    func currentProxySession() -> URLSession? {
        routingSnapshot().proxySession
    }

    func stagingProxyPort(for url: URL, sourceHint: String? = nil) -> UInt16? {
        let snap = routingSnapshot()
        let plan = routePlan(for: url, sourceHint: sourceHint, snapshot: snap)
        guard let httpPort = snap.httpPort, plan.primary === snap.proxySession else { return nil }
        return httpPort
    }

    static func routingHost(for url: URL) -> String {
        (url.host ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".[]"))
    }

    private static func matches(_ host: String, suffix: String) -> Bool {
        host == suffix || host.hasSuffix("." + suffix)
    }

    static func isLocalHost(_ host: String) -> Bool {
        if matches(host, suffix: "localhost") || matches(host, suffix: "local") { return true }
        if let ipv4 = IPv4Address(host) {
            let octets = Array(ipv4.rawValue)
            return octets[0] == 0 || octets[0] == 10 || octets[0] == 127
                || (octets[0] == 169 && octets[1] == 254)
                || (octets[0] == 172 && (16...31).contains(octets[1]))
                || (octets[0] == 192 && octets[1] == 168)
        }
        if let ipv6 = IPv6Address(host) {
            let octets = Array(ipv6.rawValue)
            return ipv6 == .loopback || octets.allSatisfy { $0 == 0 } || octets[0] & 0xfe == 0xfc
                || (octets[0] == 0xfe && octets[1] & 0xc0 == 0x80)
                || (octets.prefix(10).allSatisfy { $0 == 0 } && octets[10] == 0xff && octets[11] == 0xff
                    && isLocalHost(octets.suffix(4).map(String.init).joined(separator: ".")))
        }
        return false
    }

    static func classifyRoute(for url: URL, sourceHint: String? = nil) -> NetworkRouteDecision {
        classifyRoute(host: routingHost(for: url), sourceHint: sourceHint)
    }

    private static func classifyRoute(host: String, sourceHint: String?) -> NetworkRouteDecision {
        if host.isEmpty || isLocalHost(host) {
            return .alwaysDirect
        }
        if host != "kodik-api.com",
           let hint = sourceHint?.lowercased(),
           hint.contains("kodik") || hint.contains("cdn videohub") {
            return .alwaysDirect
        }
        if alwaysDirectSuffixes.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            return .alwaysDirect
        }
        if proxyPreferredSuffixes.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            return .proxyWhenAvailable
        }
        return .directWithProxyFallback
    }

    func routePlan(for url: URL, sourceHint: String? = nil) -> (primary: URLSession, fallback: URLSession?, primaryLabel: String) {
        routePlan(for: url, sourceHint: sourceHint, snapshot: routingSnapshot())
    }

    private func routePlan(
        for url: URL, sourceHint: String?, snapshot: RoutingState
    ) -> (primary: URLSession, fallback: URLSession?, primaryLabel: String) {
        let host = Self.routingHost(for: url)
        guard let proxySession = snapshot.proxySession else {
            return (Self.directSession, nil, "Прямой")
        }

        switch Self.effectiveOverride(host: host, rules: snapshot.manualRules) {
        case .direct:
            return (Self.directSession, nil, "Прямой (ручн.)")
        case .proxy:
            return (proxySession, nil, "Xray (ручн.)")
        case .auto:
            break
        }

        let decision = Self.classifyRoute(host: host, sourceHint: sourceHint)
        if decision == .alwaysDirect {
            return (Self.directSession, nil, "Прямой")
        }

        let useProxyFirst: Bool = {
            if snapshot.hostsRequiringProxy.contains(host) { return true }
            switch snapshot.routingMode {
            case .proxyAllExceptDirect:
                return true
            case .smart, .proxyBlockedAndCatalogs:
                return decision == .proxyWhenAvailable
            }
        }()

        if useProxyFirst {
            return (proxySession, nil, "Xray")
        }
        let fallbackSession: URLSession? = snapshot.routingMode == .smart ? proxySession : nil
        return (Self.directSession, fallbackSession, "Прямой")
    }

    func shouldProxyPlayback(url: URL, sourceHint: String? = nil) -> Bool {
        routePlan(for: url, sourceHint: sourceHint).primaryLabel.hasPrefix("Xray")
    }

    func playbackSession(for url: URL, sourceHint: String? = nil) -> URLSession {
        routePlan(for: url, sourceHint: sourceHint).primary
    }

    private static func shouldFallbackOnError(_ error: Error) -> Bool {
        if case MediaLocationError.http(let code) = error {
            return code == 403 || code == 451 || code == 429 || code == 502 || code == 503
        }
        switch NetworkFailureKind.classify(error) {
        case .dnsBlocked, .tlsTimeout, .connectionReset, .timeout, .antiBotOrGeo:
            return true
        default:
            return false
        }
    }

    private func rememberHostNeedsProxy(_ url: URL, revision: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard state.revision == revision else { return false }
        return state.hostsRequiringProxy.insert(Self.routingHost(for: url)).inserted
    }

    func routedHTTPSData(
        request: URLRequest,
        sourceHint: String? = nil,
        limit: Int = 2 * 1024 * 1024,
        delegate: URLSessionTaskDelegate? = nil,
        mapHTTPError: ((Int, Data) -> Error)? = nil
    ) async throws -> Data {
        guard let url = request.url, httpsURL(url.absoluteString) != nil else {
            throw MediaLocationError.invalidURL
        }
        return try await fetchRouted(for: url, sourceHint: sourceHint) { session in
            if session === Self.directSession, let host = url.host,
               DoHDirectTransport.shared.isKnownPoisoned(host: host) {
                return try await Self.dohHTTPSData(
                    request: request,
                    limit: limit,
                    allowsRedirects: delegate == nil,
                    mapHTTPError: mapHTTPError
                )
            }
            do {
                return try await Self.httpsData(
                    session: session,
                    request: request,
                    limit: limit,
                    delegate: delegate,
                    mapHTTPError: mapHTTPError
                )
            } catch {
                guard session === Self.directSession,
                      DoHDirectTransport.canFallback(for: error, url: url) else {
                    throw error
                }
                return try await Self.dohHTTPSData(
                    request: request,
                    limit: limit,
                    allowsRedirects: delegate == nil,
                    mapHTTPError: mapHTTPError
                )
            }
        }
    }

    static func dohHTTPSData(
        request: URLRequest,
        limit: Int,
        allowsRedirects: Bool,
        mapHTTPError: ((Int, Data) -> Error)? = nil
    ) async throws -> Data {
        let (data, http) = try await DoHDirectTransport.shared.fetch(
            request: request, maximumBytes: limit, allowsRedirects: allowsRedirects
        )
        guard let final = http.url, httpsURL(final.absoluteString) != nil else {
            throw MediaLocationError.invalidURL
        }
        guard (200...299).contains(http.statusCode) else {
            if let mapHTTPError {
                throw mapHTTPError(http.statusCode, Data(data.prefix(4096)))
            }
            throw MediaLocationError.http(http.statusCode)
        }
        return data
    }

    func routedResponse(for request: URLRequest, sourceHint: String? = nil,
                        requireHTTPSuccess: Bool = false, maximumBytes: Int? = nil) async throws -> (Data, URLResponse) {
        guard let url = request.url else { throw MediaLocationError.invalidURL }
        return try await fetchRouted(for: url, sourceHint: sourceHint) { session in
            if session === Self.directSession, let host = url.host,
               DoHDirectTransport.shared.isKnownPoisoned(host: host) {
                let (data, http) = try await DoHDirectTransport.shared.fetch(
                    request: request, maximumBytes: maximumBytes ?? 8 * 1024 * 1024
                )
                if requireHTTPSuccess, !(200...299).contains(http.statusCode) {
                    throw MediaLocationError.http(http.statusCode)
                }
                return (data, http)
            }
            do {
                if let maximumBytes {
                    let (bytes, response) = try await session.bytes(for: request)
                    defer { bytes.task.cancel() }
                    guard let http = response as? HTTPURLResponse else { throw MediaLocationError.invalidURL }
                    if requireHTTPSuccess && !(200...299).contains(http.statusCode) { throw MediaLocationError.http(http.statusCode) }
                    guard http.expectedContentLength <= Int64(maximumBytes) else { throw MediaLocationError.invalidCatalog }
                    var data = Data()
                    if http.expectedContentLength > 0 { data.reserveCapacity(Int(http.expectedContentLength)) }
                    for try await byte in bytes {
                        guard data.count < maximumBytes else { throw MediaLocationError.invalidCatalog }
                        data.append(byte)
                    }
                    return (data, response)
                }
                let result = try await session.data(for: request)
                if requireHTTPSuccess, let http = result.1 as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    throw MediaLocationError.http(http.statusCode)
                }
                return result
            } catch {
                guard session === Self.directSession,
                      DoHDirectTransport.canFallback(for: error, url: url) else {
                    throw error
                }
                let (data, http) = try await DoHDirectTransport.shared.fetch(
                    request: request, maximumBytes: maximumBytes ?? 8 * 1024 * 1024
                )
                if requireHTTPSuccess, !(200...299).contains(http.statusCode) {
                    throw MediaLocationError.http(http.statusCode)
                }
                return (data, http)
            }
        }
    }

    func fetchRouted<Value>(
        for url: URL, sourceHint: String?, fetch: (URLSession) async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let snapshot = routingSnapshot()
        let plan = routePlan(for: url, sourceHint: sourceHint, snapshot: snapshot)
        do {
            let value = try await fetch(plan.primary)
            try Task.checkCancellation()
            return value
        } catch {
            try Task.checkCancellation()
            guard snapshot.revision == routingSnapshot().revision else { throw error }
            if plan.primary === Self.directSession {
                NetworkManager.notifyConfirmedDirectDNSErrorIfNeeded(error, for: url) {
                    self.routingSnapshot().revision == snapshot.revision
                }
            }
            guard let fallback = plan.fallback,
                  Self.shouldFallbackOnError(error) else {
                throw error
            }
            let result = try await fetch(fallback)
            try Task.checkCancellation()
            if rememberHostNeedsProxy(url, revision: snapshot.revision) {
                DebugDiagnosticsStore.log("Сеть", "Авто-переключение через Xray для \(Self.routingHost(for: url))")
            }
            return result
        }
    }

    static func httpsData(
        session: URLSession,
        request: URLRequest,
        limit: Int,
        delegate: URLSessionTaskDelegate? = nil,
        mapHTTPError: ((Int, Data) -> Error)? = nil
    ) async throws -> Data {
        guard let url = request.url, httpsURL(url.absoluteString) != nil else {
            throw MediaLocationError.invalidURL
        }
        let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, let final = http.url,
              httpsURL(final.absoluteString) != nil else {
            throw MediaLocationError.invalidURL
        }
        guard (200...299).contains(http.statusCode) else {
            guard let mapHTTPError else { throw MediaLocationError.http(http.statusCode) }
            var prefix = Data()
            for try await byte in bytes {
                prefix.append(byte)
                if prefix.count == 4096 { break }
            }
            throw mapHTTPError(http.statusCode, prefix)
        }
        guard http.expectedContentLength <= Int64(limit) else { throw MediaLocationError.invalidCatalog }
        var body = Data()
        for try await byte in bytes {
            guard body.count < limit else { throw MediaLocationError.invalidCatalog }
            body.append(byte)
        }
        return body
    }
}

/// Manages encrypted DNS (`NWParameters.PrivacyContext` + DoH JSON resolution),
/// split direct/Xray routing (`Kodik` direct vs `TMDB`/torrents/blocked via local Xray proxy),
/// per-source working host memory, HTTP header rules, and live connectivity diagnostics.
@MainActor
final class NetworkManager: ObservableObject {
    static let shared = NetworkManager()
    nonisolated static var sourceSession: URLSession { RoutedNetworkCore.directSession }
    nonisolated static let autoDoHProbeHosts = ["api.themoviedb.org", "image.tmdb.org", "shikimori.io"]
    private static let dnsFailoverCooldownSeconds: TimeInterval = 30

    @Published var settings: NetworkSettings {
        didSet {
            guard oldValue != settings else { return }
            settings.save(to: defaults)
            let modeChanged = oldValue.dnsMode != settings.dnsMode
            if modeChanged { cancelAutoDoH() }
            if modeChanged || oldValue.activeDoHProvider != settings.activeDoHProvider {
                dohReachable = true
                routingCore.resetLearnedProxyHosts()
                Task { await OnlineSessionCache.shared.clearRouteFailures() }
                applyPrivacyContext()
            }
            if modeChanged, settings.dnsMode == .automatic, settings.cachedDoHProvider?.dohEndpoint == nil {
                beginAutoDoH(reason: "mode-auto")
            }
        }
    }

    @Published var manualRouting: ManualRoutingSettings {
        didSet {
            guard oldValue != manualRouting else { return }
            manualRouting.save(to: defaults)
            routingCore.updateManualRouting(manualRouting)
            XrayCoreService.shared.applyManualRoutingUpdate()
        }
    }

    @Published private(set) var diagnostics: [SourceDiagnosticProbe] = []
    @Published private(set) var isProbing = false
    @Published private(set) var activeDoHStatus: String = "Не проверено"

    private nonisolated static let dohSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        cfg.timeoutIntervalForResource = 5
        return URLSession(configuration: cfg)
    }()
    private let defaults: UserDefaults
    private let routingCore: RoutedNetworkCore
    private let configureResolver: (URL?) -> Void
    private let selectDoHProvider: @Sendable ([String], Set<NetworkDNSMode>) async -> NetworkDNSMode?
    private var pathMonitor: NWPathMonitor?
    private var lastNetworkSignature: String?
    private var lastDNSFailoverDate: Date?
    private var autoProbe: (id: UUID, failingHost: String?, task: Task<NetworkDNSMode?, Never>)?
    private var autoLifecycleStarted = false
    private var dohReachable = true

    nonisolated static func applySystemPrivacyContext(url: URL?) {
        // Keep OS resolver non-strict so DoH JSON probes (cloudflare-dns.com / dns.google)
        // never deadlock on encrypted DNS lookups; poisoned 127.0.0.1 responses are handled
        // deterministically via DoHDirectTransport in RoutedNetworkCore.
        NWParameters.PrivacyContext.default.requireEncryptedNameResolution(
            false, fallbackResolver: url.map { .https($0, serverAddresses: []) }
        )
    }

    nonisolated static func bootstrapSystemPrivacyContext(defaults: UserDefaults = .standard) {
        let settings = NetworkSettings.load(from: defaults)
        let endpoint = settings.activeDoHProvider?.dohEndpoint.flatMap(URL.init(string:))
        applySystemPrivacyContext(url: endpoint)
    }

    private convenience init() {
        self.init(defaults: .standard, routingCore: .shared, configureResolver: { url in
            Self.applySystemPrivacyContext(url: url)
        }, selectDoHProvider: { hosts, excluded in
            let best = await Self.selectHealthyDoHProvider(probeHosts: hosts, excluding: excluded) { request in
                try await Self.dohSession.data(for: request)
            }
            return best?.provider
        })
    }

    init(
        defaults: UserDefaults,
        routingCore: RoutedNetworkCore,
        configureResolver: @escaping (URL?) -> Void,
        selectDoHProvider: @escaping @Sendable ([String], Set<NetworkDNSMode>) async -> NetworkDNSMode?
    ) {
        self.defaults = defaults
        self.routingCore = routingCore
        self.configureResolver = configureResolver
        self.selectDoHProvider = selectDoHProvider
        let loadedManual = ManualRoutingSettings.load(from: defaults)
        self.settings = NetworkSettings.load(from: defaults)
        self.manualRouting = loadedManual
        routingCore.updateManualRouting(loadedManual)
        applyPrivacyContext()
    }

    func startAutoDNSLifecycle() {
        applyPrivacyContext()
        guard !autoLifecycleStarted else { return }
        autoLifecycleStarted = true

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let statusLabel = path.status == .satisfied ? "up" : "down"
            let interfaces = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }
                .map(\.name).sorted().joined(separator: ",")
            let signature = "\(statusLabel):\(interfaces)"
            let isSatisfied = path.status == .satisfied
            Task { @MainActor [weak self] in
                self?.handleNetworkPathUpdate(signature: signature, isSatisfied: isSatisfied)
            }
        }
        monitor.start(queue: DispatchQueue(label: "ilampa.network.pathmonitor", qos: .utility))
        pathMonitor = monitor

        if settings.dnsMode == .automatic {
            beginAutoDoH(reason: settings.cachedDoHProvider?.dohEndpoint == nil ? "first-launch" : "startup-verify")
        }
    }

    func applyPrivacyContext() {
        let mode = settings.dnsMode
        let provider = (mode == .automatic && !dohReachable) ? nil : settings.activeDoHProvider
        if let endpoint = provider?.dohEndpoint, let url = URL(string: endpoint) {
            configureResolver(url)
            if mode == .automatic && autoProbe != nil {
                activeDoHStatus = "Авто (проверка…)"
            } else {
                activeDoHStatus = mode == .automatic ? "Авто (\(url.host ?? "DoH"))" : (url.host ?? "DoH")
            }
        } else {
            configureResolver(nil)
            activeDoHStatus = "Системный DNS"
        }
    }

    func preferredHost(for source: String) -> String? {
        settings.sourcePreferredHosts[source]
    }

    func rememberWorkingHost(_ host: String, for source: String) {
        let clean = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty, settings.sourcePreferredHosts[source] != clean else { return }
        settings.sourcePreferredHosts[source] = clean
        DebugDiagnosticsStore.log("Сеть", "source=\(source) запомнен рабочий домен \(clean)")
    }

    func resetRouteMemory() {
        cancelAutoDoH()
        DoHDirectTransport.shared.resetCache()
        var reset = settings
        reset.sourcePreferredHosts.removeAll()
        reset.cachedDoHProvider = nil
        settings = reset
        applyPrivacyContext()
        routingCore.resetLearnedProxyHosts()
        Task { await OnlineSessionCache.shared.clearRouteFailures() }
        DebugDiagnosticsStore.log("Сеть", "Кэш рабочих маршрутов и DoH сброшен.")
        beginAutoDoH(reason: "reset")
    }

    /// Parses DoH JSON A records, rejecting poisoned loopback (`127.x.x.x`), unspecified (`0.0.0.0`),
    /// link-local (`169.254.x.x`), and private RFC1918 addresses returned for public media domains.
    nonisolated static func validResolvedIPv4s(fromDoHJSON data: Data) -> [String] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        guard (json["Status"] as? Int) == 0, (json["TC"] as? Bool) != true,
              let answers = json["Answer"] as? [[String: Any]] else {
            return []
        }
        return answers.compactMap { ans -> String? in
            guard (ans["type"] as? Int) == 1,
                  let rawIP = ans["data"] as? String else { return nil }
            let ip = rawIP.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let address = IPv4Address(ip), address.rawValue.first.map({ $0 < 224 }) == true,
                  !RoutedNetworkCore.isLocalHost(ip) else { return nil }
            return ip
        }
    }

    /// Returns `true` only for confirmed direct DNS lookup/sinkhole transport errors,
    /// ignoring HTTP errors (e.g. 403/500), TLS handshakes, timeouts, and local loopback targets.
    nonisolated static func isConfirmedDNSTransportError(_ error: Error, for url: URL?) -> Bool {
        confirmedDNSErrorHost(error, for: url) != nil
    }

    private nonisolated static func confirmedDNSErrorHost(_ error: Error, for url: URL?) -> String? {
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain,
              ns.code == NSURLErrorCannotFindHost || ns.code == NSURLErrorDNSLookupFailed,
              let failedURL = (ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? url else { return nil }
        let host = RoutedNetworkCore.routingHost(for: failedURL)
        guard host.contains("."), !RoutedNetworkCore.isLocalHost(host),
              IPv4Address(host) == nil, IPv6Address(host) == nil else { return nil }
        return host
    }

    nonisolated static func notifyConfirmedDirectDNSErrorIfNeeded(
        _ error: Error, for url: URL, isCurrent: @escaping @Sendable () -> Bool
    ) {
        guard !Task.isCancelled, let host = confirmedDNSErrorHost(error, for: url) else { return }
        Task { @MainActor in
            guard isCurrent() else { return }
            NetworkManager.shared.handleConfirmedDNSError(forHost: host)
        }
    }

    /// Probes Cloudflare, Google, and AdGuard in parallel against core source domains (e.g. TMDB, Shikimori),
    /// rejecting providers that return loopback (`127.0.0.1`) or invalid answers.
    nonisolated static func selectHealthyDoHProvider(
        providers: [NetworkDNSMode] = NetworkDNSMode.dohProviders,
        probeHosts: [String] = autoDoHProbeHosts,
        excluding: Set<NetworkDNSMode> = [],
        fetch: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)
    ) async -> (provider: NetworkDNSMode, latencyMs: Int)? {
        guard !Task.isCancelled, !providers.isEmpty, !probeHosts.isEmpty else { return nil }

        let healthy: [(provider: NetworkDNSMode, latencyMs: Int)] = await withTaskGroup(
            of: (NetworkDNSMode, Int)?.self
        ) { group in
            for provider in providers {
                guard let endpoint = provider.dohJSONEndpoint else { continue }
                group.addTask {
                    let start = Date()
                    let allValid = await withTaskGroup(of: Bool.self) { hostGroup in
                        for host in probeHosts {
                            hostGroup.addTask {
                                guard var comps = URLComponents(string: endpoint) else { return false }
                                comps.queryItems = [
                                    .init(name: "name", value: host),
                                    .init(name: "type", value: "A")
                                ]
                                guard let url = comps.url else { return false }
                                var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3.5)
                                req.setValue("application/dns-json", forHTTPHeaderField: "Accept")
                                guard let (data, resp) = try? await fetch(req),
                                      let http = resp as? HTTPURLResponse,
                                      (200...299).contains(http.statusCode) else {
                                    return false
                                }
                                return !validResolvedIPv4s(fromDoHJSON: data).isEmpty
                            }
                        }
                        var ok = true
                        for await result in hostGroup {
                            if !result { ok = false }
                        }
                        return ok
                    }
                    guard allValid else { return nil }
                    let ms = max(1, Int(Date().timeIntervalSince(start) * 1000))
                    return (provider, ms)
                }
            }

            var results: [(NetworkDNSMode, Int)] = []
            for await item in group {
                if let item { results.append(item) }
            }
            return results
        }

        guard !Task.isCancelled else { return nil }
        let preferredPool = healthy.filter { !excluding.contains($0.provider) }
        let finalPool = preferredPool.isEmpty ? healthy : preferredPool
        return providers.compactMap { provider in finalPool.first { $0.provider == provider } }
            .min(by: { $0.latencyMs < $1.latencyMs })
    }

    @discardableResult
    func beginAutoDoH(reason: String, failingHost: String? = nil) -> Task<NetworkDNSMode?, Never>? {
        guard settings.dnsMode == .automatic else { return nil }
        if let existing = autoProbe {
            if failingHost == nil || existing.failingHost != nil { return existing.task }
            existing.task.cancel()
        }

        let select = selectDoHProvider
        let id = UUID()
        var hosts = Self.autoDoHProbeHosts
        if let failingHost, !hosts.contains(failingHost) { hosts.append(failingHost) }
        let exclude: Set<NetworkDNSMode> = failingHost != nil ? settings.activeDoHProvider.map { [$0] } ?? [] : []
        let task = Task<NetworkDNSMode?, Never> { [weak self] in
            let picked = await select(hosts, exclude)
            guard !Task.isCancelled, let self, self.autoProbe?.id == id else { return nil }
            self.autoProbe = nil
            if failingHost != nil { self.lastDNSFailoverDate = Date() }
            if let picked {
                self.dohReachable = true
                if self.settings.cachedDoHProvider != picked {
                    self.settings.cachedDoHProvider = picked
                    DebugDiagnosticsStore.log("Сеть", "DoH автовыбор (\(reason)): \(picked.title)")
                }
            } else if self.settings.dnsMode == .automatic {
                self.dohReachable = false
                DebugDiagnosticsStore.log("Сеть", "DoH недоступен (\(reason)), откат на системный DNS.")
            }
            self.applyPrivacyContext()
            return picked
        }
        autoProbe = (id, failingHost, task)
        applyPrivacyContext()
        return task
    }

    private func cancelAutoDoH() {
        autoProbe?.task.cancel()
        autoProbe = nil
        lastDNSFailoverDate = nil
    }

    private func handleConfirmedDNSError(forHost host: String) {
        guard settings.dnsMode == .automatic else { return }
        if let last = lastDNSFailoverDate,
           Date().timeIntervalSince(last) < Self.dnsFailoverCooldownSeconds {
            return
        }
        guard autoProbe?.failingHost == nil else { return }
        DebugDiagnosticsStore.log("Сеть", "DNS-ошибка для \(host), перепроверка DoH-резолверов.")
        beginAutoDoH(reason: "dns-error:\(host)", failingHost: host)
    }

    private func handleNetworkPathUpdate(signature: String, isSatisfied: Bool) {
        let previous = lastNetworkSignature
        guard previous != signature else { return }
        lastNetworkSignature = signature
        guard previous != nil, settings.dnsMode == .automatic else { return }
        cancelAutoDoH()
        applyPrivacyContext()
        guard isSatisfied else { return }
        DebugDiagnosticsStore.log("Сеть", "Сеть изменилась (\(signature)), перепроверка DoH.")
        beginAutoDoH(reason: "network-change")
    }

    /// Resolves A records via JSON DoH providers, ignoring spoofed loopback `127.0.0.x` records.
    private func resolveHostViaDoH(_ host: String) async -> [String] {
        guard let active = settings.activeDoHProvider else { return [] }
        let providers = settings.dnsMode == .automatic
            ? [active] + NetworkDNSMode.dohProviders.filter { $0 != active }
            : [active]
        for provider in providers {
            guard let ep = provider.dohJSONEndpoint, var parts = URLComponents(string: ep) else { continue }
            parts.queryItems = [
                .init(name: "name", value: host),
                .init(name: "type", value: "A")
            ]
            guard let url = parts.url else { continue }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
            req.setValue("application/dns-json", forHTTPHeaderField: "Accept")
            guard !Task.isCancelled else { return [] }
            guard let (data, resp) = try? await Self.dohSession.data(for: req),
                  let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                continue
            }
            let ips = Self.validResolvedIPv4s(fromDoHJSON: data)
            if !ips.isEmpty { return ips }
        }
        return []
    }

    /// Probes all core media sources + DoH endpoints using active split routing and records diagnostics.
    func runDiagnostics(session: URLSession) async {
        guard !isProbing else { return }
        isProbing = true
        defer { isProbing = false }

        guard !Task.isCancelled else { return }
        _ = await beginAutoDoH(reason: "diagnostics")?.value
        guard !Task.isCancelled else { return }

        let targets: [(name: String, host: String, url: String, note: String)] = [
            ("TMDB API", "api.themoviedb.org", "https://api.themoviedb.org/3/configuration", "Каталог TMDB"),
            ("TMDB Постеры", "image.tmdb.org", "https://image.tmdb.org/t/p/w342/1E5baAaEse26fej7uHcjOgEE2t2.jpg", "Постеры и фоны"),
            ("Kodik", "kodikplayer.com", "https://kodikplayer.com/", "Всегда напрямую (РФ IP)"),
            ("CDN VideoHub", "plapi.cdnvideohub.com", "https://plapi.cdnvideohub.com/api/v1/player/sv/playlist?pub=12&aggr=imdb&id=tt0120689", "Прямой CDN РФ"),
            ("Torrentio (Stremio)", "torrentio.strem.fun", "https://torrentio.strem.fun/manifest.json", "Торренты"),
            ("Comet (Stremio)", "comet.feels.legal", "https://comet.feels.legal/manifest.json", "Торрент-агрегатор"),
            ("JacRed (Торренты)", "jr.maxvol.pro", "https://jr.maxvol.pro/api/v1.0/torrents?search=Frieren", "Встроенные торренты"),
            ("AniLibria API", "anilibria.top", "https://anilibria.top/api/v1/anime/releases/latest?limit=1", "Аниме API"),
            ("Anixart", "api-s.anixsekai.com", "https://api-s.anixsekai.com/config/urls", "Поиск Kodik"),
            ("HDRezka (hdrzk.org)", "hdrzk.org", "https://hdrzk.org/", "Основное зеркало"),
            ("Shikimori", "shikimori.io", "https://shikimori.io/", "Каталог аниме")
        ]

        let routing = routingCore
        var results: [SourceDiagnosticProbe] = []
        await withTaskGroup(of: (Int, SourceDiagnosticProbe).self) { group in
            for (idx, t) in targets.enumerated() {
                group.addTask {
                    let start = Date()
                    guard let url = URL(string: t.url) else {
                        return (idx, SourceDiagnosticProbe(sourceName: t.name, host: t.host, status: .other("Bad URL"), latencyMs: 0, note: t.note))
                    }
                    let routeLabel = routing.routePlan(for: url, sourceHint: t.name).primaryLabel
                    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
                    req.httpShouldHandleCookies = false
                    req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
                    if t.host == "hdrzk.org" {
                        req.setValue("1", forHTTPHeaderField: "X-Hdrezka-Android-App")
                        req.setValue("2.2.5", forHTTPHeaderField: "X-Hdrezka-Android-App-Version")
                    }
                    do {
                        let (_, resp) = try await routing.routedResponse(for: req, sourceHint: t.name)
                        let ms = Int(Date().timeIntervalSince(start) * 1000)
                        if let http = resp as? HTTPURLResponse {
                            let status: NetworkFailureKind = (200...399).contains(http.statusCode) || http.statusCode == 401 || http.statusCode == 404
                                ? .ok : (http.statusCode == 403 ? .antiBotOrGeo : .httpError(http.statusCode))
                            return (idx, SourceDiagnosticProbe(sourceName: t.name, host: t.host, status: status, latencyMs: ms, note: "\(routeLabel) · HTTP \(http.statusCode) · \(t.note)"))
                        }
                        return (idx, SourceDiagnosticProbe(sourceName: t.name, host: t.host, status: .ok, latencyMs: ms, note: "\(routeLabel) · \(t.note)"))
                    } catch {
                        let ms = Int(Date().timeIntervalSince(start) * 1000)
                        let kind = NetworkFailureKind.classify(error)
                        var resolution = ""
                        if let host = NetworkManager.confirmedDNSErrorHost(error, for: url),
                           !(await self.resolveHostViaDoH(host)).isEmpty {
                            resolution = " · DoH отвечает"
                        }
                        DebugDiagnosticsStore.log("Сеть", "probe=\(t.name) route=\(routeLabel) domain=\(t.host) error=\(kind.shortLabel) (\(ms)ms)")
                        return (idx, SourceDiagnosticProbe(sourceName: t.name, host: t.host, status: kind, latencyMs: ms, note: "\(routeLabel)\(resolution) · \(t.note)"))
                    }
                }
            }
            var ordered: [(Int, SourceDiagnosticProbe)] = []
            for await item in group { ordered.append(item) }
            results = ordered.sorted { $0.0 < $1.0 }.map(\.1)
        }
        if !Task.isCancelled { diagnostics = results }
    }

    /// Required playback/download HTTP headers derived cleanly from URL and source context.
    nonisolated static func mediaRequest(for url: URL, sourceHint: String, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        for (name, value) in playbackHeaders(for: url, hint: sourceHint) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }

    nonisolated static func canRetryMediaTransport(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .timedOut, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .networkConnectionLost:
            return true
        default: return false
        }
    }

    nonisolated static func playbackHeaders(for url: URL, hint: String? = nil) -> [String: String] {
        var headers: [String: String] = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
        ]
        let host = (url.host ?? "").lowercased()
        let lowerHint = (hint ?? "").lowercased()
        if isKodikMedia(url, hint: hint) {
            headers["Referer"] = "https://kodikplayer.com/"
        } else if isAniLibriaMedia(url, hint: hint) {
            headers["Referer"] = "https://anilibria.top/"
            headers["Origin"] = "https://anilibria.top"
        } else if host.contains("voidboost") || host.contains("hdrzk") || host.contains("rezka") || lowerHint.contains("hdrezka") {
            headers["Referer"] = "https://hdrzk.org/"
        }
        return headers
    }

    nonisolated static func isKodikMedia(_ url: URL, hint: String?) -> Bool {
        let host = (url.host ?? "").lowercased()
        let provider = (hint ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return KodikStreamResolver.isPlayerHost(host)
            || host == "solodcdn.com" || host.hasSuffix(".solodcdn.com") || provider.hasPrefix("kodik")
    }

    nonisolated static func isAniLibriaMedia(_ url: URL, hint: String?) -> Bool {
        guard !isKodikMedia(url, hint: hint) else { return false }
        let host = (url.host ?? "").lowercased()
        let provider = (hint ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["libria.fun", "anilibria.top", "aniliberty.top", "anilibria.tv"].contains { host == $0 || host.hasSuffix("." + $0) }
            || provider.hasPrefix("anilibria") || provider.hasPrefix("aniliberty")
    }
}

/// Settings -> СМОТРЕТЬ -> Сеть
struct NetworkSettingsView: View {
    @ObservedObject private var network = NetworkManager.shared
    @ObservedObject private var xray = XrayCoreService.shared
    @State private var showsDiagnostics = false
    let session: URLSession

    var body: some View {
        UXSettingsPage("Сеть") {
            modeSection
            diagnosticsSection
            optionsSection
        }
        .uxSubnavigation("Сеть", back: "Настройки")
        .onAppear {
            if network.diagnostics.isEmpty {
                Task { await network.runDiagnostics(session: session) }
            }
        }
    }

    @ViewBuilder private var modeSection: some View {
        UXSettingsSection("DNS и маршрутизация") {
            Picker("DNS", selection: $network.settings.dnsMode) {
                ForEach(NetworkDNSMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }.pickerStyle(.menu).uxSettingInsets()
            UXRule()
            LabeledContent("Активный резолвер", value: network.activeDoHStatus).uxSettingInsets()
            UXRule()
            Toggle("Предпочитать IPv4 для прямых соединений Xray", isOn: $network.settings.preferIPv4).uxSettingInsets()
            Text("Применяется при следующем запуске ядра Xray.")
                .font(.footnote).foregroundStyle(UXColor.muted).uxSettingInsets()
            UXRule()
            NavigationLink {
                Form { XrayProxySettingsSection(session: session) }
                    .uxSubnavigation("Xray и маршрутизация", back: "Сеть")
            } label: {
                UXRowLabel(title: "Xray и маршрутизация", subtitle: xray.isRunning ? "Ядро запущено" : "Подписка, серверы и маршруты",
                           icon: "arrow.triangle.branch", chevron: true)
            }.buttonStyle(.plain)
        }
        Text("Зашифрованный DNS защищает запросы к резолверу, но не меняет внешний IP.")
            .font(.footnote).foregroundStyle(UXColor.muted)
    }

    private var optionsSection: some View {
        UXSettingsSection("Расширенные") {
            Button("Сбросить кэш маршрутов", role: .destructive) {
                network.resetRouteMemory()
            }.uxSettingInsets()
        }
    }

    private var diagnosticsSection: some View {
        UXSettingsSection("Диагностика источников") {
            Button {
                Task { await network.runDiagnostics(session: session) }
            } label: {
                HStack {
                    Text(network.isProbing ? "Проверка источников…" : "Проверить доступность источников")
                    Spacer()
                    if network.isProbing { ProgressView() }
                }
            }
            .disabled(network.isProbing)
            .uxSettingInsets()

            if !network.diagnostics.isEmpty {
                UXRule()
                let available = network.diagnostics.filter { $0.status == .ok }.count
                DisclosureGroup("Доступно: \(available) из \(network.diagnostics.count)", isExpanded: $showsDiagnostics) {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(network.diagnostics) { row in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.sourceName).font(.subheadline.weight(.medium))
                                Text("\(row.status.shortLabel) · \(row.latencyMs) мс")
                                    .font(.caption).monospacedDigit()
                                    .foregroundStyle(row.status == .ok ? UXColor.muted : .orange)
                                Text(row.host).font(.caption).foregroundStyle(UXColor.muted)
                                if !row.note.isEmpty {
                                    Text(row.note).font(.caption2).foregroundStyle(UXColor.muted)
                                }
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .padding(.top, 8)
                }
                .uxSettingInsets()
            }
        }
    }
}

private struct XrayProxySettingsSection: View {
    @ObservedObject private var xray = XrayCoreService.shared
    @ObservedObject private var network = NetworkManager.shared
    let session: URLSession
    @State private var inputText = ""
    @State private var confirmClear = false

    var body: some View {
        Section {
            Toggle("Включить встроенный Xray", isOn: $xray.enabled)

            HStack {
                Text("Статус ядра")
                Spacer()
                if xray.isBusy {
                    ProgressView().controlSize(.small)
                } else {
                    Text(statusSummary)
                        .font(.caption)
                        .foregroundStyle(xray.isRunning ? .green : .secondary)
                        .lineLimit(1)
                }
            }

            Picker("Маршрутизация", selection: $xray.routingMode) {
                ForEach(XrayRoutingMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }

            NavigationLink {
                ManualRoutingSettingsView()
                    .uxSubnavigation("Ручная маршрутизация", back: "Xray и маршрутизация")
            } label: {
                HStack {
                    Text("Ручная маршрутизация")
                    Spacer()
                    let count = network.manualRouting.activeRuleCount
                    Text(count > 0 ? "Правил: \(count)" : "По умолчанию")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let err = xray.lastError, !err.isEmpty {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            Text(xray.xrayVersionText.isEmpty ? "Xray-ядро (Split Routing)" : "Xray-ядро v\(xray.xrayVersionText)")
        } footer: {
            Text("Отключите системный VPN: Kodik пойдёт напрямую, а TMDB, постеры, Torrentio, Comet и выбранные вами домены — через Xray (VLESS, VMess, Trojan, SS, XHTTP/SplitHTTP, TCP, WS, gRPC, REALITY).")
        }

        Section("Подписка и серверы Xray") {
            TextField("https://подписка или vless:// / vmess:// / trojan://", text: $inputText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)

            Button("Загрузить / Применить") {
                let submitted = inputText
                Task {
                    await xray.importInput(submitted, session: session)
                    if xray.lastError == nil { inputText = "" }
                }
            }
            .disabled(xray.isBusy || inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            if !xray.subscriptionURL.isEmpty {
                Button("Обновить подписку") {
                    Task { await xray.refreshSubscription(session: session) }
                }
                .disabled(xray.isBusy)
            }

            if !xray.nodes.isEmpty {
                ForEach(xray.nodes) { node in
                    Button {
                        xray.selectedNodeID = node.id
                        if !xray.enabled { xray.enabled = true }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(node.name)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(node.specSummary.isEmpty ? node.host : node.specSummary)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                if node.tcpLatencyMs != nil || node.connectLatencyMs != nil {
                                    HStack(spacing: 8) {
                                        if let tcp = node.tcpLatencyMs {
                                            latencyBadge(prefix: "TCP", ms: tcp, warnThreshold: 180)
                                        }
                                        if let conn = node.connectLatencyMs {
                                            latencyBadge(prefix: "Connect", ms: conn, warnThreshold: 450)
                                        }
                                    }
                                    .font(.caption2.monospacedDigit())
                                }
                            }
                            Spacer()
                            if node.id == xray.selectedNode?.id {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.blue)
                            }
                        }
                    }
                }

                Button("Пинг по TCP") {
                    Task { await xray.pingTCPNodes() }
                }
                .disabled(xray.isBusy)

                Button("Пинг по Connect (Xray)") {
                    Task { await xray.pingConnectNodes() }
                }
                .disabled(xray.isBusy)

                Button("Пинг по TCP и Connect") {
                    Task { await xray.pingAllNodes() }
                }
                .disabled(xray.isBusy)

                Button("Очистить конфиги", role: .destructive) {
                    confirmClear = true
                }
                .disabled(xray.isBusy)
            }
        }
        .alert("Удалить подписку и серверы Xray?", isPresented: $confirmClear) {
            Button("Удалить", role: .destructive) {
                xray.clearAllConfigurations()
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Встроенный Xray будет остановлен, а сохранённая подписка и список серверов удалены.")
        }
    }

    private func latencyBadge(prefix: String, ms: Int, warnThreshold: Int) -> some View {
        if ms < 0 {
            return Text("\(prefix): недоступен").foregroundStyle(.red)
        }
        return Text("\(prefix): \(ms) мс")
            .foregroundStyle(ms < warnThreshold ? Color.green : Color.orange)
    }

    private var statusSummary: String {
        if xray.isRunning, let port = xray.activeHTTPPort {
            let name = xray.selectedNode?.name ?? "Xray"
            return "Активен · 127.0.0.1:\(port) · \(name)"
        }
        return xray.enabled ? "Ожидание запуска…" : "Выключен"
    }
}

struct ManualRoutingSettingsView: View {
    @ObservedObject private var network = NetworkManager.shared
    @State private var domainInput = ""
    @State private var domainRoute: DomainRouteOverride = .proxy
    @State private var domainError: String?

    var body: some View {
        Form {
            Section {
                ForEach(ManualServiceRoute.builtIn) { service in
                    Picker(selection: binding(for: service.id)) {
                        ForEach(DomainRouteOverride.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(service.title)
                                .font(.subheadline)
                            Text(service.subtitle)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("Сервисы и источники")
            } footer: {
                Text("«Авто» следует выбранному профилю (Kodik напрямую, TMDB и торренты через Xray). «Напрямую» всегда обходит Xray; «Через Xray» принудительно направляет через ваш Xray-сервер.")
            }

            Section("Свои домены") {
                TextField("Домен (например, example.com)", text: $domainInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)

                Picker("Направление", selection: $domainRoute) {
                    Text(DomainRouteOverride.proxy.title).tag(DomainRouteOverride.proxy)
                    Text(DomainRouteOverride.direct.title).tag(DomainRouteOverride.direct)
                }
                .pickerStyle(.segmented)

                Button("Добавить домен") {
                    addCustomDomain()
                }
                .disabled(domainInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if let domainError {
                    Text(domainError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                ForEach(network.manualRouting.customRules) { rule in
                    HStack {
                        Text(rule.domain)
                            .font(.subheadline)
                        Spacer()
                        Picker("", selection: customBinding(for: rule.id)) {
                            Text(DomainRouteOverride.proxy.title).tag(DomainRouteOverride.proxy)
                            Text(DomainRouteOverride.direct.title).tag(DomainRouteOverride.direct)
                        }
                        .labelsHidden()
                    }
                }
                .onDelete { offsets in
                    network.manualRouting.customRules.remove(atOffsets: offsets)
                }
            }

            if network.manualRouting.activeRuleCount > 0 || !network.manualRouting.customRules.isEmpty {
                Section {
                    Button("Сбросить ручные правила в «Авто»", role: .destructive) {
                        network.manualRouting = ManualRoutingSettings()
                    }
                }
            }
        }
        .navigationTitle("Ручная маршрутизация")
    }

    private func binding(for serviceID: String) -> Binding<DomainRouteOverride> {
        Binding(
            get: { network.manualRouting.serviceOverrides[serviceID] ?? .auto },
            set: { newValue in
                if newValue == .auto {
                    network.manualRouting.serviceOverrides.removeValue(forKey: serviceID)
                } else {
                    network.manualRouting.serviceOverrides[serviceID] = newValue
                }
            }
        )
    }

    private func customBinding(for id: UUID) -> Binding<DomainRouteOverride> {
        Binding(
            get: { network.manualRouting.customRules.first(where: { $0.id == id })?.route ?? .proxy },
            set: { newValue in
                guard let idx = network.manualRouting.customRules.firstIndex(where: { $0.id == id }) else { return }
                network.manualRouting.customRules[idx].route = newValue
            }
        )
    }

    private func addCustomDomain() {
        domainError = nil
        guard let normalized = CustomDomainRule.normalizedDomain(from: domainInput) else {
            domainError = "Введите корректный домен, например example.com"
            return
        }
        if let existingIdx = network.manualRouting.customRules.firstIndex(where: { $0.domain == normalized }) {
            network.manualRouting.customRules[existingIdx].route = domainRoute
        } else {
            network.manualRouting.customRules.append(CustomDomainRule(id: UUID(), domain: normalized, route: domainRoute))
        }
        domainInput = ""
    }
}
