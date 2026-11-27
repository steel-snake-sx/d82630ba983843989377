import Foundation
import ImageIO
import UIKit

/// Routed, bounded artwork shared by visible cells. Decode directly to the
/// requested size instead of letting the main thread decode the original.
actor CatalogArtworkLoader {
    static let shared = CatalogArtworkLoader()
    private static let maxResponseBytes = 8 * 1024 * 1024
    private static let admissions = ArtworkAdmissions(maximum: 4)

    private let memory: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()
    private let disk = URLCache(memoryCapacity: 0, diskCapacity: 80 * 1024 * 1024,
                                directory: StoragePaths.cachesDirectory.appendingPathComponent("CatalogArtwork"))
    private struct Flight {
        let id = UUID()
        let task: Task<Loaded?, Never>
        var waiters: Set<UUID>
    }

    private var inFlight: [String: Flight] = [:]
    private var failures: [String: Date] = [:]

    func image(at address: URL, pixels: Int, routePort: UInt16?) async -> UIImage? {
        let url = Self.sizedURL(address, pixels: pixels)
        let digest = PlaybackVariantPreference.digest(url.absoluteString)
        let thumbnail = "\(digest):\(pixels)" as NSString
        if let image = memory.object(forKey: thumbnail) { return image }
        let requestKey = "\(thumbnail):\(routePort ?? 0)"
        let now = Date()
        if failures[requestKey].map({ $0 > now }) == true { return nil }
        if failures.count >= 100 { failures = failures.filter { $0.value > now } }

        guard let cacheURL = URL(string: "https://catalog-artwork.invalid/\(digest)") else { return nil }
        let cacheKey = URLRequest(url: cacheURL)
        let waiter = UUID()
        let flight: Flight
        if var pending = inFlight[requestKey] {
            pending.waiters.insert(waiter)
            flight = pending
        } else {
            let disk = self.disk
            flight = Flight(task: Task { await Self.load(url: url, disk: disk, cacheKey: cacheKey, pixels: pixels) },
                            waiters: [waiter])
        }
        inFlight[requestKey] = flight
        let result = await withTaskCancellationHandler {
            await flight.task.value
        } onCancel: {
            Task { await self.cancel(waiter: waiter, key: requestKey, flightID: flight.id) }
        }
        guard !Task.isCancelled else { return nil }
        if inFlight[requestKey]?.id == flight.id {
            inFlight[requestKey] = nil
            store(result, requestKey: requestKey, thumbnail: thumbnail, cacheKey: cacheKey, cacheURL: cacheURL)
        }
        return result?.image
    }

    private func cancel(waiter: UUID, key: String, flightID: UUID) {
        guard var flight = inFlight[key], flight.id == flightID else { return }
        flight.waiters.remove(waiter)
        if flight.waiters.isEmpty {
            flight.task.cancel()
            inFlight[key] = nil
        } else {
            inFlight[key] = flight
        }
    }

    private func store(_ result: Loaded?, requestKey: String, thumbnail: NSString, cacheKey: URLRequest, cacheURL: URL) {
        if let result {
            let cgImage = result.image.cgImage
            memory.setObject(result.image, forKey: thumbnail,
                             cost: (cgImage?.bytesPerRow ?? 0) * (cgImage?.height ?? 0))
            if let data = result.cacheableData,
               let response = HTTPURLResponse(url: cacheURL, statusCode: 200, httpVersion: "HTTP/1.1",
                                              headerFields: ["Content-Length": "\(data.count)", "Cache-Control": "max-age=604800"]) {
                disk.storeCachedResponse(CachedURLResponse(response: response, data: data,
                                                           userInfo: ["storedAt": Date()], storagePolicy: .allowed),
                                         for: cacheKey)
            }
        } else {
            failures[requestKey] = Date().addingTimeInterval(12)
        }
    }

    func clear() {
        inFlight.values.forEach { $0.task.cancel() }
        inFlight.removeAll()
        memory.removeAllObjects()
        disk.removeAllCachedResponses()
        failures.removeAll()
    }

    private struct Loaded {
        let image: UIImage
        var cacheableData: Data? = nil
    }

    private static func load(url: URL, disk: URLCache, cacheKey: URLRequest, pixels: Int) async -> Loaded? {
        guard await admissions.acquire() else { return nil }
        let result = Task.isCancelled ? nil : await fetchArtwork(url: url, disk: disk, cacheKey: cacheKey, pixels: pixels)
        await admissions.release()
        return result
    }

    private static func fetchArtwork(url: URL, disk: URLCache, cacheKey: URLRequest, pixels: Int) async -> Loaded? {
        if let cached = disk.cachedResponse(for: cacheKey), let storedAt = cached.userInfo?["storedAt"] as? Date,
           Date().timeIntervalSince(storedAt) < 7 * 86_400,
           let image = thumbnail(from: cached.data, pixels: pixels) { return Loaded(image: image) }
        var request = URLRequest(url: url, timeoutInterval: 7)
        request.httpShouldHandleCookies = false
        request.setValue("image/webp,image/png,image/jpeg,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await RoutedNetworkCore.shared.routedResponse(
            for: request, sourceHint: "Постер", requireHTTPSuccess: true, maximumBytes: maxResponseBytes
        ), !Task.isCancelled, let http = response as? HTTPURLResponse,
            let final = http.url, httpsURL(final.absoluteString) != nil,
            data.count <= maxResponseBytes, let image = thumbnail(from: data, pixels: pixels) else { return nil }
        let cacheControl = http.value(forHTTPHeaderField: "Cache-Control")?.lowercased() ?? ""
        let cacheable = url.query == nil && final.query == nil && !cacheControl.contains("no-store") && !cacheControl.contains("private")
        return Loaded(image: image, cacheableData: cacheable ? data : nil)
    }

    static func decodePersonalArtwork(_ data: Data, pixels: Int) async -> UIImage? {
        guard data.count <= maxResponseBytes else { return nil }
        return thumbnail(from: data, pixels: pixels)
    }

    private static func thumbnail(from data: Data, pixels: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: pixels,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    static func sizedURL(_ original: URL, pixels: Int) -> URL {
        guard original.host == "image.tmdb.org", original.query == nil,
              var components = URLComponents(url: original, resolvingAgainstBaseURL: false) else { return original }
        let parts = original.path.split(separator: "/")
        guard parts.count == 4, parts[0] == "t", parts[1] == "p" else { return original }
        let width = pixels <= 240 ? 185 : pixels <= 580 ? 342 : pixels <= 1_000 ? 780 : 1_280
        components.path = "/t/p/w\(width)/\(parts[3])"
        return components.url ?? original
    }
}

private actor ArtworkAdmissions {
    let maximum: Int
    private var active = 0
    private var queue: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(maximum: Int) { self.maximum = maximum }

    func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if active < maximum {
            active += 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(returning: false) }
                else { queue.append((id, continuation)) }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    func release() {
        if queue.isEmpty { active -= 1 }
        else { queue.removeFirst().continuation.resume(returning: true) }
    }

    private func cancel(_ id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue.remove(at: index).continuation.resume(returning: false)
    }
}
