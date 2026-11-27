import SwiftUI

struct DownloadVariantSelection: Identifiable {
    let id = UUID()
    let initial: DetailVariant
    let currentEpisode: EpisodeNavigation.Episode?
    let seasonEpisodes: [EpisodeNavigation.Episode]
    let seasonLabel: String?

    func availableVariants(_ variants: [DetailVariant], settings: DisplayQualitySettings) -> [DetailVariant] {
        let streams = DetailVariant.uniqueDisplayedStreams(([initial] + variants).filter(\.isDirect))
        return DisplayQualityFilter.filterBySettings(streams, settings: settings, source: { $0.source.label },
                                                     voice: \.voice, quality: \.quality, sourceIdentity: { $0.group.key })
    }

    func selectedVariant(in available: [DetailVariant], choice: DetailVariant? = nil) -> DetailVariant? {
        if let choice, available.contains(choice) { return choice }
        if available.contains(initial) { return initial }
        let sameSource = available.filter { $0.group == initial.group }
        return sameSource.first { $0.voiceKey == initial.voiceKey } ?? sameSource.first ?? available.first
    }
}

/// The draft is local to this sheet. The confirmation freezes an exact stream
/// and explicit episode IDs before attempting any download resolution.
struct BatchDownloadSheet: View {
    private typealias Episode = EpisodeNavigation.Episode
    @Environment(\.dismiss) private var dismiss
    @AppStorage(DisplayQualitySettings.storageKey) private var qualityFilterData = Data()

    private enum Mode: String, CaseIterable, Identifiable {
        case current = "Текущая серия"
        case range = "Диапазон"
        case selected = "Выбранные серии"
        case fullSeason = "Весь сезон"
        var id: Self { self }
        var symbol: String {
            switch self {
            case .current: "play.rectangle"
            case .range: "arrow.left.and.right"
            case .selected: "checkmark.circle"
            case .fullSeason: "rectangle.stack"
            }
        }
    }

    private enum RangeEndpoint: String, Identifiable {
        case start = "С серии", end = "По серию"
        var id: Self { self }
    }

    let item: LibraryItem
    let posterURL: String?
    let selection: DownloadVariantSelection
    let variants: [DetailVariant]
    var watchRecords: [WatchRecord] = []
    let session: URLSession
    let resolveEpisode: (EpisodeNavigation.Episode, PlaybackVariantPreference.Source) async -> [DetailVariant]
    let onCompleteNotice: (String) -> Void

    @State private var choice: DetailVariant?
    @State private var mode: Mode = .current
    @State private var rangeStart: Episode.ID?
    @State private var rangeEnd: Episode.ID?
    @State private var rangeEndpoint: RangeEndpoint?
    @State private var checkedIDs: Set<Episode.ID> = []
    @State private var prepareTask: Task<Void, Never>?
    @State private var progressText = ""
    @State private var knownBytes: Int64?
    @State private var measuring = false

    private var episodes: [Episode] { selection.seasonEpisodes }

