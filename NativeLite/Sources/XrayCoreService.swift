import Combine
import Foundation
import LibXray
import Network

enum XrayRoutingMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case smart = "smart"
    case proxyBlockedAndCatalogs = "blocked_only"
    case proxyAllExceptDirect = "all_except_direct"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .smart:
            return "Умная (Kodik напрямую · TMDB/Торренты + автофоллбэк через Xray)"
        case .proxyBlockedAndCatalogs:
            return "Каталоги и заблокированные (TMDB, Постеры, Torrentio, Comet, AniLibria)"
        case .proxyAllExceptDirect:
            return "Всё через Xray (кроме Kodik и локальных потоков)"
        }
    }
}

struct XrayNode: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    var rawLink: String
    var scheme: String
    var transport: String
    var security: String
    var host: String
    var port: String
    var tcpLatencyMs: Int?
    var connectLatencyMs: Int?

    enum CodingKeys: String, CodingKey {
        case id, name, rawLink, scheme, transport, security, host, port
        case tcpLatencyMs, connectLatencyMs, latencyMs
    }

    init(
        id: UUID,
        name: String,
        rawLink: String,
        scheme: String,
        transport: String,
        security: String,
        host: String,
        port: String,
        tcpLatencyMs: Int? = nil,
        connectLatencyMs: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.rawLink = rawLink
        self.scheme = scheme
        self.transport = transport
        self.security = security
        self.host = host
        self.port = port
        self.tcpLatencyMs = tcpLatencyMs
        self.connectLatencyMs = connectLatencyMs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        rawLink = try c.decode(String.self, forKey: .rawLink)
        scheme = try c.decode(String.self, forKey: .scheme)
        transport = try c.decode(String.self, forKey: .transport)
        security = try c.decode(String.self, forKey: .security)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decode(String.self, forKey: .port)
        tcpLatencyMs = try c.decodeIfPresent(Int.self, forKey: .tcpLatencyMs)
        connectLatencyMs = try c.decodeIfPresent(Int.self, forKey: .connectLatencyMs)
            ?? c.decodeIfPresent(Int.self, forKey: .latencyMs)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(rawLink, forKey: .rawLink)
        try c.encode(scheme, forKey: .scheme)
        try c.encode(transport, forKey: .transport)
        try c.encode(security, forKey: .security)
        try c.encode(host, forKey: .host)
        try c.encode(port, forKey: .port)
        try c.encodeIfPresent(tcpLatencyMs, forKey: .tcpLatencyMs)
        try c.encodeIfPresent(connectLatencyMs, forKey: .connectLatencyMs)
    }

    var specSummary: String {
        [scheme.uppercased(), transport, security]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.lowercased() != "none" }
            .joined(separator: " · ")
    }
}

enum XrayServiceError: LocalizedError {
    case invalidInput
    case invalidSubscriptionURL
    case noSupportedNodes
    case coreError(String)

    var errorDescription: String? {
        switch self {
        case .invalidInput:
            return "Введите ссылку подписки (https://...) или ключ vless://, vmess://, trojan://, ss://."
        case .invalidSubscriptionURL:
            return "Некорректная HTTPS-ссылка подписки Xray."
        case .noSupportedNodes:
            return "Не удалось найти ни одной поддерживаемой конфигурации Xray (VLESS/VMess/Trojan/SS)."
        case .coreError(let msg):
            return msg
        }
    }
}

/// Manages in-process Xray-core (`LibXray`) lifecycle, subscription import, share-link parsing
/// (including XHTTP/SplitHTTP, TCP, WS, gRPC, REALITY, TLS), TCP + Connect latency checks,
/// and local HTTP/SOCKS5 loopback proxies so URLSession & StreamProxyServer can split-route
/// per domain without NetworkExtension.
@MainActor
final class XrayCoreService: ObservableObject {
    static let shared = XrayCoreService()

    private enum StorageKeys {
        static let enabled = "xray-enabled-v1"
        static let routingMode = "xray-routing-mode-v1"
        static let selectedNodeID = "xray-selected-node-v1"
        static let keychainSubscriptionAccount = "xray-subscription-v1"
        static let keychainNodesAccount = "xray-nodes-v1"
        static let nodesFileName = "xray-nodes-v1.json"
    }

