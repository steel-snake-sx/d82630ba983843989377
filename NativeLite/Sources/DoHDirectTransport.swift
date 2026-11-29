import Foundation
import Network
import Security

/// Fallback HTTPS transport over `Network.framework` (`NWConnection`) that resolves public
/// hostnames via DoH JSON (ignoring poisoned loopback/private answers) and connects to the
/// resolved public IP while preserving TLS SNI and strict X.509 certificate hostname verification.
final class DoHDirectTransport: @unchecked Sendable {
    static let shared = DoHDirectTransport()

    private struct CacheEntry {
        let ips: [String]
        let expiresAt: Date
    }

    private let lock = NSLock()
    private var ipCache: [String: CacheEntry] = [:]
    private var poisonedHosts: Set<String> = []
    private var lastHealthyProvider: NetworkDNSMode?

    private static let dohSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        cfg.timeoutIntervalForResource = 5
        return URLSession(configuration: cfg)
    }()

    init() {}

    func isKnownPoisoned(host: String) -> Bool {
        let normalized = Self.normalizedHost(host)
        lock.lock()
        let result = poisonedHosts.contains(normalized)
        lock.unlock()
        return result
    }

    func markPoisoned(host: String) {
        let normalized = Self.normalizedHost(host)
        guard !normalized.isEmpty else { return }
        lock.lock()
        poisonedHosts.insert(normalized)
        lock.unlock()
    }

    func resetCache() {
        lock.lock()
        ipCache.removeAll()
        poisonedHosts.removeAll()
        lastHealthyProvider = nil
        lock.unlock()
    }

    nonisolated static func canFallback(for error: Error, url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let rawHost = url.host else { return false }
        let host = normalizedHost(rawHost)
        guard host.contains("."),
              !RoutedNetworkCore.isLocalHost(host),
              IPv4Address(host) == nil,
              IPv6Address(host) == nil else { return false }
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return false }
        switch ns.code {
        case NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            return true
        default:
            return false
        }
    }

    func fetch(request: URLRequest, maximumBytes: Int = 8 * 1024 * 1024,
               allowsRedirects: Bool = true) async throws -> (Data, HTTPURLResponse) {
        var currentRequest = request
        for _ in 0..<4 {
            try Task.checkCancellation()
            guard let url = currentRequest.url,
                  let rawHost = url.host else { throw MediaLocationError.invalidURL }
            let host = Self.normalizedHost(rawHost)
            let ips = try await resolvePublicIPv4s(for: host)
            var lastError: Error = URLError(.cannotConnectToHost)
            for ip in ips {
                try Task.checkCancellation()
                do {
                    let (data, http) = try await performHTTPRequest(currentRequest, url: url, host: host, ip: ip, maximumBytes: maximumBytes)
                    if allowsRedirects,
                       (300...399).contains(http.statusCode),
                       let location = http.value(forHTTPHeaderField: "Location"),
                       let nextURL = URL(string: location, relativeTo: url)?.absoluteURL,
                       httpsURL(nextURL.absoluteString) != nil {
                        var redirected = currentRequest
                        redirected.url = nextURL
                        currentRequest = redirected
                        break
                    }
                    markPoisoned(host: host)
                    return (data, http)
                } catch {
                    lastError = error
                }
            }
            if let nextURL = currentRequest.url, nextURL != url {
                continue
            }
            throw lastError
        }
        throw URLError(.httpTooManyRedirects)
    }

    private func cachedIPs(for normalized: String) -> (ips: [String]?, preferred: NetworkDNSMode?) {
        lock.lock()
        defer { lock.unlock() }
        let ips = (ipCache[normalized]?.expiresAt ?? .distantPast) > Date() ? ipCache[normalized]?.ips : nil
        return (ips, lastHealthyProvider)
    }

    private func storeCachedIPs(_ ips: [String], for normalized: String, provider: NetworkDNSMode) {
        lock.lock()
        defer { lock.unlock() }
        ipCache[normalized] = CacheEntry(ips: ips, expiresAt: Date().addingTimeInterval(300))
        lastHealthyProvider = provider
    }

    func resolvePublicIPv4s(for host: String) async throws -> [String] {
        let normalized = Self.normalizedHost(host)
        let snapshot = cachedIPs(for: normalized)
        if let ips = snapshot.ips, !ips.isEmpty {
            return ips
        }

        var providers = NetworkDNSMode.dohProviders
        if let preferred = snapshot.preferred {
            providers = [preferred] + providers.filter { $0 != preferred }
        }
        for provider in providers {
            try Task.checkCancellation()
            guard let endpoint = provider.dohJSONEndpoint,
                  var comps = URLComponents(string: endpoint) else { continue }
            comps.queryItems = [
                .init(name: "name", value: normalized),
                .init(name: "type", value: "A")
            ]
            guard let queryURL = comps.url else { continue }
            var req = URLRequest(url: queryURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
            req.setValue("application/dns-json", forHTTPHeaderField: "Accept")
            guard let (data, resp) = try? await Self.dohSession.data(for: req),
                  let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                continue
            }
            let ips = NetworkManager.validResolvedIPv4s(fromDoHJSON: data)
            if !ips.isEmpty {
                storeCachedIPs(ips, for: normalized, provider: provider)
                return ips
            }
        }
        throw URLError(.cannotFindHost)
    }

    private func performHTTPRequest(
        _ request: URLRequest,
        url: URL,
        host: String,
        ip: String,
        maximumBytes: Int
    ) async throws -> (Data, HTTPURLResponse) {
        guard let addr = IPv4Address(ip) else { throw URLError(.cannotFindHost) }
        let portValue = UInt16(url.port ?? 443)
        guard let nwPort = NWEndpoint.Port(rawValue: portValue) else { throw MediaLocationError.invalidURL }

        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(tlsOptions.securityProtocolOptions, host)
        sec_protocol_options_set_verify_block(tlsOptions.securityProtocolOptions, { _, secTrust, complete in
            let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
            let policy = SecPolicyCreateSSL(true, host as CFString)
            SecTrustSetPolicies(trust, policy)
            SecTrustEvaluateAsyncWithError(trust, DispatchQueue.global(qos: .userInitiated)) { _, trusted, _ in
                complete(trusted)
            }
        }, DispatchQueue.global(qos: .userInitiated))

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.connectionTimeout = max(4, Int(ceil(min(request.timeoutInterval, 10))))
        let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        let connection = NWConnection(to: .hostPort(host: .ipv4(addr), port: nwPort), using: params)

        let rawRequest = Self.buildHTTP11Request(request, url: url, host: host)
        let timeoutSeconds = max(6, min(request.timeoutInterval, 20))
        let box = ResponseState(
            connection: connection,
            url: url,
            maximumBytes: maximumBytes,
            timeoutSeconds: timeoutSeconds
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.start(payload: rawRequest, continuation: continuation)
            }
        } onCancel: {
            box.cancel()
        }
    }

    private final class ResponseState: @unchecked Sendable {
        private let lock = NSLock()
        private let connection: NWConnection
        private let url: URL
        private let maximumBytes: Int
        private let timeoutSeconds: TimeInterval
        private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
        private var buffer = Data()
        private var timeoutWork: DispatchWorkItem?
        private let queue = DispatchQueue(label: "ilampa.doh.transport", qos: .userInitiated)
        private var startedRequest = false
        private var completed = false

        init(connection: NWConnection, url: URL, maximumBytes: Int, timeoutSeconds: TimeInterval) {
            self.connection = connection
            self.url = url
            self.maximumBytes = maximumBytes
            self.timeoutSeconds = timeoutSeconds
        }

        func cancel() {
            finish(with: .failure(CancellationError()))
        }

        func start(payload: Data, continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>) {
            let item = DispatchWorkItem { [weak self] in
                self?.finish(with: .failure(URLError(.timedOut)))
            }
            lock.lock()
            if completed {
                lock.unlock()
                continuation.resume(throwing: CancellationError())
                return
            }
            self.continuation = continuation
            timeoutWork = item
            lock.unlock()
            queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: item)

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    self.lock.lock()
                    let shouldSend = !self.startedRequest
                    self.startedRequest = true
                    self.lock.unlock()
                    if shouldSend {
                        self.sendRequest(payload)
                    }
                case .waiting(let error):
                    if case .posix(let code) = error,
                       code == .ECONNREFUSED || code == .EHOSTUNREACH || code == .ENETUNREACH {
                        self.finish(with: .failure(Self.mappedError(error)))
                    }
                case .failed(let error):
                    self.finish(with: .failure(Self.mappedError(error)))
                case .cancelled:
                    self.finish(with: .failure(CancellationError()))
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }

        private func sendRequest(_ payload: Data) {
            connection.send(content: payload, completion: .contentProcessed { error in
                if let error {
                    self.finish(with: .failure(Self.mappedError(error)))
                    return
                }
                self.receiveNext()
            })
        }

        private func receiveNext() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { chunk, _, isComplete, error in
                if let error {
                    self.finish(with: .failure(Self.mappedError(error)))
                    return
                }
                var finished: Result<(Data, HTTPURLResponse), Error>?
                self.lock.lock()
                if let chunk, !chunk.isEmpty {
                    if self.buffer.count + chunk.count > self.maximumBytes + 64 * 1024 {
                        self.lock.unlock()
                        self.finish(with: .failure(MediaLocationError.invalidCatalog))
                        return
                    }
                    self.buffer.append(chunk)
                }
                if let parsed = DoHDirectTransport.tryParseHTTPResponse(self.buffer, url: self.url, eof: isComplete, maximumBytes: self.maximumBytes) {
                    finished = parsed
                } else if isComplete {
                    finished = .failure(URLError(.badServerResponse))
                }
                self.lock.unlock()

                if let finished {
                    self.finish(with: finished)
                } else {
                    self.receiveNext()
                }
            }
        }

        private func finish(with result: Result<(Data, HTTPURLResponse), Error>) {
            lock.lock()
            guard !completed else {
                lock.unlock()
                return
            }
            completed = true
            let cont = continuation
            continuation = nil
            let item = timeoutWork
            timeoutWork = nil
            lock.unlock()
            item?.cancel()
            connection.stateUpdateHandler = nil
            connection.cancel()
            cont?.resume(with: result)
        }

        private static func mappedError(_ error: NWError) -> Error {
            if case .tls = error { return URLError(.secureConnectionFailed) }
            return URLError(.cannotConnectToHost)
        }
    }

    nonisolated static func buildHTTP11Request(_ request: URLRequest, url: URL, host: String) -> Data {
        let method = (request.httpMethod ?? "GET").uppercased()
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let path = url.path.isEmpty ? "/" : url.path
        let query = comps?.percentEncodedQuery.map { "?\($0)" } ?? ""
        let portSuffix = (url.port != nil && url.port != 443) ? ":\(url.port!)" : ""

        var lines: [String] = [
            "\(method) \(path)\(query) HTTP/1.1",
            "Host: \(host)\(portSuffix)"
        ]
        var hasUA = false
        for (key, value) in request.allHTTPHeaderFields ?? [:] {
            let lower = key.lowercased()
            if ["host", "connection", "accept-encoding", "content-length"].contains(lower) { continue }
            if lower == "user-agent" { hasUA = true }
            lines.append("\(key): \(value)")
        }
        if !hasUA {
            lines.append("User-Agent: Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15")
        }
        lines.append("Accept-Encoding: identity")
        lines.append("Connection: close")
        if let body = request.httpBody, !body.isEmpty {
            lines.append("Content-Length: \(body.count)")
        }
        var data = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if let body = request.httpBody, !body.isEmpty {
            data.append(body)
        }
        return data
    }

    nonisolated static func tryParseHTTPResponse(
        _ buffer: Data,
        url: URL,
        eof: Bool,
        maximumBytes: Int
    ) -> Result<(Data, HTTPURLResponse), Error>? {
        guard let sep = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let headText = String(data: buffer[..<sep.lowerBound], encoding: .utf8) else {
            return .failure(URLError(.cannotParseResponse))
        }
        let lines = headText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { return .failure(URLError(.cannotParseResponse)) }
        let statusParts = statusLine.split(separator: " ", maxSplits: 2)
        guard statusParts.count >= 2, let statusCode = Int(statusParts[1]) else {
            return .failure(URLError(.cannotParseResponse))
        }

        var headers: [String: String] = [:]
        var chunked = false
        var contentLength: Int?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers[name] = value
            let lower = name.lowercased()
            if lower == "transfer-encoding", value.lowercased().contains("chunked") { chunked = true }
            if lower == "content-length", let len = Int(value) { contentLength = len }
        }

        guard let http = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers) else {
            return .failure(URLError(.badServerResponse))
        }

        let bodySlice = buffer[sep.upperBound...]
        if chunked {
            guard let decoded = decodeChunkedBody(bodySlice, maximumBytes: maximumBytes) else {
                return eof ? .failure(URLError(.cannotDecodeContentData)) : nil
            }
            return .success((decoded, http))
        }
        if let contentLength {
            guard contentLength <= maximumBytes else { return .failure(MediaLocationError.invalidCatalog) }
            guard bodySlice.count >= contentLength else {
                return eof ? .failure(URLError(.networkConnectionLost)) : nil
            }
            return .success((Data(bodySlice.prefix(contentLength)), http))
        }
        guard eof else { return nil }
        guard bodySlice.count <= maximumBytes else { return .failure(MediaLocationError.invalidCatalog) }
        return .success((Data(bodySlice), http))
    }

    nonisolated static func decodeChunkedBody(_ raw: Data.SubSequence, maximumBytes: Int) -> Data? {
        var index = raw.startIndex
        var out = Data()
        let crlf = Data("\r\n".utf8)
        while index < raw.endIndex {
            guard let lineEnd = raw[index...].range(of: crlf) else { return nil }
            let sizeToken = String(decoding: raw[index..<lineEnd.lowerBound], as: UTF8.self)
                .split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
            guard let size = Int(sizeToken, radix: 16), size >= 0 else { return nil }
            index = lineEnd.upperBound
            if size == 0 {
                // Ensure final CRLF (or trailers ending in CRLFCRLF) has arrived
                return raw[index...].count >= 2 ? out : nil
            }
            guard out.count + size <= maximumBytes else { return nil }
            guard raw[index...].count >= size + 2 else { return nil }
            let chunkEnd = raw.index(index, offsetBy: size)
            out.append(contentsOf: raw[index..<chunkEnd])
            index = raw.index(chunkEnd, offsetBy: 2)
        }
        return nil
    }

    private static func normalizedHost(_ raw: String) -> String {
        raw.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
    }
}
