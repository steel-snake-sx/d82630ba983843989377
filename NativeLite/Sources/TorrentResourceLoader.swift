#if NATIVE_TORRENT
import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Built only when both the C bridge and the platform's libtorrent slice are
/// supplied. The delegate never serves bytes from an unverified partial file.
final class TorrentResourceLoader: NSObject, AVAssetResourceLoaderDelegate, TorrentChunkSource, @unchecked Sendable {
    struct File: Identifiable, Sendable {
        let id: Int32
        let name: String
        let path: String
        let bytes: Int64

        var choice: TorrentFileChoice {
            TorrentFileChoice(id: id, name: name, path: path, bytes: bytes)
        }
    }

    struct DownloadProgress: Sendable {
        let doneBytes: Int64
        let totalBytes: Int64
        let downloadRate: Int32
        let connectedPeers: Int32
        let knownPeers: Int32
        let isComplete: Bool
    }

    struct StartupStatus: Equatable, Sendable {
        enum Phase: Equatable, Sendable { case discovery, metadata, video }
        let phase: Phase
        let seconds: Int
        let connected: Int32
        let known: Int32
        var bytes: Int64 = 0
    }

    enum Failure: LocalizedError {
        case invalid, noMetadata, noPeers, unsupported, space, noData, peerWaitExpired

        var errorDescription: String? {
            switch self {
            case .invalid: return "Не удалось открыть раздачу."
            case .noMetadata: return "Не удалось дождаться списка файлов от пиров."
            case .noPeers: return "За время поиска не удалось подключиться ни к одному пиру раздачи."
            case .unsupported: return "Не найден выбранный видеофайл в раздаче."
            case .space: return "Недостаточно места для временных данных раздачи."
            case .noData: return "Пиры не успели передать запрошенную часть видео."
            case .peerWaitExpired: return "Пиры не передали достаточно данных для запуска видео. Повторите попытку или выберите другой источник."
            }
        }
    }

    private struct Read {
        let request: AVAssetResourceLoadingRequest
        let deadline: ContinuousClock.Instant
    }

