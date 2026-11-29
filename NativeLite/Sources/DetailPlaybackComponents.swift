import SwiftUI
import os

/// A player keeps the same holder while the detail screen publishes late
/// responses for that exact episode. It must not read the next episode's links.
@MainActor
final class PlaybackAlternatives: ObservableObject {
    @Published private(set) var playerOptions: [PlaybackAlternative] = []

    func update(_ links: [MediaLink], metadata: [MediaLink: PlayerVariantMetadata]) {
        let options = links.compactMap { link in PlaybackAlternative(link: link, metadata: metadata[link]) }
        if playerOptions != options { playerOptions = options }
    }
}

enum DetailVariantSource: Hashable, Sendable {
    case catalog
    case track(EpisodeNavigation.Track)
    case addon(manifestDigest: String, name: String)
    case publicMedia
    case online(name: String)

    var label: String {
        switch self {
        case .catalog: "Каталог"
        case .track(.aniLibria): "AniLibria"
        case .track(let track): track.label
        case .addon(_, let name): name
        case .publicMedia: PublicMediaSource.name
        case .online(let name): name
        }
    }

    var identity: PlaybackVariantPreference.Source {
        switch self {
        case .catalog: .catalog
        case .track(let track): .track(track)
        case .addon(let digest, _): .addon(manifestDigest: digest)
        case .publicMedia: .publicMedia
        case .online(let name): .online(name: name)
        }
    }

    var group: DetailSourceGroup {
        if case .addon(let digest, _) = self { return .init(key: "addon:\(digest)", label: label) }
        let key = DisplayQualitySettings.sourceKey(label)
        return .init(key: key, label: label)
    }
}

struct DetailSourceGroup: Hashable, Identifiable, Sendable {
    let key: String
    let label: String
    var id: String { key }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key }
    func hash(into hasher: inout Hasher) { hasher.combine(key) }
}

struct DetailVariant: Hashable, Identifiable, Sendable {
    let source: DetailVariantSource
    let link: MediaLink
    let group: DetailSourceGroup
    let voice: String?
    let voiceKey: String
    let quality: String?
    let qualityKey: String
    let height: Int?
    let isTorrent: Bool
    let isDirect: Bool
    let preference: PlaybackVariantPreference?

    init(source: DetailVariantSource, link: MediaLink) {
        self.source = source
        self.link = link
        group = source.group
        let voice = PlaybackVariantPreference.nonempty(link.voice)
        self.voice = voice
        voiceKey = voice?.lowercased() ?? ""
        let quality = StreamQuality.declaredLabel(for: link)
        self.quality = quality
        qualityKey = DisplayQualityFilter.renditionKey(quality ?? "")
        height = DisplayQualityFilter.height(from: quality)
        let location = link.opensExternally == true ? nil : try? PlaybackLocation(link.url)
        switch location {
        case .torrent?: isTorrent = true; isDirect = false
        case .stream?: isTorrent = false; isDirect = true
        default: isTorrent = false; isDirect = false
        }
        preference = .init(source: source.identity, link: link, continuityID: link.continuityID)
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.source == rhs.source && lhs.link == rhs.link }
    func hash(into hasher: inout Hasher) {
        hasher.combine(source)
        hasher.combine(link)
    }

    var id: Self { self }
    var voiceLabel: String { voice ?? "Не указана" }
    var qualityLabel: String { quality ?? "Не указано" }
    var playbackLink: MediaLink {
        var result = link
        if case .addon = source {
            result.sourceName = "Stremio · \(group.label)"
        } else {
            result.sourceName = group.label
        }
        return result
    }
    var summary: String {
        [group.label, voice, quality].compactMap { $0 }.joined(separator: " · ")
    }

    static func isDownloadable(_ variant: Self, torrentSupported: Bool = TorrentRuntime.isSupported) -> Bool {
        variant.isDirect || (variant.isTorrent && torrentSupported)
    }

