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
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}

/// Settings -> ПРИЛОЖЕНИЕ -> Хранилище screen.
struct StorageSettingsView: View {
    @ObservedObject private var storage = StorageManager.shared
    @ObservedObject private var downloads = DownloadManager.shared

    @State private var showCustomDownloadLimit = false
    @State private var customDownloadGBText = ""
    @State private var showCustomTorrentLimit = false
    @State private var customTorrentGBText = ""
    @State private var deleteConfirmTitle: DownloadTitleGroup?

    var body: some View {
        Form {
            usageSection
            downloadLimitSection
            torrentLimitSection
            cacheActionsSection
            downloadedContentSection
        }
        .navigationTitle("Хранилище")
        .onAppear { storage.refreshUsage() }
        .alert("Указать лимит загрузок (ГБ)", isPresented: $showCustomDownloadLimit) {
            TextField("Например: 15", text: $customDownloadGBText)
                .keyboardType(.decimalPad)
            Button("Сохранить") {
                if let val = Double(customDownloadGBText.replacingOccurrences(of: ",", with: ".")), val > 0 {
                    storage.limits.downloadLimitGB = val
                }
            }
            Button("Отмена", role: .cancel) {}
        }
        .alert("Указать лимит торрент-кеша (ГБ)", isPresented: $showCustomTorrentLimit) {
            TextField("Например: 4", text: $customTorrentGBText)
                .keyboardType(.decimalPad)
            Button("Сохранить") {
                if let val = Double(customTorrentGBText.replacingOccurrences(of: ",", with: ".")), val > 0 {
                    storage.limits.torrentCacheLimitGB = val
                }
            }
            Button("Отмена", role: .cancel) {}
        }
        .alert(item: $deleteConfirmTitle) { group in
            Alert(
                title: Text("Удалить «\(group.title)»?"),
                message: Text("Все скачанные серии и файлы этого произведения будут удалены с устройства."),
                primaryButton: .destructive(Text("Удалить")) {
                    downloads.deleteTitle(mediaID: group.mediaID)
                    storage.refreshUsage()
                },
                secondaryButton: .cancel(Text("Отмена"))
            )
        }
    }

    private var usageSection: some View {
        Section {
            LabeledContent("Загруженные видео", value: StorageManager.formatBytes(storage.report.downloadsBytes))
            LabeledContent("Торрент-кеш", value: StorageManager.formatBytes(storage.report.torrentCacheBytes))
            LabeledContent("Временные файлы", value: StorageManager.formatBytes(storage.report.tempFilesBytes))
            LabeledContent("Всего занято", value: StorageManager.formatBytes(storage.report.totalAppBytes))
                .fontWeight(.semibold)
            if storage.report.deviceFreeBytes > 0 {
                LabeledContent("Свободно на устройстве", value: StorageManager.formatBytes(storage.report.deviceFreeBytes))
            }
        } header: {
            HStack {
                Text("Занятое место")
                Spacer()
                if storage.isScanning {
                    ProgressView().scaleEffect(0.75)
                }
            }
        } footer: {
            Text("Место под лимит не резервируется заранее — файлы занимают только фактический размер на диске.")
        }
    }

    private var downloadLimitSection: some View {
        Section {
            limitRow(label: "Без ограничения", isSelected: storage.limits.downloadLimitGB == nil) {
                storage.limits.downloadLimitGB = nil
            }
            ForEach(StorageLimitsSettings.downloadPresetsGB, id: \.self) { gb in
                limitRow(label: "\(Int(gb)) ГБ", isSelected: storage.limits.downloadLimitGB == gb) {
                    storage.limits.downloadLimitGB = gb
                }
            }
            let isCustom = storage.limits.downloadLimitGB.map { !StorageLimitsSettings.downloadPresetsGB.contains($0) } ?? false
            Button {
                customDownloadGBText = storage.limits.downloadLimitGB.map { String(Int($0)) } ?? ""
                showCustomDownloadLimit = true
            } label: {
                HStack {
                    Text(isCustom && storage.limits.downloadLimitGB != nil
                         ? "Своё значение (\(String(format: "%.1f", storage.limits.downloadLimitGB!)) ГБ)"
                         : "Своё значение…")
                        .foregroundStyle(.primary)
                    Spacer()
                    if isCustom { Image(systemName: "checkmark").foregroundStyle(.blue) }
                }
            }
        } header: {
            Text("Лимит постоянных загрузок")
        } footer: {
            Text("При достижении лимита приложение предупредит пользователя и не будет автоматически удалять скачанные фильмы и серии.")
        }
    }

    private var torrentLimitSection: some View {
        Section("Лимит торрент-кеша") {
            limitRow(label: "Без ограничения", isSelected: storage.limits.torrentCacheLimitGB == nil) {
                storage.limits.torrentCacheLimitGB = nil
            }
            ForEach(StorageLimitsSettings.torrentPresetsGB, id: \.self) { gb in
                limitRow(label: "\(Int(gb)) ГБ", isSelected: storage.limits.torrentCacheLimitGB == gb) {
                    storage.limits.torrentCacheLimitGB = gb
                }
            }
            let isCustom = storage.limits.torrentCacheLimitGB.map { !StorageLimitsSettings.torrentPresetsGB.contains($0) } ?? false
            Button {
                customTorrentGBText = storage.limits.torrentCacheLimitGB.map { String(Int($0)) } ?? ""
                showCustomTorrentLimit = true
            } label: {
                HStack {
                    Text(isCustom && storage.limits.torrentCacheLimitGB != nil
                         ? "Своё значение (\(String(format: "%.1f", storage.limits.torrentCacheLimitGB!)) ГБ)"
                         : "Своё значение…")
                        .foregroundStyle(.primary)
                    Spacer()
                    if isCustom { Image(systemName: "checkmark").foregroundStyle(.blue) }
                }
            }
        }
    }

    private var cacheActionsSection: some View {
        Section("Очистка кеша") {
            Button(role: .destructive) {
                storage.clearTorrentCache()
            } label: {
                Label("Очистить торрент-кеш", systemImage: "trash")
            }

            Button(role: .destructive) {
                storage.clearTemporaryFiles()
            } label: {
                Label("Очистить временные файлы", systemImage: "broom")
            }
        }
    }

    @ViewBuilder private var downloadedContentSection: some View {
        let groups = downloads.groupedByTitle()
        if !groups.isEmpty {
            Section("Загруженные произведения") {
                ForEach(groups) { group in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(group.title).font(.subheadline.weight(.semibold))
                                Text("\(group.items.count) файл(ов) · \(StorageManager.formatBytes(group.totalBytes))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                deleteConfirmTitle = group
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                        let seasons = group.seasons
                        if seasons.count > 1 || (seasons.first?.season ?? 0) > 0 {
                            ForEach(seasons) { s in
                                HStack {
                                    Text(s.label).font(.caption).foregroundStyle(.secondary)
                                    Spacer()
                                    Text(StorageManager.formatBytes(s.totalBytes)).font(.caption).foregroundStyle(.secondary)
                                    Button("Удалить сезон", role: .destructive) {
                                        if let num = s.season {
                                            downloads.deleteSeason(mediaID: group.mediaID, season: num)
                                            storage.refreshUsage()
                                        }
                                    }
                                    .font(.caption)
                                    .buttonStyle(.borderless)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    private func limitRow(label: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(label).foregroundStyle(.primary)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.blue)
                        .fontWeight(.semibold)
                }
            }
        }
    }
}
