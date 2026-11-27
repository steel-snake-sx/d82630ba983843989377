import Foundation
import Network

enum TorrentChunk: Sendable {
    case data(Data)
    case pending
    case eof
    case failed(Int32)
}

protocol TorrentChunkSource: Sendable {
    func readChunk(offset: Int64, length: Int32, transfer: UUID) async -> TorrentChunk
    func endRead(_ transfer: UUID)
}

/// In-process loopback HTTP/1.1 byte-range server (`127.0.0.1:<port>`) backed directly
/// by `TorrentResourceLoader` (`libtorrent`). Enables both FFmpeg/KSPlayer (MKV, AVI, WebM,
/// MPEG-TS, MP4) and AVPlayer to stream and seek on-device without any external server.
final class TorrentHTTPServer: @unchecked Sendable {
    private let loader: any TorrentChunkSource
    private let fileSize: Int64
    private let fileExtension: String
    private let trace: PlaybackStartupTrace?
    private let queue = DispatchQueue(label: "com.steelsnake.ilampa.lite.torrent.http", qos: .userInitiated)
    // Listener, continuation and connection bookkeeping are confined to queue.
    private var listener: NWListener?
    private var startup: CheckedContinuation<URL, Error>?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var transfers: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var stopped = false
    private var sawRange = false

    init(loader: any TorrentChunkSource, fileSize: Int64, fileExtension: String, trace: PlaybackStartupTrace? = nil) {
        self.loader = loader
        self.fileSize = fileSize
        self.fileExtension = fileExtension
        self.trace = trace
    }

    deinit {
        // Never enqueue a closure retaining self from deinit. At this point no
        // queue work can hold self, and pending callbacks capture it weakly.
        listener?.cancel()
        for task in transfers.values { task.cancel() }
        for connection in connections.values { connection.cancel() }
    }

