import AVFoundation
import Network
import XCTest
@testable import NativeLite

final class OfflineTransferTests: XCTestCase {
    func testDownloadFailureSeparatesPermissionsExpiryAndTransport() throws {
        let original = try XCTUnwrap(URL(string: "https://example.test/video.mp4"))
        let expired = try XCTUnwrap(URL(string: "https://example.test/video.mp4?expires=1000000000"))
        func refusal(_ status: Int, _ text: String, url: URL = original) throws -> OfflineDownloadFailure {
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            return try XCTUnwrap(OfflineDownloadFailure.rejection(response, prefix: Data(text.utf8), stage: "CDN"))
        }
        guard case .accessDenied = try refusal(200, "You don't have permissions to access offline downloads.") else {
            return XCTFail("Provider denial must not be written as media")
        }
        XCTAssertFalse(try refusal(403, "").isExpired)
        XCTAssertTrue(try refusal(403, "", url: expired).isExpired)
        XCTAssertNil(OfflineDownloadFailure.retryDelay(for: try refusal(403, ""), attempt: 1))
        XCTAssertEqual(OfflineDownloadFailure.retryDelay(for: URLError(.networkConnectionLost), attempt: 1), 2)
        XCTAssertEqual(OfflineDownloadFailure.retryDelay(for: URLError(.notConnectedToInternet), attempt: 3), 8)
        XCTAssertNil(OfflineDownloadFailure.retryDelay(for: URLError(.networkConnectionLost), attempt: 7))
        XCTAssertNil(OfflineByteCheckpoint.RangeReply("bytes 0-100/100"))
        XCTAssertTrue(OfflineDownloadFailure.isSystemFileError(URLError(.cannotCreateFile)))
        XCTAssertFalse(OfflineDownloadFailure.isSystemFileError(URLError(.networkConnectionLost)))
        XCTAssertTrue(OfflineDownloadFailure.storageMessage(CocoaError(.fileWriteOutOfSpace))?.contains("недостаточно") == true)
    }

    func testRezkaDownloadVariantsKeepPlaybackAndExactAdvertisedMP4() {
        let streams = HDRezkaSource.parseQualityRenditions("""
        [720p]https://example.test/720.m3u8 or https://example.test/720.mp4,[1080p Ultra]https://example.test/ultra.m3u8 or https://example.test/ultra.mp4?sig=a%2Bb or https://other.test/ultra.mp4
        """)
        XCTAssertEqual(streams.first?.url, "https://example.test/ultra.m3u8")
        XCTAssertEqual(streams.first?.mp4, ["https://example.test/ultra.mp4?sig=a%2Bb", "https://other.test/ultra.mp4"])
        XCTAssertEqual(streams.last?.mp4, ["https://example.test/720.mp4"])
    }

    @MainActor
    func testCompleteHTTPVideoWithWrongDurationCannotEnterOfflineLibrary() async throws {
        let server = try OfflineFixtureServer()
        let root = try await server.start()
        let (manager, index, mediaID) = makeManager()
        defer { cleanup(manager, index); server.stop() }
        var advertisedEpisode = request(root, "ok.mp4", mediaID, episode: 1)
        advertisedEpisode.expectedDuration = 1_350
        manager.enqueue([advertisedEpisode])
        try await until { manager.activeCount == 0 }
        let item = try XCTUnwrap(manager.items.first)
        XCTAssertEqual(item.status, .failed)
        XCTAssertNil(item.localPlaybackURL)
        XCTAssertNil(item.verifiedDuration)
        XCTAssertTrue(item.errorMessage?.contains("офлайн") == true)
    }

