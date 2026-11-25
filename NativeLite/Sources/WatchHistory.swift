import Foundation

/// Stable playback identity, independent of short-lived CDN URLs.
struct WatchTarget: Codable, Hashable {
    let itemID: String
    let episodeID: String?
}

struct WatchContext {
    let item: LibraryItem
    let episodeID: String?
    let episodeLabel: String?
    var previousEpisode: (() -> Void)? = nil
    var nextEpisode: (() -> Void)? = nil
    var target: WatchTarget { .init(itemID: item.id, episodeID: episodeID) }
}

struct WatchRecord: Codable, Identifiable {
    struct ID: Hashable {
        let target: WatchTarget
    }

    var id: ID { ID(target: target) }
    let item: LibraryItem
    let episodeID: String?
    let episodeLabel: String?
    let seconds: Double
    let duration: Double
    let updatedAt: Date

    var target: WatchTarget { .init(itemID: item.id, episodeID: episodeID) }
    var fraction: Double {
        guard seconds.isFinite, duration.isFinite, duration > 0 else { return 0 }
        return max(0, min(1, seconds / duration))
    }
    var canResume: Bool { seconds >= 10 && fraction < 0.95 }

    static func record(in records: [Self], item: LibraryItem, episodeID: String?,
                       episodeLabel: String?, seconds: Double, duration: Double, now: Date = .now) -> [Self] {
        guard seconds.isFinite, duration.isFinite, duration >= 15, seconds >= 3 else { return records }
        let new = Self(item: item.metadataOnly, episodeID: episodeID, episodeLabel: episodeLabel,
                       seconds: min(seconds, duration), duration: duration, updatedAt: now)
        return Array(([new] + records.filter { $0.target != new.target }).prefix(100))
    }
}
