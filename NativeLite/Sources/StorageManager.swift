import Foundation
import SwiftUI

/// Canonical storage directories used across Downloads, Torrent Cache, and Temp cleanup.
enum StoragePaths {
    static var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }

    static var cachesDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }

    static var appSupportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? documentsDirectory
    }

    static var downloadsDirectory: URL {
        documentsDirectory.appendingPathComponent("OfflineDownloads", isDirectory: true)
    }

    static var torrentCacheRoot: URL {
        cachesDirectory.appendingPathComponent("NativeLiteTorrent", isDirectory: true)
    }
}

/// Configurable limits for offline downloads and torrent cache (no pre-allocation).
struct StorageLimitsSettings: Codable, Equatable, Sendable {
    static let storageKey = "storage-limits-v1"
    static let downloadPresetsGB: [Double] = [5, 10, 20, 30, 50]
    static let torrentPresetsGB: [Double] = [1, 2, 5, 10, 20]

    /// `nil` means unlimited.
    var downloadLimitGB: Double? = nil
    /// `nil` means unlimited.
    var torrentCacheLimitGB: Double? = nil

    var downloadLimitBytes: Int64? {
        downloadLimitGB.map { Int64(($0 * 1_073_741_824.0).rounded()) }
    }

    var torrentCacheLimitBytes: Int64? {
        torrentCacheLimitGB.map { Int64(($0 * 1_073_741_824.0).rounded()) }
    }

    static func load(from defaults: UserDefaults = .standard) -> StorageLimitsSettings {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(StorageLimitsSettings.self, from: data) else {
            return StorageLimitsSettings()
        }
        return decoded
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}

struct StorageUsageReport: Equatable, Sendable {
    var downloadsBytes: Int64 = 0
    var torrentCacheBytes: Int64 = 0
    var tempFilesBytes: Int64 = 0
    var deviceFreeBytes: Int64 = 0

    var totalAppBytes: Int64 {
        downloadsBytes + torrentCacheBytes + tempFilesBytes
    }
}

/// Computes actual disk usage, manages download/cache limits without auto-deleting
/// permanent downloads, and exposes cache cleanup helpers.
@MainActor
final class StorageManager: ObservableObject {
    static let shared = StorageManager()

    @Published private(set) var report = StorageUsageReport()
    @Published var limits: StorageLimitsSettings {
        didSet { limits.save() }
    }
    @Published private(set) var isScanning = false

    private init() {
        self.limits = StorageLimitsSettings.load()
    }

    func refreshUsage() {
        guard !isScanning else { return }
        isScanning = true
        let downloadsURL = StoragePaths.downloadsDirectory
        let cachesURL = StoragePaths.cachesDirectory
        let torrentRoot = StoragePaths.torrentCacheRoot
        let tempURL = FileManager.default.temporaryDirectory

        Task.detached(priority: .utility) {
            let dlBytes = Self.directorySize(at: downloadsURL)
            let torrentBytes = Self.torrentCacheSize(root: torrentRoot, legacyCaches: cachesURL)
            let tmpBytes = Self.directorySize(at: tempURL)
            let freeBytes = Self.deviceAvailableBytes(at: downloadsURL)

            let updated = StorageUsageReport(
                downloadsBytes: dlBytes,
                torrentCacheBytes: torrentBytes,
                tempFilesBytes: tmpBytes,
                deviceFreeBytes: freeBytes
            )
            await MainActor.run {
                self.report = updated
                self.isScanning = false
            }
        }
    }

    /// Checks whether adding `estimatedIncomingBytes` would cross user's configured
    /// download limit or available device space. Never deletes user downloads automatically.
    func checkDownloadAllowance(estimatedIncomingBytes: Int64 = 0) -> String? {
        if let limitBytes = limits.downloadLimitBytes {
            if report.downloadsBytes + estimatedIncomingBytes >= limitBytes {
                let used = Self.formatBytes(report.downloadsBytes)
                let limit = Self.formatBytes(limitBytes)
                return "Достигнут лимит постоянных загрузок (\(used) из \(limit)). Освободите место в Хранилище или увеличьте лимит."
            }
        }
        if report.deviceFreeBytes > 0 && report.deviceFreeBytes < max(350 * 1024 * 1024, estimatedIncomingBytes) {
            return "Мало свободной памяти на устройстве (\(Self.formatBytes(report.deviceFreeBytes)))."
        }
        return nil
    }