    func start() async throws -> URL {
        try Task.checkCancellation()
        let url: URL = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    self.startOnQueue(continuation)
                }
            }
        } onCancel: {
            self.stop()
        }
        try Task.checkCancellation()
        return url
    }

    private func startOnQueue(_ continuation: CheckedContinuation<URL, Error>) {
        guard !stopped, listener == nil else {
            continuation.resume(throwing: CancellationError())
            return
        }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        do {
            let listener = try NWListener(using: params)
            self.listener = listener
            startup = continuation
            listener.stateUpdateHandler = { [weak self] state in
                guard let self, !self.stopped else { return }
                switch state {
                case .ready:
                    guard let port = self.listener?.port?.rawValue,
                          let url = URL(string: "http://127.0.0.1:\(port)/video.\(self.fileExtension)") else {
                        self.stopOnQueue(error: URLError(.cannotConnectToHost))
                        return
                    }
                    self.finishStartup(.success(url))
                    self.trace?.mark(.routeReady)
                case .failed(let error):
                    self.stopOnQueue(error: error)
                case .cancelled:
                    self.stopOnQueue()
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                self.accept(connection)
            }
            listener.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 8) { [weak self] in
                guard let self, self.startup != nil else { return }
                self.stopOnQueue(error: URLError(.timedOut))
            }
        } catch {
            continuation.resume(throwing: error)
        }
    }

    private func finishStartup(_ result: Result<URL, Error>) {
        let continuation = startup
        startup = nil
        continuation?.resume(with: result)
    }

    func stop() {
        queue.async { self.stopOnQueue() }
    }

    private func stopOnQueue(error: Error = CancellationError()) {
        guard !stopped else { return }
        stopped = true
        finishStartup(.failure(error))
        listener?.cancel()
        listener = nil
        for task in transfers.values { task.cancel() }
        transfers.removeAll()
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped, connections.count < 8 else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.transfers.removeValue(forKey: id)?.cancel()
                self?.connections.removeValue(forKey: id)
            default: break
            }
        }
        connection.start(queue: queue)
        readRequestHeader(from: connection, accumulated: Data())
    }

    private func readRequestHeader(from connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self, !self.stopped, error == nil else {
                connection.cancel()
                return
            }
            var buffer = accumulated
            if let data { buffer.append(data) }
            if let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = buffer[..<range.lowerBound]
                let headerText = String(decoding: headerData, as: UTF8.self)
                self.handleHTTPRequest(headerText, on: connection)
            } else if isComplete || buffer.count > 32768 {
                connection.cancel()
            } else {
                self.readRequestHeader(from: connection, accumulated: buffer)
            }
        }
    }

    private func handleHTTPRequest(_ raw: String, on connection: NWConnection) {
        let lines = raw.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            connection.cancel()
            return
        }
        let parts = requestLine.split(separator: " ")
        let method = parts.first.map(String.init) ?? "GET"
        guard method == "GET" || method == "HEAD" else {
            sendSimple(status: "405 Method Not Allowed", on: connection)
            return
        }

        var rangeHeader: String?
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                if name == "range" {
                    rangeHeader = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
            }
        }

        let lower: Int64
        let upper: Int64
        let isPartial: Bool
        if let rangeHeader, let parsed = Self.parseByteRange(rangeHeader, fileSize: fileSize) {
            lower = parsed.lower
            upper = parsed.upper
            isPartial = true
        } else if rangeHeader != nil {
            sendSimple(status: "416 Range Not Satisfiable", extraHeaders: ["Content-Range: bytes */\(fileSize)"], on: connection)
            return
        } else {
            lower = 0
            upper = fileSize - 1
            isPartial = false
        }

        let contentLength = upper - lower + 1
        let status = isPartial ? "206 Partial Content" : "200 OK"
        var headers = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(Self.mimeType(for: fileExtension))",
            "Accept-Ranges: bytes",
            "Content-Length: \(contentLength)",
            "Connection: close"
        ]
        if isPartial {
            headers.append("Content-Range: bytes \(lower)-\(upper)/\(fileSize)")
        }
        let responseHead = Data((headers.joined(separator: "\r\n") + "\r\n\r\n").utf8)

        connection.send(content: responseHead, completion: .contentProcessed { [weak self] error in
            let id = ObjectIdentifier(connection)
            guard let self, !self.stopped, self.connections[id] != nil, error == nil, method != "HEAD" else {
                connection.cancel()
                return
            }
            let loader = self.loader
            let trace = self.trace
            if !self.sawRange {
                self.sawRange = true
                trace?.mark(.firstRange)
            }
            self.transfers[id] = Task {
                await Self.streamBytes(from: lower, through: upper, on: connection, loader: loader, trace: trace)
            }
        })
    }

    private static func streamBytes(from start: Int64, through end: Int64, on connection: NWConnection,
                                    loader: any TorrentChunkSource, trace: PlaybackStartupTrace?) async {
        let transfer = UUID()
        defer { loader.endRead(transfer) }
        var cursor = start
        let deadlineWait: Duration = .seconds(45)

        while cursor <= end && !Task.isCancelled {
            let remaining = end - cursor + 1
            let requestLen = Int32(min(remaining, 256 * 1024))
            let waitUntil = ContinuousClock.now.advanced(by: deadlineWait)

            var sentChunk = false
            while !Task.isCancelled && ContinuousClock.now < waitUntil {
                let result = await loader.readChunk(offset: cursor, length: requestLen, transfer: transfer)
                guard !Task.isCancelled else { return }
                switch result {
                case .data(let chunk):
                    let ok = await sendChunk(chunk, on: connection)
                    guard ok else {
                        connection.cancel()
                        return
                    }
                    cursor += Int64(chunk.count)
                    sentChunk = true
                case .pending:
                    try? await Task.sleep(for: .milliseconds(35))
                case .eof:
                    connection.cancel()
                    return
                case .failed:
                    connection.cancel()
                    return
                }
                if sentChunk { break }
            }
            if !sentChunk {
                if !Task.isCancelled { trace?.mark(.rangeTimedOut) }
                connection.cancel()
                return
            }
        }
        guard !Task.isCancelled else { return }
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func sendChunk(_ data: Data, on connection: NWConnection) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }

    private func sendSimple(status: String, extraHeaders: [String] = [], on connection: NWConnection) {
        let lines = ["HTTP/1.1 \(status)", "Content-Length: 0", "Connection: close"] + extraHeaders
        let payload = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    static func parseByteRange(_ header: String, fileSize: Int64) -> (lower: Int64, upper: Int64)? {
        guard fileSize > 0, header.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = String(header.dropFirst("bytes=".count)).split(separator: ",").first.map(String.init) ?? ""
        let bounds = spec.split(separator: "-", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard bounds.count == 2 else { return nil }
        if bounds[0].isEmpty {
            guard let suffix = Int64(bounds[1]), suffix > 0 else { return nil }
            let lower = max(0, fileSize - suffix)
            return (lower, fileSize - 1)
        }
        guard let lower = Int64(bounds[0]), lower >= 0, lower < fileSize else { return nil }
        if bounds[1].isEmpty {
            return (lower, fileSize - 1)
        }
        guard let upperRaw = Int64(bounds[1]), upperRaw >= lower else { return nil }
        return (lower, min(upperRaw, fileSize - 1))
    }

    private static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "mkv": return "video/x-matroska"
        case "webm": return "video/webm"
        case "avi": return "video/x-msvideo"
        case "ts", "m2ts": return "video/mp2t"
        case "flv": return "video/x-flv"
        default: return "application/octet-stream"
        }
    }
}