    /// Batch work must remain with the exact provider and rendition; it may
    /// not pick the first of two otherwise indistinguishable URLs.
    func exactDownloadMatch(in entries: [Self]) -> Self? {
        let matching = entries.filter {
            $0.isDirect && $0.source.identity == source.identity && $0.voiceKey == voiceKey && $0.qualityKey == qualityKey
        }.uniqued()
        if let exact = preference?.uniqueMatch(in: matching, identifiedBy: { $0.preference }) { return exact }
        // Without a repeatable identity even one unlabeled stream is not
        // proof that a different episode has the same dub/cut.
        return nil
    }

    static func uniqueDisplayedStreams(_ entries: [Self]) -> [Self] {
        struct DisplayID: Hashable {
            let group: DetailSourceGroup
            let link: MediaLink
        }
        var seen = Set<DisplayID>()
        return entries.filter { seen.insert(.init(group: $0.group, link: $0.link)).inserted }
    }
}

struct DetailSourcePresentation: Equatable, Sendable {
    struct Row: Equatable, Identifiable, Sendable {
        let group: DetailSourceGroup
        let subtitle: String
        let badge: String?
        let busy: Bool
        let available: Bool
        var id: String { group.key }
    }

    let visible: [DetailVariant]
    let preferred: [Row]
    let alternate: [Row]
    let beforeTorrents: [Row]
    let afterTorrents: [Row]
    let waiting: [Row]
    let hasVisibleGroups: Bool
    let hasFilteredGroups: Bool
    let torrentCount: Int
    let waitingForTorrents: Bool

    static let torrentGroup = DetailVariantSource.online(name: "JacRed (Торренты)").group
    private static let signposter = OSSignposter(subsystem: "com.steelsnake.ilampa.lite", category: "TitleSources")

    static func prepare(_ variants: [DetailVariant], pending: Set<DetailSourceGroup>,
                        settings: DisplayQualitySettings, unfiltered: Bool) async -> Self {
        let interval = signposter.beginInterval("Prepare source rows")
        defer { signposter.endInterval("Prepare source rows", interval) }
        return Self(variants, pending: pending, settings: settings, unfiltered: unfiltered)
    }

    init(_ variants: [DetailVariant], pending: Set<DetailSourceGroup>,
         settings: DisplayQualitySettings, unfiltered: Bool) {
        let online = DetailVariant.uniqueDisplayedStreams(variants.filter { !$0.isTorrent })
        visible = unfiltered ? online : DisplayQualityFilter.filterBySettings(
            online, settings: settings, source: { $0.source.label }, voice: \.voice,
            quality: \.quality, sourceIdentity: { $0.group.key }
        )
        let byGroup = Dictionary(grouping: online, by: \.group)
        let shown = Dictionary(grouping: visible, by: \.group)
        let ranks = shown.mapValues { entries in
            entries.map { settings.qualityRank($0.quality, source: $0.source.label) }.min() ?? .max
        }
        let groups = shown.keys.sorted { a, b in
            let sa = settings.sourceRank(a.label), sb = settings.sourceRank(b.label)
            if settings.sourceSort == .source, sa != sb { return sa < sb }
            let qa = ranks[a] ?? .max, qb = ranks[b] ?? .max
            if qa != qb { return qa < qb }
            if sa != sb { return sa < sb }
            let order = a.label.localizedStandardCompare(b.label)
            return order == .orderedSame ? a.key < b.key : order == .orderedAscending
        }
        let matched = Set(groups.filter { group in
            shown[group, default: []].contains { variant in
                guard let height = variant.height else { return false }
                return settings.effectivePreferred(for: variant.source.label).map { height == $0 } ?? true
            }
        })
        var seen = Set<DetailSourceGroup>()
        let filtered = online.map(\.group).filter { seen.insert($0).inserted && shown[$0] == nil }
        let rows = byGroup.mapValues { entries -> Row in
            let group = entries[0].group
            let permitted = shown[group, default: []]
            let status: String? = if permitted.isEmpty {
                "Скрыто фильтром · ручной выбор"
            } else if !unfiltered && permitted.contains(where: { !settings.permitsExplicit($0.quality, source: $0.source.label) }) {
                "Исключение качества"
            } else { nil }
            let offered = permitted.isEmpty ? entries : permitted
            let highest = offered.filter { $0.height != nil }.max {
                ($0.height ?? 0, $0.quality ?? "") < ($1.height ?? 0, $1.quality ?? "")
            }
            let voiceCount = Set(entries.compactMap { $0.voice == nil ? nil : $0.voiceKey }).count
            let voiceNoun = switch (voiceCount % 10, voiceCount % 100) {
            case (_, 11...14): "озвучек"
            case (1, _): "озвучка"
            case (2...4, _): "озвучки"
            default: "озвучек"
            }
            let voices = voiceCount > 0 ? "\(voiceCount) \(voiceNoun)" : "Озвучка не указана"
            let quality = highest.map { "до \($0.qualityLabel)" } ?? "Качество не указано"
            let subtitle = [voices, quality, status].compactMap { $0 }.joined(separator: " · ")
            let badge = (permitted.isEmpty ? entries : permitted).compactMap(\.height).max().map { "\($0)p" }
            return Row(group: group, subtitle: subtitle, badge: badge, busy: pending.contains(group), available: true)
        }
        preferred = groups.filter { matched.contains($0) }.compactMap { rows[$0] }
        alternate = (groups.filter { !matched.contains($0) } + filtered).compactMap { rows[$0] }
        if settings.sourceSort == .source {
            let rank = settings.sourceRank("Торренты")
            beforeTorrents = groups.filter { settings.sourceRank($0.label) < rank }.compactMap { rows[$0] }
            afterTorrents = (groups.filter { settings.sourceRank($0.label) >= rank } + filtered).compactMap { rows[$0] }
        } else {
            beforeTorrents = groups.compactMap { rows[$0] }
            afterTorrents = filtered.compactMap { rows[$0] }
        }
        waiting = pending.filter { rows[$0] == nil && $0 != Self.torrentGroup }
            .sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
            .map { Row(group: $0, subtitle: "Поиск…", badge: nil, busy: true, available: false) }
        hasVisibleGroups = !groups.isEmpty
        hasFilteredGroups = !filtered.isEmpty
        torrentCount = variants.lazy.filter(\.isTorrent).count
        waitingForTorrents = pending.contains(Self.torrentGroup)
    }
}

