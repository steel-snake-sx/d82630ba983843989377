import Foundation

/// The cache belongs to the torrent engine, not the user. Retire promptly
/// after closing libtorrent and reclaim abandoned data on a later open.
final class TorrentScratchSpace: @unchecked Sendable {
    static let shared = TorrentScratchSpace()
    static let maximumAge: TimeInterval = 24 * 60 * 60
    static let metainfoFolder = "metainfo"

    private let lock = NSLock()
    private var active = Set<String>()

    func make(in caches: URL, now: Date = Date()) throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        let manager = FileManager.default
        let root = caches.appendingPathComponent("NativeLiteTorrent", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        sweep(root, now: now)
        // Older builds used the same UUID naming directly under Caches.
        sweep(caches, now: now)
        let scratch = root.appendingPathComponent("Torrent-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: scratch, withIntermediateDirectories: false)
        active.insert(scratch.standardizedFileURL.path)
        return scratch
    }

    func remove(_ scratch: URL) {
        lock.lock()
        defer { lock.unlock() }
        guard active.remove(scratch.standardizedFileURL.path) != nil else { return }
        try? FileManager.default.removeItem(at: scratch)
    }

    /// Removes all inactive torrent scratch folders immediately (used by Storage Manager).
    func clearIdleCaches(in caches: URL) {
        lock.lock()
        defer { lock.unlock() }
        let manager = FileManager.default
        let root = caches.appendingPathComponent("NativeLiteTorrent", isDirectory: true)
        try? manager.removeItem(at: root.appendingPathComponent(Self.metainfoFolder, isDirectory: true))
        for directory in [root, caches] {
            guard let children = try? manager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for entry in children where entry.lastPathComponent.hasPrefix("Torrent-") {
                guard !active.contains(entry.standardizedFileURL.path) else { continue }
                try? manager.removeItem(at: entry)
            }
        }
    }

    private func sweep(_ root: URL, now: Date) {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let children = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys),
                                                              options: [.skipsHiddenFiles]) else { return }
        for entry in children {
            let name = entry.lastPathComponent
            guard name.hasPrefix("Torrent-"), UUID(uuidString: String(name.dropFirst("Torrent-".count))) != nil,
                  !active.contains(entry.standardizedFileURL.path),
                  let values = try? entry.resourceValues(forKeys: keys), values.isDirectory == true,
                  values.isSymbolicLink == false, let modified = values.contentModificationDate,
                  now.timeIntervalSince(modified) >= Self.maximumAge else { continue }
            try? manager.removeItem(at: entry)
        }
    }
}