    private final class HTTPSRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(request.url.flatMap { httpsURL($0.absoluteString) } == nil ? nil : request)
        }
    }

    private let scratch: URL
    private let ownedScratch: Bool
    private let metadataKey: String?
    let startupTrace: PlaybackStartupTrace
    private let queue = DispatchQueue(label: "com.steelsnake.ilampa.lite.torrent", qos: .userInitiated)
    // Only the queue uses/deletes the C handle. The lock lets `close` signal
    // the C atomic cancellation flag from another thread without a use-after-free.
    private let lock = NSLock()
    private var handle: OpaquePointer?
    private var closing = false

    // Remaining mutable state is accessed only on `queue`.
    private var file: File?
    private var pending: [Read] = []
    private var pumping = false
    private var buffer = Data()
    // Most recently started range first, but keep deadlines for older live
    // requests (for example, a demuxer reading a header and tail together).
    private var httpReads: [(transfer: UUID, offset: Int64)] = []
    private var recordedTransfer = false
    private var sawPeer = false

    private init(handle: OpaquePointer, scratch: URL, ownedScratch: Bool, metadataKey: String?, trace: PlaybackStartupTrace) {
        self.handle = handle
        self.scratch = scratch
        self.ownedScratch = ownedScratch
        self.metadataKey = metadataKey
        startupTrace = trace
    }

    deinit {
        if let handle { lite_torrent_close(handle) }
        if ownedScratch { TorrentScratchSpace.shared.remove(scratch) }
    }

    static func open(_ url: URL, session: URLSession, trace: PlaybackStartupTrace,
                     scratchDirectory: URL? = nil) async throws -> TorrentResourceLoader {
        trace.mark(.routeStarted)
        let metadata: Data?
        let magnet: String?
        let metadataKey: String?
        if url.isFileURL {
            metadata = try await background { try TorrentMetainfo.readImported(url) }
            magnet = nil
            metadataKey = nil
        } else if let normalized = TorrentMetainfo.magnetURI(url) {
            metadata = nil
            magnet = normalized
            metadataKey = TorrentMetainfo.cacheKey(for: normalized)
        } else {
            guard url.pathExtension.lowercased() == "torrent", httpsURL(url.absoluteString) != nil else {
                throw Failure.invalid
            }
            metadata = try await boundedHTTPSData(session: session, url: url, limit: TorrentMetainfo.limit,
                                                  delegate: HTTPSRedirect())
            magnet = nil
            metadataKey = nil
        }
        try Task.checkCancellation()
        let loader = try await background {
            let ownedScratch = scratchDirectory == nil
            let scratch: URL
            if let scratchDirectory {
                try FileManager.default.createDirectory(at: scratchDirectory, withIntermediateDirectories: true)
                scratch = scratchDirectory
            } else {
                let root = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                       appropriateFor: nil, create: true)
                scratch = try TorrentScratchSpace.shared.make(in: root)
            }
            let handle = scratch.path.withCString { path -> OpaquePointer? in
                if let metadata {
                    return metadata.withUnsafeBytes { data in
                        lite_torrent_metainfo(data.baseAddress, data.count, path)
                    }
                }
                return magnet?.withCString { uri in
                    if let metadataKey, let cached = try? TorrentMetainfo.readRegularFile(Self.cachedMetainfo(metadataKey)),
                       let restored = cached.withUnsafeBytes({ lite_torrent_cached_magnet(uri, $0.baseAddress, $0.count, path) }) {
                        return restored
                    }
                    return lite_torrent_magnet(uri, path)
                }
            }
            guard let handle else {
                if ownedScratch { TorrentScratchSpace.shared.remove(scratch) }
                throw Failure.invalid
            }
            return TorrentResourceLoader(handle: handle, scratch: scratch, ownedScratch: ownedScratch,
                                         metadataKey: metadataKey, trace: trace)
        }
        if Task.isCancelled {
            loader.close()
            throw CancellationError()
        }
        trace.mark(.torrentEngine)
        return loader
    }

    private static func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    func files(peerWaitSeconds: Int, onProgress: @MainActor (StartupStatus) -> Void) async throws -> [File] {
        var deadline = TorrentPeerWait(seconds: peerWaitSeconds)
        var waitingForMetadata = false
        var last: StartupStatus?
        while deadline.remaining() > 0 {
            try Task.checkCancellation()
            let snapshot = try await discoverySnapshot()
            if let result = snapshot.files {
                startupTrace.mark(.torrentMetadata, count: result.count)
                return result
            }
            if !waitingForMetadata, snapshot.connected > 0 {
                waitingForMetadata = true
                deadline = TorrentPeerWait(seconds: max(25, deadline.remaining()))
            }
            let status = StartupStatus(phase: waitingForMetadata ? .metadata : .discovery, seconds: deadline.remaining(),
                                       connected: snapshot.connected, known: snapshot.known)
            if status != last { last = status; await onProgress(status) }
            let nextPoll = ContinuousClock.now.advanced(by: .milliseconds(250))
            try await Task.sleep(until: min(deadline.deadline, nextPoll), clock: .continuous)
        }
        if let metadataKey { TorrentAvailability.record(metadataKey, transferred: false) }
        startupTrace.mark(waitingForMetadata ? .routeFailed : .peerWaitExpired)
        throw waitingForMetadata ? Failure.noMetadata : Failure.noPeers
    }

    private func discoverySnapshot() async throws -> (files: [File]?, connected: Int32, known: Int32) {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard let handle = self.activeHandle else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let count = lite_torrent_file_count(handle)
                guard count >= 0 else {
                    continuation.resume(throwing: Failure.invalid)
                    return
                }
                let peers = self.peerCounts(handle)
                guard count > 0 else {
                    continuation.resume(returning: (nil, peers.connected, peers.known))
                    return
                }
                let files: [File] = (0..<count).compactMap { index in
                    var name = [CChar](repeating: 0, count: 1024)
                    var size: Int64 = 0
                    let result = name.withUnsafeMutableBufferPointer {
                        lite_torrent_file(handle, index, $0.baseAddress, $0.count, &size)
                    }
                    guard result == 1 else { return nil }
                    let label = name.withUnsafeBufferPointer { String(validatingCString: $0.baseAddress!) } ?? "Видео"
                    var pathBuf = [CChar](repeating: 0, count: 2048)
                    let pathResult = pathBuf.withUnsafeMutableBufferPointer {
                        lite_torrent_file_path(handle, index, $0.baseAddress, $0.count)
                    }
                    let relPath = pathResult == 1
                        ? (pathBuf.withUnsafeBufferPointer { String(validatingCString: $0.baseAddress!) } ?? label)
                        : label
                    return File(id: index, name: label, path: relPath, bytes: size)
                }
                if !files.isEmpty, let metadataKey = self.metadataKey {
                    let size = lite_torrent_copy_metadata(handle, nil, 0)
                    if size > 0 {
                        var metadata = Data(count: Int(size))
                        if metadata.withUnsafeMutableBytes({ lite_torrent_copy_metadata(handle, $0.baseAddress, $0.count) }) == size {
                            Self.cache(metadata, key: metadataKey)
                        }
                    }
                }
                continuation.resume(returning: (files, peers.connected, peers.known))
            }
        }
    }

    private func peerCounts(_ handle: OpaquePointer) -> (connected: Int32, known: Int32) {
        let connected = max(0, lite_torrent_peer_count(handle))
        if !sawPeer, connected > 0 {
            sawPeer = true
            startupTrace.mark(.firstPeer, count: Int(connected))
        }
        return (connected, max(connected, lite_torrent_known_peer_count(handle)))
    }

    private static let metadataDirectory = StoragePaths.torrentCacheRoot
        .appendingPathComponent(TorrentScratchSpace.metainfoFolder, isDirectory: true)

    private static func cachedMetainfo(_ key: String) -> URL {
        metadataDirectory.appendingPathComponent(key).appendingPathExtension("torrent")
    }

    private static func cache(_ metadata: Data, key: String) {
        let fm = FileManager.default
        let path = cachedMetainfo(key)
        try? fm.createDirectory(at: metadataDirectory, withIntermediateDirectories: true)
        try? metadata.write(to: path, options: .atomic)
        let files = (try? fm.contentsOfDirectory(at: metadataDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let newest = files.sorted {
            let left = try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            let right = try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            return (left ?? .distantPast) > (right ?? .distantPast)
        }
        for old in newest.dropFirst(8) { try? fm.removeItem(at: old) }
    }

    func makeAsset(for file: File) async throws -> AVURLAsset {
        let selected = try await selectFile(file)
        var address = URLComponents()
        address.scheme = "ilampa-torrent"
        address.host = "local"
        address.path = "/\(scratch.lastPathComponent)/video.\(selected.ext)"
        guard let url = address.url else { throw Failure.invalid }
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: self.queue)
        return asset
    }

    func selectFile(_ file: File) async throws -> (file: File, ext: String) {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard let handle = self.activeHandle, self.file == nil else {
                    continuation.resume(throwing: Failure.invalid)
                    return
                }
                let disk = try? self.scratch.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                guard file.bytes > 0, let available = disk?.volumeAvailableCapacityForImportantUsage,
                      available > file.bytes, available - file.bytes > 128 * 1024 * 1024 else {
                    continuation.resume(throwing: Failure.space)
                    return
                }
                guard lite_torrent_select(handle, file.id) == 0 else {
                    continuation.resume(throwing: Failure.unsupported)
                    return
                }
                let ext = (file.name as NSString).pathExtension.lowercased()
                self.file = file
                self.buffer = Data(count: 256 * 1024)
                self.startupTrace.mark(.fileSelected)
                continuation.resume(returning: (file, ext.isEmpty ? "mkv" : ext))
            }
        }
    }

    /// Prioritize and verify only the first small span of the selected file.
    /// The normal read cache reuses these pieces when the demuxer opens.
    func waitForVideo(file: File, seconds: Int, onProgress: @MainActor (StartupStatus) -> Void) async throws {
        let wait = TorrentPeerWait(seconds: seconds)
        let target = min(file.bytes, TorrentPeerWait.startupBytes)
        let transfer = UUID()
        defer { endRead(transfer) }
        var received: Int64 = 0
        var last: StartupStatus?
        while wait.remaining() > 0 {
            try Task.checkCancellation()
            let status = await startupStatus(received: received, wait: wait)
            if status != last { last = status; await onProgress(status) }
            switch await readChunk(offset: received, length: Int32(target - received), transfer: transfer,
                                   recordAvailability: false) {
            case .data(let bytes):
                if received == 0 { startupTrace.mark(.firstUsefulBytes, count: bytes.count) }
                received += Int64(bytes.count)
                if received == target {
                    if let metadataKey { TorrentAvailability.record(metadataKey, transferred: true) }
                    startupTrace.mark(.torrentStartupData, count: Int(received))
                    return
                }
            case .pending:
                let nextPoll = ContinuousClock.now.advanced(by: .milliseconds(100))
                try await Task.sleep(until: min(wait.deadline, nextPoll), clock: .continuous)
            case .failed(-3): throw CancellationError()
            case .failed, .eof: throw Failure.noData
            }
        }
        try Task.checkCancellation()
        if let metadataKey { TorrentAvailability.record(metadataKey, transferred: false) }
        startupTrace.mark(.peerWaitExpired, count: Int(received))
        throw Failure.peerWaitExpired
    }

    private func startupStatus(received: Int64, wait: TorrentPeerWait) async -> StartupStatus {
        await withCheckedContinuation { continuation in
            queue.async {
                let peers = self.activeHandle.map { self.peerCounts($0) }
                continuation.resume(returning: StartupStatus(phase: .video, seconds: wait.remaining(),
                                                              connected: peers?.connected ?? 0, known: peers?.known ?? 0,
                                                              bytes: received))
            }
        }
    }

    /// Downloads the currently selected torrent file sequentially until all its
    /// pieces pass verification, then closes the libtorrent session and moves the
    /// verified file directly to `destinationURL`.
    func downloadSelectedFile(peerWaitSeconds: Int = 90, to destinationURL: URL,
                              onProgress: @MainActor (DownloadProgress) -> Void) async throws {
        var lastBytes: Int64 = -1
        var lastProgressAt = ContinuousClock.now
        let stallBudget = max(45, peerWaitSeconds)
        while true {
            try Task.checkCancellation()
            let (progress, relPath): (DownloadProgress, String?) = try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard let handle = self.activeHandle else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    var done: Int64 = 0
                    var total: Int64 = 0
                    var rate: Int32 = 0
                    var complete: Int32 = 0
                    let rc = lite_torrent_download_status(handle, &done, &total, &rate, &complete)
                    if rc == -3 {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    guard rc == 0 else {
                        continuation.resume(throwing: Failure.invalid)
                        return
                    }
                    let peers = self.peerCounts(handle)
                    var pathValue: String?
                    if complete == 1 {
                        if let metadataKey = self.metadataKey {
                            TorrentAvailability.record(metadataKey, transferred: true)
                        }
                        var pathBuf = [CChar](repeating: 0, count: 2048)
                        let pathRC = pathBuf.withUnsafeMutableBufferPointer {
                            lite_torrent_selected_file_path(handle, $0.baseAddress, $0.count)
                        }
                        if pathRC == 0 {
                            pathValue = pathBuf.withUnsafeBufferPointer { String(validatingCString: $0.baseAddress!) }
                        }
                    }
                    let status = DownloadProgress(
                        doneBytes: done, totalBytes: total, downloadRate: rate,
                        connectedPeers: peers.connected, knownPeers: peers.known, isComplete: complete == 1
                    )
                    continuation.resume(returning: (status, pathValue))
                }
            }
            await onProgress(progress)
            if progress.isComplete {
                guard let relPath else { throw Failure.invalid }
                let sourceURL = scratch.appendingPathComponent(relPath)
                await closeAndFlush()
                let fm = FileManager.default
                guard fm.fileExists(atPath: sourceURL.path) else { throw Failure.noData }
                try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: destinationURL.path) { try fm.removeItem(at: destinationURL) }
                try fm.moveItem(at: sourceURL, to: destinationURL)
                return
            }
            if progress.doneBytes != lastBytes {
                lastBytes = progress.doneBytes
                lastProgressAt = ContinuousClock.now
            } else if ContinuousClock.now - lastProgressAt > .seconds(stallBudget) && progress.connectedPeers == 0 {
                if let metadataKey { TorrentAvailability.record(metadataKey, transferred: false) }
                throw Failure.noPeers
            } else if ContinuousClock.now - lastProgressAt > .seconds(stallBudget * 2) {
                if let metadataKey { TorrentAvailability.record(metadataKey, transferred: false) }
                throw Failure.noData
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    private func closeAndFlush() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            closing = true
            let h = handle
            if let h { lite_torrent_cancel(h) }
            lock.unlock()
            queue.async {
                for read in self.pending where !read.request.isFinished && !read.request.isCancelled {
                    read.request.finishLoading(with: CancellationError())
                }
                self.pending.removeAll()
                self.httpReads.removeAll()
                self.buffer = Data()
                self.lock.lock()
                let closingHandle = self.handle
                self.handle = nil
                self.lock.unlock()
                if let closingHandle { lite_torrent_close(closingHandle) }
                continuation.resume()
            }
        }
    }

    func readChunk(offset: Int64, length: Int32, transfer: UUID) async -> TorrentChunk {
        await readChunk(offset: offset, length: length, transfer: transfer, recordAvailability: true)
    }

    func subtitleFile(for selected: File) async throws -> StremioSubtitleFile {
        try await StremioSubtitleFile.fromVerifiedTorrentBytes(length: selected.bytes) { offset in
            let deadline = ContinuousClock.now + .milliseconds(350)
            var block = Data()
            while ContinuousClock.now < deadline {
                try Task.checkCancellation()
                let requested = StremioSubtitleFile.blockSize - block.count
                let chunk = await self.readVerifiedOnly(offset: offset + Int64(block.count),
                                                        length: requested, selected: selected.id)
                switch chunk {
                case .data(let bytes):
                    block.append(bytes)
                    if block.count == StremioSubtitleFile.blockSize { return block }
                case .pending:
                    try await Task.sleep(for: .milliseconds(35))
                case .eof, .failed:
                    throw Failure.noData
                }
            }
            throw Failure.noData
        }
    }

    private func readVerifiedOnly(offset: Int64, length: Int, selected: Int32) async -> TorrentChunk {
        await withCheckedContinuation { continuation in
            queue.async {
                guard let handle = self.activeHandle, self.file?.id == selected else {
                    continuation.resume(returning: .failed(-3))
                    return
                }
                // This native call can read a verified piece from disk. It
                // never adds a request to httpReads or changes peer deadlines.
                var data = Data(count: length)
                let result = data.withUnsafeMutableBytes {
                    lite_torrent_read(handle, offset, $0.baseAddress, Int32(length))
                }
                if result > 0 && result <= length {
                    continuation.resume(returning: .data(Data(data.prefix(Int(result)))))
                } else if result == -2 {
                    continuation.resume(returning: .pending)
                } else {
                    continuation.resume(returning: .failed(result))
                }
            }
        }
    }

    private func readChunk(offset: Int64, length: Int32, transfer: UUID, recordAvailability: Bool) async -> TorrentChunk {
        await withCheckedContinuation { continuation in
            queue.async {
                guard let handle = self.activeHandle, let file = self.file else {
                    continuation.resume(returning: .failed(-3))
                    return
                }
                if offset >= file.bytes {
                    continuation.resume(returning: .eof)
                    return
                }
                if let index = self.httpReads.firstIndex(where: { $0.transfer == transfer }) {
                    self.httpReads[index].offset = offset
                } else {
                    self.httpReads.insert((transfer, offset), at: 0)
                }
                let prio = self.prioritizeHTTPReads(handle)
                if prio < 0 {
                    continuation.resume(returning: .failed(prio))
                    return
                }
                let cap = max(1, min(length, Int32(self.buffer.count)))
                let bytes = self.buffer.withUnsafeMutableBytes {
                    lite_torrent_read(handle, offset, $0.baseAddress, cap)
                }
                if self.activeHandle == nil {
                    continuation.resume(returning: .failed(-3))
                } else if bytes > 0, bytes <= cap {
                    if recordAvailability, !self.recordedTransfer, let metadataKey = self.metadataKey {
                        self.recordedTransfer = true
                        TorrentAvailability.record(metadataKey, transferred: true)
                    }
                    let chunk = self.buffer.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: Int(bytes)) }
                    continuation.resume(returning: .data(chunk))
                } else if bytes == 0 {
                    continuation.resume(returning: .eof)
                } else if bytes == -2 {
                    continuation.resume(returning: .pending)
                } else {
                    continuation.resume(returning: .failed(bytes))
                }
            }
        }
    }

    func endRead(_ transfer: UUID) {
        queue.async {
            self.httpReads.removeAll { $0.transfer == transfer }
            if let handle = self.activeHandle { _ = self.prioritizeHTTPReads(handle) }
        }
    }

    private func prioritizeHTTPReads(_ handle: OpaquePointer) -> Int32 {
        let offsets = httpReads.prefix(16).map(\.offset)
        return offsets.withUnsafeBufferPointer {
            lite_torrent_prioritize(handle, $0.baseAddress, $0.count)
        }
    }

    func close() {
        lock.lock()
        if closing {
            lock.unlock()
            return
        }
        closing = true
        if let handle { lite_torrent_cancel(handle) }
        lock.unlock()
        queue.async {
            for read in self.pending where !read.request.isFinished && !read.request.isCancelled {
                read.request.finishLoading(with: CancellationError())
            }
            self.pending.removeAll()
            self.httpReads.removeAll()
            self.buffer = Data()
            self.lock.lock()
            let handle = self.handle
            self.handle = nil
            self.lock.unlock()
            if let handle { lite_torrent_close(handle) }
            if self.ownedScratch { TorrentScratchSpace.shared.remove(self.scratch) }
        }
    }

    private var activeHandle: OpaquePointer? {
        lock.lock()
        defer { lock.unlock() }
        return closing ? nil : handle
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard activeHandle != nil, let file else { return false }
        if let info = request.contentInformationRequest {
            let ext = (file.name as NSString).pathExtension
            info.contentType = UTType(filenameExtension: ext)?.identifier ?? UTType.movie.identifier
            info.contentLength = file.bytes
            info.isByteRangeAccessSupported = true
        }
        guard request.dataRequest != nil else {
            request.finishLoading()
            return true
        }
        pending.removeAll { $0.request.isCancelled || $0.request.isFinished }
        guard pending.count < 16 else { return false }
        pending.append(Read(request: request, deadline: ContinuousClock.now.advanced(by: .seconds(40))))
        startPump()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        pending.removeAll { $0.request === request }
        startPump()
    }

    private func startPump(delay: DispatchTimeInterval = .milliseconds(0)) {
        guard !pumping else { return }
        pumping = true
        queue.asyncAfter(deadline: .now() + delay) {
            self.pumping = false
            self.pump()
        }
    }

    private func pump() {
        guard let handle = activeHandle, let file else { return }
        let reads = pending
        pending.removeAll(keepingCapacity: true)
        var live: [(read: Read, data: AVAssetResourceLoadingDataRequest, range: TorrentByteRange)] = []
        for read in reads {
            let request = read.request
            guard !request.isCancelled, !request.isFinished else { continue }
            guard let data = request.dataRequest,
                  let range = TorrentByteRange(requestedOffset: data.requestedOffset, currentOffset: data.currentOffset,
                                               requestedLength: data.requestedLength, toEnd: data.requestsAllDataToEndOfResource,
                                               fileSize: file.bytes) else {
                request.finishLoading(with: Failure.invalid)
                continue
            }
            if range.count == 0 { request.finishLoading() }
            else { live.append((read, data, range)) }
        }

        // A new seek wins the read-ahead window, but a simultaneous start/end
        // probe (e.g. a MOV/MP4 index at EOF) never blocks the other reads.
        let offsets = live.reversed().map { $0.range.lower }
        let prioritized = offsets.withUnsafeBufferPointer { lite_torrent_prioritize(handle, $0.baseAddress, $0.count) }
        guard prioritized == 0 else {
            let error: Error = prioritized == -3 ? CancellationError() : Failure.invalid
            for entry in live where !entry.read.request.isCancelled { entry.read.request.finishLoading(with: error) }
            close()
            return
        }
        var progressed = false
        for (read, data, range) in live {
            let request = read.request
            guard !request.isCancelled, !request.isFinished else { continue }
            let capacity = Int32(min(range.count, Int64(buffer.count)))
            let bytes = buffer.withUnsafeMutableBytes {
                lite_torrent_read(handle, range.lower, $0.baseAddress, capacity)
            }
            guard !request.isCancelled, !request.isFinished else { continue }
            if activeHandle == nil {
                request.finishLoading(with: CancellationError())
            } else if bytes > 0, bytes <= capacity {
                progressed = true
                let chunk = buffer.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: Int(bytes)) }
                data.respond(with: chunk)
                if Int64(bytes) == range.count {
                    request.finishLoading()
                } else {
                    pending.append(Read(request: request, deadline: ContinuousClock.now.advanced(by: .seconds(40))))
                }
            } else if bytes == -2, ContinuousClock.now < read.deadline {
                pending.append(read)
            } else {
                let error: Error
                switch bytes {
                case -2: error = Failure.noData
                case -3: error = CancellationError()
                default: error = Failure.invalid
                }
                request.finishLoading(with: error)
            }
        }
        if pending.isEmpty {
            _ = lite_torrent_prioritize(handle, nil, 0)
        } else {
            startPump(delay: .milliseconds(progressed ? 0 : 35))
        }
    }
}
#endif