extension Sequence where Element: Hashable {
    fileprivate func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

struct DetailPrimaryButton: View {
    let title: String
    let symbol: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.bold))
                .multilineTextAlignment(.center)
                .padding(.vertical, 10)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 48)
                .foregroundStyle(.white)
                .background(UXColor.fill.opacity(isEnabled ? 1 : 0.45), in: .rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
    }
}

struct DetailSquareButton: View {
    let title: String
    let symbol: String
    var active = false
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.medium))
                .foregroundStyle((active ? UXColor.accent : UXColor.text).opacity(isEnabled ? 1 : 0.4))
                .frame(width: 46, height: 48)
                .background(UXColor.surface, in: .rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

struct DetailSheet<Content: View, Footer: View>: View {
    let title: String
    var canClose = true
    @ViewBuilder let content: Content
    @ViewBuilder let footer: Footer
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Text(title).font(.title2.weight(.bold))
                    .foregroundStyle(UXColor.text).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                DetailSquareButton(title: "Закрыть", symbol: "xmark") { dismiss() }
                    .disabled(!canClose)
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 8)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)
            }
            .frame(maxHeight: .infinity)
            .scrollDismissesKeyboard(.interactively)

            footer
        }
        .background(UXColor.background)
        .foregroundStyle(UXColor.text)
        .tint(UXColor.accent)
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(24)
    }
}

