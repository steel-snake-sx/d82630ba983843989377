import Foundation

enum UXSearchHistory {
    static let enabledKey = "ux-search-history-enabled-v1"
    static let queriesKey = "ux-search-recent-queries-v1"
    static let openedKey = "ux-search-recent-opens-v1"
    private static let legacyEnabledKey = "save_search_history"
    private static let legacyQueriesKey = "ilampa_recent_searches"

    static func migrate(defaults: UserDefaults = .standard) {
        if defaults.object(forKey: enabledKey) == nil,
           let oldPreference = defaults.object(forKey: legacyEnabledKey) as? Bool {
            defaults.set(oldPreference, forKey: enabledKey)
        }
        if let oldQueries = defaults.stringArray(forKey: legacyQueriesKey) {
            if defaults.object(forKey: queriesKey) == nil {
                defaults.set(encode(oldQueries), forKey: queriesKey)
            }
            defaults.removeObject(forKey: legacyQueriesKey)
        }
    }

    static func clearAll(defaults: UserDefaults = .standard) {
        clearQueries(defaults: defaults)
        defaults.removeObject(forKey: openedKey)
    }

    static func clearQueries(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: legacyQueriesKey)
        defaults.removeObject(forKey: queriesKey)
    }

    static func recording(query: String, in queries: [String]) -> [String] {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return queries }
        return Array(([clean] + queries.filter { $0.compare(clean, options: .caseInsensitive) != .orderedSame }).prefix(12))
    }

    static func recording(opened item: LibraryItem, in items: [LibraryItem]) -> [LibraryItem] {
        Array(([item.metadataOnly] + items.filter { !CatalogIdentity.matches($0, item) }).prefix(8))
    }

    static func encode<T: Encodable>(_ entries: [T]) -> Data {
        (try? JSONEncoder().encode(entries)) ?? Data()
    }

    static func decode<T: Decodable>(_ data: Data, as _: T.Type) -> [T] {
        (try? JSONDecoder().decode([T].self, from: data)) ?? []
    }
}