    func testLocalHLSRequiresEverySegmentAndDeclaredVODDuration() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let playlistURL = folder.appendingPathComponent("index.m3u8")
        let playlist = "#EXTM3U\n#EXTINF:4.5,\none.ts\n#EXTINF:2,\ntwo.ts\n#EXT-X-ENDLIST"
        let segment = Data([42])
        try segment.write(to: folder.appendingPathComponent("one.ts"))
        XCTAssertThrowsError(try OfflineMediaIntegrity.hlsDuration(playlist, baseURL: playlistURL))
        try segment.write(to: folder.appendingPathComponent("two.ts"))
        XCTAssertEqual(try OfflineMediaIntegrity.hlsDuration(playlist, baseURL: playlistURL), 6.5)
        XCTAssertThrowsError(try OfflineMediaIntegrity.hlsDuration(
            playlist.replacingOccurrences(of: "two.ts", with: "https://example.test/two.ts"), baseURL: playlistURL
        ))
    }

    @MainActor
    func testRangeResumesAfterConnectionDropAndQueueContinuesOffline() async throws {
        let server = try OfflineFixtureServer()
        let root = try await server.start()
        let (manager, index, mediaID) = makeManager()
        defer { cleanup(manager, index); server.stop() }
        manager.enqueue([
            request(root, "range.mp4", mediaID, episode: 1),
            request(root, "denied.mp4", mediaID, episode: 2),
            request(root, "ok.mp4", mediaID, episode: 3)
        ])
        try await until {
            manager.items.contains { $0.episode == 1 && $0.status == .waitingForNetwork }
        }
        server.restoreConnection()
        try await until { manager.activeCount == 0 }
        XCTAssertTrue(manager.items.first { $0.episode == 2 }?.errorMessage?.contains("источник не разрешил") == true)
        XCTAssertEqual(manager.items.first { $0.episode == 3 }?.status, .completed)
        let first = try XCTUnwrap(manager.items.first { $0.episode == 1 })
        XCTAssertEqual(first.quality, "32p")
        XCTAssertEqual(first.voice, "Fixture voice")
        let file = try XCTUnwrap(first.localPlaybackURL)
        XCTAssertEqual(try Data(contentsOf: file), OfflineFixtureServer.video)
        let ranges = server.requests(for: "/range.mp4")
        XCTAssertEqual(ranges.first, "bytes=0-16777215")
        XCTAssertGreaterThanOrEqual(ranges.count, 3)
        XCTAssertTrue(ranges.dropFirst().allSatisfy { $0 == "bytes=512-\(OfflineFixtureServer.video.count - 1)" })
        XCTAssertTrue(server.ifRangeWasValid)
        server.stop()
        // The one-frame fixture can reach EOF before a playback screenshot is
        // available. Decode the saved frame directly; the live tests use KSPlayer.
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
        let frame = try await generator.image(at: .zero).image
        XCTAssertEqual(frame.width, 64)
        XCTAssertEqual(frame.height, 32)
        print("Direct transfer recovered at byte 512, unaffected episode completed, local frame decoded 64×32")
    }

    @MainActor
    func testSystemTemporaryFileFailureFallsBackWithoutDiscardingRange() async throws {
        let server = try OfflineFixtureServer()
        let root = try await server.start()
        server.restoreConnection()
        let (manager, index, mediaID) = makeManager(directProtocols: [CannotCreateDownloadFile.self])
        defer { cleanup(manager, index); server.stop() }
        manager.enqueue([request(root, "range.mp4", mediaID, episode: 1)])
        try await until { manager.activeCount == 0 }
        let item = try XCTUnwrap(manager.items.first)
        XCTAssertEqual(item.usesLocalStaging, true)
        let saved = try XCTUnwrap(item.localPlaybackURL, item.errorMessage ?? "")
        XCTAssertEqual(try Data(contentsOf: saved), OfflineFixtureServer.video)
        XCTAssertEqual(server.requests(for: "/range.mp4"), ["bytes=0-16777215", "bytes=512-\(OfflineFixtureServer.video.count - 1)"])
        XCTAssertTrue(server.ifRangeWasValid)
        print("System file error -3000: local staging resumed at byte 512 without re-downloading the prefix")
    }

    @MainActor
    func testSeparateAudioHLSAndTextHTMLMasterAndNoValidatorMP4CompleteCleanly() async throws {
        XCTAssertTrue(OfflineDownloadFailure.isBackgroundDaemonError(URLError(.unknown)))
        XCTAssertTrue(OfflineDownloadFailure.isBackgroundDaemonError(URLError(.cannotCreateFile)))
        XCTAssertFalse(OfflineDownloadFailure.isBackgroundDaemonError(URLError(.timedOut)))

        let server = try OfflineFixtureServer()
        let root = try await server.start()
        server.restoreConnection()
        let key = UUID().uuidString
        let index = FileManager.default.temporaryDirectory.appendingPathComponent("offline-\(key).json")
        let manager = DownloadManager(
            indexFileURL: index,
            permitLoopback: true,
            verifyMedia: { url, expected in
                if url.pathExtension.lowercased() == "m3u8" {
                    return try OfflineMediaIntegrity.hlsDuration(String(contentsOf: url, encoding: .utf8), baseURL: url)
                }
                return try await OfflineMediaIntegrity.validate(url, expected: expected)
            }
        )
        let mediaID = key
        defer { cleanup(manager, index); server.stop() }

        let hlsReq = DownloadRequest(
            mediaID: mediaID, title: "Local test", originalTitle: nil, posterURL: nil, kind: .series,
            season: 1, episode: 1, episodeTitle: nil, sourceName: "HDVB / VeoVeo", voice: "Дубляж",
            quality: "32p", remoteURL: root.appendingPathComponent("sep-master.m3u8").absoluteString, subtitles: []
        )
        let mp4Req = DownloadRequest(
            mediaID: mediaID, title: "Local test", originalTitle: nil, posterURL: nil, kind: .series,
            season: 1, episode: 2, episodeTitle: nil, sourceName: "CDN VideoHub", voice: "Fixture voice",
            quality: "32p", remoteURL: root.appendingPathComponent("novalidator.mp4").absoluteString, subtitles: []
        )

        manager.enqueue([hlsReq, mp4Req])
        try await until { manager.activeCount == 0 }

        let hlsItem = try XCTUnwrap(manager.items.first { $0.episode == 1 })
        XCTAssertEqual(hlsItem.status, .completed, hlsItem.errorMessage ?? "")
        let masterURL = try XCTUnwrap(hlsItem.localPlaybackURL)
        let folder = masterURL.deletingLastPathComponent()
        let masterText = try String(contentsOf: masterURL, encoding: .utf8)
        XCTAssertTrue(masterText.contains("#EXT-X-MEDIA:TYPE=AUDIO"))
        XCTAssertTrue(masterText.contains("video.m3u8"))
        XCTAssertTrue(masterText.contains("audio.m3u8"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("video.m3u8").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("audio.m3u8").path))
        let hlsDuration = try OfflineMediaIntegrity.hlsDuration(masterText, baseURL: masterURL)
        XCTAssertEqual(hlsDuration, 2.0, accuracy: 0.01)

        let mp4Item = try XCTUnwrap(manager.items.first { $0.episode == 2 })
        XCTAssertEqual(mp4Item.status, .completed, mp4Item.errorMessage ?? "")
        XCTAssertEqual(mp4Item.fullTransfer, true)
        let mp4URL = try XCTUnwrap(mp4Item.localPlaybackURL)
        XCTAssertEqual(try Data(contentsOf: mp4URL), OfflineFixtureServer.video)
    }

    @MainActor
    func testPartialMP4RestoresCommittedOffsetAfterRelaunch() async throws {
        let server = try OfflineFixtureServer()
        let root = try await server.start()
        let (original, index, mediaID) = makeManager()
        var restored: DownloadManager?
        defer { cleanup(restored ?? original, index); server.stop() }
        original.enqueue([request(root, "range.mp4", mediaID, episode: 1)])
        try await until { original.items.first?.status == .waitingForNetwork }
        let interrupted = try XCTUnwrap(original.items.first)
        let snapshot = try Data(contentsOf: index)
        original.pause(id: interrupted.id)
        try snapshot.write(to: index, options: .atomic)
        server.restoreConnection()
        let manager = DownloadManager(indexFileURL: index, permitLoopback: true)
        restored = manager
        try await until { manager.activeCount == 0 }
        let item = try XCTUnwrap(manager.items.first)
        XCTAssertEqual(item.id, interrupted.id)
        let file = try XCTUnwrap(item.localPlaybackURL, item.errorMessage ?? "")
        XCTAssertEqual(try Data(contentsOf: file), OfflineFixtureServer.video)
        XCTAssertEqual(server.requests(for: "/range.mp4").filter { $0.hasPrefix("bytes=0-") }.count, 1)
    }

    @MainActor
    func testInterruptedHLSRestoresQueueAndReusesSavedSegment() async throws {
        let server = try OfflineFixtureServer()
        let root = try await server.start()
        let (original, index, mediaID) = makeManager()
        var restored: DownloadManager?
        defer { cleanup(restored ?? original, index); server.stop() }
        original.enqueue([request(root, "index.m3u8", mediaID, episode: 1)])
        try await until { original.items.first?.status == .waitingForNetwork }
        let snapshot = try Data(contentsOf: index)
        let id = try XCTUnwrap(original.items.first?.id)
        original.pause(id: id)
        try snapshot.write(to: index, options: .atomic) // Last durable queue state before a process exit.
        server.restoreConnection()
        let manager = DownloadManager(indexFileURL: index, permitLoopback: true, verifyMedia: { url, _ in
            try OfflineMediaIntegrity.hlsDuration(String(contentsOf: url, encoding: .utf8), baseURL: url)
        })
        restored = manager
        try await until { manager.activeCount == 0 }
        let item = try XCTUnwrap(manager.items.first)
        let url = try XCTUnwrap(item.localPlaybackURL, item.errorMessage ?? "")
        let playlist = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(playlist.contains("seg_00000.ts"))
        XCTAssertEqual(server.requests(for: "/first.ts").count, 1)
        XCTAssertGreaterThanOrEqual(server.requests(for: "/second.ts").count, 2)
    }

    @MainActor private func makeManager(directProtocols: [AnyClass]? = nil) -> (DownloadManager, URL, String) {
        let key = UUID().uuidString
        let index = FileManager.default.temporaryDirectory.appendingPathComponent("offline-\(key).json")
        return (DownloadManager(indexFileURL: index, permitLoopback: true, directProtocols: directProtocols), index, key)
    }

    private func request(_ root: URL, _ path: String, _ id: String, episode: Int) -> DownloadRequest {
        DownloadRequest(mediaID: id, title: "Local test", originalTitle: nil, posterURL: nil, kind: .series,
                        season: 1, episode: episode, episodeTitle: nil, sourceName: "Fixture", voice: "Fixture voice",
                        quality: "32p", remoteURL: root.appendingPathComponent(path).absoluteString, subtitles: [])
    }

    @MainActor private func cleanup(_ manager: DownloadManager, _ index: URL) {
        for item in manager.items { manager.cancelAndDelete(id: item.id) }
        try? FileManager.default.removeItem(at: index)
    }

    @MainActor private func until(_ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(20)
        while !condition() {
            guard Date() < end else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(30))
        }
    }
}

