import Foundation

/// Stable playback identity, independent of short-lived CDN URLs.
struct WatchTarget: Codable, Hashable {
    let itemID: String
    let episodeID: String?
}

struct PlayerEpisodeChoice: Identifiable {
    let id: String
    let label: String
    let isCurrent: Bool
    let select: () -> Void
    var season: String? = nil
    var number: String? = nil
    var name: String? = nil
    var selectWithVariant: ((PlaybackVariantPreference?) -> Void)? = nil
}

struct WatchContext {
    let item: LibraryItem
    let episodeID: String?
    let episodeLabel: String?
    var previousEpisode: (() -> Void)? = nil
    var nextEpisode: (() -> Void)? = nil
    var episodeChoices: [PlayerEpisodeChoice] = []
    var variant: PlaybackVariantPreference? = nil
    var declaredQuality: String? = nil
    var playerVariantMetadata: [MediaLink: PlayerVariantMetadata] = [:]
    var previousEpisodeWithVariant: ((PlaybackVariantPreference?) -> Void)? = nil
    var nextEpisodeWithVariant: ((PlaybackVariantPreference?) -> Void)? = nil
    var liveAlternatives: PlaybackAlternatives? = nil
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
    let variant: PlaybackVariantPreference?

    private enum CodingKeys: String, CodingKey {
        case item, episodeID, episodeLabel, seconds, duration, updatedAt, variant
    }

    init(item: LibraryItem, episodeID: String?, episodeLabel: String?, seconds: Double,
         duration: Double, updatedAt: Date, variant: PlaybackVariantPreference? = nil) {
        self.item = item
        self.episodeID = episodeID
        self.episodeLabel = episodeLabel
        self.seconds = seconds
        self.duration = duration
        self.updatedAt = updatedAt
        self.variant = variant
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(item: try values.decode(LibraryItem.self, forKey: .item),
                  episodeID: try values.decodeIfPresent(String.self, forKey: .episodeID),
                  episodeLabel: try values.decodeIfPresent(String.self, forKey: .episodeLabel),
                  seconds: try values.decode(Double.self, forKey: .seconds),
                  duration: try values.decode(Double.self, forKey: .duration),
                  updatedAt: try values.decode(Date.self, forKey: .updatedAt),
                  // An unsupported future preference must not erase progress.
                  variant: try? values.decodeIfPresent(PlaybackVariantPreference.self, forKey: .variant))
    }

    var target: WatchTarget { .init(itemID: item.id, episodeID: episodeID) }
    var fraction: Double {
        guard seconds.isFinite, duration.isFinite, duration > 0 else { return 0 }
        return max(0, min(1, seconds / duration))
    }
    var canResume: Bool { seconds >= 10 && fraction < 0.95 }

    static func record(in records: [Self], item: LibraryItem, episodeID: String?,
                       episodeLabel: String?, seconds: Double, duration: Double, now: Date = .now,
                       variant: PlaybackVariantPreference? = nil) -> [Self] {
        guard seconds.isFinite, duration.isFinite, duration >= 15, seconds >= 3 else { return records }
        let new = Self(item: item.metadataOnly, episodeID: episodeID, episodeLabel: episodeLabel,
                       seconds: min(seconds, duration), duration: duration, updatedAt: now, variant: variant)
        return Array(([new] + records.filter { $0.target != new.target }).prefix(100))
    }

    static func record(in records: [Self], context: WatchContext, seconds: Double,
                       duration: Double, now: Date = .now) -> [Self] {
        record(in: records, item: context.item, episodeID: context.episodeID, episodeLabel: context.episodeLabel,
               seconds: seconds, duration: duration, now: now, variant: context.variant)
    }
}