struct DetailSourceRow: View {
    let title: String
    let subtitle: String
    let symbol: String
    let badge: String?
    var busy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: symbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(UXColor.accent)
                    .frame(width: 34, height: 34)
                    .background(UXColor.accent.opacity(0.13), in: .rect(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(UXColor.text)
                    if !subtitle.isEmpty {
                        Text(subtitle).font(.caption).foregroundStyle(UXColor.muted)
                    }
                }
                Spacer(minLength: 6)
                if let badge {
                    Text(badge).font(.caption2.bold()).foregroundStyle(UXColor.accent)
                        .padding(.horizontal, 6).padding(.vertical, 4)
                        .background(UXColor.accent.opacity(0.12), in: .rect(cornerRadius: 5))
                }
                if busy {
                    ProgressView().controlSize(.small).accessibilityLabel("Загрузка источника")
                } else {
                    Image(systemName: "chevron.forward").font(.caption.weight(.medium))
                        .foregroundStyle(UXColor.muted).accessibilityHidden(true)
                }
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 12).padding(.vertical, 9)
            .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

protocol StreamPickerVariant: Identifiable, Hashable {
    var group: DetailSourceGroup { get }
    var voiceKey: String { get }
    var voiceLabel: String { get }
    var qualityKey: String { get }
    var qualityLabel: String { get }
    var height: Int? { get }
    var isDirect: Bool { get }
    var pickerSource: PlaybackVariantPreference.Source? { get }
    var renditionLabel: String { get }
    var subtitleCount: Int { get }
}

extension DetailVariant: StreamPickerVariant {
    var pickerSource: PlaybackVariantPreference.Source? { source.identity }
    var renditionLabel: String { link.title }
    var subtitleCount: Int { link.nativeSubtitles.count }
}

struct DetailSourceSheet<Variant: StreamPickerVariant>: View {
    let title: String
    let subtitle: String
    let candidates: [Variant]
    let initial: Variant?
    let best: ([Variant]) -> Variant?
    var active: Variant? = nil
    let onPlay: (Variant) -> Void
    var playTitle: (Variant) -> String
    var playSymbol: (Variant) -> String
    var onSelect: ((Variant) -> Void)? = nil
    var onDownload: ((Variant) -> Void)? = nil
    var toggleHidden: (() -> Void)? = nil
    var showingHidden = false
    @State private var choice: Variant?

    private var selected: Variant? { choice ?? initial ?? best(candidates) }

    var body: some View {
        let sources = candidates.map(\.group).uniqued()
        let source = selected?.group
        let variants = sources.count == 1 ? candidates : candidates.filter { $0.group == source }
        let voices = variants.map(\.voiceKey).uniqued()
        let byVoice = Dictionary(grouping: variants, by: \.voiceKey)
        DetailSheet(title: title) {
            if !subtitle.isEmpty { Text(subtitle).font(.caption).foregroundStyle(UXColor.muted) }
            if sources.count > 1 {
                Menu {
                    ForEach(sources) { group in
                        Button {
                            guard group != source else { return }
                            let options = candidates.filter { $0.group == group }
                            let sameVoice = options.filter { $0.voiceKey == selected?.voiceKey }
                            choice = best(sameVoice.filter { $0.qualityKey == selected?.qualityKey })
                                ?? best(sameVoice) ?? best(options)
                        } label: {
                            if group == source { Label(group.label, systemImage: "checkmark") }
                            else { Text(group.label) }
                        }
                    }
                } label: {
                    UXRowLabel(title: source?.label ?? "Источник", icon: "point.3.connected.trianglepath.dotted", chevron: true)
                        .background(UXColor.surface, in: .rect(cornerRadius: 12))
                }
                .accessibilityLabel("Источник")
                .accessibilityValue(source?.label ?? "")
            }
            HStack {
                UXSectionTitle("Озвучка")
                Spacer()
                Text("Вариантов: \(voices.count)").font(.caption).foregroundStyle(UXColor.muted)
            }
            UXGroup {
                ForEach(Array(voices.enumerated()), id: \.element) { index, key in
                    if index > 0 { UXRule() }
                    if let group = byVoice[key] {
                        voiceRow(group, selected: selected)
                    }
                }
            }
            if onSelect != nil {
                Text("Можно выбрать качество вне фильтра просмотра.")
                    .font(.footnote).foregroundStyle(UXColor.muted)
            }
            if let toggleHidden {
                Button(showingHidden ? "Скрыть по фильтру" : "Показать скрытые качества", action: toggleHidden)
                    .font(.subheadline.weight(.medium))
                    .frame(minHeight: 44)
            }
        } footer: {
            if let selected {
                VStack(spacing: 4) {
                    DetailPrimaryButton(title: playTitle(selected), symbol: playSymbol(selected)) {
                        onPlay(selected)
                    }
                    .disabled(selected == active)
                    if onSelect != nil || onDownload != nil {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 12) { secondaryActions(selected) }
                            VStack(spacing: 4) { secondaryActions(selected) }
                        }
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 8)
                .background(UXColor.background)
            }
        }
        .onAppear { if choice == nil { choice = selected } }
        .onChange(of: candidates) { _, options in
            if let choice, !options.contains(choice) { self.choice = options.contains(where: { $0 == initial }) ? initial : best(options) }
        }
        .sensoryFeedback(.selection, trigger: choice)
    }

