import SwiftUI

enum MyLibraryRoute: Hashable {
    case detail(MediaDetailRoute)
    case history
    case favorites
    case downloads
}

struct LiteMyLibraryScreen<Detail: View>: View {
    let saved: [LibraryItem]
    let history: [WatchRecord]
    let artwork: (LibraryItem) -> PersonalArtwork?
    let removeSaved: (IndexSet) -> Void
    let removeHistory: (IndexSet) -> Void
    let clearHistory: () -> Void
    let playOffline: (DownloadItem) -> Void
    let onOpenSettings: (() -> Void)?
    let detail: (LibraryItem, String?) -> Detail

    @ObservedObject private var downloads = DownloadManager.shared
    @State private var showAllResumable = false

    init(saved: [LibraryItem], history: [WatchRecord], artwork: @escaping (LibraryItem) -> PersonalArtwork?,
         removeSaved: @escaping (IndexSet) -> Void, removeHistory: @escaping (IndexSet) -> Void,
         clearHistory: @escaping () -> Void = {}, playOffline: @escaping (DownloadItem) -> Void = { _ in },
         onOpenSettings: (() -> Void)? = nil,
         @ViewBuilder detail: @escaping (LibraryItem, String?) -> Detail) {
        self.saved = saved
        self.history = history
        self.artwork = artwork
        self.removeSaved = removeSaved
        self.removeHistory = removeHistory
        self.clearHistory = clearHistory
        self.playOffline = playOffline
        self.onOpenSettings = onOpenSettings
        self.detail = detail
    }