    func clearTorrentCache() {
        TorrentScratchSpace.shared.clearIdleCaches(in: StoragePaths.cachesDirectory)
        refreshUsage()
    }

    func clearTemporaryFiles() {
        URLCache.shared.removeAllCachedResponses()
        Task {
            await CatalogArtworkLoader.shared.clear()
            await CatalogHomeCache.shared.clear()
        }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
        if let items = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) {
            for item in items {
                try? fm.removeItem(at: item)
            }
        }
        refreshUsage()
    }

    nonisolated static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return 0 }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: keys),
                  vals.isRegularFile == true else { continue }
            total += Int64(vals.totalFileAllocatedSize ?? vals.fileSize ?? 0)
        }
        return total
    }

    nonisolated static func torrentCacheSize(root: URL, legacyCaches: URL) -> Int64 {
        var total = directorySize(at: root)
        let fm = FileManager.default
        if let children = try? fm.contentsOfDirectory(at: legacyCaches, includingPropertiesForKeys: [.isDirectoryKey]) {
            for entry in children where entry.lastPathComponent.hasPrefix("Torrent-") {
                total += directorySize(at: entry)
            }
        }
        return total
    }

    nonisolated static func deviceAvailableBytes(at url: URL = StoragePaths.documentsDirectory) -> Int64 {
        let probe = FileManager.default.fileExists(atPath: url.path) ? url : StoragePaths.documentsDirectory
        if let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let regular = values.volumeAvailableCapacity {
            return Int64(regular)
        }
        return 0
    }

    nonisolated static func formatBytes(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 КБ" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// Storage presentation shared by Settings and the offline library.
struct StorageSettingsView: View {
    @ObservedObject private var storage = StorageManager.shared
    @ObservedObject private var downloads = DownloadManager.shared

    let back: String
    let onOpenDownloads: (() -> Void)?

    @State private var dialog: Dialog?
    @State private var customGBText = ""
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(back: String = "Настройки", onOpenDownloads: (() -> Void)? = nil) {
        self.back = back
        self.onOpenDownloads = onOpenDownloads
    }

    var body: some View {
        UXLibraryPage {
            UXHeading("Хранилище")
                .padding(.bottom, 15)
            storageCard
                .padding(.bottom, 22)
            usageSection
                .padding(.bottom, 22)
            limitsSection
                .padding(.bottom, 22)
            cacheActionsSection
            downloadedContentSection
        }
        .uxSubnavigation("Хранилище", back: back)
        .onAppear { storage.refreshUsage() }
        .refreshable { await MainActor.run { storage.refreshUsage() } }
        .alert(dialog?.title ?? "", isPresented: Binding(
            get: { dialog != nil },
            set: { if !$0 { dialog = nil } }
        ), presenting: dialog) { presented in
            switch presented {
            case .custom(let kind):
                TextField("Значение в ГБ", text: $customGBText)
                    .keyboardType(.decimalPad)
                Button("Сохранить") {
                    if let value = customGB { setLimit(value, for: kind) }
                }
                .disabled(customGB == nil)
            case .remove(let removal):
                Button("Удалить", role: .destructive) {
                    if let season = removal.season {
                        downloads.deleteSeason(mediaID: removal.mediaID, season: season)
                    } else {
                        downloads.deleteTitle(mediaID: removal.mediaID)
                    }
                    storage.refreshUsage()
                }
            case .clearTorrent:
                Button("Очистить", role: .destructive) { storage.clearTorrentCache() }
            case .clearTemp:
                Button("Очистить", role: .destructive) { storage.clearTemporaryFiles() }
            }
            Button("Отмена", role: .cancel) {}
        } message: { presented in
            Text(presented.message)
        }
    }

    private enum LimitKind {
        case downloads, torrent

        var title: String {
            switch self {
            case .downloads: return "Постоянные загрузки"
            case .torrent: return "Торрент-кеш"
            }
        }

        var presets: [Double] {
            switch self {
            case .downloads: return StorageLimitsSettings.downloadPresetsGB
            case .torrent: return StorageLimitsSettings.torrentPresetsGB
            }
        }
    }

    private enum Dialog {
        case custom(LimitKind)
        case remove(UXDownloadRemoval)
        case clearTorrent
        case clearTemp

        var title: String {
            switch self {
            case .custom(.downloads): return "Лимит загрузок"
            case .custom(.torrent): return "Лимит торрент-кеша"
            case .remove(let removal): return removal.prompt
            case .clearTorrent: return "Очистить торрент-кеш?"
            case .clearTemp: return "Очистить временные файлы?"
            }
        }

        var message: String {
            switch self {
            case .custom: return "Укажите положительное значение в ГБ."
            case .remove(let removal): return removal.message
            case .clearTorrent: return "Будут удалены неиспользуемые файлы торрент-кеша. Офлайн-загрузки сохранятся."
            case .clearTemp: return "Будут удалены временные файлы и кеш сетевых ответов. Офлайн-загрузки сохранятся."
            }
        }
    }

    private struct UsageSegment: Identifiable {
        var id: String { title }
        let title: String
        let bytes: Int64
        let color: Color
    }

    private var segments: [UsageSegment] {
        [
            UsageSegment(title: "Загрузки", bytes: storage.report.downloadsBytes, color: UXColor.accent),
            UsageSegment(title: "Торрент-кеш", bytes: storage.report.torrentCacheBytes,
                         color: UXColor.adaptive(dark: 0x5AB49D, light: 0x287C69)),
            UsageSegment(title: "Временные", bytes: storage.report.tempFilesBytes,
                         color: UXColor.adaptive(dark: 0xD0A45C, light: 0x985C22))
        ]
    }

    private var storageCard: some View {
        UXGroup {
            VStack(alignment: .leading, spacing: 13) {
                HStack {
                    Text("Занято приложением")
                        .font(.footnote)
                        .foregroundStyle(UXColor.muted)
                    Spacer()
                    if storage.isScanning {
                        ProgressView()
                            .tint(UXColor.accent)
                            .accessibilityLabel("Проверка хранилища")
                    }
                }
                Text(StorageManager.formatBytes(storage.report.totalAppBytes))
                    .font(.largeTitle.weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(UXColor.text)
                    .accessibilityLabel("Всего занято: \(StorageManager.formatBytes(storage.report.totalAppBytes))")
                usageBar
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { legendItems }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 5) { legendItems }
                }
            }
            .padding(16)
        }
    }

    private var usageBar: some View {
        GeometryReader { geometry in
            let total = Double(storage.report.totalAppBytes)
            HStack(spacing: 0) {
                if total > 0 {
                    ForEach(segments) { segment in
                        Rectangle().fill(segment.color)
                            .frame(width: geometry.size.width * (Double(max(0, segment.bytes)) / total))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(UXColor.line)
            .clipShape(Capsule())
        }
        .frame(height: 12)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var legendItems: some View {
        ForEach(segments) { segment in
            HStack(spacing: 4) {
                Circle().fill(segment.color).frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(segment.title)
                    .font(.caption2)
                    .foregroundStyle(UXColor.muted)
            }
            .accessibilityHidden(true)
        }
    }

    private var usageSection: some View {
        UXSettingsSection("Занятое место") {
            usageRow("Скачанные видео", value: StorageManager.formatBytes(storage.report.downloadsBytes))
            UXRule()
            usageRow("Торрент-кеш", value: StorageManager.formatBytes(storage.report.torrentCacheBytes))
            UXRule()
            usageRow("Временные файлы", value: StorageManager.formatBytes(storage.report.tempFilesBytes))
            if storage.report.deviceFreeBytes > 0 {
                UXRule()
                usageRow("Свободно на устройстве", value: StorageManager.formatBytes(storage.report.deviceFreeBytes))
            }
        }
    }

    private func usageRow(_ title: String, value: String) -> some View {
        rowLayout {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(UXColor.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(value)
                .font(.footnote.monospacedDigit())
                .foregroundStyle(UXColor.muted)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 8)
        .frame(minHeight: 54)
        .accessibilityElement(children: .combine)
    }

    private var limitsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            UXSettingsSection("Лимиты") {
                limitRow(.downloads)
                UXRule()
                limitRow(.torrent)
            }
            Text("Лимиты не резервируют место заранее. Постоянные загрузки не удаляются автоматически.")
                .font(.footnote)
                .foregroundStyle(UXColor.muted)
                .padding(.horizontal, 3)
        }
    }

    private func limitRow(_ kind: LimitKind) -> some View {
        let current = limit(for: kind)
        return rowLayout {
            Text(kind.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(UXColor.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            Menu {
                limitAction(nil, kind: kind, current: current)
                ForEach(kind.presets, id: \.self) { preset in
                    limitAction(preset, kind: kind, current: current)
                }
                Button("Своё значение…", systemImage: "pencil") {
                    customGBText = current.map { String($0) } ?? ""
                    dialog = .custom(kind)
                }
            } label: {
                HStack(spacing: 7) {
                    Text(limitLabel(current))
                        .multilineTextAlignment(.leading)
                        .monospacedDigit()
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .accessibilityHidden(true)
                }
                .font(.footnote)
                .foregroundStyle(UXColor.text)
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background { RoundedRectangle(cornerRadius: 8).strokeBorder(UXColor.line) }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Лимит: \(kind.title)")
            .accessibilityValue(limitLabel(current))
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 5)
    }

    private func rowLayout<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 8))
        return layout { content() }
    }

    private var customGB: Double? {
        let text = customGBText.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard let value = Double(text), value.isFinite, value * 1_073_741_824 >= 1,
              (value * 1_073_741_824).rounded() < Double(Int64.max) else { return nil }
        return value
    }

    private func limit(for kind: LimitKind) -> Double? {
        switch kind {
        case .downloads: return storage.limits.downloadLimitGB
        case .torrent: return storage.limits.torrentCacheLimitGB
        }
    }

    private func setLimit(_ value: Double?, for kind: LimitKind) {
        switch kind {
        case .downloads: storage.limits.downloadLimitGB = value
        case .torrent: storage.limits.torrentCacheLimitGB = value
        }
    }

    private func limitLabel(_ value: Double?) -> String {
        guard let value else { return "Без ограничения" }
        return "\(value.formatted(.number.precision(.fractionLength(0...3)))) ГБ"
    }

    private func limitAction(_ value: Double?, kind: LimitKind, current: Double?) -> some View {
        Button {
            setLimit(value, for: kind)
        } label: {
            if current == value { Label(limitLabel(value), systemImage: "checkmark") }
            else { Text(limitLabel(value)) }
        }
    }

    private var cacheActionsSection: some View {
        UXSettingsSection("Управление") {
            if let onOpenDownloads {
                Button(action: onOpenDownloads) {
                    UXRowLabel(title: "Открыть загрузки", icon: "arrow.down.to.line", chevron: true)
                }
                .buttonStyle(.plain)
                UXRule()
            }
            Button(role: .destructive) {
                dialog = .clearTorrent
            } label: {
                cacheAction("Очистить торрент-кеш", symbol: "trash")
            }
            .buttonStyle(.plain)
            UXRule()
            Button(role: .destructive) {
                dialog = .clearTemp
            } label: {
                cacheAction("Очистить временные файлы", symbol: "broom")
            }
            .buttonStyle(.plain)
        }
    }

    private func cacheAction(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(UXDownloadStyle.danger)
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            .padding(.horizontal, 13)
            .contentShape(Rectangle())
    }

    @ViewBuilder private var downloadedContentSection: some View {
        let groups = downloads.groupedByTitle()
        if !groups.isEmpty {
            UXSettingsSection("Загруженные произведения") {
                ForEach(groups) { group in
                    if group.id != groups.first?.id { UXRule() }
                    HStack(spacing: 0) {
                        UXLibraryRow(group.title,
                                     subtitle: "Файлов: \(group.items.count) · \(StorageManager.formatBytes(group.totalBytes))",
                                     trailingSymbol: nil) { EmptyView() }
                        DownloadControl(symbol: "trash", title: "Удалить «\(group.title)»",
                                        color: UXDownloadStyle.danger, role: .destructive) {
                            dialog = .remove(UXDownloadRemoval(mediaID: group.mediaID, title: group.title))
                        }
                    }
                    ForEach(group.seasons.filter { $0.season != nil }) { season in
                        if let num = season.season {
                            UXRule()
                            HStack(spacing: 0) {
                                UXLibraryRow(season.label, subtitle: StorageManager.formatBytes(season.totalBytes),
                                             trailingSymbol: nil) { EmptyView() }
                                .padding(.leading, 10)
                                DownloadControl(symbol: "trash", title: "Удалить сезон \(num): \(group.title)",
                                                color: UXDownloadStyle.danger, role: .destructive) {
                                    dialog = .remove(UXDownloadRemoval(mediaID: group.mediaID, title: group.title, season: num))
                                }
                            }
                        }
                    }
                }
            }
            .padding(.top, 22)
        }
    }
}
