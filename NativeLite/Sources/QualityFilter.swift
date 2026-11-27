import Foundation
import SwiftUI

enum SourceSortMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case quality, source, online
    var id: Self { self }
    var title: String {
        switch self {
        case .quality: "Качество → торренты → альтернативы"
        case .source: "Сначала приоритетные источники"
        case .online: "Сначала онлайн"
        }
    }
}

enum QualityFallback: String, Codable, CaseIterable, Identifiable, Sendable {
    case inherit, allow, strict
    var id: Self { self }
    var title: String {
        switch self {
        case .inherit: "Как в общих"
        case .allow: "Разрешить ниже"
        case .strict: "Строго"
        }
    }
}

struct SourceQualityRule: Codable, Equatable, Sendable {
    // nil inherits; 0 explicitly requests automatic ranking for this source.
    var preferredHeight: Int?
    // nil inherits; [] is a deliberately empty fixed-resolution filter.
    var selectedHeights: [Int]?
    var fallback: QualityFallback = .inherit
}

/// User-facing filtering and ranking; this does not restrict the playback engine.
struct DisplayQualitySettings: Codable, Equatable, Sendable {
    static let storageKey = "display-quality-filter-v1"
    static let availableResolutions: [Int] = [2160, 1440, 1080, 720, 480, 360, 240]
    static let standardSources = ["HDRezka", "CDN VideoHub", "AniLibria", "Kodik", "Collaps", "Filmix", "Торренты"]

    var showAll: Bool = true
    var selectedHeights: [Int] = [1080, 720]
    var includeNearestLower: Bool = true
    var preferredHeight: Int? = 1080
    var includeUnknown = true
    var hide1080pUltra = false
    var sourceOrder = Self.standardSources
    var sourceRules: [String: SourceQualityRule] = [:]
    var sourceSort: SourceSortMode = .quality

    private enum CodingKeys: String, CodingKey {
        case showAll, selectedHeights, includeNearestLower, preferredHeight, includeUnknown, hide1080pUltra
        case sourceOrder, sourceRules, sourceSort
    }

    init(showAll: Bool = true, selectedHeights: [Int] = [1080, 720], includeNearestLower: Bool = true) {
        self.showAll = showAll
        self.selectedHeights = selectedHeights
        self.includeNearestLower = includeNearestLower
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        showAll = try values.decodeIfPresent(Bool.self, forKey: .showAll) ?? true
        selectedHeights = try values.decodeIfPresent([Int].self, forKey: .selectedHeights) ?? [1080, 720]
        includeNearestLower = try values.decodeIfPresent(Bool.self, forKey: .includeNearestLower) ?? true
        if !values.contains(.includeUnknown), selectedHeights.isEmpty { showAll = true }
        includeUnknown = try values.decodeIfPresent(Bool.self, forKey: .includeUnknown) ?? true
        hide1080pUltra = try values.decodeIfPresent(Bool.self, forKey: .hide1080pUltra) ?? false
        preferredHeight = values.contains(.preferredHeight) ? try values.decodeIfPresent(Int.self, forKey: .preferredHeight) : 1080
        let order = try values.decodeIfPresent([String].self, forKey: .sourceOrder) ?? []
        var seen = Set<String>()
        sourceOrder = (order + Self.standardSources).filter { seen.insert(Self.sourceKey($0)).inserted }
        sourceRules = try values.decodeIfPresent([String: SourceQualityRule].self, forKey: .sourceRules) ?? [:]
        sourceSort = try values.decodeIfPresent(SourceSortMode.self, forKey: .sourceSort) ?? .quality
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(showAll, forKey: .showAll)
        try values.encode(selectedHeights, forKey: .selectedHeights)
        try values.encode(includeNearestLower, forKey: .includeNearestLower)
        try values.encode(preferredHeight, forKey: .preferredHeight)
        try values.encode(includeUnknown, forKey: .includeUnknown)
        try values.encode(hide1080pUltra, forKey: .hide1080pUltra)
        try values.encode(sourceOrder, forKey: .sourceOrder)
        try values.encode(sourceRules, forKey: .sourceRules)
        try values.encode(sourceSort, forKey: .sourceSort)
    }

