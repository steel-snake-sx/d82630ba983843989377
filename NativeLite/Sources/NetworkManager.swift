import Foundation
import Network
import SwiftUI

enum NetworkDNSMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case automatic = "auto"
    case system = "system"
    case googleDoH = "google"
    case adGuardDoH = "adguard"
    case cloudflareDoH = "cloudflare"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: return "Автоматически (рекомендуется)"
        case .system: return "Системный DNS"
        case .googleDoH: return "Google DoH (dns.google)"
        case .adGuardDoH: return "AdGuard DoH"
        case .cloudflareDoH: return "Cloudflare DoH (1.1.1.1)"
        }
    }

    var dohEndpoint: String? {
        switch self {
        case .automatic, .system: return nil
        case .googleDoH: return "https://dns.google/dns-query"
        case .adGuardDoH: return "https://dns.adguard-dns.com/dns-query"
        case .cloudflareDoH: return "https://cloudflare-dns.com/dns-query"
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
        case .connectionReset: return "Сброс соединения (TCP/TLS)"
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
            case NSURLErrorNetworkConnectionLost:
                return .connectionReset
            case NSURLErrorTimedOut:
                return .timeout
            case NSURLErrorCannotConnectToHost:
                return .other("Не удалось подключиться к серверу")
            default:
                break
            }
        }
        return .other(error.localizedDescription)
    }
}

struct NetworkSettings: Codable, Equatable, Sendable {
    static let storageKey = "network-settings-v1"
    var dnsMode: NetworkDNSMode = .automatic
    var preferIPv4: Bool = true
    var sourcePreferredHosts: [String: String] = [:]
    var cachedDoHProvider: NetworkDNSMode? = nil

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

/// Manages encrypted DNS (`NWParameters.PrivacyContext` + DoH JSON resolution),
/// per-source working host memory, HTTP header rules for streaming engines,
/// and live connectivity diagnostics without compromising TLS verification.
@MainActor
final class NetworkManager: ObservableObject {
    static let shared = NetworkManager()
    nonisolated static let sourceSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 25
        return URLSession(configuration: configuration)
    }()

    @Published var settings: NetworkSettings {
        didSet {
            settings.save()
            applyPrivacyContext()
        }
    }

    @Published private(set) var diagnostics: [SourceDiagnosticProbe] = []
    @Published private(set) var isProbing = false
    @Published private(set) var activeDoHStatus: String = "Не проверено"

