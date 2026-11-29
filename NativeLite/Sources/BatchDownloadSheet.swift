import SwiftUI

struct DownloadVariantSelection: Identifiable {
    let id = UUID()
    let initial: DetailVariant
    let currentEpisode: EpisodeNavigation.Episode?
    let seasonEpisodes: [EpisodeNavigation.Episode]
    let seasonLabel: String?

    func availableVariants(_ variants: [DetailVariant], settings: DisplayQualitySettings,
                           includeTorrents: Bool = TorrentRuntime.isSupported) -> [DetailVariant] {
        let uniqueAll = DetailVariant.uniqueDisplayedStreams([initial] + variants)
        let streams = uniqueAll.filter(\.isDirect)
        let filtered = DisplayQualityFilter.filterBySettings(streams, settings: settings, source: { $0.source.label },
                                                             voice: \.voice, quality: \.quality, sourceIdentity: { $0.group.key })
        guard includeTorrents else { return filtered }
        return filtered + uniqueAll.filter(\.isTorrent)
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
    typealias TorrentInspector = @Sendable (URL, @MainActor @Sendable (Int32, Int32) -> Void) async throws -> [TorrentFileChoice]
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
    var torrentSupported: Bool = TorrentRuntime.isSupported
    var inspectTorrent: TorrentInspector = BatchDownloadSheet.defaultInspectTorrent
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
    @State private var torrentFiles: [TorrentFileChoice] = []
    @State private var torrentInspecting = false
    @State private var torrentError: String?
    @State private var torrentPeers: (connected: Int32, known: Int32) = (0, 0)
    @State private var manualTorrentFileIDs: Set<Int32> = []
    @State private var manualTorrentMode = false
    @State private var torrentRetryToken = 0

    private var episodes: [Episode] { selection.seasonEpisodes }

    var body: some View {
        let settings = DisplayQualitySettings.decode(qualityFilterData)
        let available = selection.availableVariants(variants, settings: settings, includeTorrents: torrentSupported)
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
            if let selected, selected.isTorrent {
                torrentInspectionSection(for: selected)
                    .disabled(prepareTask != nil)
            }
            if !episodes.isEmpty && !(selected?.isTorrent == true && manualTorrentMode) {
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
        .task(id: "\(selected?.id.hashValue ?? 0)-\(torrentRetryToken)") {
            await loadTorrentFilesIfNeeded(for: selected)
        }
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
                        if options.first?.isTorrent == true {
                            choice = options.first
                        } else {
                            let matchingVoice = options.filter { $0.voiceKey == selected.voiceKey }
                            let eligible = matchingVoice.isEmpty ? options : matchingVoice
                            choice = eligible.first { $0.qualityKey == selected.qualityKey } ?? eligible.first
                        }
                    }
                }
            }
            if selected.isTorrent {
                UXRule()
                control("Раздача", value: selected.link.title) {
                    ForEach(sourceVariants) { candidate in
                        let suffix = candidate.voice.map { " (\($0))" } ?? ""
                        menuChoice("\(candidate.link.title)\(suffix)", selected: candidate == selected) {
                            choice = candidate
                        }
                    }
                }
            } else {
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

    private func selectedTorrentFiles(in files: [TorrentFileChoice], for episodesList: [Episode]) -> [TorrentFileChoice] {
        guard !files.isEmpty else { return [] }
        if manualTorrentMode || isSingleMedia {
            let picked = files.filter { manualTorrentFileIDs.contains($0.id) }
            if !picked.isEmpty { return picked }
            if isSingleMedia, let main = TorrentEpisodeMatcher.preferredMovieFile(in: files, preferredIndex: nil) {
                return [main]
            }
            return []
        }
        return TorrentEpisodeMatcher.match(episodes: episodesList, in: files).map(\.file)
    }

    private func count(for selected: DetailVariant?) -> Int {
        guard let selected else { return 0 }
        if selected.isTorrent {
            if manualTorrentMode || (isSingleMedia && torrentFiles.count > 1) {
                return selectedTorrentFiles(in: torrentFiles, for: targets).count
            }
            if !isSingleMedia && !torrentFiles.isEmpty && targets.count == 1 && selected.link.torrentFileIndex != nil {
                return 1
            }
            if !isSingleMedia && !torrentFiles.isEmpty {
                return TorrentEpisodeMatcher.match(episodes: targets, in: torrentFiles).count
            }
        }
        return isSingleMedia ? 1 : targets.count
    }

    private func estimateText(for selected: DetailVariant?, itemCount: Int) -> String {
        if itemCount == 0 { return "—" }
        if selected?.isTorrent == true {
            if !torrentFiles.isEmpty {
                let chosen = selectedTorrentFiles(in: torrentFiles, for: targets)
                let total = chosen.reduce(Int64(0)) { $0 + $1.bytes }
                return total > 0 ? total.formatted(.byteCount(style: .file)) : "Размер неизвестен"
            }
            return torrentInspecting ? "Уточняем размер…" : "Размер уточнится при загрузке"
        }
        if measuring { return "Уточняем размер…" }
        guard let knownBytes else { return "Размер неизвестен" }
        let (total, overflow) = knownBytes.multipliedReportingOverflow(by: Int64(itemCount))
        return overflow ? "Размер неизвестен" : "≈ \(total.formatted(.byteCount(style: .file)))"
    }

    @ViewBuilder private func torrentInspectionSection(for selected: DetailVariant) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            UXSectionTitle("Раздача и файлы")
            if torrentInspecting {
                UXGroup {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView("Получение списка файлов раздачи…")
                        Text("Найдено пиров: \(torrentPeers.known) · Подключено: \(torrentPeers.connected)")
                            .font(.caption).foregroundStyle(UXColor.muted).monospacedDigit()
                    }
                    .padding(12)
                }
            } else if let torrentError {
                UXGroup {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(torrentError).font(.footnote).foregroundStyle(UXColor.muted)
                        Button("Повторить поиск файлов") { torrentRetryToken += 1 }
                            .font(.subheadline.weight(.medium))
                            .frame(minHeight: 44)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                }
            } else if !torrentFiles.isEmpty {
                let showChecklist = manualTorrentMode || (isSingleMedia && torrentFiles.count > 1)
                UXGroup {
                    if !isSingleMedia {
                        let matched = TorrentEpisodeMatcher.match(episodes: targets, in: torrentFiles)
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Видеофайлов в раздаче: \(torrentFiles.count)")
                                    .font(.subheadline.weight(.medium))
                                if !manualTorrentMode {
                                    Text(matched.isEmpty
                                         ? "Серии не определены автоматически — выберите файлы вручную."
                                         : "Сопоставлено с сериями: \(matched.count) из \(targets.count)")
                                        .font(.caption).foregroundStyle(UXColor.muted)
                                }
                            }
                            Spacer()
                            Button(manualTorrentMode ? "Авто по сериям" : "Выбрать файлы") {
                                if !manualTorrentMode && manualTorrentFileIDs.isEmpty {
                                    manualTorrentFileIDs = Set(matched.map(\.file.id))
                                    if manualTorrentFileIDs.isEmpty {
                                        manualTorrentFileIDs = Set(torrentFiles.filter { !TorrentEpisodeMatcher.isExtraOrSample($0) }.map(\.id))
                                    }
                                }
                                manualTorrentMode.toggle()
                            }
                            .font(.caption.weight(.semibold))
                            .frame(minHeight: 44)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 6)
                    } else {
                        Text("Видеофайлов в раздаче: \(torrentFiles.count)")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 12).padding(.vertical, 8)
                    }
                    if showChecklist {
                        UXRule()
                        HStack {
                            Button("Выбрать все") { manualTorrentFileIDs = Set(torrentFiles.map(\.id)) }
                            Spacer()
                            Button("Очистить") { manualTorrentFileIDs.removeAll() }
                        }
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 4)
                        ForEach(torrentFiles) { file in
                            UXRule()
                            let checked = manualTorrentFileIDs.contains(file.id)
                            Button {
                                if checked { manualTorrentFileIDs.remove(file.id) }
                                else { manualTorrentFileIDs.insert(file.id) }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(checked ? UXColor.accent : UXColor.muted)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(file.name).font(.subheadline).foregroundStyle(UXColor.text)
                                        let folder = (file.path as NSString).deletingLastPathComponent
                                        let meta = [folder.isEmpty ? nil : folder, file.bytes.formatted(.byteCount(style: .file))]
                                            .compactMap { $0 }.joined(separator: " · ")
                                        Text(meta).font(.caption).foregroundStyle(UXColor.muted)
                                    }
                                    Spacer(minLength: 4)
                                }
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private func footer(selected: DetailVariant?) -> some View {
        let itemCount = count(for: selected)
        let summaryLabel = (selected?.isTorrent == true && (manualTorrentMode || isSingleMedia))
            ? "Файлов: \(itemCount)"
            : (isSingleMedia ? "1 файл" : "Серий: \(itemCount)")
        return VStack(alignment: .leading, spacing: 6) {
            if prepareTask != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(progressText).font(.footnote).foregroundStyle(UXColor.muted)
                    Spacer(minLength: 8)
                    Button("Отмена") { prepareTask?.cancel() }.frame(minHeight: 44)
                }
            } else {
                HStack(alignment: .top) {
                    Text(summaryLabel)
                    Spacer()
                    Text(selected == nil ? "—" : estimateText(for: selected, itemCount: itemCount)).multilineTextAlignment(.trailing)
                }
                .font(.subheadline.weight(.semibold))
                if selected?.isTorrent != true && selected != nil && itemCount > 1 && knownBytes != nil {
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
            .disabled(prepareTask != nil || selected == nil || (itemCount == 0 && !(selected?.isTorrent == true && torrentInspecting && isSingleMedia)))
        }
        .padding(.horizontal, 20).padding(.vertical, 9)
        .background(UXColor.background)
    }

    @MainActor private func loadTorrentFilesIfNeeded(for variant: DetailVariant?) async {
        torrentFiles = []
        torrentInspecting = false
        torrentError = nil
        torrentPeers = (0, 0)
        manualTorrentFileIDs = []
        manualTorrentMode = false
        guard let variant, variant.isTorrent, let url = URL(string: variant.link.url) else { return }
        torrentInspecting = true
        defer { if !Task.isCancelled { torrentInspecting = false } }
        do {
            let loaded = try await inspectTorrent(url) { connected, known in
                torrentPeers = (connected, known)
            }
            guard !Task.isCancelled else { return }
            torrentFiles = loaded
            if isSingleMedia {
                if let main = TorrentEpisodeMatcher.preferredMovieFile(in: loaded, preferredIndex: variant.link.torrentFileIndex) {
                    manualTorrentFileIDs = [main.id]
                }
            } else {
                let matched = TorrentEpisodeMatcher.match(episodes: targets, in: loaded)
                manualTorrentFileIDs = Set(matched.map(\.file.id))
                if matched.isEmpty && !loaded.isEmpty {
                    manualTorrentFileIDs = Set(loaded.filter { !TorrentEpisodeMatcher.isExtraOrSample($0) }.map(\.id))
                }
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            torrentError = error.localizedDescription
        }
    }

    @MainActor private func estimateSize(for variant: DetailVariant?) async {
        guard !Task.isCancelled else { return }
        knownBytes = nil
        measuring = false
        guard let variant, !variant.isTorrent else { return }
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
        if frozen.isTorrent {
            let files: [TorrentFileChoice]
            if !torrentFiles.isEmpty {
                files = torrentFiles
            } else if isSingleMedia && frozen.link.torrentFileIndex != nil {
                files = []
            } else if let url = URL(string: frozen.link.url),
                      !(isSingleMedia && torrentError == nil) {
                progressText = "Получение файлов раздачи…"
                do {
                    files = try await inspectTorrent(url) { connected, known in
                        progressText = "Поиск файлов раздачи (\(connected)/\(known))…"
                    }
                } catch is CancellationError {
                    return
                } catch {
                    if isSingleMedia {
                        files = []
                    } else {
                        onCompleteNotice(error.localizedDescription)
                        return
                    }
                }
            } else {
                files = []
            }
            guard !Task.isCancelled else { return }
            let planned = Self.planTorrentRequests(
                item: item, posterURL: posterURL, frozen: frozen, isSingleMedia: isSingleMedia,
                episodes: episodes, files: files, selectedFileIDs: manualTorrentFileIDs,
                manualSelection: manualTorrentMode || (isSingleMedia && files.count > 1),
                watchRecords: watchRecords
            )
            requests = planned.requests
            missing = planned.missing
        } else {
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
        }
        guard !Task.isCancelled else { return }
        let result = requests.isEmpty ? (added: 0, warning: nil as String?) : DownloadManager.shared.enqueue(requests)
        var summary = if isSingleMedia || (mode == .current && !manualTorrentMode) {
            result.added > 0 ? "Загрузка добавлена в очередь." : (requests.isEmpty ? "Не удалось сопоставить файлы раздачи." : "Этот вариант уже есть в загрузках.")
        } else {
            "В очередь добавлено файлов: \(result.added)."
        }
        if !missing.isEmpty {
            let preview = missing.prefix(12).joined(separator: ", ")
            let rest = missing.count > 12 ? " и ещё \(missing.count - 12)" : ""
            let reason = frozen.isTorrent ? "Не найдены файлы в раздаче" : "Нет точного совпадения источника, озвучки и качества"
            summary += "\n\n\(reason): \(preview)\(rest)."
        }
        if let warning = result.warning { summary += "\n\n\(warning)" }
        onCompleteNotice(summary)
        dismiss()
    }

    static func planTorrentRequests(
        item: LibraryItem,
        posterURL: String?,
        frozen: DetailVariant,
        isSingleMedia: Bool,
        episodes: [EpisodeNavigation.Episode],
        files: [TorrentFileChoice],
        selectedFileIDs: Set<Int32>,
        manualSelection: Bool,
        watchRecords: [WatchRecord] = []
    ) -> (requests: [DownloadRequest], missing: [String]) {
        func expectedDuration(for ep: Episode?) -> Double? {
            watchRecords.first { $0.episodeID == ep?.id.historyID && CatalogIdentity.matches($0.item, item) }?.duration
        }
        func baseRequest(ep: Episode?, season: Int?, episodeNumber: Int?, episodeTitle: String?, file: TorrentFileChoice?) -> DownloadRequest {
            let voice = frozen.voice ?? frozen.link.title
            let quality = frozen.quality ?? "Торрент"
            return DownloadRequest(
                mediaID: item.id, title: item.title, originalTitle: item.originalTitle, posterURL: posterURL,
                kind: item.kind ?? (isSingleMedia ? .movie : .series),
                season: season, episode: episodeNumber, episodeTitle: episodeTitle,
                sourceName: frozen.group.label, voice: voice, quality: quality,
                remoteURL: frozen.link.url, subtitles: frozen.link.nativeSubtitles,
                historyEpisodeID: ep?.id.historyID, expectedDuration: expectedDuration(for: ep),
                torrentFileIndex: file.map { Int($0.id) } ?? frozen.link.torrentFileIndex,
                torrentFileName: file?.name, torrentFileBytes: file?.bytes
            )
        }
        if files.isEmpty {
            if isSingleMedia {
                return ([baseRequest(ep: nil, season: nil, episodeNumber: nil, episodeTitle: nil, file: nil)], [])
            }
            if frozen.link.torrentFileIndex != nil, let ep = episodes.first, episodes.count == 1 {
                return ([baseRequest(ep: ep, season: ep.season.flatMap(Int.init), episodeNumber: ep.number.flatMap(Int.init),
                                     episodeTitle: ep.title, file: nil)], [])
            }
            return ([], episodes.map { $0.number ?? $0.label })
        }
        if manualSelection {
            let chosen = files.filter { selectedFileIDs.contains($0.id) }
            let picked = chosen.isEmpty ? (isSingleMedia ? [TorrentEpisodeMatcher.preferredMovieFile(in: files, preferredIndex: frozen.link.torrentFileIndex)].compactMap { $0 } : []) : chosen
            let requests = picked.map { file in
                let inferred = isSingleMedia ? nil : TorrentEpisodeMatcher.episodeIdentity(for: file)
                let matchingEpisode = inferred.flatMap { info in
                    episodes.first { ep in
                        ep.number.flatMap(Int.init) == info.episode
                            && (info.season == nil || [ep.providerSeason, ep.season].compactMap { $0.flatMap(Int.init) }.contains(info.season))
                    }
                }
                let s = matchingEpisode?.season.flatMap(Int.init) ?? inferred?.season
                let e = matchingEpisode?.number.flatMap(Int.init) ?? inferred?.episode
                return baseRequest(ep: matchingEpisode, season: s, episodeNumber: e, episodeTitle: matchingEpisode?.title ?? file.name, file: file)
            }
            return (requests, [])
        }
        if isSingleMedia {
            let main = TorrentEpisodeMatcher.preferredMovieFile(in: files, preferredIndex: frozen.link.torrentFileIndex) ?? files.first
            return ([baseRequest(ep: nil, season: nil, episodeNumber: nil, episodeTitle: nil, file: main)], [])
        }
        if episodes.count == 1, let onlyEp = episodes.first,
           let preferredIdx = frozen.link.torrentFileIndex,
           let exact = files.first(where: { Int($0.id) == preferredIdx }) {
            return ([baseRequest(ep: onlyEp, season: onlyEp.season.flatMap(Int.init),
                                 episodeNumber: onlyEp.number.flatMap(Int.init), episodeTitle: onlyEp.title, file: exact)], [])
        }
        let matches = TorrentEpisodeMatcher.match(episodes: episodes, in: files)
        let byEpisode = Dictionary(uniqueKeysWithValues: matches.map { ($0.episode.id, $0.file) })
        var requests: [DownloadRequest] = []
        var missing: [String] = []
        for ep in episodes {
            if let file = byEpisode[ep.id] {
                requests.append(baseRequest(ep: ep, season: ep.season.flatMap(Int.init),
                                            episodeNumber: ep.number.flatMap(Int.init), episodeTitle: ep.title, file: file))
            } else {
                missing.append(ep.number ?? ep.label)
            }
        }
        return (requests, missing)
    }

    static let defaultInspectTorrent: TorrentInspector = { url, onProgress in
        #if NATIVE_TORRENT
        let configuredWait = UserDefaults.standard.integer(forKey: TorrentPeerWait.key)
        let peerWait = TorrentPeerWait.customRange.contains(configuredWait) ? configuredWait : TorrentPeerWait.defaultSeconds
        let trace = PlaybackStartupTrace()
        let loader = try await TorrentResourceLoader.open(url, session: NetworkManager.sourceSession, trace: trace)
        defer { loader.close() }
        let files = try await loader.files(peerWaitSeconds: peerWait) { status in
            onProgress(status.connected, status.known)
        }
        return files.map(\.choice)
        #else
        throw MediaLocationError.torrentNeedsEngine
        #endif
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
