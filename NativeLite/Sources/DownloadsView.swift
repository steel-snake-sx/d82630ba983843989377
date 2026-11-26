import SwiftUI

/// Dedicated Offline Library (`Моё` -> `Загрузки`) displaying active queue and downloaded
/// title cards with posters, episode counts, seasons, and storage usage. Tapping a title opens
/// `DownloadedTitleDetailView` with full season/episode offline playback and management.
struct DownloadsView: View {
    @ObservedObject private var downloads = DownloadManager.shared
    let history: [WatchRecord]
    let playOffline: (DownloadItem) -> Void

    init(history: [WatchRecord] = [], playOffline: @escaping (DownloadItem) -> Void) {
        self.history = history
        self.playOffline = playOffline
    }

    var body: some View {
        List {
            if let warning = downloads.storageWarning {
                Section {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }

            if downloads.items.isEmpty {
                Section {
                    emptyState
                }
            } else {
                activeQueueSection
                downloadedTitlesSection
            }
        }
        .navigationTitle("Загрузки")
        .toolbar {
            if downloads.activeCount > 0 {
                ToolbarItem(placement: .topBarTrailing) {
                    Text("\(downloads.activeCount) акт.")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "arrow.down.circle")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("Офлайн-медиатека пуста")
                .font(.headline)
            Text("Скачайте фильм, серию или целый сезон на странице произведения, чтобы смотреть без интернета.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    @ViewBuilder private var activeQueueSection: some View {
        let active = downloads.items.filter { $0.status != .completed }
        if !active.isEmpty {
            Section("Очередь и текущие загрузки") {
                ForEach(active) { item in
                    ActiveDownloadRow(item: item)
                }
            }
        }
    }

    @ViewBuilder private var downloadedTitlesSection: some View {
        let groups = downloads.groupedByTitle().filter { group in
            group.items.contains { $0.status == .completed }
        }
        if !groups.isEmpty {
            Section("Скачанные произведения") {
                ForEach(groups) { group in
                    NavigationLink {
                        DownloadedTitleDetailView(mediaID: group.mediaID, history: history, playOffline: playOffline)
                    } label: {
                        DownloadedTitleCardRow(group: group)
                    }
                    .swipeActions(edge: .trailing) {
                        Button("Удалить всё", role: .destructive) {
                            downloads.deleteTitle(mediaID: group.mediaID)
                        }
                    }
                }
            }
        }
    }
}

private struct DownloadedTitleCardRow: View {
    let group: DownloadTitleGroup

    private var completedItems: [DownloadItem] {
        group.items.filter { $0.status == .completed }
    }

    private var seasonsSummary: String? {
        let nums = Set(completedItems.compactMap(\.season)).sorted()
        guard !nums.isEmpty else { return nil }
        if nums.count == 1, let first = nums.first {
            return "Сезон \(first)"
        }
        return "Сезоны: \(nums.map(String.init).joined(separator: ", "))"
    }

    var body: some View {
        HStack(spacing: 12) {
            DownloadPosterThumbnail(urlString: group.posterURL, width: 52, height: 76)
            VStack(alignment: .leading, spacing: 4) {
                Text(group.title)
                    .font(.headline)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    Text(group.kind == .movie && completedItems.count == 1 ? "Фильм" : "Эпизодов: \(completedItems.count)")
                    if let seasonsSummary {
                        Text("• \(seasonsSummary)")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                Text(StorageManager.formatBytes(completedItems.reduce(0) { $0 + $1.bytesDownloaded }))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.blue)
            }
        }
        .padding(.vertical, 4)
    }
}

/// Second-level offline library detail view showing all downloaded seasons & episodes for a title,
/// with playback progress, voice/quality/source metadata, and deletion of episode/season/title.
struct DownloadedTitleDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var downloads = DownloadManager.shared

    let mediaID: String
    let history: [WatchRecord]
    let playOffline: (DownloadItem) -> Void

    @State private var confirmDeleteAll = false

    private var group: DownloadTitleGroup? {
        downloads.groupedByTitle().first { $0.mediaID == mediaID }
    }

    var body: some View {
        List {
            if let group {
                headerSection(for: group)
                ForEach(group.seasons) { season in
                    seasonSection(season, in: group)
                }
            } else {
                Text("Нет скачанных файлов для этого произведения.")
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle(group?.title ?? "Загрузка")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if group != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .destructive) {
                        confirmDeleteAll = true
                    } label: {
                        Image(systemName: "trash")
                    }
                }
            }
        }
        .alert("Удалить все серии и файлы?", isPresented: $confirmDeleteAll) {
            Button("Удалить", role: .destructive) {
                downloads.deleteTitle(mediaID: mediaID)
                dismiss()
            }
            Button("Отмена", role: .cancel) {}
        }
    }

    private func headerSection(for group: DownloadTitleGroup) -> some View {
        Section {
            HStack(spacing: 14) {
                DownloadPosterThumbnail(urlString: group.posterURL, width: 64, height: 94)
                VStack(alignment: .leading, spacing: 4) {
                    Text(group.title)
                        .font(.title3.bold())
                    Text("Файлов: \(group.items.count)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("Занято: \(StorageManager.formatBytes(group.totalBytes))")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.blue)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private func seasonSection(_ season: DownloadSeasonGroup, in group: DownloadTitleGroup) -> some View {
        Section {
            ForEach(season.items) { item in
                let record = historyRecord(for: item)
                if item.status == .completed {
                    Button {
                        playOffline(item)
                    } label: {
                        DownloadedEpisodeRow(item: item, watchRecord: record)
                    }
                    .swipeActions(edge: .trailing) {
                        Button("Удалить", role: .destructive) {
                            downloads.cancelAndDelete(id: item.id)
                        }
                    }
                } else {
                    ActiveDownloadRow(item: item)
                }
            }
        } header: {
            HStack {
                Text("\(season.label) · \(StorageManager.formatBytes(season.totalBytes))")
                Spacer()
                if let seasonNum = season.season {
                    Button("Удалить сезон", role: .destructive) {
                        downloads.deleteSeason(mediaID: group.mediaID, season: seasonNum)
                    }
                    .font(.caption)
                }
            }
        }
    }

    private func historyRecord(for item: DownloadItem) -> WatchRecord? {
        let epID = item.episode.map { "offline-\(item.season ?? 1)-\($0)" }
        return history.first {
            ($0.item.id == item.mediaID || $0.item.title == item.title)
                && ($0.episodeID == epID || item.episode == nil && $0.episodeID == nil)
        }
    }
}

private struct DownloadedEpisodeRow: View {
    let item: DownloadItem
    let watchRecord: WatchRecord?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.episodeDisplayLabel ?? item.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                    Text("\(item.sourceName) · \(item.voice) · \(item.quality)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Text(StorageManager.formatBytes(item.bytesDownloaded))
                        Text("• \(item.status.label)")
                        if let record = watchRecord, record.duration > 1 {
                            Text("• \(formatTime(record.seconds)) / \(formatTime(record.duration))")
                        }
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "play.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.blue)
            }
            if let record = watchRecord, record.canResume {
                ProgressView(value: record.fraction)
                    .tint(.blue)
            }
        }
        .padding(.vertical, 2)
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }
}

private struct ActiveDownloadRow: View {
    let item: DownloadItem
    @ObservedObject private var downloads = DownloadManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                DownloadPosterThumbnail(urlString: item.posterURL, width: 36, height: 52)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if let ep = item.episodeDisplayLabel {
                        Text(ep).font(.caption).foregroundStyle(.primary)
                    }
                    Text(item.metadataSummary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                controls
            }

            if [.downloading, .paused, .waitingForNetwork].contains(item.status) {
                ProgressView(value: item.progress)
                    .tint(item.status == .paused ? .secondary : .blue)
            }

            HStack {
                Text(statusDescription)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(item.status == .failed ? .red : .secondary)
                Spacer()
                if item.status == .downloading && item.speedBytesPerSec > 0 {
                    Text("\(StorageManager.formatBytes(Int64(item.speedBytesPerSec)))/с")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var statusDescription: String {
        switch item.status {
        case .queued:
            return "В очереди…"
        case .waitingForNetwork:
            return "Ожидание сети · \(Int((item.progress * 100).rounded()))%"
        case .downloading:
            let pct = Int((item.progress * 100).rounded())
            let done = StorageManager.formatBytes(item.bytesDownloaded)
            if let total = item.totalBytes, total > 0 {
                return "\(pct)% · \(done) / \(StorageManager.formatBytes(total))"
            }
            return "\(pct)% · \(done)"
        case .paused:
            return "Пауза · \(Int((item.progress * 100).rounded()))%"
        case .completed:
            return StorageManager.formatBytes(item.bytesDownloaded)
        case .failed:
            return item.errorMessage ?? "Ошибка загрузки"
        }
    }

    @ViewBuilder private var controls: some View {
        HStack(spacing: 12) {
            switch item.status {
            case .downloading, .queued, .waitingForNetwork:
                Button { downloads.pause(id: item.id) } label: {
                    Image(systemName: "pause.circle.fill").font(.title3)
                }
            case .paused, .failed:
                Button { downloads.resume(id: item.id) } label: {
                    Image(systemName: item.status == .failed ? "arrow.clockwise.circle.fill" : "play.circle.fill")
                        .font(.title3)
                }
            case .completed:
                EmptyView()
            }
            Button(role: .destructive) { downloads.cancelAndDelete(id: item.id) } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.borderless)
    }
}

private struct DownloadPosterThumbnail: View {
    let urlString: String?
    var width: CGFloat = 34
    var height: CGFloat = 50

    var body: some View {
        if let url = urlString.flatMap(httpsURL) {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFill()
                default:
                    Color.secondary.opacity(0.2)
                }
            }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 6))
        } else {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.secondary.opacity(0.15))
                .frame(width: width, height: height)
                .overlay {
                    Image(systemName: "film")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
        }
    }
}