    var body: some View {
        let settings = (try? JSONDecoder().decode(DisplayQualitySettings.self, from: qualityFilterData)) ?? .init()
        let available = selection.availableVariants(variants, settings: settings)
        let selected = selection.selectedVariant(in: available, choice: choice)
        DetailSheet(title: "Скачать", canClose: prepareTask == nil) {
            Text([item.title, selection.seasonLabel, selection.currentEpisode?.label].compactMap { $0 }.joined(separator: " · "))
                .font(.subheadline).foregroundStyle(UXColor.muted)
            VStack(alignment: .leading, spacing: 8) {
                UXSectionTitle("Параметры загрузки")
                if let selected {
                    variantControls(selected: selected, available: available)
                    Text("Параметры загрузки не меняют выбранный вариант просмотра.")
                        .font(.footnote).foregroundStyle(UXColor.muted)
                } else {
                    Text("Нет вариантов для загрузки по фильтру качества.")
                        .font(.footnote).foregroundStyle(UXColor.muted)
                }
            }
            .disabled(prepareTask != nil)
            if !episodes.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    UXSectionTitle("Что скачать")
                    modes
                    modeDetails
                }
                .disabled(prepareTask != nil)
            }
        } footer: {
            footer(selected: selected)
        }
        .interactiveDismissDisabled(prepareTask != nil)
        .sheet(item: $rangeEndpoint) { endpoint in
            let existing = endpoint == .start ? rangeStart : rangeEnd
            DetailSheet(title: endpoint.rawValue) {
                DetailEpisodeBrowser(episodes: episodes, currentID: existing,
                                     selectedIDs: Set([existing].compactMap { $0 }),
                                     watched: [], offline: []) { id in
                    if endpoint == .start { rangeStart = id } else { rangeEnd = id }
                    rangeEndpoint = nil
                }
            } footer: { EmptyView() }
        }
        .onAppear {
            if rangeStart == nil, let first = episodes.first {
                let index = selection.currentEpisode.flatMap { current in episodes.firstIndex { $0.id == current.id } } ?? 0
                rangeStart = episodes[index].id
                rangeEnd = episodes[min(episodes.count - 1, index + 4)].id
                checkedIDs = [selection.currentEpisode?.id ?? first.id]
            }
        }
        .onDisappear { prepareTask?.cancel() }
        .task(id: selected) { await estimateSize(for: selected) }
    }

    private func variantControls(selected: DetailVariant, available: [DetailVariant]) -> some View {
        let sources = unique(available.map(\.group))
        let sourceVariants = available.filter { $0.group == selected.group }
        let voiceVariants = sourceVariants.filter { $0.voiceKey == selected.voiceKey }
        let exactRenditions = voiceVariants.filter { $0.qualityKey == selected.qualityKey }
        return UXGroup {
            control("Источник", value: selected.group.label) {
                ForEach(sources) { source in
                    menuChoice(source.label, selected: source == selected.group) {
                        let options = available.filter { $0.group == source }
                        guard source != selected.group else { return }
                        let matchingVoice = options.filter { $0.voiceKey == selected.voiceKey }
                        let eligible = matchingVoice.isEmpty ? options : matchingVoice
                        choice = eligible.first { $0.qualityKey == selected.qualityKey } ?? eligible.first
                    }
                }
            }
            UXRule()
            control("Озвучка", value: selected.voiceLabel) {
                ForEach(unique(sourceVariants.map(\.voiceKey)), id: \.self) { voice in
                    if let first = sourceVariants.first(where: { $0.voiceKey == voice }) {
                        menuChoice(first.voiceLabel, selected: voice == selected.voiceKey) {
                            guard voice != selected.voiceKey else { return }
                            let options = sourceVariants.filter { $0.voiceKey == voice }
                            choice = options.first { $0.qualityKey == selected.qualityKey } ?? options.first
                        }
                    }
                }
            }
            UXRule()
            control("Качество", value: selected.qualityLabel) {
                ForEach(unique(voiceVariants.map(\.qualityKey)), id: \.self) { quality in
                    if let first = voiceVariants.first(where: { $0.qualityKey == quality }) {
                        menuChoice(first.qualityLabel, selected: quality == selected.qualityKey) {
                            guard quality != selected.qualityKey else { return }
                            let options = voiceVariants.filter { $0.qualityKey == quality }
                            choice = options.first { $0.source == selected.source } ?? options.first
                        }
                    }
                }
            }
            if exactRenditions.count > 1 {
                UXRule()
                control("Версия потока", value: selected.link.title) {
                    ForEach(Array(exactRenditions.enumerated()), id: \.element.id) { index, variant in
                        menuChoice("\(index + 1) · \(variant.link.title)", selected: variant == selected) { choice = variant }
                    }
                }
            }
        }
    }

    private func control<Options: View>(_ title: String, value: String, @ViewBuilder options: () -> Options) -> some View {
        Menu {
            options()
        } label: {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(title).font(.subheadline.weight(.medium)).foregroundStyle(UXColor.text)
                    Spacer()
                    Label(value, systemImage: "chevron.down").font(.subheadline)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.subheadline.weight(.medium)).foregroundStyle(UXColor.text)
                    Label(value, systemImage: "chevron.down").font(.subheadline)
                }
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }

    private func menuChoice(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }

    private var modes: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 7), GridItem(.flexible(), spacing: 7)], spacing: 7) {
            ForEach(Mode.allCases) { option in
                let active = mode == option
                Button { mode = option } label: {
                    Label(option.rawValue, systemImage: option.symbol)
                        .font(.caption.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 5).padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(active ? .white : UXColor.text)
                        .background(active ? UXColor.fill : UXColor.surface, in: .rect(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
    }

    @ViewBuilder private var modeDetails: some View {
        switch mode {
        case .current, .fullSeason: EmptyView()
        case .range:
            UXGroup {
                endpointRow(.start, id: rangeStart)
                UXRule()
                endpointRow(.end, id: rangeEnd)
            }
            if targets.isEmpty {
                Text("Конец диапазона не может быть раньше его начала.")
                    .font(.footnote).foregroundStyle(UXColor.muted)
            }
        case .selected:
            DetailEpisodeBrowser(episodes: episodes, currentID: selection.currentEpisode?.id,
                                 selectedIDs: checkedIDs, watched: [], offline: []) { id in
                if checkedIDs.contains(id) { checkedIDs.remove(id) } else { checkedIDs.insert(id) }
            }
        }
    }

    private func endpointRow(_ endpoint: RangeEndpoint, id: Episode.ID?) -> some View {
        Button {
            rangeEndpoint = endpoint
        } label: {
            HStack {
                Text(endpoint.rawValue).foregroundStyle(UXColor.text)
                Spacer()
                Text(episodes.first(where: { $0.id == id })?.label ?? "Выбрать")
                Image(systemName: "chevron.forward").font(.caption)
            }
            .font(.subheadline)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var targets: [Episode] {
        switch mode {
        case .current: return [selection.currentEpisode].compactMap { $0 }
        case .selected: return episodes.filter { checkedIDs.contains($0.id) }
        case .fullSeason: return episodes
        case .range:
            guard let start = episodes.firstIndex(where: { $0.id == rangeStart }),
                  let end = episodes.firstIndex(where: { $0.id == rangeEnd }),
                  start <= end else { return [] }
            return Array(episodes[start...end])
        }
    }

    private var isSingleMedia: Bool { selection.currentEpisode == nil }
    private var count: Int { isSingleMedia ? 1 : targets.count }
    private var estimate: String {
        if count == 0 { return "—" }
        if measuring { return "Уточняем размер…" }
        guard let knownBytes else { return "Размер неизвестен" }
        let (total, overflow) = knownBytes.multipliedReportingOverflow(by: Int64(count))
        return overflow ? "Размер неизвестен" : "≈ \(total.formatted(.byteCount(style: .file)))"
    }

    private func footer(selected: DetailVariant?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if prepareTask != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(progressText).font(.footnote).foregroundStyle(UXColor.muted)
                    Spacer(minLength: 8)
                    Button("Отмена") { prepareTask?.cancel() }.frame(minHeight: 44)
                }
            } else {
                HStack(alignment: .top) {
                    Text(isSingleMedia ? "1 файл" : "Серий: \(count)")
                    Spacer()
                    Text(selected == nil ? "—" : estimate).multilineTextAlignment(.trailing)
                }
                .font(.subheadline.weight(.semibold))
                if selected != nil && count > 1 && knownBytes != nil {
                    Text("Оценка по размеру текущей серии. Фактический объём может отличаться.")
                        .font(.caption).foregroundStyle(UXColor.muted)
                }
            }
            DetailPrimaryButton(title: "Добавить в очередь", symbol: "arrow.down.to.line") {
                guard let frozen = selected else { return }
                let frozenEpisodes = targets
                progressText = "Подготовка загрузки…"
                prepareTask = Task { await startBatch(frozen, episodes: frozenEpisodes) }
            }
            .accessibilityIdentifier("ux-batch-confirm")
            .disabled(prepareTask != nil || selected == nil || count == 0)
        }
        .padding(.horizontal, 20).padding(.vertical, 9)
        .background(UXColor.background)
    }

    @MainActor private func estimateSize(for variant: DetailVariant?) async {
        guard !Task.isCancelled else { return }
        knownBytes = nil
        measuring = false
        guard let variant else { return }
        let raw = variant.link.hdRezkaDownload?.mp4.first ?? variant.link.url
        guard let url = httpsURL(raw), !raw.lowercased().contains(".m3u8"),
              DisplayQualityFilter.renditionKey(variant.quality ?? "") != "hls" else { return }
        measuring = true
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.httpMethod = "HEAD"
        let routed = session === NetworkManager.sourceSession
            ? RoutedNetworkCore.shared.playbackSession(for: url, sourceHint: variant.group.label)
            : session
        let result = try? await routed.bytes(for: request)
        guard !Task.isCancelled else { return }
        measuring = false
        guard let response = result?.1 as? HTTPURLResponse,
              (200...299).contains(response.statusCode),
              let final = response.url, httpsURL(final.absoluteString) != nil,
              let type = response.mimeType?.lowercased(), type.hasPrefix("video/") || type == "application/octet-stream",
              let length = response.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init), length > 0 else { return }
        knownBytes = length
    }

    @MainActor private func startBatch(_ frozen: DetailVariant, episodes: [Episode]) async {
        defer { prepareTask = nil }
        var requests: [DownloadRequest] = []
        var missing: [String] = []
        if isSingleMedia {
            requests.append(makeRequest(frozen, resolved: frozen, ep: nil))
        }
        for (index, episode) in episodes.enumerated() {
            guard !Task.isCancelled else { return }
            progressText = "Подготовка серии \(index + 1) из \(episodes.count)…"
            if episode.id == selection.currentEpisode?.id {
                requests.append(makeRequest(frozen, resolved: frozen, ep: episode))
            } else if frozen.link.hdRezkaDownload != nil,
                      let season = selection.currentEpisode?.season.flatMap(Int.init),
                      episode.season.flatMap(Int.init) != nil, episode.number.flatMap(Int.init) != nil {
                // HDRezka's existing downloader resolves the exact translator
                // and quality by ID, including refreshed signed MP4 routes.
                var pending = makeRequest(frozen, resolved: frozen, ep: episode)
                pending.resolveFromSeason = season
                requests.append(pending)
            } else {
                let variants = await resolveEpisode(episode, frozen.source.identity)
                if let exact = frozen.exactDownloadMatch(in: variants) {
                    requests.append(makeRequest(frozen, resolved: exact, ep: episode))
                } else {
                    missing.append(episode.number ?? episode.label)
                }
            }
        }
        guard !Task.isCancelled else { return }
        let result = requests.isEmpty ? (added: 0, warning: nil as String?) : DownloadManager.shared.enqueue(requests)
        var summary = if isSingleMedia || mode == .current {
            result.added > 0 ? "Загрузка добавлена в очередь." : "Этот вариант уже есть в загрузках."
        } else {
            "В очередь добавлено серий: \(result.added)."
        }
        if !missing.isEmpty {
            let preview = missing.prefix(12).joined(separator: ", ")
            let rest = missing.count > 12 ? " и ещё \(missing.count - 12)" : ""
            summary += "\n\nНет точного совпадения источника, озвучки и качества: \(preview)\(rest)."
        }
        if let warning = result.warning { summary += "\n\n\(warning)" }
        onCompleteNotice(summary)
        dismiss()
    }

    private func makeRequest(_ frozen: DetailVariant, resolved: DetailVariant, ep: Episode?) -> DownloadRequest {
        let expected = watchRecords.first {
            $0.episodeID == ep?.id.historyID && CatalogIdentity.matches($0.item, item)
        }?.duration
        return DownloadRequest(mediaID: item.id, title: item.title, originalTitle: item.originalTitle, posterURL: posterURL,
                        kind: item.kind ?? (ep == nil ? .movie : .series), season: ep?.season.flatMap(Int.init),
                        episode: ep?.number.flatMap(Int.init), episodeTitle: ep?.title, sourceName: frozen.group.label,
                        voice: frozen.voice ?? frozen.link.title, quality: frozen.quality ?? "Авто",
                        remoteURL: resolved.link.url, subtitles: resolved.link.nativeSubtitles,
                         hdRezkaDownload: resolved.link.hdRezkaDownload, historyEpisodeID: ep?.id.historyID,
                         expectedDuration: expected)
    }

    private func unique<T: Hashable>(_ values: [T]) -> [T] {
        var seen = Set<T>()
        return values.filter { seen.insert($0).inserted }
    }
}