    var body: some View {
        UXLibraryPage {
            HStack {
                UXHeading("Моё")
                if let onOpenSettings {
                    Button(action: onOpenSettings) {
                        Image(systemName: "gearshape")
                            .font(.body)
                            .foregroundStyle(UXColor.text)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Настройки")
                }
            }
            .padding(.bottom, 16)
            continueSection
            offlineSection
            favoritesSection
            UXSectionTitle("История")
                .padding(.top, 28)
                .padding(.bottom, 10)
            UXGroup {
                NavigationLink(value: MyLibraryRoute.history) {
                    UXLibraryRow("История просмотров", subtitle: "Записей: \(history.count)") {
                        UXLibraryIcon(symbol: "clock", color: UXColor.muted)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(for: MyLibraryRoute.self) { route in
            switch route {
            case .detail(let selection):
                detail(selection.item, selection.episodeID)
            case .history:
                LiteWatchHistoryScreen(artwork: artwork, remove: removeHistory, clear: clearHistory,
                                       playOffline: playOffline)
            case .favorites:
                LiteFavoritesScreen(artwork: artwork, remove: removeSaved)
            case .downloads:
                DownloadsView(history: history, artwork: offlineArtwork, playOffline: playOffline)
            }
        }
    }

    @ViewBuilder private var continueSection: some View {
        let resumable = history.filter(\.canResume)
        UXLibrarySectionHeader(title: "Продолжить просмотр") {
            NavigationLink(value: MyLibraryRoute.history) { UXLibrarySectionAction("История") }
                .buttonStyle(.plain)
        }
        .padding(.bottom, 7)
        if resumable.isEmpty {
            UXGroup {
                UXLibraryEmpty("Нет незавершённых просмотров",
                               subtitle: "Начните смотреть, чтобы позже продолжить с того же места.",
                               symbol: "play.circle")
            }
        } else {
            let visible = showAllResumable ? resumable : Array(resumable.prefix(4))
            UXGroup {
                LazyVStack(spacing: 0) {
                    ForEach(visible) { record in
                        if record.id != visible.first?.id { UXRule() }
                        let artwork = artwork(record.item)
                        if let offline = UXOfflineHistory.download(for: record, in: downloads.items) {
                            Button { playOffline(offline) } label: { ContinueTile(record: record, artwork: artwork) }
                                .buttonStyle(.plain)
                        } else {
                            NavigationLink(value: MyLibraryRoute.detail(MediaDetailRoute(record.item, episodeID: record.episodeID))) {
                                ContinueTile(record: record, artwork: artwork)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if resumable.count > 4 {
                        UXRule()
                        Button {
                            showAllResumable.toggle()
                        } label: {
                            Text(showAllResumable ? "Свернуть" : "Показать ещё: \(resumable.count - 4)")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(UXColor.accent)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var offlineSection: some View {
        let completed = downloads.items.filter { $0.status == .completed }
        let completedBytes = completed.reduce(Int64(0)) { $0 + $1.bytesDownloaded }
        let active = downloads.activeCount
        let subtitle = completed.isEmpty && active == 0 ? "Офлайн-медиатека" :
            "Файлов: \(completed.count) · \(StorageManager.formatBytes(completedBytes))"
                + (active > 0 ? " · Активных: \(active)" : "")
        return VStack(alignment: .leading, spacing: 10) {
            UXSectionTitle("Офлайн")
            UXGroup {
                NavigationLink(value: MyLibraryRoute.downloads) {
                    UXLibraryRow("Загрузки", subtitle: subtitle) {
                        UXLibraryIcon(symbol: "arrow.down.to.line",
                                      color: UXColor.adaptive(dark: 0x9ACBFF, light: 0x375D93))
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("uxMyDownloads")
            }
        }
        .padding(.top, 27)
    }

    private func offlineArtwork(_ item: LibraryItem) -> PersonalArtwork? {
        let knownPersonal = saved.first { $0.id == item.id && $0.personal != nil }
            ?? history.first { $0.item.id == item.id && $0.item.personal != nil }?.item
        return artwork(knownPersonal ?? item)
    }

    @ViewBuilder private var favoritesSection: some View {
        UXLibrarySectionHeader(title: "Мой список") {
            if !saved.isEmpty {
                NavigationLink(value: MyLibraryRoute.favorites) {
                    UXLibrarySectionAction("Все")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Всё избранное")
            }
        }
        .padding(.top, 18)
        .padding(.bottom, 7)
        if saved.isEmpty {
            UXLibraryEmpty("В избранном пока ничего нет",
                           subtitle: "Нажмите значок закладки на странице фильма или сериала.",
                           symbol: "bookmark")
        } else {
            CatalogPosterGrid {
                ForEach(Array(saved.prefix(6).enumerated()), id: \.element.id) { index, item in
                    favoriteLink(item, artwork: artwork(item), remove: { removeSaved(IndexSet(integer: index)) })
                }
            }
        }
    }
}

private struct LiteFavoritesScreen: View {
    @AppStorage("library") private var savedData = Data()

    let artwork: (LibraryItem) -> PersonalArtwork?
    let remove: (IndexSet) -> Void

    private var saved: [LibraryItem] { (try? JSONDecoder().decode([LibraryItem].self, from: savedData)) ?? [] }

    var body: some View {
        UXLibraryPage {
            UXHeading("Избранное")
                .padding(.bottom, 22)
            if saved.isEmpty {
                UXLibraryEmpty("В избранном пока ничего нет", symbol: "bookmark")
            } else {
                CatalogPosterGrid {
                    ForEach(Array(saved.enumerated()), id: \.element.id) { index, item in
                        favoriteLink(item, artwork: artwork(item), remove: { remove(IndexSet(integer: index)) })
                    }
                }
            }
        }
        .uxSubnavigation("Мой список", back: "Моё")
    }
}

private func favoriteLink(_ item: LibraryItem, artwork: PersonalArtwork?,
                          remove: @escaping () -> Void) -> some View {
    NavigationLink(value: MyLibraryRoute.detail(MediaDetailRoute(item))) {
        PosterTile(item: item, artwork: artwork)
    }
    .buttonStyle(.plain)
    .contextMenu {
        Button(role: .destructive, action: remove) {
            Label("Убрать из избранного", systemImage: "bookmark.slash")
        }
    }
    .accessibilityAction(named: Text("Убрать из избранного")) { remove() }
}

private struct LiteWatchHistoryScreen: View {
    @AppStorage("watch-history-v1") private var historyData = Data()
    @ObservedObject private var downloads = DownloadManager.shared
    @State private var confirmClear = false

    let artwork: (LibraryItem) -> PersonalArtwork?
    let remove: (IndexSet) -> Void
    let clear: () -> Void
    let playOffline: (DownloadItem) -> Void

    private var records: [WatchRecord] { (try? JSONDecoder().decode([WatchRecord].self, from: historyData)) ?? [] }

    var body: some View {
        UXLibraryPage {
            HStack {
                UXHeading("История")
                if !records.isEmpty {
                    Button { confirmClear = true } label: { UXLibrarySectionAction("Очистить") }
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(UXColor.accent)
                        .buttonStyle(.plain)
                }
            }
            .padding(.bottom, 22)
            if records.isEmpty {
                UXLibraryEmpty("История просмотров пуста", symbol: "clock")
            } else {
                UXGroup {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(records.enumerated()), id: \.element.id) { index, record in
                            if index > 0 { UXRule() }
                            HStack(spacing: 0) {
                                historyLink(record)
                                Menu {
                                    Button(role: .destructive) {
                                        remove(IndexSet(integer: index))
                                    } label: {
                                        Label("Удалить запись", systemImage: "trash")
                                    }
                                } label: {
                                    Image(systemName: "ellipsis")
                                        .foregroundStyle(UXColor.muted)
                                        .frame(width: 44, height: 44)
                                        .contentShape(Rectangle())
                                }
                                .accessibilityLabel("Действия записи: \(record.item.title)")
                            }
                        }
                    }
                }
            }
        }
        .uxSubnavigation("История", back: "Моё")
        .alert("Очистить историю просмотров?", isPresented: $confirmClear) {
            Button("Очистить", role: .destructive, action: clear)
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Записи и сохранённый прогресс просмотра будут удалены.")
        }
    }

    @ViewBuilder private func historyLink(_ record: WatchRecord) -> some View {
        if let offline = UXOfflineHistory.download(for: record, in: downloads.items) {
            Button { playOffline(offline) } label: { historyRow(record) }
                .buttonStyle(.plain)
        } else {
            NavigationLink(value: MyLibraryRoute.detail(MediaDetailRoute(record.item, episodeID: record.episodeID))) {
                historyRow(record)
            }
                .buttonStyle(.plain)
        }
    }

    private func historyRow(_ record: WatchRecord) -> some View {
        UXLibraryRow(record.item.title,
                     subtitle: [record.displayEpisodeLabel, uxWatchTimestamp(record.seconds)].compactMap { $0 }.joined(separator: " · "),
                     trailingSymbol: nil) {
            LitePoster(address: record.item.poster, artwork: artwork(record.item))
                .frame(width: 40, height: 60)
        }
    }
}

struct ContinueTile: View {
    let record: WatchRecord
    var artwork: PersonalArtwork? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 12) {
            if !dynamicTypeSize.isAccessibilitySize {
                CatalogArtwork(address: record.item.backdrop ?? record.item.poster, artwork: artwork, ratio: 16 / 10)
                    .frame(width: 100, height: 64)
                    .clipShape(.rect(cornerRadius: 8))
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(record.item.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(UXColor.text)
                Text(record.displayEpisodeLabel ?? "\(uxWatchTimestamp(record.seconds)) просмотрено")
                    .font(.caption)
                    .foregroundStyle(UXColor.muted)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                UXLibraryProgress(fraction: record.fraction, decorative: true)
                    .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "play.fill")
                .font(.footnote)
                .foregroundStyle(UXColor.text)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(minHeight: 56)
        .multilineTextAlignment(.leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(record.fraction.formatted(.percent.precision(.fractionLength(0))))
    }
}