    @Published var enabled: Bool {
        didSet {
            guard oldValue != enabled else { return }
            defaults.set(enabled, forKey: StorageKeys.enabled)
            enablementRevision &+= 1
            requestLifecycleUpdate()
        }
    }

    @Published var routingMode: XrayRoutingMode {
        didSet {
            guard oldValue != routingMode else { return }
            defaults.set(routingMode.rawValue, forKey: StorageKeys.routingMode)
            syncNetworkManager()
        }
    }

    @Published private(set) var subscriptionURL: String
    @Published private(set) var nodes: [XrayNode]
    @Published var selectedNodeID: UUID? {
        didSet {
            guard oldValue != selectedNodeID else { return }
            if let id = selectedNodeID {
                defaults.set(id.uuidString, forKey: StorageKeys.selectedNodeID)
            } else {
                defaults.removeObject(forKey: StorageKeys.selectedNodeID)
            }
            if enabled {
                requestLifecycleUpdate()
            }
        }
    }

    @Published private(set) var isRunning = false
    @Published private(set) var isBusy = false
    @Published private(set) var activeHTTPPort: UInt16?
    @Published private(set) var activeSOCKSPort: UInt16?
    @Published private(set) var xrayVersionText: String = ""
    @Published private(set) var lastError: String?

    var selectedNode: XrayNode? {
        if let selectedNodeID, let match = nodes.first(where: { $0.id == selectedNodeID }) {
            return match
        }
        return nodes.first
    }

    typealias DomainRules = [(domain: String, route: DomainRouteOverride)]
    typealias RuntimePorts = (http: UInt16, socks: UInt16)

    private let defaults: UserDefaults
    private let nodesFileURL: URL
    private let routingCore: RoutedNetworkCore
    private let saveSecret: ([String], String) -> Bool
    private let startRuntime: @Sendable (String, DomainRules, Bool) async -> Result<RuntimePorts, Error>
    private let stopRuntime: @Sendable () async -> Void

    private var operationID: UUID?
    private var enablementRevision: UInt64 = 0
    private var lifecycleRevision: UInt64 = 0
    private var lifecycleTask: Task<Void, Never>?

    private convenience init() {
        let dir = StoragePaths.appSupportDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.init(defaults: .standard,
                  nodesFileURL: dir.appendingPathComponent(StorageKeys.nodesFileName),
                  routingCore: .shared,
                  loadSecret: AddonSettings.load,
                  saveSecret: AddonSettings.save,
                  startRuntime: { link, rules, preferIPv4 in
                      await Task.detached(priority: .userInitiated) {
                          Self.startCore(for: link, domainRules: rules, preferIPv4: preferIPv4)
                      }.value
                  },
                  stopRuntime: {
                      await Task.detached { _ = try? Self.invokeJSON(method: "stopXray") }.value
                  })
        self.xrayVersionText = (try? Self.fetchXrayVersion()) ?? ""
    }

    init(
        defaults: UserDefaults,
        nodesFileURL: URL,
        routingCore: RoutedNetworkCore,
        loadSecret: (String) -> [String],
        saveSecret: @escaping ([String], String) -> Bool,
        startRuntime: @escaping @Sendable (String, DomainRules, Bool) async -> Result<RuntimePorts, Error>,
        stopRuntime: @escaping @Sendable () async -> Void
    ) {
        self.defaults = defaults
        self.nodesFileURL = nodesFileURL
        self.routingCore = routingCore
        self.saveSecret = saveSecret
        self.startRuntime = startRuntime
        self.stopRuntime = stopRuntime
        self.enabled = defaults.bool(forKey: StorageKeys.enabled)
        self.routingMode = defaults.string(forKey: StorageKeys.routingMode)
            .flatMap(XrayRoutingMode.init(rawValue:)) ?? .smart
        self.subscriptionURL = loadSecret(StorageKeys.keychainSubscriptionAccount).first ?? ""

        let restored = Self.restoreNodes(file: try? Data(contentsOf: nodesFileURL), legacy: {
            loadSecret(StorageKeys.keychainNodesAccount).first
        })
        self.nodes = restored.nodes
        if let migrated = restored.migration {
            try? Self.writeNodes(migrated, to: nodesFileURL)
        }

        let savedID = defaults.string(forKey: StorageKeys.selectedNodeID).flatMap(UUID.init(uuidString:))
        self.selectedNodeID = restored.nodes.first { $0.id == savedID }?.id ?? restored.nodes.first?.id
        syncNetworkManager()
    }

