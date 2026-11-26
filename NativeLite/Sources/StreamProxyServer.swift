import Foundation
import Network

/// Lightweight local HTTP/1.1 loopback proxy on `127.0.0.1` for online HLS streams
/// that need persistent `Referer`/`Origin` headers or automatic
/// direct-node fallback (such as AniLibria `cache.libria.fun` -> `cache1..8.libria.fun`),
/// eliminating `avformat can't open input` in KSPlayer/AVPlayer.
final class StreamProxyServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.steelsnake.ilampa.lite.streamproxy", qos: .userInitiated)
    private let lock = NSLock()
    private let listener: NWListener
    private let upstreamSession: URLSession
    private let sourceHint: String
    private var pendingPort: CheckedContinuation<UInt16, Error>?
    private var tokenMap: [String: URL] = [:]
    private var urlToToken: [URL: String] = [:]
    private var rootToken: String = "master"
    private(set) var localMasterURL: URL

    private init(streamURL: URL, sourceHint: String, session: URLSession?) throws {
        self.sourceHint = sourceHint
        if let session {
            self.upstreamSession = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 12
            cfg.timeoutIntervalForResource = 60
            self.upstreamSession = URLSession(configuration: cfg)
        }

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        self.listener = try NWListener(using: params)
        self.localMasterURL = URL(string: "http://127.0.0.1/")!

        tokenMap[rootToken] = streamURL
        urlToToken[streamURL] = rootToken
    }

    static func start(streamURL: URL, sourceHint: String, session: URLSession? = nil) async throws -> StreamProxyServer {
        let proxy = try StreamProxyServer(streamURL: streamURL, sourceHint: sourceHint, session: session)
        do {
            let port = try await proxy.startListener()
            try Task.checkCancellation()
            proxy.localMasterURL = URL(string: "http://127.0.0.1:\(port)/master.m3u8")!
            DebugDiagnosticsStore.log("Плеер", "StreamProxy запущен на 127.0.0.1:\(port) для \(streamURL.host ?? "")")
            return proxy
        } catch {
            proxy.stop()
            throw error
        }
    }

    private func startListener() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.pendingPort = continuation
                self.listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        if let port = self.listener.port?.rawValue, port > 0 {
                            self.finishStartup(.success(port))
                        } else {
                            self.finishStartup(.failure(URLError(.cannotConnectToHost)))
                        }
                    case .failed(let error): self.finishStartup(.failure(error))
                    case .cancelled: self.finishStartup(.failure(CancellationError()))
                    default: break
                    }
                }
                self.listener.newConnectionHandler = { [weak self] connection in
                    guard let self else { connection.cancel(); return }
                    self.handle(connection)
                }
                self.listener.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + 8) { [weak self] in
                    guard let self, self.pendingPort != nil else { return }
                    self.finishStartup(.failure(URLError(.timedOut)))
                    self.listener.cancel()
                }
            }
        }
    }

    /// Both listener callbacks and the deadline run on the same serial queue.
    private func finishStartup(_ result: Result<UInt16, Error>) {
        let continuation = pendingPort
        pendingPort = nil
        continuation?.resume(with: result)
    }

    func stop() {
        listener.cancel()
    }

    static func shouldProxy(url: URL, sourceHint: String?) -> Bool {
        let overrideRoute = RoutedNetworkCore.shared.effectiveOverride(for: url)
        switch overrideRoute {
        case .proxy:
            return RoutedNetworkCore.shared.currentProxySession() != nil
        case .direct:
            let ext = url.pathExtension.lowercased()
            let isHLS = ext == "m3u8" || url.absoluteString.lowercased().contains(".m3u8")
            return isHLS && NetworkManager.isAniLibriaMedia(url, hint: sourceHint)
        case .auto:
            if NetworkManager.isKodikMedia(url, hint: sourceHint) {
                return false
            }
            let ext = url.pathExtension.lowercased()
            let isHLS = ext == "m3u8" || url.absoluteString.lowercased().contains(".m3u8")
            if isHLS && NetworkManager.isAniLibriaMedia(url, hint: sourceHint) {
                return true
            }
            return RoutedNetworkCore.shared.shouldProxyPlayback(url: url, sourceHint: sourceHint)
        }
    }

    /// Only a legacy, unsigned AniLibria playlist can use a known alternative
    /// origin on a transport failure. Do not strip parameters or rewrite the
    /// host of a signed URL, segment, encryption key, or initialization map.
    static func candidateURLs(for original: URL) -> [URL] {
        var candidates: [URL] = [original]
        if original.query == nil, original.pathExtension.lowercased() == "m3u8",
           original.host?.lowercased() == "cache.libria.fun" {
            for node in 1...8 {
                if var comps = URLComponents(url: original, resolvingAgainstBaseURL: false) {
                    comps.host = "cache\(node).libria.fun"
                    if let nodeURL = comps.url, !candidates.contains(nodeURL) {
                        candidates.append(nodeURL)
                    }
                }
            }
        }
        return candidates
    }

    private func registerToken(for remoteURL: URL) -> String {
        lock.lock()
        defer { lock.unlock() }
        if let existing = urlToToken[remoteURL] { return existing }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        tokenMap[token] = remoteURL
        urlToToken[remoteURL] = token
        return token
    }

    private func remoteURL(forPath path: String) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        if path == "/master.m3u8" || path == "/" {
            return tokenMap[rootToken]
        }
        if path.hasPrefix("/s/") {
            let trimmed = String(path.dropFirst(3))
            let token = trimmed.split(separator: ".").first.map(String.init) ?? trimmed
            return tokenMap[token]
        }
        return nil
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveRequestHeader(conn: conn, buffer: Data())
    }

    private func receiveRequestHeader(conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] chunk, _, _, error in
            guard let self else { conn.cancel(); return }
            if let error {
                _ = error
                conn.cancel()
                return
            }
            var data = buffer
            if let chunk { data.append(chunk) }
            if let range = data.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(data: data[..<range.lowerBound], encoding: .utf8) ?? ""
                self.dispatchRequest(head: head, conn: conn)
            } else if data.count > 32 * 1024 {
                conn.cancel()
            } else {
                self.receiveRequestHeader(conn: conn, buffer: data)
            }
        }
    }

    private func dispatchRequest(head: String, conn: NWConnection) {
        let lines = head.components(separatedBy: "\r\n")
        guard let first = lines.first else { conn.cancel(); return }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { conn.cancel(); return }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let pathOnly = rawTarget.split(separator: "?").first.map(String.init) ?? rawTarget

        guard let targetURL = remoteURL(forPath: pathOnly) else {
            sendResponse(conn: conn, status: "404 Not Found", contentType: "text/plain", body: Data("Not found".utf8))
            return
        }

        let rangeHeader = lines.dropFirst().first { $0.lowercased().hasPrefix("range:") }
            .flatMap { $0.split(separator: ":", maxSplits: 1).dropFirst().first }
            .map { $0.trimmingCharacters(in: .whitespaces) }

        Task {
            do {
                let (data, finalURL, contentType, statusCode) = try await fetchUpstream(
                    targetURL,
                    method: method,
                    rangeHeader: rangeHeader
                )
                let isPlaylist = finalURL.pathExtension.lowercased() == "m3u8"
                    || contentType.lowercased().contains("mpegurl")
                    || (data.count < 512 * 1024 && String(data: data.prefix(32), encoding: .utf8)?.contains("#EXTM3U") == true)

                if method == "HEAD" {
                    sendResponse(conn: conn, status: "\(statusCode) OK", contentType: contentType, body: Data(), contentLength: data.count)
                    return
                }

                if isPlaylist, let text = String(data: data, encoding: .utf8) {
                    let basePort = localMasterURL.port ?? 80
                    let rewritten = rewritePlaylist(text, baseURL: finalURL, localPort: basePort)
                    sendResponse(conn: conn, status: "200 OK", contentType: "application/vnd.apple.mpegurl", body: Data(rewritten.utf8))
                } else {
                    let statusLine = statusCode == 206 ? "206 Partial Content" : "200 OK"
                    sendResponse(conn: conn, status: statusLine, contentType: contentType, body: data)
                }
            } catch {
                DebugDiagnosticsStore.log("Плеер", "StreamProxy error host=\(targetURL.host ?? "") err=\(error.localizedDescription)")
                sendResponse(conn: conn, status: "502 Bad Gateway", contentType: "text/plain", body: Data(error.localizedDescription.utf8))
            }
        }
    }

    private func fetchUpstream(_ url: URL, method: String, rangeHeader: String?) async throws -> (Data, URL, String, Int) {
        let candidates = Self.candidateURLs(for: url)
        var lastError: Error = MediaLocationError.invalidCatalog
        for candidate in candidates {
            try Task.checkCancellation()
            var req = NetworkManager.mediaRequest(for: candidate, sourceHint: sourceHint, timeout: 10)
            req.httpMethod = method == "HEAD" ? "GET" : method
            if let rangeHeader {
                req.setValue(rangeHeader, forHTTPHeaderField: "Range")
            } else if method == "HEAD" {
                req.setValue("bytes=0-1", forHTTPHeaderField: "Range")
            }

            do {
                let (data, response) = try await upstreamSession.data(for: req)
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                if (200...299).contains(http.statusCode) {
                    let final = http.url ?? candidate
                    let ctype = http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
                    if let h = final.host {
                        await MainActor.run {
                            NetworkManager.shared.rememberWorkingHost(h, for: sourceHint)
                        }
                    }
                    return (data, final, ctype, http.statusCode)
                }
                throw MediaLocationError.http(http.statusCode)
            } catch where NetworkManager.canRetryMediaTransport(error) {
                lastError = error
            }
        }
        throw lastError
    }

    private func rewritePlaylist(_ content: String, baseURL: URL, localPort: Int) -> String {
        content.components(separatedBy: .newlines).map { rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { return rawLine }
            if line.hasPrefix("#") {
                if let regex = try? NSRegularExpression(pattern: #"URI="([^"]+)""#),
                   let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                   let r = Range(match.range(at: 1), in: line),
                   let remote = URL(string: String(line[r]), relativeTo: baseURL)?.absoluteURL {
                    let token = registerToken(for: remote)
                    let ext = remote.pathExtension.isEmpty ? "bin" : remote.pathExtension
                    let proxied = "http://127.0.0.1:\(localPort)/s/\(token).\(ext)"
                    return line.replacingOccurrences(of: "URI=\"\(line[r])\"", with: "URI=\"\(proxied)\"")
                }
                return rawLine
            }
            if let remote = URL(string: line, relativeTo: baseURL)?.absoluteURL {
                let token = registerToken(for: remote)
                let ext = remote.pathExtension.isEmpty ? "ts" : remote.pathExtension
                return "http://127.0.0.1:\(localPort)/s/\(token).\(ext)"
            }
            return rawLine
        }.joined(separator: "\n")
    }

    private func sendResponse(conn: NWConnection, status: String, contentType: String, body: Data, contentLength: Int? = nil) {
        let len = contentLength ?? body.count
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(len)\r\n"
        header += "Access-Control-Allow-Origin: *\r\n"
        header += "Connection: close\r\n\r\n"
        var payload = Data(header.utf8)
        if !body.isEmpty { payload.append(body) }
        conn.send(content: payload, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}
