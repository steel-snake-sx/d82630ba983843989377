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

    private init(handle: OpaquePointer, scratch: URL) {
        self.handle = handle
        self.scratch = scratch
    }

    deinit {
        if let handle { lite_torrent_close(handle) }
        try? FileManager.default.removeItem(at: scratch)
    }

    static func open(_ url: URL, session: URLSession) async throws -> TorrentResourceLoader {
        let metadata: Data?
        if url.scheme == "magnet" {
            metadata = nil
        } else {
            metadata = try await boundedHTTPSData(session: session, url: url)
        }
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let root = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                           appropriateFor: nil, create: true)
                    let scratch = root.appendingPathComponent("Torrent-\(UUID().uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
                    let handle = scratch.path.withCString { path -> OpaquePointer? in
                        if let metadata {
                            return metadata.withUnsafeBytes { data in
                                lite_torrent_metainfo(data.baseAddress, data.count, path)
                            }
                        }
                        return url.absoluteString.withCString { lite_torrent_magnet($0, path) }
                    }
                    guard let handle else {
                        try? FileManager.default.removeItem(at: scratch)
                        throw Failure.invalid
                    }
                    continuation.resume(returning: TorrentResourceLoader(handle: handle, scratch: scratch))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func files() async throws -> [File] {
        let end = ContinuousClock.now.advanced(by: .seconds(35))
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
                guard let available = disk?.volumeAvailableCapacityForImportantUsage,
                      available > file.bytes + 128 * 1024 * 1024 else {
                    continuation.resume(throwing: Failure.space)
                    return
                }
                guard lite_torrent_select(handle, file.id) == 0 else {
                    continuation.resume(throwing: Failure.unsupported)
                    return
                }
                self.file = file
                let ext = (file.name as NSString).pathExtension.lowercased()
                let asset = AVURLAsset(url: URL(string: "ilampa-torrent://local/video.\(ext)")!)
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
            for read in self.pending { read.request.finishLoading(with: CancellationError()) }
            self.pending.removeAll()
            self.lock.lock()
            let handle = self.handle
            self.handle = nil
            self.lock.unlock()
            if let handle { lite_torrent_close(handle) }
            try? FileManager.default.removeItem(at: self.scratch)
        }
    }

    private var activeHandle: OpaquePointer? {
        lock.lock()
        defer { lock.unlock() }
        return closing ? nil : handle
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard activeHandle != nil, let file, pending.count < 16 else { return false }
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
        pending.append(Read(request: request, deadline: ContinuousClock.now.advanced(by: .seconds(40))))
        startPump()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        pending.removeAll { $0.request === request }
    }

    private func startPump(delay: DispatchTimeInterval = .milliseconds(0)) {
        guard !pumping, !pending.isEmpty else { return }
        pumping = true
        queue.asyncAfter(deadline: .now() + delay) {
            self.pumping = false
            self.pump()
        }
    }

    private func pump() {
        guard let handle = activeHandle, let file, let read = pending.first else { return }
        pending.removeFirst()
        let request = read.request
        guard !request.isCancelled, !request.isFinished else { startPump(); return }
        guard let data = request.dataRequest,
              let range = TorrentByteRange(requestedOffset: data.requestedOffset, currentOffset: data.currentOffset,
                                           requestedLength: data.requestedLength, toEnd: data.requestsAllDataToEndOfResource,
                                           fileSize: file.bytes) else {
            request.finishLoading(with: Failure.invalid)
            startPump()
            return
        }
        guard range.count > 0 else { request.finishLoading(); startPump(); return }
        var buffer = Data(count: Int(min(range.count, 256 * 1024)))
        let bytes = buffer.withUnsafeMutableBytes {
            lite_torrent_read(handle, range.lower, $0.baseAddress, Int32($0.count))
        }
        guard !request.isCancelled, !request.isFinished else { startPump(); return }
        if bytes == -2 && ContinuousClock.now < read.deadline {
            // Keep the same piece prioritized until it arrives or AVPlayer
            // cancels the range. Alternating incomplete requests could starve both.
            pending.insert(read, at: 0)
            startPump(delay: .milliseconds(25))
            return
        }
        if bytes > 0 && Int(bytes) <= buffer.count {
            buffer.count = Int(bytes)
            data.respond(with: buffer)
            if Int64(bytes) == range.count {
                request.finishLoading()
            } else {
                pending.append(Read(request: request, deadline: ContinuousClock.now.advanced(by: .seconds(40))))
            }
        } else {
            request.finishLoading(with: bytes == -2 ? Failure.noData : Failure.invalid)
        }
        startPump()
    }
}
#endif
