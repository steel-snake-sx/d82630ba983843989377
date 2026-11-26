import Foundation
import LibXray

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
    var latencyMs: Int?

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
/// (including XHTTP/SplitHTTP, TCP, WS, gRPC, REALITY, TLS), latency checks, and local HTTP/SOCKS5
/// loopback proxies so URLSession & StreamProxyServer can split-route per domain without NetworkExtension.
@MainActor
final class XrayCoreService: ObservableObject {
    static let shared = XrayCoreService()

    private enum StorageKeys {
        static let enabled = "xray-enabled-v1"
        static let routingMode = "xray-routing-mode-v1"
        static let selectedNodeID = "xray-selected-node-v1"
        static let keychainSubscriptionAccount = "xray-subscription-v1"
        static let keychainNodesAccount = "xray-nodes-v1"
    }

    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: StorageKeys.enabled)
            Task { await reconcileLifecycle() }
        }
    }

    @Published var routingMode: XrayRoutingMode {
        didSet {
            UserDefaults.standard.set(routingMode.rawValue, forKey: StorageKeys.routingMode)
            syncNetworkManager()
        }
    }

    @Published var subscriptionURL: String
    @Published private(set) var nodes: [XrayNode]
    @Published var selectedNodeID: UUID? {
        didSet {
            if let id = selectedNodeID {
                UserDefaults.standard.set(id.uuidString, forKey: StorageKeys.selectedNodeID)
            } else {
                UserDefaults.standard.removeObject(forKey: StorageKeys.selectedNodeID)
            }
            if enabled {
                Task { await restartIfEnabled() }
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

    private init() {
        let defaults = UserDefaults.standard
        self.enabled = defaults.bool(forKey: StorageKeys.enabled)
        self.routingMode = defaults.string(forKey: StorageKeys.routingMode)
            .flatMap(XrayRoutingMode.init(rawValue:)) ?? .smart
        self.subscriptionURL = AddonSettings.load(StorageKeys.keychainSubscriptionAccount).first ?? ""
        if let encodedNodes = AddonSettings.load(StorageKeys.keychainNodesAccount).first,
           let data = Data(base64Encoded: encodedNodes),
           let decoded = try? JSONDecoder().decode([XrayNode].self, from: data) {
            self.nodes = decoded
        } else {
            self.nodes = []
        }
        self.selectedNodeID = defaults.string(forKey: StorageKeys.selectedNodeID).flatMap(UUID.init(uuidString:))
            ?? nodes.first?.id
        self.xrayVersionText = (try? Self.fetchXrayVersion()) ?? ""
        syncNetworkManager()
    }

    func autoStartIfNeeded() async {
        guard enabled, selectedNode != nil, !isRunning else { return }
        await startSelectedNode()
    }

    func importInput(_ rawInput: String, session: URLSession) async {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            lastError = XrayServiceError.invalidInput.localizedDescription
            return
        }
        isBusy = true
        lastError = nil
        defer { isBusy = false }

        do {
            let parsedNodes: [XrayNode]
            if let subURL = httpsURL(trimmed), !Self.looksLikeShareLinks(trimmed) {
                parsedNodes = try await downloadSubscription(url: subURL, session: session)
                saveSubscriptionURL(subURL.absoluteString)
            } else {
                parsedNodes = try Self.parseNodes(fromSubscriptionText: trimmed)
                if trimmed.lowercased().hasPrefix("vless://") || trimmed.lowercased().hasPrefix("vmess://")
                    || trimmed.lowercased().hasPrefix("trojan://") || trimmed.lowercased().hasPrefix("ss://")
                    || trimmed.lowercased().hasPrefix("hy2://") || trimmed.lowercased().hasPrefix("hysteria2://") {
                    saveSubscriptionURL("")
                }
            }
            guard !parsedNodes.isEmpty else { throw XrayServiceError.noSupportedNodes }
            saveNodes(parsedNodes)
            selectedNodeID = parsedNodes.first?.id
            enabled = true
            await startSelectedNode()
        } catch {
            lastError = error.localizedDescription
            DebugDiagnosticsStore.log("Xray", "import error=\(error.localizedDescription)")
        }
    }

    func refreshSubscription(session: URLSession) async {
        guard let subURL = httpsURL(subscriptionURL) else {
            lastError = XrayServiceError.invalidSubscriptionURL.localizedDescription
            return
        }
        isBusy = true
        lastError = nil
        defer { isBusy = false }

        do {
            let fetched = try await downloadSubscription(url: subURL, session: session)
            guard !fetched.isEmpty else { throw XrayServiceError.noSupportedNodes }
            let previousName = selectedNode?.name
            saveNodes(fetched)
            if let previousName, let sameName = fetched.first(where: { $0.name == previousName }) {
                selectedNodeID = sameName.id
            } else {
                selectedNodeID = fetched.first?.id
            }
            if enabled {
                await startSelectedNode()
            }
        } catch {
            lastError = error.localizedDescription
            DebugDiagnosticsStore.log("Xray", "subscription refresh err=\(error.localizedDescription)")
        }
    }

    func clearAllConfigurations() {
        stop()
        enabled = false
        subscriptionURL = ""
        saveSubscriptionURL("")
        saveNodes([])
        selectedNodeID = nil
        lastError = nil
    }

    func pingAllNodes() async {
        guard !nodes.isEmpty else { return }
        isBusy = true
        lastError = nil
        defer { isBusy = false }

        let currentNodes = nodes
        let pings = await Task.detached(priority: .userInitiated) {
            Self.measurePingBatch(for: currentNodes)
        }.value

        var updated = nodes
        for (idx, node) in updated.enumerated() {
            if let delay = pings[node.id] {
                updated[idx].latencyMs = delay
            }
        }
        saveNodes(updated)
    }

    func startSelectedNode() async {
        guard let node = selectedNode else {
            stop()
            lastError = "Сначала добавьте подписку или ключ Xray."
            syncNetworkManager()
            return
        }
        isBusy = true
        lastError = nil
        defer { isBusy = false }

        let result = await Task.detached(priority: .userInitiated) {
            Self.startCore(for: node.rawLink)
        }.value

        switch result {
        case .success(let ports):
            activeHTTPPort = ports.http
            activeSOCKSPort = ports.socks
            isRunning = true
            lastError = nil
            DebugDiagnosticsStore.log("Xray", "started node='\(node.name)' (\(node.specSummary)) http=127.0.0.1:\(ports.http) socks=\(ports.socks)")
        case .failure(let error):
            isRunning = false
            activeHTTPPort = nil
            activeSOCKSPort = nil
            lastError = error.localizedDescription
            DebugDiagnosticsStore.log("Xray", "start failed node='\(node.name)' err=\(error.localizedDescription)")
        }
        syncNetworkManager()
    }

    func stop() {
        _ = try? Self.invokeJSON(method: "stopXray")
        isRunning = false
        activeHTTPPort = nil
        activeSOCKSPort = nil
        syncNetworkManager()
    }

    private func reconcileLifecycle() async {
        if enabled {
            await startSelectedNode()
        } else {
            stop()
        }
    }

    private func restartIfEnabled() async {
        guard enabled else { return }
        await startSelectedNode()
    }

    private func syncNetworkManager() {
        RoutedNetworkCore.shared.configureXrayRouting(
            httpPort: isRunning ? activeHTTPPort : nil,
            socksPort: isRunning ? activeSOCKSPort : nil,
            routingMode: routingMode
        )
    }

    private func saveSubscriptionURL(_ url: String) {
        subscriptionURL = url
        _ = AddonSettings.save(url.isEmpty ? [] : [url], account: StorageKeys.keychainSubscriptionAccount)
    }

    private func saveNodes(_ list: [XrayNode]) {
        nodes = list
        if list.isEmpty {
            _ = AddonSettings.save([], account: StorageKeys.keychainNodesAccount)
        } else if let data = try? JSONEncoder().encode(list) {
            _ = AddonSettings.save([data.base64EncodedString()], account: StorageKeys.keychainNodesAccount)
        }
    }

    // MARK: - Subscription & Share Link Helpers

    private func downloadSubscription(url: URL, session: URLSession) async throws -> [XrayNode] {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.httpShouldHandleCookies = false
        req.setValue("v2rayNG/1.9.0", forHTTPHeaderField: "User-Agent")
        let data: Data
        do {
            let (raw, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                throw MediaLocationError.invalidCatalog
            }
            data = raw
        } catch {
            if let proxy = RoutedNetworkCore.shared.currentProxySession() {
                let (raw, resp) = try await proxy.data(for: req)
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    throw MediaLocationError.invalidCatalog
                }
                data = raw
            } else {
                throw error
            }
        }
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
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = cleaned.count % 4
        if rem != 0 { cleaned += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters) else { return nil }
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
            guard supportedSchemes.contains(scheme) else { continue }
            nodes.append(describeNode(fromShareLink: line, scheme: scheme, index: nodes.count + 1))
        }
        if nodes.isEmpty {
            // Check if text itself is an Xray JSON config containing outbounds.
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
                    port: "",
                    latencyMs: nil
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
                return XrayNode(id: UUID(), name: label, rawLink: link, scheme: scheme, transport: net, security: tls, host: add, port: port, latencyMs: nil)
            }
        }

        let comps = URLComponents(string: link)
        let query = Dictionary(uniqueKeysWithValues: (comps?.queryItems ?? []).compactMap { item -> (String, String)? in
            guard let value = item.value else { return nil }
            return (item.name.lowercased(), value)
        })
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
            port: port,
            latencyMs: nil
        )
    }

    // MARK: - LibXray Bridge & Config Generation

    nonisolated static func buildRuntimeConfig(for shareLinkOrJSON: String, httpPort: UInt16, socksPort: UInt16) throws -> String {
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
                ["tag": "direct", "protocol": "freedom", "settings": ["domainStrategy": "UseIPv4"]],
                ["tag": "block", "protocol": "blackhole"]
            ],
            "routing": [
                "domainStrategy": "AsIs",
                "rules": [
                    [
                        "type": "field",
                        "ip": [
                            "127.0.0.0/8",
                            "10.0.0.0/8",
                            "172.16.0.0/12",
                            "192.168.0.0/16",
                            "169.254.0.0/16",
                            "::1/128",
                            "fc00::/7"
                        ],
                        "outboundTag": "direct"
                    ],
                    [
                        "type": "field",
                        "domain": [
                            "domain:kodikplayer.com",
                            "domain:aniqit.com",
                            "domain:kodik.info",
                            "domain:kodik.cc",
                            "domain:kodik.biz",
                            "domain:kodik.online",
                            "domain:solodcdn.com"
                        ],
                        "outboundTag": "direct"
                    ]
                ]
            ]
        ]
        let raw = try JSONSerialization.data(withJSONObject: config)
        guard let str = String(data: raw, encoding: .utf8) else {
            throw XrayServiceError.invalidPayload
        }
        return str
    }

    private nonisolated static func startCore(for rawLink: String) -> Result<(http: UInt16, socks: UInt16), Error> {
        do {
            let portsData = try invokeJSON(method: "getFreePorts", payload: ["count": 2])
            guard let rawPorts = portsData["ports"] as? [Int], rawPorts.count >= 2 else {
                return .failure(XrayServiceError.coreError("Не удалось выделить локальные порты для Xray."))
            }
            let httpPort = UInt16(rawPorts[0])
            let socksPort = UInt16(rawPorts[1])
            let configJSON = try buildRuntimeConfig(for: rawLink, httpPort: httpPort, socksPort: socksPort)
            _ = try? invokeJSON(method: "stopXray")
            _ = try invokeJSON(method: "runXray", payload: ["xrayJson": configJSON])
            return .success((http: httpPort, socks: socksPort))
        } catch {
            return .failure(error)
        }
    }

    private nonisolated static func measurePingBatch(for nodes: [XrayNode]) -> [UUID: Int] {
        var configs: [[String: Any]] = []
        var ids: [UUID] = []
        for node in nodes.prefix(24) {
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
                  "timeout": 4000,
                  "url": "https://www.gstatic.com/generate_204",
                  "warm": false
              ]),
              let results = resp["results"] as? [[String: Any]] else {
            return [:]
        }
        var out: [UUID: Int] = [:]
        for (idx, item) in results.enumerated() where idx < ids.count {
            let ok = item["success"] as? Bool ?? false
            let delay = item["delay"] as? Int ?? -1
            if ok && delay > 0 {
                out[ids[idx]] = delay
            }
        }
        return out
    }

    private nonisolated static func fetchXrayVersion() throws -> String {
        let data = try invokeJSON(method: "xrayVersion")
        return data["version"] as? String ?? ""
    }

    private enum InternalError: Error { case invalidPayload }

    private nonisolated static func invokeJSON(method: String, payload: [String: Any]? = nil) throws -> [String: Any] {
        var envelope: [String: Any] = ["apiVersion": 3, "method": method]
        if let payload { envelope["payload"] = payload }
        let reqData = try JSONSerialization.data(withJSONObject: envelope)
        guard let reqText = String(data: reqData, encoding: .utf8) else {
            throw XrayServiceError.coreError("Некорректный JSON-запрос к LibXray.")
        }
        let respText = LibXrayInvoke(reqText)
        guard let respData = respText.data(using: .utf8),
              let json = try JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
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
