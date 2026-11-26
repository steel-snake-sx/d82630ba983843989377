import SwiftUI

/// A player keeps the same holder while the detail screen publishes late
/// responses for that exact episode. It must not read the next episode's links.
@MainActor
final class PlaybackAlternatives: ObservableObject {
    @Published private(set) var links: [MediaLink] = []
    private(set) var metadata: [MediaLink: PlayerVariantMetadata] = [:]

    func update(_ links: [MediaLink], metadata: [MediaLink: PlayerVariantMetadata]) {
        let changedMetadata = self.metadata.count != metadata.count || metadata.contains { link, entry in
            self.metadata[link]?.source != entry.source || self.metadata[link]?.preference != entry.preference
        }
        self.metadata = metadata
        if self.links != links || changedMetadata { self.links = links }
    }
}

enum DetailVariantSource: Hashable {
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

struct DetailSourceGroup: Hashable, Identifiable {
    let key: String
    let label: String
    var id: String { key }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key }
    func hash(into hasher: inout Hasher) { hasher.combine(key) }
}

struct DetailVariant: Hashable, Identifiable {
    let source: DetailVariantSource
    let link: MediaLink
    var id: Self { self }
    var group: DetailSourceGroup { source.group }
    var voice: String? { PlaybackVariantPreference.nonempty(link.voice) }
    var voiceLabel: String { voice ?? "Не указана" }
    var voiceKey: String { voice?.lowercased() ?? "" }
    var quality: String? { StreamQuality.declaredLabel(for: link) }
    var qualityLabel: String { quality ?? "Не указано" }
    var qualityKey: String { DisplayQualityFilter.renditionKey(quality ?? "") }
    var height: Int? { DisplayQualityFilter.height(from: quality) }
    var isTorrent: Bool {
        guard link.opensExternally != true, case .torrent? = try? PlaybackLocation(link.url) else { return false }
        return true
    }
    var isDirect: Bool {
        guard link.opensExternally != true, case .stream? = try? PlaybackLocation(link.url) else { return false }
        return true
    }
    var preference: PlaybackVariantPreference? {
        .init(source: source.identity, link: link, continuityID: link.continuityID)
    }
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

struct DetailSourceSheet: View {
    let title: String
    let subtitle: String
    let candidates: [DetailVariant]
    let initial: DetailVariant?
    let best: ([DetailVariant]) -> DetailVariant?
    let onPlay: (DetailVariant) -> Void
    let onSelect: (DetailVariant) -> Void
    let onDownload: (DetailVariant) -> Void
    @State private var choice: DetailVariant?

    private var all: [DetailVariant] {
        DetailVariant.uniqueDisplayedStreams([initial].compactMap { $0 } + candidates)
    }
    private var selected: DetailVariant? { choice ?? initial ?? best(all) }
    private var voices: [String] { all.map(\.voiceKey).uniqued() }