    nonisolated static func restoreNodes(file: Data?, legacy: () -> String?) -> (nodes: [XrayNode], migration: Data?) {
        let decoder = JSONDecoder()
        if let file, let nodes = try? decoder.decode([XrayNode].self, from: file) { return (nodes, nil) }
        guard let legacy = legacy(), let data = Data(base64Encoded: legacy),
              let nodes = try? decoder.decode([XrayNode].self, from: data) else { return ([], nil) }
        return (nodes, try? JSONEncoder().encode(nodes))
    }

    func autoStartIfNeeded() async {
        guard !Task.isCancelled, enabled, selectedNode != nil, !isRunning else { return }
        await (lifecycleTask ?? requestLifecycleUpdate()).value
    }

    func importInput(_ rawInput: String, session: URLSession) async {
        guard let operation = beginOperation() else { return }
        defer { endOperation(operation) }
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            lastError = XrayServiceError.invalidInput.localizedDescription
            return
        }
        let enablement = enablementRevision

        do {
            let list: [XrayNode]
            let url: String
            if let subscription = httpsURL(trimmed), !Self.looksLikeShareLinks(trimmed) {
                list = try await downloadSubscription(url: subscription, session: session)
                url = subscription.absoluteString
            } else {
                list = try Self.parseNodes(fromSubscriptionText: trimmed)
                url = ""
            }
            guard isCurrentOperation(operation) else { return }
            guard !list.isEmpty else { throw XrayServiceError.noSupportedNodes }
            try saveNodes(list, subscription: url)
            selectedNodeID = list.first?.id
            if enablementRevision == enablement { enabled = true }
            await lifecycleTask?.value
        } catch {
            if isCurrentOperation(operation) { lastError = error.localizedDescription }
        }
    }

    func refreshSubscription(session: URLSession) async {
        guard let operation = beginOperation() else { return }
        defer { endOperation(operation) }
        guard let subURL = httpsURL(subscriptionURL) else {
            lastError = XrayServiceError.invalidSubscriptionURL.localizedDescription
            return
        }
        do {
            let fetched = try await downloadSubscription(url: subURL, session: session)
            guard isCurrentOperation(operation) else { return }
            guard !fetched.isEmpty else { throw XrayServiceError.noSupportedNodes }
            let previous = selectedNode
            let refreshed = Self.reconcileSubscription(fetched, previousNodes: nodes, selected: previous)
            try saveNodes(refreshed.nodes)
            selectedNodeID = refreshed.selection
            if enabled, lifecycleTask == nil, !isRunning {
                requestLifecycleUpdate()
            }
            await lifecycleTask?.value
        } catch {
            if isCurrentOperation(operation) { lastError = error.localizedDescription }
        }
    }

    private nonisolated static func reconcileSubscription(
        _ fetched: [XrayNode], previousNodes: [XrayNode], selected: XrayNode?
    ) -> (nodes: [XrayNode], selection: UUID?) {
        var previousByLink = Dictionary(grouping: previousNodes.reversed(), by: \.rawLink)
        let nodes = fetched.map { node -> XrayNode in
            guard let previous = previousByLink[node.rawLink]?.popLast() else { return node }
            return previous
        }
        if let selected {
            if nodes.contains(where: { $0.id == selected.id }) { return (nodes, selected.id) }
            if let sameLink = nodes.first(where: { $0.rawLink == selected.rawLink }) { return (nodes, sameLink.id) }
            let sameName = nodes.filter { $0.name == selected.name }
            if sameName.count == 1 { return (nodes, sameName[0].id) }
        }
        return (nodes, nodes.first?.id)
    }

    func clearAllConfigurations() {
        operationID = nil
        updateBusyState()
        do {
            try saveNodes([], subscription: "")
            enabled = false
            selectedNodeID = nil
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func beginOperation() -> UUID? {
        guard operationID == nil, !Task.isCancelled else { return nil }
        let id = UUID()
        operationID = id
        lastError = nil
        updateBusyState()
        return id
    }

    private func isCurrentOperation(_ id: UUID) -> Bool {
        operationID == id && !Task.isCancelled
    }

    private func endOperation(_ id: UUID) {
        guard operationID == id else { return }
        operationID = nil
        updateBusyState()
    }

    private func updateBusyState() {
        isBusy = operationID != nil || lifecycleTask != nil
    }

    func pingTCPNodes() async {
        await pingNodes(tcp: true, connect: false)
    }

    func pingConnectNodes() async {
        await pingNodes(tcp: false, connect: true)
    }

    func pingAllNodes() async {
        await pingNodes(tcp: true, connect: true)
    }

    private func pingNodes(tcp: Bool, connect: Bool) async {
        guard !nodes.isEmpty, let operation = beginOperation() else { return }
        defer { endOperation(operation) }
        let currentNodes = nodes
        let tcpPings = tcp ? await Self.measureTCPBatch(for: currentNodes) : [:]
        guard isCurrentOperation(operation) else { return }
        var connectPings: [UUID: Int] = [:]
        if connect {
            connectPings = await Task.detached(priority: .userInitiated) {
                Self.measureConnectBatch(for: currentNodes)
            }.value
        }
        guard isCurrentOperation(operation) else { return }
        let updated = currentNodes.map { node in
            var result = node
            result.tcpLatencyMs = tcpPings[node.id] ?? node.tcpLatencyMs
            result.connectLatencyMs = connectPings[node.id] ?? node.connectLatencyMs
            return result
        }
        do {
            try saveNodes(updated)
        } catch {
            lastError = error.localizedDescription
        }
    }

    func applyManualRoutingUpdate() {
        if enabled, selectedNode != nil {
            requestLifecycleUpdate()
        }
    }

    @discardableResult
    private func requestLifecycleUpdate() -> Task<Void, Never> {
        lifecycleRevision &+= 1
        isRunning = false
        activeHTTPPort = nil
        activeSOCKSPort = nil
        syncNetworkManager()
        if let lifecycleTask { return lifecycleTask }
        let task = Task { await self.runLifecycle() }
        lifecycleTask = task
        updateBusyState()
        return task
    }

    private func runLifecycle() async {
        defer {
            lifecycleTask = nil
            updateBusyState()
        }
        while true {
            let revision = lifecycleRevision
            await stopRuntime()
            guard revision == lifecycleRevision else { continue }
            guard enabled else { return }
            guard let node = selectedNode else {
                lastError = "Сначала добавьте подписку или ключ Xray."
                return
            }
            let preferIPv4 = NetworkSettings.load(from: defaults).preferIPv4
            let result = await startRuntime(node.rawLink, routingCore.xrayDomainRoutingRules(), preferIPv4)
            guard revision == lifecycleRevision else { continue }
            switch result {
            case .success(let ports):
                activeHTTPPort = ports.http
                activeSOCKSPort = ports.socks
                isRunning = true
                lastError = nil
                DebugDiagnosticsStore.log("Xray", "Ядро запущено: HTTP \(ports.http), SOCKS \(ports.socks)")
            case .failure(let error):
                lastError = error.localizedDescription
                DebugDiagnosticsStore.log("Xray", "Не удалось запустить ядро.")
            }
            syncNetworkManager()
            return
        }
    }

    private func syncNetworkManager() {
        routingCore.configureXrayRouting(
            httpPort: isRunning ? activeHTTPPort : nil,
            routingMode: routingMode
        )
    }

    private nonisolated static func writeNodes(_ data: Data, to file: URL) throws {
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func saveNodes(_ list: [XrayNode], subscription: String? = nil) throws {
        let data = try JSONEncoder().encode(list)
        let newSubscription = subscription.flatMap { $0 != subscriptionURL || list.isEmpty ? $0 : nil }
        let previousData = newSubscription == nil ? nil : (try? Data(contentsOf: nodesFileURL))
        try Self.writeNodes(data, to: nodesFileURL)
        if let newSubscription {
            guard saveSecret(newSubscription.isEmpty ? [] : [newSubscription], StorageKeys.keychainSubscriptionAccount) else {
                if let previousData {
                    try Self.writeNodes(previousData, to: nodesFileURL)
                } else {
                    try FileManager.default.removeItem(at: nodesFileURL)
                }
                throw XrayServiceError.coreError("Не удалось сохранить ссылку подписки Xray в связке ключей.")
            }
            subscriptionURL = newSubscription
        }
        nodes = list
        // An empty file remains authoritative if a legacy Keychain backup cannot be cleared.
        _ = saveSecret(list.isEmpty ? [] : [data.base64EncodedString()], StorageKeys.keychainNodesAccount)
    }

    // MARK: - Subscription & Share Link Helpers

    private func downloadSubscription(url: URL, session: URLSession) async throws -> [XrayNode] {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.httpShouldHandleCookies = false
        req.setValue("v2rayNG/1.9.0", forHTTPHeaderField: "User-Agent")
        let delegate = XraySubscriptionRedirectDelegate()
        let limit = 4 * 1024 * 1024
        let data: Data
        if session === NetworkManager.sourceSession {
            data = try await routingCore.routedHTTPSData(request: req, limit: limit, delegate: delegate)
        } else {
            data = try await RoutedNetworkCore.httpsData(session: session, request: req, limit: limit, delegate: delegate)
        }
        try Task.checkCancellation()
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else {
            throw XrayServiceError.noSupportedNodes
        }
        return try Self.parseNodes(fromSubscriptionText: text)
    }

    nonisolated static func looksLikeShareLinks(_ text: String) -> Bool {
        text.components(separatedBy: .newlines).contains { rawLine in
            let lower = rawLine.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return lower.hasPrefix("vless://") || lower.hasPrefix("vmess://")
                || lower.hasPrefix("trojan://") || lower.hasPrefix("ss://")
                || lower.hasPrefix("hy2://") || lower.hasPrefix("hysteria2://")
        }
    }

    nonisolated static func decodeBase64Flexible(_ raw: String) -> String? {
        var cleaned = raw
            .filter { !$0.isWhitespace }
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = cleaned.count % 4
        if rem != 0 { cleaned += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: cleaned) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    nonisolated static func parseNodes(fromSubscriptionText raw: String) throws -> [XrayNode] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var decodedText = trimmed
        if !looksLikeShareLinks(decodedText), !decodedText.hasPrefix("{") {
            if let libDecoded = try? invokeJSON(method: "decodeSubscriptionText", payload: ["text": decodedText]),
               let text = libDecoded["text"] as? String, !text.isEmpty {
                decodedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if !looksLikeShareLinks(decodedText), !decodedText.hasPrefix("{"),
           let swiftDecoded = decodeBase64Flexible(decodedText) {
            decodedText = swiftDecoded.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let supportedSchemes: Set<String> = ["vless", "vmess", "trojan", "ss", "hy2", "hysteria2"]
        var nodes: [XrayNode] = []
        for rawLine in decodedText.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                  let colonSlash = line.range(of: "://") else { continue }
            let scheme = String(line[..<colonSlash.lowerBound]).lowercased()
            guard supportedSchemes.contains(scheme), colonSlash.upperBound < line.endIndex else { continue }
            nodes.append(describeNode(fromShareLink: line, scheme: scheme, index: nodes.count + 1))
        }
        if nodes.isEmpty {
            if decodedText.hasPrefix("{"),
               let data = decodedText.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let outbounds = json["outbounds"] as? [[String: Any]],
               !outbounds.isEmpty {
                nodes.append(XrayNode(
                    id: UUID(),
                    name: "Xray JSON конфиг",
                    rawLink: decodedText,
                    scheme: "json",
                    transport: "custom",
                    security: "",
                    host: "custom",
                    port: ""
                ))
            }
        }
        guard !nodes.isEmpty else { throw XrayServiceError.noSupportedNodes }
        return nodes
    }

    nonisolated static func describeNode(fromShareLink link: String, scheme: String, index: Int) -> XrayNode {
        if scheme == "vmess" {
            let payload = String(link.dropFirst("vmess://".count))
                .split(separator: "#", maxSplits: 1)
                .first
                .map(String.init) ?? ""
            if let jsonStr = decodeBase64Flexible(payload),
               let data = jsonStr.data(using: .utf8),
               let map = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let ps = (map["ps"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let add = map["add"] as? String ?? ""
                let port = map["port"].map { "\($0)" } ?? ""
                let net = (map["net"] as? String) ?? "tcp"
                let tls = (map["tls"] as? String) ?? ""
                let label = !ps.isEmpty ? ps : (!add.isEmpty ? "\(add):\(port)" : "VMess #\(index)")
                return XrayNode(id: UUID(), name: label, rawLink: link, scheme: scheme, transport: net, security: tls, host: add, port: port)
            }
        }

        let comps = URLComponents(string: link)
        let query = (comps?.queryItems ?? []).reduce(into: [String: String]()) { fields, item in
            let key = item.name.lowercased()
            if fields[key] == nil, let value = item.value { fields[key] = value }
        }
        let host = comps?.host ?? ""
        let port = comps?.port.map(String.init) ?? ""
        let fragment = comps?.fragment?.removingPercentEncoding?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let transport = query["type"] ?? "tcp"
        let security = query["security"] ?? ""
        let label = !fragment.isEmpty ? fragment : (!host.isEmpty ? "\(host):\(port)" : "\(scheme.uppercased()) #\(index)")
        return XrayNode(
            id: UUID(),
            name: label,
            rawLink: link,
            scheme: scheme,
            transport: transport,
            security: security,
            host: host,
            port: port
        )
    }

    // MARK: - LibXray Bridge & Config Generation

    nonisolated static func buildRuntimeConfig(
        for shareLinkOrJSON: String,
        httpPort: UInt16,
        socksPort: UInt16,
        domainRules: DomainRules = [],
        preferIPv4: Bool = true
    ) throws -> String {
        let proxyOutbound: [String: Any]
        let trimmed = shareLinkOrJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"),
           let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let outbounds = obj["outbounds"] as? [[String: Any]],
           var first = outbounds.first(where: {
               let proto = ($0["protocol"] as? String ?? "").lowercased()
               return proto != "freedom" && proto != "blackhole"
           }) ?? outbounds.first {
            first["tag"] = "proxy"
            proxyOutbound = first
        } else {
            let converted = try invokeJSON(method: "convertShareLinksToXrayJson", payload: ["text": trimmed])
            guard let outbounds = converted["outbounds"] as? [[String: Any]],
                  var first = outbounds.first else {
                throw XrayServiceError.coreError("Не удалось преобразовать ссылку в конфигурацию Xray.")
            }
            first["tag"] = "proxy"
            proxyOutbound = first
        }

        var rules: [[String: Any]] = [
            [
                "type": "field",
                "ip": [
                    "0.0.0.0/8",
                    "127.0.0.0/8",
                    "10.0.0.0/8",
                    "172.16.0.0/12",
                    "192.168.0.0/16",
                    "169.254.0.0/16",
                    "::/128",
                    "::1/128",
                    "fc00::/7",
                    "fe80::/10"
                ],
                "outboundTag": "direct"
            ],
            [
                "type": "field",
                "domain": ["domain:localhost", "domain:local"],
                "outboundTag": "direct"
            ]
        ]
        for rule in domainRules where rule.route != .auto {
            rules.append([
                "type": "field",
                "domain": ["domain:\(rule.domain)"],
                "outboundTag": rule.route.rawValue
            ])
        }
        rules.append([
            "type": "field",
            "domain": RoutedNetworkCore.alwaysDirectSuffixes.map { "domain:\($0)" },
            "outboundTag": "direct"
        ])

        let config: [String: Any] = [
            "log": ["loglevel": "warning"],
            "inbounds": [
                [
                    "tag": "socks-in",
                    "listen": "127.0.0.1",
                    "port": Int(socksPort),
                    "protocol": "socks",
                    "settings": ["auth": "noauth", "udp": true],
                    "sniffing": ["enabled": true, "destOverride": ["http", "tls", "quic"]]
                ],
                [
                    "tag": "http-in",
                    "listen": "127.0.0.1",
                    "port": Int(httpPort),
                    "protocol": "http",
                    "sniffing": ["enabled": true, "destOverride": ["http", "tls"]]
                ]
            ],
            "outbounds": [
                proxyOutbound,
                ["tag": "direct", "protocol": "freedom", "settings": ["domainStrategy": preferIPv4 ? "UseIPv4" : "AsIs"]],
                ["tag": "block", "protocol": "blackhole"]
            ],
            "routing": [
                "domainStrategy": "AsIs",
                "rules": rules
            ]
        ]
        let raw = try JSONSerialization.data(withJSONObject: config)
        guard let str = String(data: raw, encoding: .utf8) else {
            throw XrayServiceError.invalidPayload
        }
        return str
    }

    private nonisolated static func startCore(
        for rawLink: String,
        domainRules: DomainRules,
        preferIPv4: Bool
    ) -> Result<RuntimePorts, Error> {
        do {
            let portsData = try invokeJSON(method: "getFreePorts", payload: ["count": 2])
            guard let rawPorts = portsData["ports"] as? [Int], rawPorts.count >= 2,
                  let httpPort = UInt16(exactly: rawPorts[0]), httpPort > 0,
                  let socksPort = UInt16(exactly: rawPorts[1]), socksPort > 0, socksPort != httpPort else {
                return .failure(XrayServiceError.coreError("Не удалось выделить локальные порты для Xray."))
            }
            let configJSON = try buildRuntimeConfig(
                for: rawLink,
                httpPort: httpPort,
                socksPort: socksPort,
                domainRules: domainRules,
                preferIPv4: preferIPv4
            )
            _ = try invokeJSON(method: "runXray", payload: ["xrayJson": configJSON])
            return .success((http: httpPort, socks: socksPort))
        } catch {
            return .failure(error)
        }
    }

    // MARK: - TCP Ping & Connect (Xray) Ping

    nonisolated static func measureTCPBatch(for nodes: [XrayNode]) async -> [UUID: Int] {
        await measureTCPBatch(for: nodes) { node in
            await measureSingleTCP(host: node.host, portString: node.port)
        }
    }

    nonisolated static func measureTCPBatch(
        for nodes: [XrayNode], probe: @escaping @Sendable (XrayNode) async -> Int
    ) async -> [UUID: Int] {
        let concurrency = 12
        var remaining = nodes.dropFirst(concurrency).makeIterator()
        var results: [UUID: Int] = nodes.reduce(into: [:]) { $0[$1.id] = -1 }
        await withTaskGroup(of: (UUID, Int).self) { group in
            for node in nodes.prefix(concurrency) {
                guard !Task.isCancelled, group.addTaskUnlessCancelled(operation: {
                    (node.id, Task.isCancelled ? -1 : await probe(node))
                }) else { break }
            }
            for await (id, ms) in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                results[id] = ms
                if let node = remaining.next() {
                    _ = group.addTaskUnlessCancelled { (node.id, Task.isCancelled ? -1 : await probe(node)) }
                }
            }
        }
        return results
    }

    private nonisolated static func measureSingleTCP(host: String, portString: String) async -> Int {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Task.isCancelled, !trimmedHost.isEmpty,
              let portInt = UInt16(portString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let port = NWEndpoint.Port(rawValue: portInt) else {
            return -1
        }
        return await XrayTCPProbe(host: NWEndpoint.Host(trimmedHost), port: port).run()
    }

    private nonisolated static func measureConnectBatch(for nodes: [XrayNode]) -> [UUID: Int] {
        var out: [UUID: Int] = [:]
        // Process in batches of 12 to keep Xray probe memory predictable on mobile devices.
        for chunkStart in stride(from: 0, to: nodes.count, by: 12) {
            let chunk = Array(nodes[chunkStart..<min(chunkStart + 12, nodes.count)])
            var configs: [[String: Any]] = []
            var ids: [UUID] = []
            for node in chunk {
                if var converted = try? invokeJSON(method: "convertShareLinksToXrayJson", payload: ["text": node.rawLink]),
                   var outbounds = converted["outbounds"] as? [[String: Any]],
                   var first = outbounds.first {
                    first["tag"] = "proxy"
                    outbounds[0] = first
                    converted["outbounds"] = outbounds
                    if let data = try? JSONSerialization.data(withJSONObject: converted),
                       let jsonStr = String(data: data, encoding: .utf8) {
                        configs.append(["xrayJson": jsonStr, "outboundTag": "proxy"])
                        ids.append(node.id)
                    }
                }
            }
            guard !configs.isEmpty,
                  let resp = try? invokeJSON(method: "pingBatch", payload: [
                      "configs": configs,
                      "timeout": 4500,
                      "url": "https://www.gstatic.com/generate_204",
                      "warm": false
                  ]),
                  let results = resp["results"] as? [[String: Any]] else {
                for id in ids { out[id] = -1 }
                continue
            }
            for (idx, item) in results.enumerated() where idx < ids.count {
                let ok = item["success"] as? Bool ?? false
                let delay = item["delay"] as? Int ?? -1
                out[ids[idx]] = (ok && delay > 0) ? delay : -1
            }
        }
        return out
    }

    private nonisolated static func fetchXrayVersion() throws -> String {
        let data = try invokeJSON(method: "xrayVersion")
        return data["version"] as? String ?? ""
    }

    private nonisolated static func invokeJSON(method: String, payload: [String: Any]? = nil) throws -> [String: Any] {
        var envelope: [String: Any] = ["apiVersion": 3, "method": method]
        if let payload { envelope["payload"] = payload }
        let reqData = try JSONSerialization.data(withJSONObject: envelope)
        guard let reqText = String(data: reqData, encoding: .utf8) else {
            throw XrayServiceError.coreError("Некорректный JSON-запрос к LibXray.")
        }
        let respText = LibXrayInvoke(reqText)
        guard let respData = respText.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
            throw XrayServiceError.coreError("Некорректный ответ ядра Xray.")
        }
        let ok = json["success"] as? Bool ?? false
        if !ok {
            let err = json["error"] as? String ?? "Ошибка Xray"
            throw XrayServiceError.coreError(err)
        }
        return json["data"] as? [String: Any] ?? [:]
    }
}

private extension XrayServiceError {
    static var invalidPayload: Self { .coreError("Не удалось закодировать запрос Xray.") }
}

private final class XrayTCPProbe: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.steelsnake.ilampa.xray.tcpping")
    private let connection: NWConnection
    private var continuation: CheckedContinuation<Int, Never>?
    private var timeout: DispatchWorkItem?
    private var finished = false

    init(host: NWEndpoint.Host, port: NWEndpoint.Port) {
        connection = NWConnection(host: host, port: port, using: .tcp)
    }

    func run() async -> Int {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    guard !self.finished else {
                        continuation.resume(returning: -1)
                        return
                    }
                    self.continuation = continuation
                    let started = DispatchTime.now()
                    self.connection.stateUpdateHandler = { [weak self] state in
                        switch state {
                        case .ready:
                            let elapsed = DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds
                            self?.finish(max(1, Int(elapsed / 1_000_000)))
                        case .failed, .cancelled:
                            self?.finish(-1)
                        default:
                            break
                        }
                    }
                    self.connection.start(queue: self.queue)
                    let timeout = DispatchWorkItem { [weak self] in self?.finish(-1) }
                    self.timeout = timeout
                    self.queue.asyncAfter(deadline: started + 3.5, execute: timeout)
                }
            }
        } onCancel: {
            self.queue.async { self.finish(-1) }
        }
    }

    // State changes, cancellation, and the deadline all finish on the connection queue.
    private func finish(_ latency: Int) {
        guard !finished else { return }
        finished = true
        timeout?.cancel()
        timeout = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation?.resume(returning: latency)
        continuation = nil
    }
}

private final class XraySubscriptionRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let isHTTPS = request.url.flatMap { httpsURL($0.absoluteString) } != nil
        completionHandler(isHTTPS ? request : nil)
    }
}
