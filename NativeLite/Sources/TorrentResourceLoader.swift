#if NATIVE_TORRENT
import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Built only when both the C bridge and the platform's libtorrent slice are
/// supplied. The delegate never serves bytes from an unverified partial file.
final class TorrentResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    struct File: Identifiable, Sendable {
        let id: Int32
        let name: String
        let bytes: Int64
    }

    enum Failure: LocalizedError {
        case invalid, noMetadata, unsupported, space, noData

        var errorDescription: String? {
            switch self {
            case .invalid: return "Не удалось открыть раздачу."
            case .noMetadata: return "Не удалось дождаться списка файлов от пиров."
            case .unsupported: return "Не найден выбранный видеофайл MP4, M4V или MOV."
            case .space: return "Недостаточно места для временных данных раздачи."
            case .noData: return "Пиры не успели передать запрошенную часть видео."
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

    private init(handle: OpaquePointer, scratch: URL) {
        self.handle = handle
        self.scratch = scratch
    }

    deinit {
        if let handle { lite_torrent_close(handle) }
        TorrentScratchSpace.shared.remove(scratch)
    }

    static func open(_ url: URL, session: URLSession) async throws -> TorrentResourceLoader {
        let metadata: Data?
        let magnet: String?
        if url.isFileURL {
            metadata = try await background { try TorrentMetainfo.readImported(url) }
            magnet = nil
        } else if let normalized = TorrentMetainfo.magnetURI(url) {
            metadata = nil
            magnet = normalized
        } else {
            guard url.pathExtension.lowercased() == "torrent", httpsURL(url.absoluteString) != nil else {
                throw Failure.invalid
            }
            metadata = try await boundedHTTPSData(session: session, url: url, limit: TorrentMetainfo.limit,
                                                  delegate: HTTPSRedirect())
            magnet = nil
        }
        try Task.checkCancellation()
        let loader = try await background {
            let root = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
            let scratch = try TorrentScratchSpace.shared.make(in: root)
            let handle = scratch.path.withCString { path -> OpaquePointer? in
                if let metadata {
                    return metadata.withUnsafeBytes { data in
                        lite_torrent_metainfo(data.baseAddress, data.count, path)
                    }
                }
                return magnet?.withCString { lite_torrent_magnet($0, path) } ?? nil
            }
            guard let handle else {
                TorrentScratchSpace.shared.remove(scratch)
                throw Failure.invalid
            }
            return TorrentResourceLoader(handle: handle, scratch: scratch)
        }
        if Task.isCancelled {
            loader.close()
            throw CancellationError()
        }
        return loader
    }

    private static func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    func files() async throws -> [File] {
        let end = ContinuousClock.now.advanced(by: .seconds(60))
        while ContinuousClock.now < end {
            try Task.checkCancellation()
            if let result = try await filesIfAvailable() { return result }
            try await Task.sleep(for: .milliseconds(300))
        }
        throw Failure.noMetadata
    }

    private func filesIfAvailable() async throws -> [File]? {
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
                guard count > 0 else {
                    continuation.resume(returning: nil)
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
                    return File(id: index, name: label, bytes: size)
                }
                continuation.resume(returning: files)
            }
        }
    }

    func makeAsset(for file: File) async throws -> AVURLAsset {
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
                var address = URLComponents()
                address.scheme = "ilampa-torrent"
                address.host = "local"
                address.path = "/\(self.scratch.lastPathComponent)/video.\(ext)"
                guard let url = address.url else {
                    continuation.resume(throwing: Failure.invalid)
                    return
                }
                self.file = file
                self.buffer = Data(count: 256 * 1024)
                let asset = AVURLAsset(url: url)
                asset.resourceLoader.setDelegate(self, queue: self.queue)
                continuation.resume(returning: asset)
            }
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
            self.buffer = Data()
            self.lock.lock()
            let handle = self.handle
            self.handle = nil
            self.lock.unlock()
            if let handle { lite_torrent_close(handle) }
            TorrentScratchSpace.shared.remove(self.scratch)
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
            if bytes > 0, bytes <= capacity, activeHandle != nil {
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