    var body: some View {
        DetailSheet(title: title) {
            Text(subtitle).font(.caption).foregroundStyle(UXColor.muted)
            HStack {
                UXSectionTitle("Озвучка")
                Spacer()
                Text("Вариантов: \(voices.count)").font(.caption).foregroundStyle(UXColor.muted)
            }
            UXGroup {
                ForEach(Array(voices.enumerated()), id: \.element) { index, key in
                    if index > 0 { UXRule() }
                    let group = all.filter { $0.voiceKey == key }
                    let current = selected?.voiceKey == key
                    voiceRow(group, current: current)
                }
            }
            Text("Можно выбрать качество вне фильтра просмотра.")
                .font(.footnote).foregroundStyle(UXColor.muted)
        } footer: {
            if let selected {
                VStack(spacing: 4) {
                    DetailPrimaryButton(title: selected.link.opensExternally == true ? "Открыть ссылку" : "Смотреть · \(selected.qualityLabel)",
                                        symbol: selected.link.opensExternally == true ? "arrow.up.right" : "play.fill") {
                        onPlay(selected)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { secondaryActions(selected) }
                        VStack(spacing: 4) { secondaryActions(selected) }
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 8)
                .background(UXColor.background)
            }
        }
        .onAppear { if choice == nil { choice = selected } }
    }

    @ViewBuilder private func secondaryActions(_ selected: DetailVariant) -> some View {
        Button("Выбрать без запуска") { onSelect(selected) }
            .buttonStyle(.plain).frame(minHeight: 44)
        if selected.isDirect {
            Button("Скачать", systemImage: "arrow.down.to.line") { onDownload(selected) }
                .buttonStyle(.plain).frame(minHeight: 44)
        }
    }

    private func voiceRow(_ group: [DetailVariant], current: Bool) -> some View {
        let qualities = group.map(\.qualityKey).uniqued().sorted { a, b in
            let aHeight = group.first { $0.qualityKey == a }?.height ?? 0
            let bHeight = group.first { $0.qualityKey == b }?.height ?? 0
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
                        Text(qualities.compactMap { key in group.first { $0.qualityKey == key }?.qualityLabel }.joined(separator: " · "))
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
                        if let first = group.first(where: { $0.qualityKey == quality }) {
                            let selected = self.selected?.qualityKey == quality
                            Button {
                                if !selected {
                                    let options = group.filter { $0.qualityKey == quality }
                                    choice = options.first(where: { $0.source == self.selected?.source }) ?? best(options)
                                }
                            } label: {
                                Text(first.qualityLabel).font(.caption.weight(.semibold))
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 5).padding(.vertical, 5)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .foregroundStyle(selected ? .white : UXColor.text)
                                    .background(selected ? UXColor.fill : UXColor.background, in: .rect(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                let renditions = group.filter { $0.qualityKey == selected?.qualityKey }
                if renditions.count > 1, let selected {
                    Menu {
                        ForEach(Array(renditions.enumerated()), id: \.element.id) { i, variant in
                            Button {
                                choice = variant
                            } label: {
                                Text("\(i + 1) · \(variant.link.title)")
                            }
                        }
                    } label: {
                        Label(selected.link.title, systemImage: "chevron.down")
                            .font(.caption.weight(.semibold)).frame(minHeight: 44)
                    }
                    .accessibilityLabel("Версия потока")
                    .accessibilityValue(selected.link.title)
                    .padding(.horizontal, 12)
                }
                if let selected, !selected.link.nativeSubtitles.isEmpty {
                    Label("Субтитров: \(selected.link.nativeSubtitles.count)", systemImage: "captions.bubble")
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
    @State private var sortBySeeds = true

    var body: some View {
        DetailSheet(title: "Торренты") {
            HStack {
                Text("Раздач: \(variants.count)").font(.subheadline).foregroundStyle(UXColor.muted)
                Spacer(minLength: 8)
                Menu {
                    Button("По сидам") { sortBySeeds = true }
                    Button("По качеству") { sortBySeeds = false }
                } label: {
                    Label(sortBySeeds ? "По сидам" : "По качеству", systemImage: "arrow.up.arrow.down")
                        .font(.subheadline).frame(minHeight: 44)
                }
                .accessibilityLabel("Порядок раздач")
                .accessibilityValue(sortBySeeds ? "По сидам" : "По качеству")
            }
            #if !NATIVE_TORRENT
            Text("В этой сборке торрент-движок не подключён.").font(.footnote).foregroundStyle(UXColor.muted)
            #endif
            UXGroup {
                ForEach(Array(ordered.enumerated()), id: \.element.id) { index, variant in
                    if index > 0 { UXRule() }
                    let subtitle = [variant.source.label, variant.voice, formatDetails(variant.link.title)]
                        .compactMap { $0 }.joined(separator: " · ")
                    DetailSourceRow(title: variant.link.title, subtitle: subtitle, symbol: "arrow.down.to.line",
                                    badge: variant.height.map { "\($0)p" }) { play(variant) }
                    #if !NATIVE_TORRENT
                        .disabled(true)
                    #endif
                }
            }
        } footer: { EmptyView() }
    }

    private var ordered: [DetailVariant] {
        variants.enumerated().sorted { a, b in
            let l = a.element, r = b.element
            let s1 = seeds(l) ?? -1, s2 = seeds(r) ?? -1
            let h1 = l.height ?? 0, h2 = r.height ?? 0
            if sortBySeeds, s1 != s2 { return s1 > s2 }
            if h1 != h2 { return h1 > h2 }
            if s1 != s2 { return s1 > s2 }
            return a.offset < b.offset
        }.map(\.element)
    }

    private func seeds(_ variant: DetailVariant) -> Int? {
        let raw = [variant.voice, variant.link.title].compactMap { $0 }.joined(separator: "\n")
        let pattern = #"(?i)(?:\bS:|👤|сид(?:ов)?\s*:|seed(?:s|ers)?\s*:?)\s*(\d+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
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
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "magnifyingglass").accessibilityHidden(true)
                TextField("Номер или название серии", text: $query)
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
            if searching {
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

    private var searching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var pageCount: Int { (episodes.count + pageSize - 1) / pageSize }
    private var visible: [Episode] {
        searching ? episodes.filter { $0.matches(search: query) }
            : Array(episodes.dropFirst(page * pageSize).prefix(pageSize))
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
