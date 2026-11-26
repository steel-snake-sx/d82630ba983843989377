import SwiftUI

/// Dedicated Offline Downloads view (`Моё` -> `Загрузки`) displaying active queue,
/// speed, pause/resume/cancel/retry, grouped titles & seasons, and offline KSPlayer playback.
struct DownloadsView: View {
    @ObservedObject private var downloads = DownloadManager.shared
    let playOffline: (DownloadItem) -> Void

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
                groupedCompletedSection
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
        VStack(spacing: 8) {
            Image(systemName: "arrow.down.circle")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("Загрузок пока нет")
                .font(.headline)
            Text("Нажмите значок загрузки рядом с выбранным вариантом на странице фильма или сериала.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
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

    @ViewBuilder private var groupedCompletedSection: some View {
        let groups = downloads.groupedByTitle().filter { group in
            group.items.contains { $0.status == .completed }
        }
        ForEach(groups) { group in
            Section {
                ForEach(group.seasons) { season in
                    let completedItems = season.items.filter { $0.status == .completed }
                    if !completedItems.isEmpty {
                        if group.seasons.count > 1 || (season.season ?? 0) > 0 {
                            Text(season.label)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        ForEach(completedItems) { item in
                            Button {
                                playOffline(item)
                            } label: {
                                CompletedDownloadRow(item: item)
                            }
                            .swipeActions(edge: .trailing) {
                                Button("Удалить", role: .destructive) {
                                    downloads.cancelAndDelete(id: item.id)
                                }
                            }
                        }
                    }
                }
            } header: {
                HStack(spacing: 10) {
                    DownloadPosterThumbnail(urlString: group.posterURL)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(StorageManager.formatBytes(group.totalBytes))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

private struct ActiveDownloadRow: View {
    let item: DownloadItem
    @ObservedObject private var downloads = DownloadManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                DownloadPosterThumbnail(urlString: item.posterURL)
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

            if item.status == .downloading || item.status == .paused {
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
            case .downloading, .queued:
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

private struct CompletedDownloadRow: View {
    let item: DownloadItem

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.episodeDisplayLabel ?? item.title)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                Text("\(item.metadataSummary) · \(StorageManager.formatBytes(item.bytesDownloaded))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "play.circle")
                .font(.title3)
                .foregroundStyle(.blue)
        }
    }
}

private struct DownloadPosterThumbnail: View {
    let urlString: String?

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
            .frame(width: 34, height: 50)
            .clipShape(RoundedRectangle(cornerRadius: 5))
        }
    }
}
