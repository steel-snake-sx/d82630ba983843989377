import SwiftUI

struct DownloadVariantSelection: Identifiable {
    let id = UUID()
    let sourceName: String
    let voice: String
    let quality: String
    let link: MediaLink
    let seasonNumber: Int?
    let currentEpisodeNumber: Int?
    let episodeTitle: String?
    let seasonEpisodes: [EpisodeNavigation.Episode]
}

/// Prompts the user to download a single episode, selected episodes,
/// a numeric episode range, or the whole season while locking the exact
/// chosen source, voice, and quality.
struct BatchDownloadSheet: View {
    @Environment(\.dismiss) private var dismiss

    enum Mode: String, CaseIterable, Identifiable {
        case current = "Текущая серия"
        case range = "Диапазон серий"
        case selected = "Выбранные серии"
        case fullSeason = "Весь сезон"

        var id: String { rawValue }
    }

    let item: LibraryItem
    let posterURL: String?
    let selection: DownloadVariantSelection
    let imdbID: String?
    let onlineConfig: OnlineResolver.Configuration
    let session: URLSession
    let onCompleteNotice: (String) -> Void

    @State private var mode: Mode = .current
    @State private var rangeStartIndex: Int = 0
    @State private var rangeEndIndex: Int = 0
    @State private var checkedEpisodeIDs: Set<EpisodeNavigation.Episode.ID> = []
    @State private var isPreparing = false
    @State private var progressText = ""

    private var episodes: [EpisodeNavigation.Episode] {
        selection.seasonEpisodes
    }

