#if NATIVE_TORRENT
import Foundation
import Network

/// In-process loopback HTTP/1.1 byte-range server (`127.0.0.1:<port>`) backed directly
/// by `TorrentResourceLoader` (`libtorrent`). Enables both FFmpeg/KSPlayer (MKV, AVI, WebM,
/// MPEG-TS, MP4) and AVPlayer to stream and seek on-device without any external server.
final class TorrentHTTPServer: @unchecked Sendable {
    private let loader: TorrentResourceLoader
    private let fileSize: Int64
    private let fileExtension: String
    private let queue = DispatchQueue(label: "com.steelsnake.ilampa.lite.torrent.http", qos: .userInitiated)
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var stopped = false

    private(set) var streamURL: URL?

    init(loader: TorrentResourceLoader, fileSize: Int64, fileExtension: String) {
        self.loader = loader
        self.fileSize = fileSize
        self.fileExtension = fileExtension
    }

    deinit {
        stop()
    }

    func start() async throws -> URL {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredInterfaceType = .loopback
        let listener = try NWListener(using: params, on: .any)
        self.listener = listener

        return try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if !resumed, let port = listener.port?.rawValue {
                        resumed = true
                        let url = URL(string: "http://127.0.0.1:\(port)/video.\(self.fileExtension)")!
                        self.streamURL = url
                        continuation.resume(returning: url)
                    }
                case .failed(let error):
                    if !resumed {
                        resumed = true
                        continuation.resume(throwing: error)
                    }
                case .cancelled:
                    if !resumed {
                        resumed = true
                        continuation.resume(throwing: CancellationError())
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        queue.async {
            guard !self.stopped else { return }
            self.stopped = true
            self.listener?.cancel()
            self.listener = nil
            for conn in self.connections.values {
                conn.cancel()
            }
            self.connections.removeAll()
        }
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state {
                self?.connections.removeValue(forKey: id)
            } else if case .failed = state {
                self?.connections.removeValue(forKey: id)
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
            guard let self, error == nil else {
                connection.cancel()
                return
            }
            if method == "HEAD" {
                connection.cancel()
                return
            }
            Task {
                await self.streamBytes(from: lower, through: upper, on: connection)
            }
        })
    }

    private func streamBytes(from start: Int64, through end: Int64, on connection: NWConnection) async {
        var cursor = start
        let deadlineWait: Duration = .seconds(45)

        while cursor <= end && !stopped {
            if case .cancelled = connection.state { return }
            if case .failed = connection.state { return }

            let remaining = end - cursor + 1
            let requestLen = Int32(min(remaining, 256 * 1024))
            var waitUntil = ContinuousClock.now.advanced(by: deadlineWait)

            var sentChunk = false
            while !stopped && ContinuousClock.now < waitUntil {
                if case .cancelled = connection.state { return }
                if case .failed = connection.state { return }

                let lookAhead = (1...3).map { cursor + Int64($0) * 512 * 1024 }.filter { $0 < fileSize }
                let result = await loader.readChunk(offset: cursor, length: requestLen, lookAheadOffsets: lookAhead)
                switch result {
                case .data(let chunk):
                    let ok = await sendChunk(chunk, on: connection)
                    guard ok else {
                        connection.cancel()
                        return
                    }
                    cursor += Int64(chunk.count)
                    sentChunk = true
                    waitUntil = ContinuousClock.now.advanced(by: deadlineWait)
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
                connection.cancel()
                return
            }
        }
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func sendChunk(_ data: Data, on connection: NWConnection) async -> Bool {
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
#endif