    private let dohSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        cfg.timeoutIntervalForResource = 5
        return URLSession(configuration: cfg)
    }()

    private init() {
        self.settings = NetworkSettings.load()
        applyPrivacyContext()
    }

    func applyPrivacyContext() {
        let mode = settings.dnsMode
        let selectedEndpoint: String? = {
            switch mode {
            case .system: return nil
            case .automatic: return settings.cachedDoHProvider?.dohEndpoint ?? "https://dns.google/dns-query"
            case .googleDoH, .adGuardDoH, .cloudflareDoH: return mode.dohEndpoint
            }
        }()

        if let urlStr = selectedEndpoint, let url = URL(string: urlStr) {
            NWParameters.PrivacyContext.default.requireEncryptedNameResolution(
                false,
                fallbackResolver: .https(url, serverAddresses: [])
            )
            activeDoHStatus = mode == .automatic ? "Авто (\(url.host ?? "DoH"))" : (url.host ?? "DoH")
        } else {
            NWParameters.PrivacyContext.default.requireEncryptedNameResolution(false, fallbackResolver: nil)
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
        settings.sourcePreferredHosts.removeAll()
        settings.cachedDoHProvider = nil
        Task { await OnlineSessionCache.shared.clearRouteFailures() }
        DebugDiagnosticsStore.log("Сеть", "Кэш рабочих маршрутов и DoH сброшен.")
    }

    /// Resolves A records via JSON DoH providers, ignoring spoofed loopback `127.0.0.x` records.
    nonisolated func resolveHostViaDoH(_ host: String) async -> [String] {
        let providers = [
            "https://dns.google/resolve",
            "https://dns.adguard-dns.com/resolve",
            "https://cloudflare-dns.com/dns-query"
        ]
        for ep in providers {
            guard var parts = URLComponents(string: ep) else { continue }
            parts.queryItems = [
                .init(name: "name", value: host),
                .init(name: "type", value: "A")
            ]
            guard let url = parts.url else { continue }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
            req.setValue("application/dns-json", forHTTPHeaderField: "Accept")
            guard let (data, resp) = try? await dohSession.data(for: req),
                  let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let answers = json["Answer"] as? [[String: Any]] else {
                continue
            }
            let ips = answers.compactMap { ans -> String? in
                guard (ans["type"] as? Int) == 1, let ip = ans["data"] as? String else { return nil }
                if ip.hasPrefix("127.") || ip == "0.0.0.0" { return nil }
                return ip
            }
            if !ips.isEmpty { return ips }
        }
        return []
    }

    /// Probes all core media sources + DoH endpoints and records concrete diagnostics.
    func runDiagnostics(session: URLSession) async {
        guard !isProbing else { return }
        isProbing = true
        defer { isProbing = false }

        // Probe reachable DoH server for Automatic mode
        let dohCandidates: [(NetworkDNSMode, String)] = [
            (.googleDoH, "https://dns.google/resolve?name=shikimori.io&type=A"),
            (.adGuardDoH, "https://dns.adguard-dns.com/resolve?name=shikimori.io&type=A"),
            (.cloudflareDoH, "https://cloudflare-dns.com/dns-query?name=shikimori.io&type=A")
        ]
        var detectedDoH: NetworkDNSMode?
        for (mode, probeURL) in dohCandidates {
            guard let u = URL(string: probeURL) else { continue }
            var r = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
            r.setValue("application/dns-json", forHTTPHeaderField: "Accept")
            if let (_, resp) = try? await dohSession.data(for: r),
               let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                detectedDoH = mode
                break
            }
        }
        if settings.dnsMode == .automatic {
            settings.cachedDoHProvider = detectedDoH
        }

        let targets: [(name: String, host: String, url: String, note: String)] = [
            ("CDN VideoHub", "plapi.cdnvideohub.com", "https://plapi.cdnvideohub.com/api/v1/player/sv/playlist?pub=12&aggr=imdb&id=tt0120689", "Прямой CDN РФ"),
            ("Kodik", "kodikplayer.com", "https://kodikplayer.com/", "Без VPN (СНГ IP)"),
            ("HDRezka (hdrzk.org)", "hdrzk.org", "https://hdrzk.org/", "Основное зеркало"),
            ("HDRezka (rezka.ag)", "rezka.ag", "https://rezka.ag/", "Резервное зеркало"),
            ("AniLibria API", "anilibria.top", "https://anilibria.top/api/v1/anime/releases/latest?limit=1", "За Cloudflare"),
            ("AniLibria CDN", "cache1.libria.fun", "https://cache1.libria.fun/", "Прямой узел стримов"),
            ("Anixart", "api-s.anixsekai.com", "https://api-s.anixsekai.com/config/urls", "Основной API"),
            ("JacRed (Торренты)", "jr.maxvol.pro", "https://jr.maxvol.pro/api/v1.0/torrents?search=Frieren", "Доступен без VPN"),
            ("Torrentio (Stremio)", "torrentio.strem.fun", "https://torrentio.strem.fun/manifest.json", "За Cloudflare"),
            ("Shikimori", "shikimori.io", "https://shikimori.io/", "Каталог аниме"),
            ("TMDB", "api.themoviedb.org", "https://api.themoviedb.org/3/configuration", "Метаданные и постеры")
        ]

        var results: [SourceDiagnosticProbe] = []
        await withTaskGroup(of: (Int, SourceDiagnosticProbe).self) { group in
            for (idx, t) in targets.enumerated() {
                group.addTask {
                    let start = Date()
                    guard let url = URL(string: t.url) else {
                        return (idx, SourceDiagnosticProbe(sourceName: t.name, host: t.host, status: .other("Bad URL"), latencyMs: 0, note: t.note))
                    }
                    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
                    req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
                    if t.host == "hdrzk.org" {
                        req.setValue("1", forHTTPHeaderField: "X-Hdrezka-Android-App")
                        req.setValue("2.2.2", forHTTPHeaderField: "X-Hdrezka-Android-App-Version")
                    }
                    do {
                        let (_, resp) = try await session.data(for: req)
                        let ms = Int(Date().timeIntervalSince(start) * 1000)
                        if let http = resp as? HTTPURLResponse {
                            let status: NetworkFailureKind = (200...399).contains(http.statusCode) || http.statusCode == 401 || http.statusCode == 404
                                ? .ok : (http.statusCode == 403 ? .antiBotOrGeo : .httpError(http.statusCode))
                            return (idx, SourceDiagnosticProbe(sourceName: t.name, host: t.host, status: status, latencyMs: ms, note: "HTTP \(http.statusCode) · \(t.note)"))
                        }
                        return (idx, SourceDiagnosticProbe(sourceName: t.name, host: t.host, status: .ok, latencyMs: ms, note: t.note))
                    } catch {
                        let ms = Int(Date().timeIntervalSince(start) * 1000)
                        var kind = NetworkFailureKind.classify(error)
                        if kind == .dnsBlocked || kind == .other(error.localizedDescription) {
                            let ips = await self.resolveHostViaDoH(t.host)
                            if ips.isEmpty {
                                kind = .dnsBlocked
                            }
                        }
                        DebugDiagnosticsStore.log("Сеть", "probe=\(t.name) domain=\(t.host) error=\(kind.shortLabel) (\(ms)ms)")
                        return (idx, SourceDiagnosticProbe(sourceName: t.name, host: t.host, status: kind, latencyMs: ms, note: t.note))
                    }
                }
            }
            var ordered: [(Int, SourceDiagnosticProbe)] = []
            for await item in group { ordered.append(item) }
            results = ordered.sorted { $0.0 < $1.0 }.map(\.1)
        }
        diagnostics = results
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
    let session: URLSession

    var body: some View {
        Form {
            modeSection
            optionsSection
            diagnosticsSection
        }
        .navigationTitle("Сеть")
        .onAppear {
            if network.diagnostics.isEmpty {
                Task { await network.runDiagnostics(session: session) }
            }
        }
    }

    private var modeSection: some View {
        Section {
            Picker("DNS / Маршрутизация", selection: $network.settings.dnsMode) {
                ForEach(NetworkDNSMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            LabeledContent("Активный резолвер", value: network.activeDoHStatus)
        } header: {
            Text("Зашифрованный DNS (DoH)")
        } footer: {
            Text("В автоматическом режиме используется встроенный DoH через iOS Network PrivacyContext. Зашифрованный DNS обходит подмену DNS (например, 127.0.0.1), но не изменяет внешний IP при блокировке по IP/TLS.")
        }
    }

    private var optionsSection: some View {
        Section {
            Toggle("Предпочитать IPv4", isOn: $network.settings.preferIPv4)
            Button("Сбросить кэш рабочих доменов", role: .destructive) {
                network.resetRouteMemory()
            }
        }
    }

    private var diagnosticsSection: some View {
        Section {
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

            ForEach(network.diagnostics) { row in
                HStack(alignment: .top, spacing: 10) {
                    Circle()
                        .fill(row.status == .ok ? Color.green : Color.orange)
                        .frame(width: 9, height: 9)
                        .padding(.top, 5)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(row.sourceName).font(.subheadline.weight(.medium))
                            Spacer()
                            Text("\(row.latencyMs) мс")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Text("\(row.host) · \(row.status.shortLabel)")
                            .font(.caption)
                            .foregroundStyle(row.status == .ok ? Color.secondary : Color.orange)
                        Text(row.note)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("Диагностика без/с VPN")
        }
    }
}