    var body: some View {
        NavigationStack {
            Form {
                lockedVariantSection
                if !episodes.isEmpty {
                    modePickerSection
                    modeDetailSection
                } else {
                    Section {
                        Text("Будет скачан выбранный вариант фильма без изменения источника, озвучки и качества.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                if isPreparing {
                    Section {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text(progressText)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Скачать")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                        .disabled(isPreparing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Начать") {
                        Task { await startBatch() }
                    }
                    .disabled(isPreparing || !canStart)
                }
            }
            .onAppear {
                let currentIdx = episodes.firstIndex {
                    $0.number.flatMap(Int.init) == selection.currentEpisodeNumber
                } ?? 0
                rangeStartIndex = currentIdx
                rangeEndIndex = min(episodes.count - 1, currentIdx + 4)
                if let current = episodes[safe: currentIdx] {
                    checkedEpisodeIDs = [current.id]
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var lockedVariantSection: some View {
        Section("Выбранный вариант (фиксирован)") {
            LabeledContent("Источник", value: selection.sourceName)
            LabeledContent("Озвучка", value: selection.voice)
            LabeledContent("Качество", value: selection.quality)
        }
    }

    private var modePickerSection: some View {
        Section("Что скачать") {
            Picker("Режим", selection: $mode) {
                ForEach(Mode.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
    }

    @ViewBuilder private var modeDetailSection: some View {
        switch mode {
        case .current:
            EmptyView()
        case .range:
            Section("Диапазон (всего в сезоне: \(episodes.count))") {
                Picker("С серии", selection: $rangeStartIndex) {
                    ForEach(episodes.indices, id: \.self) { idx in
                        Text(episodes[idx].label).tag(idx)
                    }
                }
                Picker("По серию", selection: $rangeEndIndex) {
                    ForEach(episodes.indices, id: \.self) { idx in
                        Text(episodes[idx].label).tag(idx)
                    }
                }
            }
        case .selected:
            Section("Отметьте серии (\(checkedEpisodeIDs.count))") {
                ForEach(episodes) { ep in
                    Button {
                        if checkedEpisodeIDs.contains(ep.id) {
                            checkedEpisodeIDs.remove(ep.id)
                        } else {
                            checkedEpisodeIDs.insert(ep.id)
                        }
                    } label: {
                        HStack {
                            Text(ep.label).foregroundStyle(.primary)
                            Spacer()
                            if checkedEpisodeIDs.contains(ep.id) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.blue)
                            } else {
                                Image(systemName: "circle")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        case .fullSeason:
            Section {
                Text("Будут поставлены в очередь все \(episodes.count) серий сезона \(selection.seasonNumber ?? 1).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var canStart: Bool {
        if episodes.isEmpty { return true }
        switch mode {
        case .current, .fullSeason: return true
        case .range: return rangeStartIndex <= rangeEndIndex && !episodes.isEmpty
        case .selected: return !checkedEpisodeIDs.isEmpty
        }
    }

    @MainActor
    private func startBatch() async {
        if episodes.isEmpty || mode == .current {
            let req = DownloadRequest(
                mediaID: item.id,
                title: item.title,
                originalTitle: item.originalTitle,
                posterURL: posterURL,
                kind: item.kind ?? (episodes.isEmpty ? .movie : .series),
                season: selection.seasonNumber,
                episode: selection.currentEpisodeNumber,
                episodeTitle: selection.episodeTitle,
                sourceName: selection.sourceName,
                voice: selection.voice,
                quality: selection.quality,
                remoteURL: selection.link.url,
                subtitles: selection.link.nativeSubtitles,
                hdRezkaDownload: selection.link.hdRezkaDownload
            )
            let result = DownloadManager.shared.enqueue([req])
            let msg = result.warning ?? (result.added > 0 ? "Загрузка добавлена в очередь." : "Этот вариант уже есть в загрузках.")
            onCompleteNotice(msg)
            dismiss()
            return
        }

        isPreparing = true
        defer { isPreparing = false }

        let targetEpisodes: [EpisodeNavigation.Episode] = {
            switch mode {
            case .current:
                return []
            case .range:
                let lo = max(0, min(rangeStartIndex, rangeEndIndex))
                let hi = min(episodes.count - 1, max(rangeStartIndex, rangeEndIndex))
                return Array(episodes[lo...hi])
            case .selected:
                return episodes.filter { checkedEpisodeIDs.contains($0.id) }
            case .fullSeason:
                return episodes
            }
        }()

        var added = 0
        var warning: String?
        var missing: [String] = []
        let resolver = OnlineResolver(session: session, config: onlineConfig)
        func enqueue(_ request: DownloadRequest) {
            let result = DownloadManager.shared.enqueue([request])
            added += result.added
            warning = warning ?? result.warning
        }

        for (index, ep) in targetEpisodes.enumerated() {
            progressText = "Подготовка серии \(index + 1) из \(targetEpisodes.count)…"
            let epNum = ep.number.flatMap(Int.init)
            let epSeason = ep.season.flatMap(Int.init) ?? selection.seasonNumber ?? 1

            if epNum != nil, epNum == selection.currentEpisodeNumber, epSeason == (selection.seasonNumber ?? 1) {
                enqueue(makeRequest(ep: ep, season: epSeason, episodeNum: epNum, link: selection.link))
                continue
            }

            if let localExact = findExactMatch(in: ep.links.map { (sourceName: ep.id.track.label, link: $0) }) {
                enqueue(makeRequest(ep: ep, season: epSeason, episodeNum: epNum, link: localExact))
                continue
            }

            if let epNum {
                if selection.link.hdRezkaDownload != nil {
                    var request = makeRequest(ep: ep, season: epSeason, episodeNum: epNum, link: selection.link)
                    request.resolveFromSeason = selection.seasonNumber ?? 1
                    enqueue(request)
                    continue
                }
                let resolved = await resolver.resolveStreams(
                    for: item,
                    imdbID: imdbID,
                    season: epSeason,
                    episode: epNum
                )
                if let exact = findExactMatch(in: resolved.variants) {
                    enqueue(makeRequest(ep: ep, season: epSeason, episodeNum: epNum, link: exact))
                    continue
                }
            }
            missing.append(ep.number ?? ep.label)
        }

        var summary = "В очередь добавлено серий: \(added)."
        if !missing.isEmpty {
            summary += " Пропущено без точного совпадения источника/озвучки/качества: \(missing.joined(separator: ", "))."
        }
        if let warning {
            summary += "\n\n\(warning)"
        }
        onCompleteNotice(summary)
        dismiss()
    }

    private func findExactMatch(in variants: [(sourceName: String, link: MediaLink)]) -> MediaLink? {
        let wantedSource = canonicalSource(selection.sourceName)
        let wantedVoice = selection.voice.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let wantedQuality = DisplayQualityFilter.renditionKey(selection.quality)

        return variants.first { entry in
            guard canonicalSource(entry.sourceName) == wantedSource, entry.link.opensExternally != true,
                  case .stream? = try? PlaybackLocation(entry.link.url) else { return false }
            let entryVoice = (entry.link.voice?.trimmingCharacters(in: .whitespacesAndNewlines) ?? entry.link.title)
                .lowercased()
            guard entryVoice == wantedVoice else { return false }
            let entryQuality = DisplayQualityFilter.renditionKey(StreamQuality.declaredLabel(for: entry.link) ?? "Авто")
            return entryQuality == wantedQuality
        }?.link
    }

    private func canonicalSource(_ name: String) -> String {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("anilibria") { return "anilibria" }
        return lower
    }

    private func makeRequest(ep: EpisodeNavigation.Episode, season: Int?, episodeNum: Int?, link: MediaLink) -> DownloadRequest {
        DownloadRequest(
            mediaID: item.id,
            title: item.title,
            originalTitle: item.originalTitle,
            posterURL: posterURL,
            kind: item.kind ?? (episodes.isEmpty ? .movie : .series),
            season: season,
            episode: episodeNum,
            episodeTitle: ep.title,
            sourceName: selection.sourceName,
            voice: selection.voice,
            quality: selection.quality,
            remoteURL: link.url,
            subtitles: link.nativeSubtitles,
            hdRezkaDownload: link.hdRezkaDownload
        )
    }
}

private extension Collection {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