    static func load(from defaults: UserDefaults = .standard) -> DisplayQualitySettings {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(DisplayQualitySettings.self, from: data) else {
            return DisplayQualitySettings()
        }
        return decoded
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    mutating func toggleResolution(_ height: Int) {
        showAll = false
        if let idx = selectedHeights.firstIndex(of: height) {
            selectedHeights.remove(at: idx)
        } else {
            selectedHeights.append(height)
            selectedHeights.sort(by: >)
        }
    }

    static func sourceKey(_ label: String) -> String {
        let key = label.lowercased().filter { $0.isLetter || $0.isNumber }
        if key == "anixart" || key == "anixartkodik" || key == "kodikanixart" || key == "kodikapi" { return "kodik" }
        if key.hasPrefix("hdrezka") { return "hdrezka" }
        if key == "torrent" || key == "торрентраздачи" { return "торренты" }
        return key
    }

    func rule(for label: String) -> SourceQualityRule {
        sourceRules[Self.sourceKey(label)] ?? SourceQualityRule()
    }

    mutating func updateRule(for label: String, _ update: (inout SourceQualityRule) -> Void) {
        var rule = rule(for: label)
        update(&rule)
        sourceRules[Self.sourceKey(label)] = rule == SourceQualityRule() ? nil : rule
    }

    func allowedHeights(for label: String) -> [Int]? {
        rule(for: label).selectedHeights ?? (showAll ? nil : selectedHeights)
    }

    func effectivePreferred(for label: String) -> Int? {
        guard let value = rule(for: label).preferredHeight ?? preferredHeight, value > 0 else { return nil }
        return value
    }

    func sourceRank(_ label: String) -> Int {
        let key = Self.sourceKey(label)
        return sourceOrder.firstIndex { Self.sourceKey($0) == key } ?? sourceOrder.count
    }

    func qualityRank(_ label: String?, source: String) -> Int {
        guard let height = DisplayQualityFilter.height(from: label) else { return 30_000 }
        guard let preferred = effectivePreferred(for: source) else { return max(0, 10_000 - height) }
        if height == preferred { return 0 }
        if height < preferred { return preferred - height }
        return 10_000 + height - preferred
    }

    func permitsExplicit(_ quality: String?, source: String) -> Bool {
        guard !hidesRendition(quality) else { return false }
        guard let height = DisplayQualityFilter.height(from: quality) else { return includeUnknown }
        return allowedHeights(for: source)?.contains(height) ?? true
    }

    func hidesRendition(_ quality: String?) -> Bool {
        guard hide1080pUltra, DisplayQualityFilter.height(from: quality) == 1080, let quality else { return false }
        return quality.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains("ultra")
    }

    func allowsLower(for label: String) -> Bool {
        switch rule(for: label).fallback {
        case .inherit: includeNearestLower
        case .allow: true
        case .strict: false
        }
    }
}

/// Parses quality labels across all sources, deduplicates identical streams,
/// and applies `DisplayQualitySettings` per (source, voice) group.
enum DisplayQualityFilter {
    /// Extracts numeric vertical pixel height when a stream represents a fixed resolution.
    /// Returns `nil` for adaptive master playlists (`"HLS"`, `"Auto"`, unspecified).
    static func height(from label: String?) -> Int? {
        StreamQuality.declaredHeight(of: label)
    }

    /// Removes duplicate streams (same normalized source, voice, resolution/quality, and canonical URL).
    static func deduplicate<Element>(
        _ items: [Element],
        source: (Element) -> String,
        voice: (Element) -> String?,
        quality: (Element) -> String?,
        url: (Element) -> String
    ) -> [Element] {
        var seen = Set<StreamKey>()
        return items.filter { item in
            let bucket = BucketKey(source: source(item), voice: voice(item), identity: nil)
            let key = StreamKey(bucket: bucket, rendition: renditionKey(quality(item) ?? ""),
                                url: url(item).trimmingCharacters(in: .whitespacesAndNewlines))
            return seen.insert(key).inserted
        }
    }

    /// Normalize plain resolution aliases, never named encodes (Ultra, HDR).
    static func renditionKey(_ quality: String) -> String {
        let label = quality.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return StreamQuality.plainHeight(of: label).map(String.init) ?? label
    }

    private struct BucketKey: Hashable {
        let source: String
        let voice: String

