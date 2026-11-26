import Foundation

/// Reopen public shelves while they refresh. Private catalog rows and access
/// tokens are never written to this cache.
actor CatalogHomeCache {
    static let shared = CatalogHomeCache()
    private let url = StoragePaths.cachesDirectory.appendingPathComponent("PublicCatalogSnapshot.json")

    private struct Snapshot: Codable {
        let configuration: String
        let storedAt: Date
        let items: [LibraryItem]
    }

    func load(configuration: String) -> [LibraryItem] {
        guard let data = try? Data(contentsOf: url), data.count <= 4 * 1_024 * 1_024,
              let saved = try? JSONDecoder().decode(Snapshot.self, from: data), saved.configuration == configuration,
              Date().timeIntervalSince(saved.storedAt) < 24 * 3_600 else { return [] }
        return saved.items
    }

    func save(_ items: [LibraryItem], configuration: String) {
        guard !items.isEmpty, !Task.isCancelled,
              let data = try? JSONEncoder().encode(Snapshot(configuration: configuration, storedAt: .now, items: items)),
              data.count <= 4 * 1_024 * 1_024 else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    func clear() {
        try? FileManager.default.removeItem(at: url)
    }
}