private final class CannotCreateDownloadFile: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.path == "/range.mp4" && request.value(forHTTPHeaderField: "Range")?.hasPrefix("bytes=512-") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.cannotCreateFile))
    }
    override func stopLoading() {}
}

private final class OfflineFixtureServer: @unchecked Sendable {
    // Generated color slate, H.264, no third-party material.
    static let video = Data(base64Encoded: "AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAMNbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAA+gAAQAAAQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAjh0cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAA+gAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAEAAAAAgAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAPoAAAAAAABAAAAAAGwbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAABAAAAAQABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAABW21pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAARtzdGJsAAAAt3N0c2QAAAAAAAAAAQAAAKdhdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAEAAIABIAAAASAAAAAAAAAABFUxhdmM2MS4xOS4xMDEgbGlieDI2NAAAAAAAAAAAAAAAGP//AAAALWF2Y0MBQsAK/+EAFmdCwAraEWwEQAAAAwBAAAADAIPEiagBAARozg/IAAAAEHBhc3AAAAABAAAAAQAAABRidHJ0AAAAAAAAAOgAAAAAAAAAGHN0dHMAAAAAAAAAAQAAAAEAAEAAAAAAHHN0c2MAAAAAAAAAAQAAAAEAAAABAAAAAQAAABRzdHN6AAAAAAAAAB0AAAABAAAAFHN0Y28AAAAAAAAAAQAAAz0AAABhdWR0YQAAAFltZXRhAAAAAAAAACFoZGxyAAAAAAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAACxpbHN0AAAAJKl0b28AAAAcZGF0YQAAAAEAAAAATGF2ZjYxLjcuMTAzAAAACGZyZWUAAAAlbWRhdAAAABlliIQ6EYoAAjFxwABDyjgACAXJycnXXXXg")!
    private let listener: NWListener
    private let queue = DispatchQueue(label: "offline.fixture")
    private var log: [String: [String]] = [:]
    private var validIfRange = true
    private var connectionBroken = true
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }

    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.listener.stateUpdateHandler = nil
                    if let port = self.listener.port { continuation.resume(returning: URL(string: "http://127.0.0.1:\(port.rawValue)")!) }
                    else { continuation.resume(throwing: URLError(.cannotConnectToHost)) }
                case .failed(let error):
                    self.listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                self.connections[ObjectIdentifier(connection)] = connection
                connection.start(queue: self.queue)
                self.read(connection, buffer: Data())
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        queue.sync {
            listener.cancel()
            for connection in connections.values { connection.cancel() }
            connections.removeAll()
        }
    }
    func restoreConnection() { queue.sync { connectionBroken = false } }
    func requests(for path: String) -> [String] { queue.sync { log[path] ?? [] } }
    var ifRangeWasValid: Bool { queue.sync { validIfRange } }

    private func read(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, done, error in
            guard let self else { c.cancel(); return }
            let all = buffer + (data ?? Data())
            if all.range(of: Data("\r\n\r\n".utf8)) != nil {
                self.reply(c, request: String(decoding: all, as: UTF8.self))
            } else if done || error != nil || all.count > 16_384 {
                self.close(c)
            } else {
                self.read(c, buffer: all)
            }
        }
    }

    private func close(_ c: NWConnection) {
        c.cancel()
        connections.removeValue(forKey: ObjectIdentifier(c))
    }

    private func reply(_ c: NWConnection, request: String) {
        let lines = request.components(separatedBy: "\r\n")
        let path = lines[0].split(separator: " ").dropFirst().first.map(String.init) ?? ""
        let range = lines.first { $0.lowercased().hasPrefix("range: ") }.map { String($0.dropFirst(7)) } ?? ""
        log[path, default: []].append(range)
        var status = "200 OK"
        var headers = "Content-Type: video/mp4\r\n"
        var data = Self.video
        var length: Int?
        switch path {
        case "/range.mp4":
            let total = data.count
            let start = range.hasPrefix("bytes=512-") ? 512 : 0
            let end = start == 0 ? 511 : total - 1
            status = "206 Partial Content"
            headers += "Content-Range: bytes \(start)-\(end)/\(total)\r\nETag: \"fixture-v1\"\r\n"
            data = data.subdata(in: start..<(end + 1))
            if start > 0 { validIfRange = validIfRange && lines.contains { $0.lowercased() == "if-range: \"fixture-v1\"" } }
            if start > 0, connectionBroken { length = data.count; data = Data(data.prefix(10)) }
        case "/denied.mp4":
            status = "403 Forbidden"
            headers = "Content-Type: text/plain\r\n"
            data = Data("You don't have permissions to access offline downloads.".utf8)
        case "/index.m3u8":
            headers = "Content-Type: application/vnd.apple.mpegurl\r\n"
            data = Data("#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nfirst.ts\n#EXTINF:1,\nsecond.ts\n#EXT-X-ENDLIST\n".utf8)
        case "/first.ts", "/second.ts", "/vseg.ts", "/aseg.aac":
            headers = "Content-Type: video/mp2t\r\n"
            data = Data(repeating: 0x47, count: 188)
            if path == "/second.ts", connectionBroken { length = data.count; data = Data(data.prefix(6)) }
        case "/sep-master.m3u8":
            // HDVB returns #EXTM3U with text/html Content-Type; VeoVeo includes EXT-X-MEDIA TYPE=AUDIO.
            headers = "Content-Type: text/html; charset=UTF-8\r\n"
            data = Data("""
            #EXTM3U
            #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Дубляж",LANGUAGE="ru",DEFAULT=YES,AUTOSELECT=YES,URI="sep-audio.m3u8"
            #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Оригинал",LANGUAGE="ja",URI="sep-audio.m3u8"
            #EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720,AUDIO="aud"
            sep-video.m3u8
            """.utf8)
        case "/sep-video.m3u8":
            headers = "Content-Type: text/html; charset=UTF-8\r\n"
            data = Data("#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nvseg.ts\n#EXTINF:1,\nvseg.ts\n#EXT-X-ENDLIST\n".utf8)
        case "/sep-audio.m3u8":
            headers = "Content-Type: application/vnd.apple.mpegurl\r\n"
            data = Data("#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\naseg.aac\n#EXTINF:1,\naseg.aac\n#EXT-X-ENDLIST\n".utf8)
        case "/novalidator.mp4":
            // CDN VideoHub (okcdn.ru) returns 206 without ETag or Last-Modified, falling back to fullTransfer.
            let total = data.count
            if range.hasPrefix("bytes=0-") {
                let end = min(511, total - 1)
                status = "206 Partial Content"
                headers += "Content-Range: bytes 0-\(end)/\(total)\r\n"
                data = data.subdata(in: 0..<(end + 1))
            }
        default: break
        }
        let response = Data("HTTP/1.1 \(status)\r\n\(headers)Content-Length: \(length ?? data.count)\r\nConnection: close\r\n\r\n".utf8) + data
        c.send(content: response, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.close(c); return }
            c.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in self?.close(c) }
        })
    }
}