        init(source: String, voice: String?, identity: String?) {
            self.source = identity ?? source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            self.voice = (voice ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
    }

    private struct StreamKey: Hashable {
        let bucket: BucketKey
        let rendition: String
        let url: String
    }

    /// Applies user's resolution filter and optional nearest-lower-quality fallback per (source, voice) bucket.
    static func apply<Element>(
        _ items: [Element],
        settings: DisplayQualitySettings,
        source: (Element) -> String,
        voice: (Element) -> String?,
        quality: (Element) -> String?,
        url: (Element) -> String
    ) -> [Element] {
        let streams = deduplicate(items, source: source, voice: voice, quality: quality, url: url)
        return filterBySettings(streams, settings: settings, source: source, voice: voice, quality: quality)
    }

    /// Filters already-distinct options, including different download versions that share a media URL.
    static func filterBySettings<Element>(
        _ items: [Element],
        settings: DisplayQualitySettings,
        source: (Element) -> String,
        voice: (Element) -> String?,
        quality: (Element) -> String?,
        sourceIdentity: ((Element) -> String)? = nil
    ) -> [Element] {
        if settings.showAll, settings.includeUnknown, !settings.hide1080pUltra,
           settings.sourceRules.values.allSatisfy({ $0.selectedHeights == nil }) {
            return items
        }
        let buckets = Dictionary(grouping: items.indices) { index in
            let item = items[index]
            return BucketKey(source: source(item), voice: voice(item), identity: sourceIdentity?(item))
        }

        var visible = Set<Int>()
        for indices in buckets.values {
            let label = source(items[indices[0]])
            let allowed = settings.allowedHeights(for: label).map { Set($0) }
            let candidates = indices.compactMap { index -> (index: Int, height: Int?)? in
                let label = quality(items[index])
                guard !settings.hidesRendition(label) else { return nil }
                return (index, height(from: label))
            }
            let exact = candidates.filter { candidate in
                candidate.height.map { allowed?.contains($0) ?? true } ?? false
            }
            visible.formUnion(exact.map(\.index))
            if exact.isEmpty, let ceiling = allowed?.max(), settings.allowsLower(for: label),
               let lower = candidates.compactMap(\.height).filter({ $0 < ceiling }).max() {
                visible.formUnion(candidates.filter { $0.height == lower }.map(\.index))
            }
            if settings.includeUnknown {
                visible.formUnion(candidates.filter { $0.height == nil }.map(\.index))
            }
        }
        return items.indices.filter(visible.contains).map { items[$0] }
    }
}

struct QualitySettingsView: View {
    var backTitle = "Настройки"
    @AppStorage(DisplayQualitySettings.storageKey) private var data = Data()
    @State private var showingResolutions = false
    @State private var showingReset = false

    private var settings: DisplayQualitySettings { QualitySettingsBinding.decode(data) }

    var body: some View {
        UXSettingsPage("Предпочтения просмотра") {
            UXSettingsSection("Качество") {
                menuRow("Предпочтительное", subtitle: "Не скрывает альтернативы") {
                    QualityHeightPicker(selection: bind(\.preferredHeight), inherit: false)
                }
                UXRule()
                Button { showingResolutions = true } label: {
                    UXRowLabel(title: "Отображаемые разрешения", subtitle: QualityResolutionSheet.description(settings.showAll ? nil : settings.selectedHeights), chevron: true)
                }.buttonStyle(.plain)
                UXRule()
                Toggle(isOn: bind(\.includeNearestLower)) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Ближайшее меньшее")
                        Text("Если выбранного качества нет").font(.footnote).foregroundStyle(UXColor.muted)
                    }
                }.uxPreferenceControl()
                UXRule()
                Toggle("Неизвестное качество", isOn: bind(\.includeUnknown)).uxPreferenceControl()
                UXRule()
                Toggle("Скрывать 1080p Ultra", isOn: bind(\.hide1080pUltra)).uxPreferenceControl()
                UXRule()
                NavigationLink {
                    QualityExceptionsView()
                } label: {
                    UXRowLabel(title: "Исключения для источников", subtitle: "Разрешения вне общего фильтра", chevron: true)
                }.buttonStyle(.plain)
            }
            UXSettingsSection("Сортировка") {
                ForEach(SourceSortMode.allCases) { mode in
                    if mode != .quality { UXRule() }
                    Button { change { $0.sourceSort = mode } } label: {
                        HStack {
                            UXRowLabel(title: mode.title)
                            if settings.sourceSort == mode {
                                Image(systemName: "checkmark").foregroundStyle(UXColor.accent).padding(.trailing, 13)
                            }
                        }
                    }.buttonStyle(.plain)
                        .accessibilityAddTraits(settings.sourceSort == mode ? .isSelected : [])
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                Text("ПРИОРИТЕТ ИСТОЧНИКОВ").font(.caption2.weight(.semibold)).tracking(0.8)
                Text("Перетащите строку за значок слева или используйте действия «Выше» и «Ниже».")
                    .font(.footnote)
                UXGroup {
                    ForEach(Array(settings.sourceOrder.enumerated()), id: \.element) { index, source in
                        if index > 0 { UXRule() }
                        priorityRow(source, index: index)
                    }
                }
            }.foregroundStyle(UXColor.muted)
            Button("Сбросить предпочтения") { showingReset = true }
                .font(.subheadline.weight(.semibold)).foregroundStyle(UXColor.accent)
                .frame(minHeight: 44)
        }
        .uxSubnavigation("Предпочтения просмотра", back: backTitle)
        .sheet(isPresented: $showingResolutions) {
            QualityResolutionSheet(title: "Отображаемые разрешения", selection: Binding(
                get: { settings.showAll ? nil : settings.selectedHeights },
                set: { value in change {
                    $0.showAll = value == nil
                    if let value { $0.selectedHeights = value }
                } }
            ))
        }
        .confirmationDialog("Сбросить предпочтения просмотра?", isPresented: $showingReset, titleVisibility: .visible) {
            Button("Сбросить", role: .destructive) { data = QualitySettingsBinding.encode(.init()) }
        }
    }

