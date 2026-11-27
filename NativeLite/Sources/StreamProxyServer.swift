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
    private let upstreamSession: URLSession?
    private let sourceHint: String
    private let rootPath: String
    private let startupTrace: PlaybackStartupTrace?
    private var pendingPort: CheckedContinuation<UInt16, Error>?
    private var stopped = false
    private var tracedRoot = false
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var requests: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var tokenMap: [String: URL] = [:]
    private var urlToToken: [URL: String] = [:]
    private static let rootToken = "master"
    private static let uriAttribute = try! NSRegularExpression(pattern: #"URI="([^"]+)""#)
    private(set) var localMasterURL: URL

    private init(streamURL: URL, sourceHint: String, session: URLSession?, container: PlaybackContainer?,
                 trace: PlaybackStartupTrace?) throws {
        self.sourceHint = sourceHint
        startupTrace = trace
        let ext = streamURL.pathExtension.lowercased()
        switch container {
        case .hls: rootPath = "/master.m3u8"
        case .mp4: rootPath = "/master.mp4"
        case nil:
            rootPath = ["mp4", "m4v", "mov", "mkv", "webm", "ts"].contains(ext) ? "/master.\(ext)" : "/master.m3u8"
        }
        upstreamSession = session

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        self.listener = try NWListener(using: params)
        self.localMasterURL = URL(string: "http://127.0.0.1/")!

        tokenMap[Self.rootToken] = streamURL
        urlToToken[streamURL] = Self.rootToken
    }

    deinit {
        listener.cancel()
        for request in requests.values { request.cancel() }
        for connection in connections.values { connection.cancel() }
    }

    static func start(streamURL: URL, sourceHint: String, session: URLSession? = nil,
                      container: PlaybackContainer? = nil, trace: PlaybackStartupTrace? = nil) async throws -> StreamProxyServer {
        let proxy = try StreamProxyServer(streamURL: streamURL, sourceHint: sourceHint, session: session,
                                          container: container, trace: trace)
        do {
            let port = try await proxy.startListener()
            try Task.checkCancellation()
            proxy.localMasterURL = URL(string: "http://127.0.0.1:\(port)\(proxy.rootPath)")!
            DebugDiagnosticsStore.log("Плеер", "StreamProxy запущен на 127.0.0.1:\(port) для \(streamURL.host ?? "")")
            return proxy
        } catch {
            proxy.stop()
            throw error
        }
    }

    private func startListener() async throws -> UInt16 {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard !self.stopped else { continuation.resume(throwing: CancellationError()); return }
                    self.pendingPort = continuation
                    self.listener.stateUpdateHandler = { [weak self] state in
                        guard let self, !self.stopped else { return }
                        switch state {
                        case .ready:
                            if let port = self.listener.port?.rawValue, port > 0 {
                                self.finishStartup(.success(port))
                            } else {
                                self.stopOnQueue(URLError(.cannotConnectToHost))
                            }
                        case .failed(let error): self.stopOnQueue(error)
                        case .cancelled: self.stopOnQueue()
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
                        self.stopOnQueue(URLError(.timedOut))
                    }
                }
            }
        } onCancel: {
            self.stop()
        }
    }

    /// Both listener callbacks and the deadline run on the same serial queue.
    private func finishStartup(_ result: Result<UInt16, Error>) {
        let continuation = pendingPort
        pendingPort = nil
        continuation?.resume(with: result)
    }

    func stop() {
        queue.async { self.stopOnQueue() }
    }

    private func stopOnQueue(_ error: Error = CancellationError()) {
        guard !stopped else { return }
        stopped = true
        finishStartup(.failure(error))
        listener.cancel()
        for request in requests.values { request.cancel() }
        requests.removeAll()
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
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
        if path == rootPath || path == "/" {
            return tokenMap[Self.rootToken]
        }
        if path.hasPrefix("/s/") {
            let trimmed = String(path.dropFirst(3))
            let token = trimmed.split(separator: ".").first.map(String.init) ?? trimmed
            return tokenMap[token]
        }
        return nil
    }

    private func handle(_ conn: NWConnection) {
        guard !stopped, connections.count < 16 else { conn.cancel(); return }
        let id = ObjectIdentifier(conn)
        connections[id] = conn
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.requests.removeValue(forKey: id)?.cancel()
                self?.connections.removeValue(forKey: id)
            default: break
            }
        }
        conn.start(queue: queue)
        receiveRequestHeader(conn: conn, buffer: Data())
    }

    private func receiveRequestHeader(conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] chunk, _, isComplete, error in
            guard let self, !self.stopped, error == nil else {
                conn.cancel()
                return
            }
            var data = buffer
            if let chunk { data.append(chunk) }
            if let range = data.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(data: data[..<range.lowerBound], encoding: .utf8) ?? ""
                self.dispatchRequest(head: head, conn: conn)
            } else if isComplete || data.count > 32 * 1024 {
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
        guard method == "GET" || method == "HEAD" else {
            sendEmptyResponse(conn, status: "405 Method Not Allowed")
            return
        }
        let rawTarget = String(parts[1])
        let pathOnly = rawTarget.split(separator: "?").first.map(String.init) ?? rawTarget

        guard let targetURL = remoteURL(forPath: pathOnly) else {
            sendEmptyResponse(conn, status: "404 Not Found")
            return
        }

        let rangeHeader = lines.dropFirst().first { $0.lowercased().hasPrefix("range:") }
            .flatMap { $0.split(separator: ":", maxSplits: 1).dropFirst().first }
            .map { $0.trimmingCharacters(in: .whitespaces) }

        let isRoot = pathOnly == rootPath || pathOnly == "/"
        let trace = isRoot && method == "GET" && !tracedRoot ? startupTrace : nil
        if trace != nil { tracedRoot = true; trace?.mark(.firstRange) }
        requests[ObjectIdentifier(conn)] = Task { [weak self, sourceHint, upstreamSession] in
            var sentHead = false
            defer { conn.cancel() }
            do {
                let (bytes, response) = try await Self.fetchUpstream(targetURL, method: method, rangeHeader: rangeHeader,
                    sourceHint: sourceHint, session: upstreamSession, trace: trace)
                trace?.mark(.upstreamResponse, count: response.statusCode)
                defer { bytes.task.cancel() }
                let finalURL = response.url ?? targetURL
                if isRoot, finalURL.host != targetURL.host, let host = finalURL.host {
                    await NetworkManager.shared.rememberWorkingHost(host, for: sourceHint)
                }
                let mime = response.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
                var iterator = bytes.makeAsyncIterator()
                var prefix = Data()
                if method == "GET", response.statusCode == 200 {
                    while prefix.count < 10, let byte = try await iterator.next() { prefix.append(byte) }
                }
                let isPlaylist = response.statusCode == 200
                    && (finalURL.pathExtension.lowercased() == "m3u8" || mime.lowercased().contains("mpegurl")
                        || String(decoding: prefix, as: UTF8.self).contains("#EXTM3U"))
                if method == "GET", isPlaylist {
                    var body = prefix
                    while let byte = try await iterator.next() {
                        guard body.count < 2 * 1024 * 1024 else { throw URLError(.dataLengthExceedsMaximum) }
                        body.append(byte)
                    }
                    guard let text = String(data: body, encoding: .utf8),
                          let rewritten = self?.rewritePlaylist(text, baseURL: finalURL) else { throw URLError(.cannotDecodeContentData) }
                    let payload = Data(rewritten.utf8)
                    sentHead = true
                    try await Self.send(Self.responseHead("200 OK", headers: [
                        "Content-Type: application/vnd.apple.mpegurl", "Content-Length: \(payload.count)"
                    ]), on: conn)
                    try await Self.send(payload, on: conn)
                    return
                }
                sentHead = true
                try await Self.send(Self.forwardedHead(response, mime: mime, playlist: isPlaylist,
                                                       requestedRange: rangeHeader), on: conn)
                guard method == "GET" else { return }
                var chunk = prefix
                chunk.reserveCapacity(64 * 1024)
                while let byte = try await iterator.next() {
                    chunk.append(byte)
                    if chunk.count == 64 * 1024 {
                        try await Self.send(chunk, on: conn)
                        chunk.removeAll(keepingCapacity: true)
                    }
                }
                if !chunk.isEmpty { try await Self.send(chunk, on: conn) }
            } catch {
                guard !Task.isCancelled else { return }
                trace?.mark(.routeFailed, count: (error as NSError).code)
                DebugDiagnosticsStore.log("Плеер", "StreamProxy error host=\(targetURL.host ?? "") code=\((error as NSError).code)")
                if !sentHead {
                    try? await Self.send(Self.responseHead("502 Bad Gateway", headers: ["Content-Length: 0"]), on: conn)
                }
            }
        }
    }

    static func fetchUpstream(_ url: URL, method: String, rangeHeader: String?, sourceHint: String,
                              session: URLSession?, trace: PlaybackStartupTrace? = nil) async throws
        -> (URLSession.AsyncBytes, HTTPURLResponse) {
        let candidates = Self.candidateURLs(for: url)
        var lastError: Error = MediaLocationError.invalidCatalog
        for (index, candidate) in candidates.enumerated() {
            try Task.checkCancellation()
            if index > 0 { trace?.mark(.upstreamRetry, count: index) }
            var req = NetworkManager.mediaRequest(for: candidate, sourceHint: sourceHint, timeout: 10)
            req.httpMethod = method
            req.setValue(rangeHeader, forHTTPHeaderField: "Range")
            req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

            do {
                func fetch(_ session: URLSession) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
                    let networkTiming = trace?.networkDelegate()
                    var (bytes, http) = try await Self.upstreamResponse(session, for: req, delegate: networkTiming)
                    if let rangeHeader, rangeHeader.lowercased().hasPrefix("bytes=-"),
                       (http.statusCode == 200 || http.statusCode == 206 || http.statusCode == 416),
                       !Self.satisfiesRange(http.value(forHTTPHeaderField: "Content-Range"), requested: rangeHeader) {
                        var length = Self.totalLength(http)
                        if length <= 0 {
                            var head = req
                            head.httpMethod = "HEAD"
                            head.setValue(nil, forHTTPHeaderField: "Range")
                            if let (body, response) = try? await Self.upstreamResponse(session, for: head) {
                                body.task.cancel()
                                if response.statusCode == 200 { length = response.expectedContentLength }
                            }
                            if Task.isCancelled { bytes.task.cancel(); throw CancellationError() }
                        }
                        if let explicit = Self.explicitSuffix(rangeHeader, size: length) {
                            bytes.task.cancel()
                            var retry = req
                            retry.setValue(explicit, forHTTPHeaderField: "Range")
                            trace?.mark(.upstreamRetry, count: http.statusCode)
                            (bytes, http) = try await Self.upstreamResponse(session, for: retry, delegate: networkTiming)
                        }
                    }
                    if http.statusCode == 206, let rangeHeader,
                       !Self.satisfiesRange(http.value(forHTTPHeaderField: "Content-Range"), requested: rangeHeader) {
                        bytes.task.cancel()
                        throw URLError(.badServerResponse)
                    }
                    if (200...299).contains(http.statusCode) || http.statusCode == 416 { return (bytes, http) }
                    bytes.task.cancel()
                    throw MediaLocationError.http(http.statusCode)
                }
                if let session { return try await fetch(session) }
                return try await RoutedNetworkCore.shared.fetchRouted(for: candidate, sourceHint: sourceHint, fetch: fetch)
            } catch where NetworkManager.canRetryMediaTransport(error) {
                lastError = error
            }
        }
        throw lastError
    }

    private static func upstreamResponse(_ session: URLSession, for request: URLRequest, delegate: URLSessionTaskDelegate? = nil) async throws
        -> (URLSession.AsyncBytes, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
        guard let http = response as? HTTPURLResponse, let final = http.url, httpsURL(final.absoluteString) != nil else {
            bytes.task.cancel()
            throw URLError(.badServerResponse)
        }
        return (bytes, http)
    }

    private static func totalLength(_ response: HTTPURLResponse) -> Int64 {
        if response.statusCode == 200 { return response.expectedContentLength }
        let total = response.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last
        return total.flatMap { Int64($0) } ?? -1
    }

    static func explicitSuffix(_ request: String, size: Int64) -> String? {
        guard request.lowercased().hasPrefix("bytes=-"), !request.contains(","),
              let range = TorrentHTTPServer.parseByteRange(request, fileSize: size) else { return nil }
        return "bytes=\(range.lower)-\(range.upper)"
    }

    static func satisfiesRange(_ response: String?, requested: String) -> Bool {
        // Multipart replies have their Content-Range in each part.
        if requested.contains(",") { return true }
        guard let response, response.lowercased().hasPrefix("bytes "),
              let slash = response.firstIndex(of: "/"),
              let total = Int64(response[response.index(after: slash)...]),
              let expected = TorrentHTTPServer.parseByteRange(requested, fileSize: total) else { return false }
        let bounds = response[response.index(response.startIndex, offsetBy: "bytes ".count)..<slash]
            .split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let lower = Int64(bounds[0]), let upper = Int64(bounds[1]),
              lower == expected.lower, upper >= lower, upper <= expected.upper else { return false }
        return !requested.lowercased().hasPrefix("bytes=-") || upper == expected.upper
    }

    private func rewritePlaylist(_ content: String, baseURL: URL) -> String {
        let localPort = localMasterURL.port ?? 80
        return content.components(separatedBy: .newlines).map { rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { return rawLine }
            if line.hasPrefix("#") {
                if let match = Self.uriAttribute.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                    let r = Range(match.range(at: 1), in: line),
                    let remote = URL(string: String(line[r]), relativeTo: baseURL)?.absoluteURL,
                    httpsURL(remote.absoluteString) != nil {
                    let token = registerToken(for: remote)
                    let ext = remote.pathExtension.isEmpty ? "bin" : remote.pathExtension
                    let proxied = "http://127.0.0.1:\(localPort)/s/\(token).\(ext)"
                    return line.replacingOccurrences(of: "URI=\"\(line[r])\"", with: "URI=\"\(proxied)\"")
                }
                return rawLine
            }
            if let remote = URL(string: line, relativeTo: baseURL)?.absoluteURL, httpsURL(remote.absoluteString) != nil {
                let token = registerToken(for: remote)
                let ext = remote.pathExtension.isEmpty ? "ts" : remote.pathExtension
                return "http://127.0.0.1:\(localPort)/s/\(token).\(ext)"
            }
            return rawLine
        }.joined(separator: "\n")
    }

    static func forwardedHead(_ response: HTTPURLResponse, mime: String, playlist: Bool,
                              requestedRange: String? = nil) -> Data {
        let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        let identity = encoding == nil || encoding == "identity"
        let contentLength = response.expectedContentLength
        // Some media origins respond to bytes=0- with the complete entity
        // and status 200, although they serve later byte ranges normally.
        // The complete identity response is also exactly this requested range.
        let completeRange = !playlist && response.statusCode == 200 && identity && contentLength > 0
            && requestedRange?.lowercased() == "bytes=0-"
        let status: String
        switch completeRange ? 206 : response.statusCode {
        case 200: status = "200 OK"
        case 206: status = "206 Partial Content"
        case 416: status = "416 Range Not Satisfiable"
        default: status = "\(response.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: response.statusCode))"
        }
        var headers = ["Content-Type: \(playlist ? "application/vnd.apple.mpegurl" : mime)"]
        if completeRange {
            headers.append("Content-Range: bytes 0-\(contentLength - 1)/\(contentLength)")
            headers.append("Accept-Ranges: bytes")
        } else {
            for field in ["Content-Range", "Accept-Ranges"] {
                if let value = response.value(forHTTPHeaderField: field) { headers.append("\(field): \(value)") }
            }
        }
        if !playlist, identity, contentLength >= 0 {
            headers.append("Content-Length: \(contentLength)")
        }
        return responseHead(status, headers: headers)
    }

    private static func responseHead(_ status: String, headers: [String]) -> Data {
        Data((["HTTP/1.1 \(status)"] + headers + ["Connection: close", "", ""]).joined(separator: "\r\n").utf8)
    }

    private static func send(_ data: Data, on conn: NWConnection) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    private func sendEmptyResponse(_ conn: NWConnection, status: String) {
        conn.send(content: Self.responseHead(status, headers: ["Content-Length: 0"]), completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}
