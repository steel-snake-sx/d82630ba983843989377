import SwiftUI

/// Offline queue and completed library are backed by the same download manager.
struct DownloadsView: View {
    @ObservedObject private var downloads = DownloadManager.shared
    @State private var removal: UXDownloadRemoval?
    let history: [WatchRecord]
    let artwork: (LibraryItem) -> PersonalArtwork?
    let playOffline: (DownloadItem) -> Void

    init(history: [WatchRecord] = [], artwork: @escaping (LibraryItem) -> PersonalArtwork? = { _ in nil },
         playOffline: @escaping (DownloadItem) -> Void) {
        self.history = history
        self.artwork = artwork
        self.playOffline = playOffline
    }

    var body: some View {
        UXLibraryPage {
            UXHeading("Загрузки", subtitle: summary)
                .padding(.bottom, 24)
            if let warning = downloads.storageWarning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(UXColor.adaptive(dark: 0xFFD190, light: 0x854B20))
                    .padding(.bottom, 16)
            }
            activeQueueSection
            downloadedTitlesSection
            NavigationLink {
                StorageSettingsView(back: "Загрузки")
            } label: {
                Label("Управление хранилищем", systemImage: "internaldrive")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(UXColor.text)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 45)
                    .background(UXColor.surface, in: .rect(cornerRadius: 12))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("uxDownloadStorage")
            .padding(.top, 14)
        }
        .uxSubnavigation("Загрузки", back: "Моё")
        .alert(item: $removal) { removal in
            Alert(title: Text(removal.prompt), message: Text(removal.message),
                  primaryButton: .destructive(Text("Удалить")) {
                      downloads.deleteTitle(mediaID: removal.mediaID)
                  },
                  secondaryButton: .cancel(Text("Отмена")))
        }
    }

    private var summary: String {
        let completed = downloads.items.filter { $0.status == .completed }
        let bytes = completed.reduce(Int64(0)) { $0 + $1.bytesDownloaded }
        return "Файлов: \(completed.count) · \(StorageManager.formatBytes(bytes))"
    }

    @ViewBuilder private var activeQueueSection: some View {
        let active = downloads.items.filter { $0.status != .completed }
        if !active.isEmpty {
            UXSectionTitle("Очередь")
                .padding(.bottom, 10)
            UXGroup {
                LazyVStack(spacing: 0) {
                    ForEach(active) { item in
                        if item.id != active.first?.id { UXRule() }
                        ActiveDownloadRow(item: item, artwork: artwork(item.toLibraryItem()))
                    }
                }
            }
            .padding(.bottom, 24)
        }
    }

    @ViewBuilder private var downloadedTitlesSection: some View {
        let groups = downloads.groupedByTitle().filter { group in
            group.items.contains { $0.status == .completed }
        }
        UXSectionTitle("Скачано")
            .padding(.bottom, 10)
        if groups.isEmpty {
            UXGroup {
                UXLibraryEmpty("Пока нет скачанных файлов",
                               subtitle: "Выберите произведение и нажмите «Скачать», чтобы смотреть без интернета.",
                               symbol: "arrow.down.to.line")
            }
        } else {
            UXGroup {
                LazyVStack(spacing: 0) {
                    ForEach(groups) { group in
                        if group.id != groups.first?.id { UXRule() }
                        NavigationLink {
                            DownloadedTitleDetailView(mediaID: group.mediaID, history: history,
                                                      artwork: artwork, playOffline: playOffline)
                        } label: {
                            DownloadedTitleCardRow(group: group, artwork: group.items.first.flatMap {
                                artwork($0.toLibraryItem())
                            })
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) {
                                removal = UXDownloadRemoval(mediaID: group.mediaID, title: group.title)
                            } label: {
                                Label("Удалить произведение", systemImage: "trash")
                            }
                        }
                        .accessibilityAction(named: Text("Удалить произведение")) {
                            removal = UXDownloadRemoval(mediaID: group.mediaID, title: group.title)
                        }
                    }
                }
            }
        }
    }
}

private struct DownloadedTitleCardRow: View {
    let group: DownloadTitleGroup
    let artwork: PersonalArtwork?