    @ViewBuilder private func secondaryActions(_ selected: Variant) -> some View {
        if let onSelect {
            Button("Выбрать без запуска") { onSelect(selected) }
                .buttonStyle(.plain).frame(minHeight: 44)
        }
        if let onDownload, selected.isDirect {
            Button("Скачать", systemImage: "arrow.down.to.line") { onDownload(selected) }
                .buttonStyle(.plain).frame(minHeight: 44)
        }
    }

    private func voiceRow(_ group: [Variant], selected: Variant?) -> some View {
        let current = selected?.voiceKey == group.first?.voiceKey
        let byQuality = Dictionary(grouping: group, by: \.qualityKey)
        let qualities = byQuality.keys.sorted { a, b in
            let aHeight = byQuality[a]?.first?.height ?? 0
            let bHeight = byQuality[b]?.first?.height ?? 0
            return aHeight == bHeight ? a < b : aHeight > bHeight
        }
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                guard !current else { return }
                let sameQuality = group.filter { $0.qualityKey == selected?.qualityKey }
                choice = best(sameQuality) ?? best(group)
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(group.first?.voiceLabel ?? "Не указана").font(.subheadline.weight(.semibold))
                        Text(qualities.compactMap { byQuality[$0]?.first?.qualityLabel }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(UXColor.muted)
                    }
                    Spacer()
                    if current {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(UXColor.accent)
                    }
                }
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(current ? .isSelected : [])
            if current {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 78), spacing: 6)], alignment: .leading, spacing: 6) {
                    ForEach(qualities, id: \.self) { quality in
                        if let options = byQuality[quality], let first = options.first {
                            let isSelected = selected?.qualityKey == quality
                            Button {
                                if !isSelected {
                                    choice = options.first { $0.pickerSource == selected?.pickerSource } ?? best(options)
                                }
                            } label: {
                                Text(first.qualityLabel).font(.caption.weight(.semibold))
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 5).padding(.vertical, 5)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .foregroundStyle(isSelected ? .white : UXColor.text)
                                    .background(isSelected ? UXColor.fill : UXColor.background, in: .rect(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                if let selected, let renditions = byQuality[selected.qualityKey], renditions.count > 1 {
                    Menu {
                        ForEach(Array(renditions.enumerated()), id: \.element.id) { i, variant in
                            Button {
                                choice = variant
                            } label: {
                                Text("\(i + 1) · \(variant.renditionLabel)")
                            }
                        }
                    } label: {
                        Label(selected.renditionLabel, systemImage: "chevron.down")
                            .font(.caption.weight(.semibold)).frame(minHeight: 44)
                    }
                    .accessibilityLabel("Версия потока")
                    .accessibilityValue(selected.renditionLabel)
                    .padding(.horizontal, 12)
                }
                if let selected, selected.subtitleCount > 0 {
                    Label("Субтитров: \(selected.subtitleCount)", systemImage: "captions.bubble")
                        .font(.caption).foregroundStyle(UXColor.muted)
                        .padding(.horizontal, 12).padding(.bottom, 8)
                }
            }
        }
    }
}

struct DetailTorrentSheet: View {
    let variants: [DetailVariant]
    let play: (DetailVariant) -> Void
    var onDownload: ((DetailVariant) -> Void)? = nil
    private enum Sort: String, CaseIterable {
        case availability = "По доступности", seeds = "По сидам", quality = "По качеству"
    }
    @State private var sort = Sort.availability
    @State private var history = [String: TorrentAvailability.Observation]()

    var body: some View {
        DetailSheet(title: "Торренты") {
            HStack {
                Text("Раздач: \(variants.count)").font(.subheadline).foregroundStyle(UXColor.muted)
                Spacer(minLength: 8)
                Menu {
                    ForEach(Sort.allCases, id: \.self) { option in
                        Button { sort = option } label: {
                            if option == sort { Label(option.rawValue, systemImage: "checkmark") }
                            else { Text(option.rawValue) }
                        }
                    }
                } label: {
                    Label(sort.rawValue, systemImage: "arrow.up.arrow.down")
                        .font(.subheadline).frame(minHeight: 44)
                }
                .accessibilityLabel("Порядок раздач")
                .accessibilityValue(sort.rawValue)
            }
            Text("Сиды указаны каталогом. Доступность подтверждается только при подключении.")
                .font(.footnote).foregroundStyle(UXColor.muted)
            #if !NATIVE_TORRENT
            Text("В этой сборке торрент-движок не подключён.").font(.footnote).foregroundStyle(UXColor.muted)
            #endif
            UXGroup {
                ForEach(Array(ordered.enumerated()), id: \.element.id) { index, variant in
                    if index > 0 { UXRule() }
                    let subtitle = [variant.source.label, variant.voice, formatDetails(variant.link.title),
                                    observation(variant).map { $0.transferred ? "Данные получены ранее" : "Ранее не найдено" }]
                        .compactMap { $0 }.joined(separator: " · ")
                    HStack(spacing: 4) {
                        DetailSourceRow(title: variant.link.title, subtitle: subtitle, symbol: "play.fill",
                                        badge: variant.height.map { "\($0)p" }) { play(variant) }
                        #if !NATIVE_TORRENT
                            .disabled(true)
                        #endif
                        if let onDownload {
                            Button {
                                onDownload(variant)
                            } label: {
                                Image(systemName: "arrow.down.to.line")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(UXColor.accent)
                                    .frame(width: 44, height: 48)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Скачать: \(variant.link.title)")
                        }
                    }
                }
            }
        } footer: { EmptyView() }
        .onAppear { history = TorrentAvailability.recent() }
    }

    private var ordered: [DetailVariant] {
        variants.enumerated().map { index, variant in
            let observation = observation(variant)
            let evidence = observation.map { $0.transferred ? 1 : -1 } ?? 0
            return (index: index, variant: variant, evidence: evidence, seeds: seeds(variant) ?? -1, height: variant.height ?? 0)
        }.sorted { left, right in
            if sort == .availability, left.evidence != right.evidence { return left.evidence > right.evidence }
            if sort != .quality, left.seeds != right.seeds { return left.seeds > right.seeds }
            if left.height != right.height { return left.height > right.height }
            if left.seeds != right.seeds { return left.seeds > right.seeds }
            return left.index < right.index
        }.map(\.variant)
    }

    private func observation(_ variant: DetailVariant) -> TorrentAvailability.Observation? {
        guard let url = URL(string: variant.link.url), let id = TorrentAvailability.identifier(for: url) else { return nil }
        return history[id]
    }

    private static let seedPattern = try! NSRegularExpression(pattern: #"(?i)(?:\bS:|👤|сид(?:ов)?\s*:|seed(?:s|ers)?\s*:?)\s*(\d+)"#)

    private func seeds(_ variant: DetailVariant) -> Int? {
        let raw = [variant.voice, variant.link.title].compactMap { $0 }.joined(separator: "\n")
        guard let match = Self.seedPattern.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
              let range = Range(match.range(at: 1), in: raw) else { return nil }
        return Int(raw[range])
    }

    private func formatDetails(_ title: String) -> String? {
        let raw = title.uppercased()
        let terms = ["MKV", "MP4", "AVI", "HEVC", "AV1", "H.264", "H.265", "X264", "X265", "DTS", "TRUEHD", "AC3", "AAC", "DOLBY ATMOS"]
        let found = terms.filter { raw.range(of: "\\b\(NSRegularExpression.escapedPattern(for: $0))\\b", options: .regularExpression) != nil }
        return found.isEmpty ? nil : found.joined(separator: " · ")
    }
}

struct DetailEpisodeTile: View {
    let text: String
    let label: String
    let selected: Bool
    var watched = false
    var offline = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(text)
                .font(.subheadline.bold())
                .multilineTextAlignment(.center)
                .padding(.horizontal, 4)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(selected ? .white : UXColor.text)
                .background(selected ? UXColor.fill : UXColor.surface, in: .rect(cornerRadius: 10))
                .overlay(alignment: .topTrailing) {
                    HStack(spacing: 2) {
                        if watched { Image(systemName: "checkmark") }
                        if offline { Image(systemName: "arrow.down") }
                    }
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(selected ? .white : UXColor.accent)
                    .padding(4)
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel([label, watched ? "Просмотрено" : nil, offline ? "Доступно офлайн" : nil].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct DetailEpisodeBrowser: View {
    typealias Episode = EpisodeNavigation.Episode
    let episodes: [Episode]
    let currentID: Episode.ID?
    let selectedIDs: Set<Episode.ID>
    let watched: Set<Episode.ID>
    let offline: Set<Episode.ID>
    let select: (Episode.ID) -> Void
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    @State private var page = 0
    @Environment(\.dynamicTypeSize) private var typeSize
    private let pageSize = 100

    var body: some View {
        let search = EpisodeSearchQuery(query)
        let visible = visibleEpisodes(matching: search)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "magnifyingglass").accessibilityHidden(true)
                TextField("Номер или название серии", text: $query,
                          prompt: Text("Номер или название серии").foregroundColor(UXColor.muted))
                    .foregroundStyle(UXColor.text)
                    .autocorrectionDisabled()
                    .frame(minHeight: 44)
                    .focused($searchFocused)
                    .submitLabel(.search)
                    .onSubmit { searchFocused = false }
                    .accessibilityIdentifier("ux-episodes-search")
                if !query.isEmpty {
                    Button("Очистить поиск", systemImage: "xmark.circle.fill") { query = "" }
                        .labelStyle(.iconOnly)
                        .frame(width: 44, height: 44)
                }
            }
            .foregroundStyle(UXColor.muted)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(UXColor.surface, in: .rect(cornerRadius: 10))
            if !search.isEmpty {
                Text(visible.isEmpty ? "Серия не найдена" : "Найдено: \(visible.count)")
                    .font(.caption).foregroundStyle(UXColor.muted)
            } else if pageCount > 1 {
                rangeControls
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 100 : 50), spacing: 7)], spacing: 7) {
                ForEach(visible) { episode in
                    DetailEpisodeTile(text: episode.number ?? episode.title ?? "—", label: episode.label,
                                      selected: selectedIDs.contains(episode.id), watched: watched.contains(episode.id),
                                      offline: offline.contains(episode.id)) { select(episode.id) }
                }
            }
        }
        .onAppear { page = (episodes.firstIndex { $0.id == currentID } ?? 0) / pageSize }
    }

    private var pageCount: Int { (episodes.count + pageSize - 1) / pageSize }
    private func visibleEpisodes(matching search: EpisodeSearchQuery) -> [Episode] {
        guard !search.isEmpty else { return Array(episodes.dropFirst(page * pageSize).prefix(pageSize)) }
        return episodes.filter { search.matches(number: $0.number, name: $0.title) }
    }

    private var rangeControls: some View {
        HStack {
            DetailSquareButton(title: "Предыдущий диапазон", symbol: "chevron.backward") { page -= 1 }
                .disabled(page == 0)
            Spacer()
            Menu {
                ForEach(0..<pageCount, id: \.self) { rangePage in
                    Button(rangeLabel(rangePage)) { page = rangePage }
                }
            } label: {
                Label(rangeLabel(page), systemImage: "chevron.down")
                    .frame(minHeight: 44)
            }
            .accessibilityLabel("Диапазон серий")
            .accessibilityValue(rangeLabel(page))
            Spacer()
            DetailSquareButton(title: "Следующий диапазон", symbol: "chevron.forward") { page += 1 }
                .disabled(page + 1 >= pageCount)
        }
    }

    private func rangeLabel(_ page: Int) -> String {
        let start = page * pageSize
        let end = min(episodes.count, start + pageSize) - 1
        guard episodes.indices.contains(start), episodes.indices.contains(end) else { return "" }
        return "\(episodes[start].number ?? "\(start + 1)")–\(episodes[end].number ?? "\(end + 1)")"
    }
}