    private func priorityRow(_ source: String, index: Int) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(UXColor.muted)
                .frame(width: 36, height: 44)
                .contentShape(Rectangle())
                .draggable(source)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(source).font(.subheadline.weight(.semibold)).foregroundStyle(UXColor.text)
                Text("\(index + 1) в порядке предпочтения").font(.caption)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAction(named: Text("Передвинуть выше")) { move(source, by: -1) }
            .accessibilityAction(named: Text("Передвинуть ниже")) { move(source, by: 1) }
            Spacer(minLength: 6)
            if source != "Торренты" {
                QualityHeightPicker(selection: Binding(
                    get: { settings.rule(for: source).preferredHeight },
                    set: { value in change { $0.updateRule(for: source) { $0.preferredHeight = value } } }
                ), inherit: true)
            }
            Menu {
                Button("Выше", systemImage: "chevron.up") { move(source, by: -1) }.disabled(index == 0)
                Button("Ниже", systemImage: "chevron.down") { move(source, by: 1) }.disabled(index == settings.sourceOrder.count - 1)
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Переместить \(source)")
        }
        .padding(.trailing, 3)
        .frame(minHeight: 55)
        .contentShape(Rectangle())
        .dropDestination(for: String.self) { values, _ in
            guard let from = values.first, from != source,
                  let oldIndex = settings.sourceOrder.firstIndex(of: from),
                  let newIndex = settings.sourceOrder.firstIndex(of: source) else { return false }
            move(from, by: newIndex - oldIndex)
            return true
        }
    }

    private func move(_ source: String, by delta: Int) {
        change { settings in
            guard let index = settings.sourceOrder.firstIndex(of: source),
                  settings.sourceOrder.indices.contains(index + delta) else { return }
            let value = settings.sourceOrder.remove(at: index)
            settings.sourceOrder.insert(value, at: index + delta)
        }
    }

    private func bind<T>(_ path: WritableKeyPath<DisplayQualitySettings, T>) -> Binding<T> {
        Binding(get: { settings[keyPath: path] }, set: { value in change { $0[keyPath: path] = value } })
    }

    private func change(_ edit: (inout DisplayQualitySettings) -> Void) {
        var value = settings
        edit(&value)
        data = QualitySettingsBinding.encode(value)
    }
}

private enum QualitySettingsBinding {
    static func decode(_ data: Data) -> DisplayQualitySettings {
        (try? JSONDecoder().decode(DisplayQualitySettings.self, from: data)) ?? .init()
    }
    static func encode(_ settings: DisplayQualitySettings) -> Data {
        (try? JSONEncoder().encode(settings)) ?? Data()
    }
}

private func menuRow<Content: View>(_ title: String, subtitle: String? = nil, @ViewBuilder control: () -> Content) -> some View {
    QualityMenuRow(title: title, subtitle: subtitle, control: control())
}

private struct QualityMenuRow<Control: View>: View {
    let title: String
    let subtitle: String?
    let control: Control
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout())
        layout {
            UXRowLabel(title: title, subtitle: subtitle)
            control.padding(.horizontal, 13)
        }
        .accessibilityElement(children: .contain)
    }
}

private struct QualityHeightPicker: View {
    @Binding var selection: Int?
    let inherit: Bool

    var body: some View {
        Picker("Предпочтительное качество", selection: $selection) {
            if inherit { Text("Общее").tag(nil as Int?) }
            Text("Авто").tag(inherit ? Optional(0) : nil)
            ForEach(DisplayQualitySettings.availableResolutions, id: \.self) { height in
                Text(verbatim: "\(height)p").tag(Optional(height))
            }
        }
        .pickerStyle(.menu).labelsHidden().font(.subheadline)
    }
}