    private var subtitle: String {
        let completed = group.items.filter { $0.status == .completed }
        let seasons = Set(completed.compactMap(\.displaySeason)).sorted()
        let bytes = completed.reduce(Int64(0)) { $0 + $1.bytesDownloaded }
        var parts = [
            group.kind == .movie && completed.count == 1 ? "Фильм" : "Эпизодов: \(completed.count)",
            StorageManager.formatBytes(bytes)
        ]
        if let first = seasons.first {
            parts.append(seasons.count == 1 ? "Сезон \(first)" : "Сезонов: \(seasons.count)")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        UXLibraryRow(group.title, subtitle: subtitle) {
            LitePoster(address: group.posterURL, artwork: artwork)
                .frame(width: 42, height: 63)
        }
    }
}

/// The downloaded title has its own stack entry so its filter and scroll stay
/// in place when the player is presented or another tab is selected.
struct DownloadedTitleDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var downloads = DownloadManager.shared
    @AppStorage("watch-history-v1") private var liveHistoryData: Data?
    @State private var removal: UXDownloadRemoval?
    @State private var query = ""
    @State private var rangeSelection: [Int?: Int] = [:]

    let mediaID: String
    let history: [WatchRecord]
    let artwork: (LibraryItem) -> PersonalArtwork?
    let playOffline: (DownloadItem) -> Void

    init(mediaID: String, history: [WatchRecord], artwork: @escaping (LibraryItem) -> PersonalArtwork? = { _ in nil },
         playOffline: @escaping (DownloadItem) -> Void) {
        self.mediaID = mediaID
        self.history = history
        self.artwork = artwork
        self.playOffline = playOffline
    }

    private var group: DownloadTitleGroup? {
        downloads.groupedByTitle().first { $0.mediaID == mediaID }
    }

    private var watchHistory: [WatchRecord] {
        if let liveHistoryData { return (try? JSONDecoder().decode([WatchRecord].self, from: liveHistoryData)) ?? [] }
        return history
    }

