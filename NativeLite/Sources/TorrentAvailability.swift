import Foundation

enum TorrentAvailability {
    struct Observation: Codable, Equatable {
        let date: Date
        let transferred: Bool
    }

    private static let key = "torrent-availability-v1"
    private static let maximumAge: TimeInterval = 86_400 * 7
    private static let lock = NSLock()

    static func identifier(for url: URL) -> String? {
        TorrentMetainfo.magnetURI(url).flatMap { TorrentMetainfo.cacheKey(for: $0) }
    }

    static func recent(now: Date = .now, defaults: UserDefaults = .standard) -> [String: Observation] {
        lock.lock()
        defer { lock.unlock() }
        return read(now: now, defaults: defaults)
    }

    static func record(_ id: String, transferred: Bool, now: Date = .now, defaults: UserDefaults = .standard) {
        lock.lock()
        defer { lock.unlock() }
        var current = read(now: now, defaults: defaults)
        guard current[id]?.transferred != transferred || now.timeIntervalSince(current[id]?.date ?? .distantPast) > 3600 else { return }
        current[id] = Observation(date: now, transferred: transferred)
        let newest = Dictionary(uniqueKeysWithValues: current.sorted { $0.value.date > $1.value.date }
            .prefix(80).map { ($0.key, $0.value) })
        if let data = try? JSONEncoder().encode(newest) { defaults.set(data, forKey: key) }
    }

    private static func read(now: Date, defaults: UserDefaults) -> [String: Observation] {
        guard let data = defaults.data(forKey: key), data.count < 64 * 1024,
              let saved = try? JSONDecoder().decode([String: Observation].self, from: data) else { return [:] }
        return saved.filter { now.timeIntervalSince($0.value.date) < maximumAge }
    }
}