private struct QualityExceptionsView: View {
    @AppStorage(DisplayQualitySettings.storageKey) private var data = Data()

    var body: some View {
        UXSettingsPage("Исключения для источников", subtitle: "Разрешение ниже не меняет указанный общий фильтр") {
            UXSettingsSection("Онлайн-источники") {
                ForEach(DisplayQualitySettings.standardSources.filter { $0 != "Торренты" }, id: \.self) { source in
                    if source != DisplayQualitySettings.standardSources.first { UXRule() }
                    menuRow(source) {
                        QualityFallbackPicker(selection: Binding(
                            get: { QualitySettingsBinding.decode(data).rule(for: source).fallback },
                            set: { rule in
                                var updated = QualitySettingsBinding.decode(data)
                                updated.updateRule(for: source) { $0.fallback = rule }
                                data = QualitySettingsBinding.encode(updated)
                            }
                        ))
                    }
                }
            }
        }
        .uxSubnavigation("Исключения для источников", back: "Предпочтения просмотра")
    }
}

struct SourceQualityControls: View {
    let source: String
    @AppStorage(DisplayQualitySettings.storageKey) private var data = Data()
    @State private var showingResolutions = false

    private var rule: SourceQualityRule { QualitySettingsBinding.decode(data).rule(for: source) }

    var body: some View {
        menuRow("Предпочтительное качество") {
            QualityHeightPicker(selection: bind(\.preferredHeight), inherit: true)
        }
        UXRule()
        Button { showingResolutions = true } label: {
            UXRowLabel(title: "Отображаемое качество", subtitle: rule.selectedHeights == nil ? "Общий фильтр" : QualityResolutionSheet.description(rule.selectedHeights), chevron: true)
        }.buttonStyle(.plain)
        UXRule()
        menuRow("Если нужного качества нет") {
            QualityFallbackPicker(selection: bind(\.fallback))
        }
        .sheet(isPresented: $showingResolutions) {
            QualityResolutionSheet(title: "Качество · \(source)", selection: bind(\.selectedHeights), inherits: true)
        }
    }

    private func bind<T>(_ path: WritableKeyPath<SourceQualityRule, T>) -> Binding<T> {
        Binding(get: { rule[keyPath: path] }, set: { value in
            var updated = QualitySettingsBinding.decode(data)
            updated.updateRule(for: source) { $0[keyPath: path] = value }
            data = QualitySettingsBinding.encode(updated)
        })
    }
}

private struct QualityFallbackPicker: View {
    @Binding var selection: QualityFallback
    var body: some View {
        Picker("Исключение качества", selection: $selection) {
            ForEach(QualityFallback.allCases) { rule in Text(rule.title).tag(rule) }
        }.pickerStyle(.menu).labelsHidden().font(.subheadline)
    }
}

private struct QualityResolutionSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    @Binding var selection: [Int]?
    var inherits = false

    private var visible: [Int] {
        if let selection { return selection }
        let settings = DisplayQualitySettings.load()
        return inherits && !settings.showAll ? settings.selectedHeights : DisplayQualitySettings.availableResolutions
    }

    static func description(_ values: [Int]?) -> String {
        guard let values else { return "Все качества" }
        return values.isEmpty ? "Не выбрано" : values.map { "\($0)p" }.joined(separator: " · ")
    }

    var body: some View {
        NavigationStack {
            UXSettingsPage(title) {
                UXGroup {
                    if inherits {
                        checkRow("Как в общих", checked: selection == nil) { selection = nil }
                        UXRule()
                    }
                    checkRow("Все качества", checked: inherits ? selection == DisplayQualitySettings.availableResolutions : selection == nil) {
                        selection = inherits ? DisplayQualitySettings.availableResolutions : nil
                    }
                    ForEach(DisplayQualitySettings.availableResolutions, id: \.self) { height in
                        UXRule()
                        checkRow("\(height)p", checked: visible.contains(height)) {
                            selection = visible.contains(height) ? visible.filter { $0 != height } : (visible + [height]).sorted(by: >)
                        }
                    }
                }
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }
        .tint(UXColor.accent)
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(24)
    }

    private func checkRow(_ title: String, checked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                UXRowLabel(title: title)
                if checked { Image(systemName: "checkmark").foregroundStyle(UXColor.accent).padding(.trailing, 13) }
            }
        }.buttonStyle(.plain).accessibilityAddTraits(checked ? .isSelected : [])
    }
}

private extension View {
    func uxPreferenceControl() -> some View {
        font(.subheadline.weight(.semibold))
            .tint(UXColor.fill)
            .padding(.horizontal, 13)
            .frame(minHeight: 47)
    }
}