    private var isFiltering: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        UXLibraryPage {
            if let group {
                header(for: group)
                let episodes = group.items.contains { $0.episode != nil }
                if episodes {
                    episodeSearch
                        .padding(.top, 17)
                }
                ForEach(group.seasons, id: \.season) { season in
                    seasonSection(season, in: group)
                }
                if isFiltering, !group.items.contains(where: { UXOfflineEpisodeFilter.matches($0, query: query) }) {
                    UXLibraryEmpty("Эпизоды не найдены", subtitle: "Попробуйте другой номер или название.", symbol: "magnifyingglass")
                        .padding(.top, 16)
                }
                Button(role: .destructive) {
                    removal = UXDownloadRemoval(mediaID: group.mediaID, title: group.title)
                } label: {
                    Label("Удалить произведение", systemImage: "trash")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(UXDownloadStyle.danger)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(UXColor.surface, in: .rect(cornerRadius: 12))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, 18)
            } else {
                UXLibraryEmpty("Нет скачанных файлов для этого произведения", symbol: "film")
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .uxSubnavigation("Скачано", back: "Загрузки")
        .alert(item: $removal) { removal in
            Alert(title: Text(removal.prompt), message: Text(removal.message),
                  primaryButton: .destructive(Text("Удалить")) {
                      if let season = removal.season {
                          downloads.deleteSeason(mediaID: removal.mediaID, season: season)
                      } else {
                          downloads.deleteTitle(mediaID: removal.mediaID)
                          dismiss()
                      }
                  },
                  secondaryButton: .cancel(Text("Отмена")))
        }
    }

    private func header(for group: DownloadTitleGroup) -> some View {
        let completed = group.items.filter { $0.status == .completed }
        let bytes = completed.reduce(Int64(0)) { $0 + $1.bytesDownloaded }
        return HStack(spacing: 13) {
            LitePoster(address: group.posterURL, artwork: group.items.first.flatMap { artwork($0.toLibraryItem()) })
                .frame(width: 66, height: 99)
            VStack(alignment: .leading, spacing: 5) {
                Text(group.title)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(UXColor.text)
                    .accessibilityAddTraits(.isHeader)
                Text("Файлов: \(completed.count) · \(StorageManager.formatBytes(bytes))")
                    .font(.footnote)
                    .foregroundStyle(UXColor.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var episodeSearch: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(UXColor.muted)
                .accessibilityHidden(true)
            TextField("Номер или название серии", text: $query)
                .autocorrectionDisabled()
                .font(.subheadline)
                .foregroundStyle(UXColor.text)
                .tint(UXColor.accent)
                .accessibilityIdentifier("offlineEpisodeSearch")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark")
                        .font(.footnote)
                        .foregroundStyle(UXColor.muted)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Очистить поиск серии")
            }
        }
        .padding(.leading, 13)
        .padding(.trailing, query.isEmpty ? 13 : 0)
        .frame(minHeight: 44)
        .background(UXColor.surface, in: .rect(cornerRadius: 12))
    }

    @ViewBuilder private func seasonSection(_ season: DownloadSeasonGroup, in group: DownloadTitleGroup) -> some View {
        let ranges = Dictionary(grouping: season.items) { UXOfflineEpisodeFilter.rangeIndex(episode: $0.episode) }
        let keys = ranges.keys.sorted()
        let history = watchHistory
        let defaultKey = defaultRange(for: season, keys: keys, history: history)
        let selected = rangeSelection[season.season].flatMap { keys.contains($0) ? $0 : nil } ?? defaultKey
        let pageable = !isFiltering && season.items.count > UXOfflineEpisodeFilter.rangeSize && keys.count > 1
        let visible = isFiltering ? season.items.filter { UXOfflineEpisodeFilter.matches($0, query: query) }
            : pageable ? (selected.flatMap { ranges[$0] } ?? season.items) : season.items

        if !visible.isEmpty {
            UXLibrarySectionHeader(title: season.label) {
                if let seasonNum = season.season {
                    Button(role: .destructive) {
                        removal = UXDownloadRemoval(mediaID: group.mediaID, title: group.title, season: seasonNum)
                    } label: {
                        UXLibrarySectionAction("Удалить")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(UXDownloadStyle.danger)
                    .accessibilityLabel("Удалить сезон \(seasonNum)")
                }
            }
            .padding(.top, 19)
            .padding(.bottom, 4)
            Text(StorageManager.formatBytes(season.totalBytes))
                .font(.footnote.monospacedDigit())
                .foregroundStyle(UXColor.muted)
                .padding(.bottom, 8)
            if pageable, let selected {
                Picker("Диапазон эпизодов", selection: Binding(
                    get: { selected },
                    set: { rangeSelection[season.season] = $0 }
                )) {
                    ForEach(keys, id: \.self) { key in
                        Text(UXOfflineEpisodeFilter.rangeLabel(index: key)).tag(key)
                    }
                }
                .pickerStyle(.menu)
                .tint(UXColor.accent)
                .frame(minHeight: 44)
            }
            UXGroup {
                LazyVStack(spacing: 0) {
                    ForEach(visible) { item in
                        if item.id != visible.first?.id { UXRule() }
                        if item.status == .completed {
                            HStack(spacing: 0) {
                                Button { playOffline(item) } label: {
                                    DownloadedEpisodeRow(item: item, watchRecord: UXOfflineHistory.record(for: item, in: history))
                                }
                                .buttonStyle(.plain)
                                DownloadControl(symbol: "trash", title: "Удалить файл: \(item.episodeDisplayLabel ?? item.title)",
                                                color: UXDownloadStyle.danger, role: .destructive) {
                                    downloads.cancelAndDelete(id: item.id)
                                }
                            }
                            .padding(.trailing, 4)
                        } else {
                            ActiveDownloadRow(item: item, artwork: artwork(item.toLibraryItem()))
                        }
                    }
                }
            }
        }
    }

    private func defaultRange(for season: DownloadSeasonGroup, keys: [Int], history: [WatchRecord]) -> Int? {
        guard season.items.count > UXOfflineEpisodeFilter.rangeSize && keys.count > 1 else { return keys.first }
        let playbackByEpisode = Dictionary(grouping: season.items) { UXOfflineHistory.episodeID(for: $0, in: history) }
        for record in history {
            guard let item = playbackByEpisode[record.episodeID]?.first,
                  CatalogIdentity.matches(record.item, item.toLibraryItem()) else { continue }
            return UXOfflineEpisodeFilter.rangeIndex(episode: item.episode)
        }
        return keys.first
    }
}

private struct DownloadedEpisodeRow: View {
    let item: DownloadItem
    let watchRecord: WatchRecord?

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "play.fill")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(UXColor.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                let title = item.episode.map { "Серия \($0)" } ?? item.title
                let episodeName = item.episodeTitle.map { " · \($0)" } ?? ""
                Text(title + episodeName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(UXColor.text)
                if !item.metadataSummary.isEmpty { Text(item.metadataSummary) }
                Text("\(StorageManager.formatBytes(item.bytesDownloaded)) · Офлайн")
                    .monospacedDigit()
                if let record = watchRecord, record.duration > 1 {
                    Text("\(uxWatchTimestamp(record.seconds)) / \(uxWatchTimestamp(record.duration))")
                        .monospacedDigit()
                    if record.canResume {
                        UXLibraryProgress(fraction: record.fraction, decorative: true)
                            .padding(.top, 2)
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(UXColor.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(minHeight: 55)
        .multilineTextAlignment(.leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct ActiveDownloadRow: View {
    let item: DownloadItem
    let artwork: PersonalArtwork?
    @ObservedObject private var downloads = DownloadManager.shared
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var percent: Int {
        guard item.progress.isFinite else { return 0 }
        return Int((min(1, max(0, item.progress)) * 100).rounded())
    }

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 9))
        layout {
            HStack(spacing: 10) {
                if !dynamicTypeSize.isAccessibilitySize {
                    LitePoster(address: item.posterURL, artwork: artwork)
                        .frame(width: 40, height: 60)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(UXColor.text)
                    if let episode = item.episodeDisplayLabel {
                        Text(episode)
                    }
                    if !item.metadataSummary.isEmpty {
                        Text(item.metadataSummary)
                    }
                    Text(statusDescription)
                        .monospacedDigit()
                        .foregroundStyle(item.status == .failed ? UXDownloadStyle.danger : UXColor.muted)
                    if item.status == .downloading, item.speedBytesPerSec.isFinite,
                       item.speedBytesPerSec > 0, item.speedBytesPerSec < Double(Int64.max) {
                        Text("\(StorageManager.formatBytes(Int64(item.speedBytesPerSec)))/с")
                            .monospacedDigit()
                    }
                    if [.downloading, .paused, .waitingForNetwork].contains(item.status) {
                        UXLibraryProgress(fraction: item.progress, tint: item.status == .paused ? UXColor.muted : UXColor.accent,
                                          decorative: true)
                            .padding(.top, 2)
                    }
                }
                .font(.caption)
                .foregroundStyle(UXColor.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            controls
        }
        .padding(.leading, 13)
        .padding(.trailing, 5)
        .padding(.vertical, 10)
    }

    private var statusDescription: String {
        switch item.status {
        case .queued:
            return item.status.label
        case .waitingForNetwork, .paused:
            return "\(item.status.label) · \(percent)%"
        case .downloading:
            let done = StorageManager.formatBytes(item.bytesDownloaded)
            if let total = item.totalBytes, total > 0 {
                return "\(percent)% · \(done) / \(StorageManager.formatBytes(total))"
            }
            return "\(item.status.label) · \(done)"
        case .completed:
            return StorageManager.formatBytes(item.bytesDownloaded)
        case .failed:
            return item.errorMessage ?? "Ошибка загрузки"
        }
    }

    private var controls: some View {
        HStack(spacing: 0) {
            switch item.status {
            case .downloading, .queued, .waitingForNetwork:
                DownloadControl(symbol: "pause", title: "Приостановить загрузку", color: UXColor.accent) {
                    downloads.pause(id: item.id)
                }
            case .paused:
                DownloadControl(symbol: "play.fill", title: "Возобновить загрузку", color: UXColor.accent) {
                    downloads.resume(id: item.id)
                }
            case .failed:
                DownloadControl(symbol: "arrow.clockwise", title: "Повторить загрузку", color: UXColor.accent) {
                    downloads.resume(id: item.id)
                }
            case .completed:
                EmptyView()
            }
            DownloadControl(symbol: "xmark", title: "Отменить загрузку", color: UXColor.muted, role: .destructive) {
                downloads.cancelAndDelete(id: item.id)
            }
        }
    }
}

enum UXDownloadStyle {
    static let danger = UXColor.adaptive(dark: 0xFFA4A6, light: 0xA42236)
}

struct DownloadControl: View {
    let symbol: String
    let title: String
    let color: Color
    var role: ButtonRole? = nil
    let action: () -> Void

    var body: some View {
        Button(role: role, action: action) {
            Image(systemName: symbol)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(color)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}
