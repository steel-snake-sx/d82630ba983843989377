import Foundation

enum UXOfflineHistory {
    private static func legacyEpisodeID(for item: DownloadItem) -> String? {
        item.episode.map { "offline-\(item.season ?? 1)-\($0)" }
    }

    static func episodeID(for item: DownloadItem, in history: [WatchRecord]) -> String? {
        guard let episode = item.episode else { return nil }
        if let id = item.historyEpisodeID { return id }

        // Older downloads only stored numbers. A matching number alone does
        // not prove that a provider episode belongs to this specific lineup.
        let season = item.displaySeason ?? 1
        let labelPrefix = "Сезон \(season) · Серия \(episode)"
        let alternatePrefix = item.season == nil ? "Серия \(episode)" : labelPrefix
        let hits = Set(history.compactMap { record -> String? in
            guard record.item.id == item.mediaID, let id = record.episodeID, !id.hasPrefix("offline-"),
                   let label = record.displayEpisodeLabel,
                  [labelPrefix, alternatePrefix].contains(where: {
                      label == $0 || label.hasPrefix($0 + " ·") || label.hasPrefix($0 + " —")
                  }) else { return nil }
            return id
        })
        return hits.count == 1 ? hits.first : legacyEpisodeID(for: item)
    }

    static func record(for item: DownloadItem, in history: [WatchRecord]) -> WatchRecord? {
        let libraryItem = item.toLibraryItem()
        let episodeID = Self.episodeID(for: item, in: history)
        return record(for: libraryItem, episodeID: episodeID, in: history)
    }

    private static func record(for item: LibraryItem, episodeID: String?, in history: [WatchRecord]) -> WatchRecord? {
        let target = WatchTarget(itemID: item.id, episodeID: episodeID)
        return history.first { $0.target == target }
            ?? history.first { $0.episodeID == episodeID && CatalogIdentity.matches($0.item, item) }
    }

    static func download(for record: WatchRecord, in items: [DownloadItem]) -> DownloadItem? {
        // Movie records are shared with online playback; only an explicitly
        // offline episode record can choose the local action from «Моё».
        guard let episodeID = record.episodeID, episodeID.hasPrefix("offline-") else { return nil }
        let matches = items.filter {
            $0.status == .completed && $0.historyEpisodeID == nil && legacyEpisodeID(for: $0) == episodeID
                && CatalogIdentity.matches(record.item, $0.toLibraryItem()) && $0.localPlaybackURL != nil
        }
        // Multiple saved voices/qualities are not interchangeable.
        return matches.count == 1 ? matches.first : nil
    }
}

enum UXOfflineEpisodeFilter {
    static let rangeSize = 100

    static func matches(_ item: DownloadItem, query: String) -> Bool {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return true }
        if clean.allSatisfy(\.isNumber) {
            guard let number = Int(clean) else { return false }
            return item.episode == number
        }
        return item.episodeTitle?.localizedStandardContains(clean) == true
    }

    static func rangeIndex(episode: Int?) -> Int {
        (max(1, episode ?? 1) - 1) / rangeSize
    }

    static func rangeLabel(index: Int) -> String {
        let start = index * rangeSize + 1
        let end = start.addingReportingOverflow(rangeSize - 1)
        return "\(start)–\(end.overflow ? Int.max : end.partialValue)"
    }
}

struct UXDownloadRemoval: Identifiable {
    var id: String { mediaID + (season.map { ":season:\($0)" } ?? ":all") }
    let mediaID: String
    let title: String
    var season: Int? = nil

    var prompt: String {
        season.map { "Удалить сезон \($0)?" } ?? "Удалить «\(title)»?"
    }

    var message: String {
        season == nil
            ? "Все скачанные файлы произведения будут удалены с устройства, а его задачи отменены."
            : "Скачанные файлы сезона будут удалены с устройства, а его задачи отменены."
    }
}
