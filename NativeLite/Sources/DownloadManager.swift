import CryptoKit
import Foundation
import UIKit

enum DownloadStatus: String, Codable, Hashable, Sendable {
    case queued
    case downloading
    case paused
    case completed
    case failed

    var label: String {
        switch self {
        case .queued: return "В очереди"
        case .downloading: return "Загрузка"
        case .paused: return "Пауза"
        case .completed: return "Готово"
        case .failed: return "Ошибка"
        }
    }
}

struct DownloadRequest: Sendable {
    let mediaID: String
    let title: String
    let originalTitle: String?
    let posterURL: String?
    let kind: MediaKind
    let season: Int?
    let episode: Int?
    let episodeTitle: String?
    let sourceName: String
    let voice: String
    let quality: String
    let remoteURL: String
    let subtitles: [ExternalSubtitle]
}

struct DownloadItem: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let mediaID: String
    let title: String
    let originalTitle: String?
    let posterURL: String?
    let kind: MediaKind
    let season: Int?
    let episode: Int?
    let episodeTitle: String?
    let sourceName: String
    let voice: String
    let quality: String
    let remoteURL: String
    var localRelativePath: String?
    var status: DownloadStatus
    var progress: Double
    var bytesDownloaded: Int64
    var totalBytes: Int64?
    var speedBytesPerSec: Double
    var errorMessage: String?
    let createdAt: Date
    var subtitles: [ExternalSubtitle]

    var isHLS: Bool {
        guard let url = URL(string: remoteURL) else { return false }
        return url.pathExtension.lowercased() == "m3u8" || remoteURL.lowercased().contains(".m3u8")
    }

    var localPlaybackURL: URL? {
        guard status == .completed, let rel = localRelativePath else { return nil }
        let file = StoragePaths.downloadsDirectory.appendingPathComponent(rel)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    var episodeDisplayLabel: String? {
        switch (season, episode) {
        case let (s?, e?):
            return "Сезон \(s) · Серия \(e)" + (episodeTitle.map { " — \($0)" } ?? "")
        case (nil, let e?):
            return "Серия \(e)" + (episodeTitle.map { " — \($0)" } ?? "")
        default:
            return nil
        }
    }

    var metadataSummary: String {
        [sourceName, voice, quality].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    func toLibraryItem() -> LibraryItem {
        LibraryItem(
            id: mediaID,
            title: title,
            overview: "",
            poster: posterURL,
            kind: kind,
            anime: nil,
            originalTitle: originalTitle
        )
    }
}

struct DownloadSeasonGroup: Identifiable, Sendable {
    let id: String
    let season: Int?
    let label: String
    let items: [DownloadItem]
    var totalBytes: Int64 { items.reduce(0) { $0 + $1.bytesDownloaded } }
}

struct DownloadTitleGroup: Identifiable, Sendable {
    var id: String { mediaID }
    let mediaID: String
    let title: String
    let posterURL: String?
    let kind: MediaKind
    let items: [DownloadItem]

    var totalBytes: Int64 { items.reduce(0) { $0 + $1.bytesDownloaded } }

    var seasons: [DownloadSeasonGroup] {
        let grouped = Dictionary(grouping: items) { $0.season }
        return grouped.keys
            .sorted { ($0 ?? 0) < ($1 ?? 0) }
            .map { seasonNum in
                let eps = (grouped[seasonNum] ?? []).sorted {
                    ($0.episode ?? 0, $0.createdAt) < ($1.episode ?? 0, $1.createdAt)
                }
                let label = seasonNum.map { "Сезон \($0)" } ?? (kind == .movie ? "Фильм" : "Серии")
                return DownloadSeasonGroup(
                    id: "\(mediaID)-s\(seasonNum ?? 0)",
                    season: seasonNum,
                    label: label,
                    items: eps
                )
            }
    }
}

/// Helper for parsing `.m3u8` master/media playlists and rewriting local offline playlists.
enum HLSOfflinePlaylist {
    struct Variant: Equatable, Sendable {
        let bandwidth: Int
        let height: Int?
        let url: URL
    }

    struct MediaPlaylist: Sendable {
        let rawContent: String
        let segmentURLs: [URL]
        let keyURLs: [URL]
        let mapURLs: [URL]
    }

    static func parseMasterVariants(_ content: String, baseURL: URL) -> [Variant] {
        let lines = content.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        var variants: [Variant] = []
        var pendingBandwidth: Int?
        var pendingHeight: Int?

        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                pendingBandwidth = firstIntCapture(#"BANDWIDTH=(\d+)"#, in: line) ?? 0
                pendingHeight = firstIntCapture(#"RESOLUTION=\d+x(\d+)"#, in: line)
            } else if !line.isEmpty && !line.hasPrefix("#"), let bw = pendingBandwidth {
                if let resolved = URL(string: line, relativeTo: baseURL)?.absoluteURL {
                    variants.append(Variant(bandwidth: bw, height: pendingHeight, url: resolved))
                }
                pendingBandwidth = nil
                pendingHeight = nil
            }
        }
        return variants
    }

    static func pickMasterVariant(_ variants: [Variant], preferredQuality: String) -> Variant? {
        guard !variants.isEmpty else { return nil }
        if let targetHeight = DisplayQualityFilter.height(from: preferredQuality) {
            return variants.filter { $0.height == targetHeight }.max(by: { $0.bandwidth < $1.bandwidth })
        }
        return variants.max(by: { $0.bandwidth < $1.bandwidth })
    }

    static func parseMediaPlaylist(_ content: String, baseURL: URL) -> MediaPlaylist {
        let lines = content.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        var segments: [URL] = []
        var keys: [URL] = []
        var maps: [URL] = []

        for line in lines where !line.isEmpty {
            if line.hasPrefix("#EXT-X-KEY:") || line.hasPrefix("#EXT-X-MAP:") {
                if let uri = firstStringCapture(#"URI="([^"]+)""#, in: line),
                   let resolved = URL(string: uri, relativeTo: baseURL)?.absoluteURL {
                    if line.hasPrefix("#EXT-X-KEY:") {
                        if !keys.contains(resolved) { keys.append(resolved) }
                    } else {
                        if !maps.contains(resolved) { maps.append(resolved) }
                    }
                }
            } else if !line.hasPrefix("#"),
                      let resolved = URL(string: line, relativeTo: baseURL)?.absoluteURL {
                segments.append(resolved)
            }
        }
        return MediaPlaylist(rawContent: content, segmentURLs: segments, keyURLs: keys, mapURLs: maps)
    }

    static func rewriteLocalPlaylist(
        _ content: String,
        baseURL: URL,
        replacements: [URL: String]
    ) -> String {
        let lines = content.components(separatedBy: .newlines)
        let rewritten = lines.map { rawLine -> String in
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("#EXT-X-KEY:") || line.hasPrefix("#EXT-X-MAP:") {
                if let uri = firstStringCapture(#"URI="([^"]+)""#, in: line),
                   let resolved = URL(string: uri, relativeTo: baseURL)?.absoluteURL,
                   let localName = replacements[resolved] {
                    return line.replacingOccurrences(of: "URI=\"\(uri)\"", with: "URI=\"\(localName)\"")
                }
                return rawLine
            }
            if !line.isEmpty && !line.hasPrefix("#"),
               let resolved = URL(string: line, relativeTo: baseURL)?.absoluteURL,
               let localName = replacements[resolved] {
                return localName
            }
            return rawLine
        }
        return rewritten.joined(separator: "\n")
    }

    private static func firstIntCapture(_ pattern: String, in text: String) -> Int? {
        firstStringCapture(pattern, in: text).flatMap(Int.init)
    }

    private static func firstStringCapture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}

/// Manages the persistent offline download queue, background iOS direct downloads,
/// HLS `.m3u8` offline bundling, speed calculation, and exact source/voice/quality tracking.
@MainActor
final class DownloadManager: NSObject, ObservableObject {
    static let shared = DownloadManager(useBackgroundSession: true)

    @Published private(set) var items: [DownloadItem] = []
    @Published var storageWarning: String?

    private let indexFileURL: URL
    private let maxConcurrent = 2
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private var directSessionTasks: [UUID: URLSessionDownloadTask] = [:]
    private var taskIDToItemID: [Int: UUID] = [:]
    private var speedTracker: [UUID: (lastBytes: Int64, lastTime: Date)] = [:]
    private var lastPersistDate = Date.distantPast

    private lazy var directSession: URLSession = {
        let config = useBackgroundSession
            ? URLSessionConfiguration.background(withIdentifier: "com.steelsnake.ilampa.lite.offline.downloads")
            : URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = true
        config.sessionSendsLaunchEvents = true
        config.timeoutIntervalForResource = 60 * 60
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    private let hlsSession: URLSession

    private let useBackgroundSession: Bool

    init(indexFileURL: URL? = nil, useBackgroundSession: Bool = false, hlsSession: URLSession? = nil) {
        self.useBackgroundSession = useBackgroundSession
        self.hlsSession = hlsSession ?? NetworkManager.sourceSession
        let support = StoragePaths.appSupportDirectory
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        self.indexFileURL = indexFileURL ?? support.appendingPathComponent("downloads-index-v1.json")
        super.init()
        loadIndex()
        recoverInterruptedTasks()
    }

    var activeCount: Int {
        items.filter { $0.status == .downloading || $0.status == .queued }.count
    }

    var completedCount: Int {
        items.filter { $0.status == .completed }.count
    }

    func groupedByTitle() -> [DownloadTitleGroup] {
        let grouped = Dictionary(grouping: items) { $0.mediaID }
        return grouped.keys
            .compactMap { key -> DownloadTitleGroup? in
                guard let groupItems = grouped[key], let first = groupItems.first else { return nil }
                return DownloadTitleGroup(
                    mediaID: key,
                    title: first.title,
                    posterURL: groupItems.compactMap(\.posterURL).first,
                    kind: first.kind,
                    items: groupItems.sorted { ($0.season ?? 0, $0.episode ?? 0, $0.createdAt) < ($1.season ?? 0, $1.episode ?? 0, $1.createdAt) }
                )
            }
            .sorted { ($0.items.first?.createdAt ?? .distantPast) > ($1.items.first?.createdAt ?? .distantPast) }
    }

    /// Enqueues one or more download requests while preserving exact source, voice, and quality.
    @discardableResult
    func enqueue(_ requests: [DownloadRequest]) -> (added: Int, warning: String?) {
        let warning = StorageManager.shared.checkDownloadAllowance()
        storageWarning = warning

        var added = 0
        for req in requests {
            let duplicateExists = items.contains { existing in
                existing.mediaID == req.mediaID
                    && existing.season == req.season
                    && existing.episode == req.episode
                    && existing.sourceName == req.sourceName
                    && existing.voice == req.voice
                    && existing.quality == req.quality
                    && existing.status != .failed
            }
            if duplicateExists { continue }

            let newItem = DownloadItem(
                id: UUID(),
                mediaID: req.mediaID,
                title: req.title,
                originalTitle: req.originalTitle,
                posterURL: req.posterURL,
                kind: req.kind,
                season: req.season,
                episode: req.episode,
                episodeTitle: req.episodeTitle,
                sourceName: req.sourceName,
                voice: req.voice,
                quality: req.quality,
                remoteURL: req.remoteURL,
                localRelativePath: nil,
                status: .queued,
                progress: 0,
                bytesDownloaded: 0,
                totalBytes: nil,
                speedBytesPerSec: 0,
                errorMessage: nil,
                createdAt: Date(),
                subtitles: req.subtitles
            )
            items.insert(newItem, at: 0)
            added += 1
        }
        persistIndex(force: true)
        scheduleNext()
        return (added, warning)
    }

    func pause(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        if items[idx].status == .queued {
            items[idx].status = .paused
            items[idx].speedBytesPerSec = 0
            persistIndex(force: true)
            return
        }
        guard items[idx].status == .downloading else { return }
        items[idx].status = .paused
        items[idx].speedBytesPerSec = 0

        if let task = activeTasks.removeValue(forKey: id) {
            task.cancel()
        }
        if let dlTask = directSessionTasks.removeValue(forKey: id) {
            taskIDToItemID.removeValue(forKey: dlTask.taskIdentifier)
            let resumeFile = resumeDataURL(for: id)
            dlTask.cancel { data in
                if let data {
                    try? data.write(to: resumeFile, options: .atomic)
                }
            }
        }
        persistIndex(force: true)
        scheduleNext()
    }

    func resume(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        guard items[idx].status == .paused || items[idx].status == .failed else { return }
        storageWarning = StorageManager.shared.checkDownloadAllowance()
        items[idx].status = .queued
        items[idx].errorMessage = nil
        persistIndex(force: true)
        scheduleNext()
    }

    func retry(id: UUID) {
        resume(id: id)
    }

    func cancelAndDelete(id: UUID) {
        if let task = activeTasks.removeValue(forKey: id) {
            task.cancel()
        }
        if let dlTask = directSessionTasks.removeValue(forKey: id) {
            taskIDToItemID.removeValue(forKey: dlTask.taskIdentifier)
            dlTask.cancel()
        }
        if let idx = items.firstIndex(where: { $0.id == id }) {
            removeFilesOnDisk(for: items[idx])
            items.remove(at: idx)
        }
        try? FileManager.default.removeItem(at: resumeDataURL(for: id))
        persistIndex(force: true)
        StorageManager.shared.refreshUsage()
        scheduleNext()
    }

    func deleteSeason(mediaID: String, season: Int) {
        let ids = items.filter { $0.mediaID == mediaID && $0.season == season }.map(\.id)
        for id in ids { cancelAndDelete(id: id) }
    }

    func deleteTitle(mediaID: String) {
        let ids = items.filter { $0.mediaID == mediaID }.map(\.id)
        for id in ids { cancelAndDelete(id: id) }
    }

    // MARK: - Scheduling & Execution

    private func scheduleNext() {
        let running = items.filter { $0.status == .downloading }.count
        guard running < maxConcurrent else { return }
        let slots = maxConcurrent - running
        let queued = items.filter { $0.status == .queued }.suffix(slots).reversed()

        for item in queued {
            startDownload(item)
        }
    }

    private func startDownload(_ item: DownloadItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx].status = .downloading
        items[idx].errorMessage = nil
        speedTracker[item.id] = (items[idx].bytesDownloaded, Date())
        persistIndex(force: true)

        if item.isHLS {
            let task = Task { [weak self] in
                guard let self else { return }
                await self.runHLSDownload(itemID: item.id)
            }
            activeTasks[item.id] = task
        } else {
            startDirectDownload(item)
        }
    }

    private func startDirectDownload(_ item: DownloadItem) {
        guard let url = httpsURL(item.remoteURL) else {
            markFailed(id: item.id, message: "Некорректный URL загрузки.")
            return
        }
        let resumeURL = resumeDataURL(for: item.id)
        let task: URLSessionDownloadTask
        if let resumeData = try? Data(contentsOf: resumeURL), !resumeData.isEmpty {
            task = directSession.downloadTask(withResumeData: resumeData)
            try? FileManager.default.removeItem(at: resumeURL)
        } else {
            var req = URLRequest(url: url)
            for (k, v) in NetworkManager.playbackHeaders(for: url, hint: item.sourceName) {
                req.setValue(v, forHTTPHeaderField: k)
            }
            task = directSession.downloadTask(with: req)
        }
        directSessionTasks[item.id] = task
        taskIDToItemID[task.taskIdentifier] = item.id
        task.resume()
    }

    private func runHLSDownload(itemID: UUID) async {
        guard let item = items.first(where: { $0.id == itemID }),
              let masterURL = httpsURL(item.remoteURL) else {
            markFailed(id: itemID, message: "Некорректный HLS-адрес.")
            return
        }

        let bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "HLSOffline-\(itemID.uuidString)")
        defer {
            if bgTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskID)
            }
        }

        let folderRel = "\(safePathComponent(item.mediaID))/\(item.id.uuidString)"
        let folderURL = StoragePaths.downloadsDirectory.appendingPathComponent(folderRel, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)

            do {
                try await saveHLS(item: item, masterURL: masterURL, folderURL: folderURL, folderRel: folderRel)
            } catch let error as HLSHTTPFailure where error.status == 403 && error.stage != "плейлист"
                && item.sourceName.localizedCaseInsensitiveContains("AniLibria") {
                // A queued/paused transfer can outlive the CDN's playlist
                // references. Re-read the same rendition once; never edit
                // signatures or retry with a smaller resolution.
                try await saveHLS(item: item, masterURL: masterURL, folderURL: folderURL, folderRel: folderRel)
            }
        } catch is CancellationError {
            // Paused or cancelled cleanly; retain partial segments for pause/resume.
        } catch {
            guard !Task.isCancelled else { return }
            DebugDiagnosticsStore.log("Загрузки", "HLS \(item.quality) id=\(itemID.uuidString.prefix(8)) err=\(error.localizedDescription)")
            markFailed(id: itemID, message: error.localizedDescription)
        }
    }

    private struct HLSHTTPFailure: LocalizedError {
        let status: Int
        let stage: String
        let host: String
        var errorDescription: String? { "\(stage) · \(host): HTTP \(status)." }
    }

    private enum HLSQualityError: LocalizedError {
        case unavailable(String)
        var errorDescription: String? {
            switch self {
            case .unavailable(let quality): return "В плейлисте нет выбранного качества \(quality)."
            }
        }
    }

    private func saveHLS(item: DownloadItem, masterURL: URL, folderURL: URL, folderRel: String) async throws {
            let itemID = item.id
            let (masterText, resolvedMasterURL) = try await fetchTextWithFallback(url: masterURL, sourceHint: item.sourceName, stage: "плейлист")
            let variants = HLSOfflinePlaylist.parseMasterVariants(masterText, baseURL: resolvedMasterURL)
            let mediaURL: URL
            let mediaText: String
            if masterText.contains("#EXT-X-STREAM-INF:") {
                guard let chosen = HLSOfflinePlaylist.pickMasterVariant(variants, preferredQuality: item.quality) else {
                    throw HLSQualityError.unavailable(item.quality)
                }
                let fetched = try await fetchTextWithFallback(url: chosen.url, sourceHint: item.sourceName, stage: "плейлист качества")
                mediaText = fetched.0
                mediaURL = fetched.1
            } else {
                mediaURL = resolvedMasterURL
                mediaText = masterText
            }

            let parsed = HLSOfflinePlaylist.parseMediaPlaylist(mediaText, baseURL: mediaURL)
            guard !parsed.segmentURLs.isEmpty, mediaText.contains("#EXT-X-ENDLIST") else {
                throw URLError(.cannotParseResponse)
            }
            try preparePartialBundle(at: folderURL, playlist: parsed)

            var replacements: [URL: String] = [:]
            var totalDownloadedBytes: Int64 = 0

            for (i, keyURL) in parsed.keyURLs.enumerated() {
                try Task.checkCancellation()
                let name = "key_\(i).bin"
                let dest = folderURL.appendingPathComponent(name)
                totalDownloadedBytes += try await downloadSegmentIfNeeded(from: keyURL, to: dest, sourceHint: item.sourceName, stage: "ключ")
                replacements[keyURL] = name
            }

            for (i, mapURL) in parsed.mapURLs.enumerated() {
                try Task.checkCancellation()
                let name = "init_\(i).mp4"
                let dest = folderURL.appendingPathComponent(name)
                totalDownloadedBytes += try await downloadSegmentIfNeeded(from: mapURL, to: dest, sourceHint: item.sourceName, stage: "инициализация")
                replacements[mapURL] = name
            }

            let totalCount = parsed.segmentURLs.count
            for (index, segURL) in parsed.segmentURLs.enumerated() {
                try Task.checkCancellation()
                guard let current = items.first(where: { $0.id == itemID }), current.status == .downloading else {
                    return
                }
                let ext = segURL.pathExtension.isEmpty ? "ts" : segURL.pathExtension
                let segName = String(format: "seg_%05d.%@", index, ext)
                let segDest = folderURL.appendingPathComponent(segName)
                totalDownloadedBytes += try await downloadSegmentIfNeeded(from: segURL, to: segDest, sourceHint: item.sourceName, stage: "сегмент \(index + 1)")
                replacements[segURL] = segName

                let progress = Double(index + 1) / Double(totalCount)
                updateProgress(id: itemID, progress: progress, bytesDownloaded: totalDownloadedBytes, totalBytes: nil)
            }

            guard totalDownloadedBytes > 0 else {
                throw URLError(.zeroByteResource)
            }

            let localPlaylist = HLSOfflinePlaylist.rewriteLocalPlaylist(
                parsed.rawContent,
                baseURL: mediaURL,
                replacements: replacements
            )
            let localPlaylistRel = "\(folderRel)/index.m3u8"
            let localPlaylistURL = StoragePaths.downloadsDirectory.appendingPathComponent(localPlaylistRel)
            try Data(localPlaylist.utf8).write(to: localPlaylistURL, options: .atomic)

            try Task.checkCancellation()
            markCompleted(id: itemID, relativePath: localPlaylistRel, finalBytes: StorageManager.directorySize(at: folderURL))
    }

    private func preparePartialBundle(at folder: URL, playlist: HLSOfflinePlaylist.MediaPlaylist) throws {
        let identityFile = folder.appendingPathComponent(".playlist-resources-v1")
        let resources = playlist.segmentURLs + playlist.keyURLs + playlist.mapURLs
        let identity = SHA256.hash(data: Data((playlist.rawContent + "\n"
            + resources.map(\.absoluteString).joined(separator: "\n")).utf8))
        let fingerprint = Data(identity)
        if (try? Data(contentsOf: identityFile)) != fingerprint {
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            for file in files where file.lastPathComponent.range(
                of: #"^(?:seg_\d+\.[^/]+|init_\d+\.mp4|key_\d+\.bin|index\.m3u8)$"#,
                options: .regularExpression
            ) != nil {
                try FileManager.default.removeItem(at: file)
            }
            try fingerprint.write(to: identityFile, options: .atomic)
        }
    }

    private func fetchTextWithFallback(url: URL, sourceHint: String, stage: String) async throws -> (String, URL) {
        let (data, finalURL) = try await fetchHLSResource(url: url, sourceHint: sourceHint, stage: stage)
        guard let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))),
              text.components(separatedBy: .newlines).first == "#EXTM3U" else {
            throw URLError(.cannotParseResponse)
        }
        return (text, finalURL)
    }

    private func downloadSegmentIfNeeded(from url: URL, to destination: URL, sourceHint: String, stage: String) async throws -> Int64 {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path),
           let attrs = try? fm.attributesOfItem(atPath: destination.path),
           let existingSize = attrs[.size] as? Int64, existingSize > 0 {
            return existingSize
        }
        let (data, _) = try await fetchHLSResource(url: url, sourceHint: sourceHint, stage: stage)
        try Task.checkCancellation()
        try data.write(to: destination, options: .atomic)
        return Int64(data.count)
    }

    private func fetchHLSResource(url: URL, sourceHint: String, stage: String) async throws -> (Data, URL) {
        guard httpsURL(url.absoluteString) != nil else { throw URLError(.badURL) }
        var lastError: Error = URLError(.cannotLoadFromNetwork)
        for candidate in StreamProxyServer.candidateURLs(for: url) {
            try Task.checkCancellation()
            let req = NetworkManager.mediaRequest(for: candidate, sourceHint: sourceHint, timeout: 20)
            do {
                let (data, response): (Data, URLResponse)
                if hlsSession === NetworkManager.sourceSession {
                    (data, response) = try await RoutedNetworkCore.shared.routedResponse(for: req, sourceHint: sourceHint)
                } else {
                    (data, response) = try await hlsSession.data(for: req)
                }
                guard let http = response as? HTTPURLResponse, let final = http.url,
                      httpsURL(final.absoluteString) != nil else { throw URLError(.badServerResponse) }
                if !(200...299).contains(http.statusCode) {
                    throw HLSHTTPFailure(status: http.statusCode, stage: stage, host: final.host ?? "")
                }
                guard !data.isEmpty else { throw URLError(.zeroByteResource) }
                let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
                guard !contentType.contains("text/html"), !contentType.contains("application/json") else {
                    throw URLError(.cannotParseResponse)
                }
                return (data, final)
            } catch where NetworkManager.canRetryMediaTransport(error) {
                lastError = error
            }
        }
        throw lastError
    }

    // MARK: - State Updates & Persistence

    private func updateProgress(id: UUID, progress: Double, bytesDownloaded: Int64, totalBytes: Int64?) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        let clamped = min(max(progress, 0), 1)
        items[idx].progress = clamped
        items[idx].bytesDownloaded = bytesDownloaded
        if let totalBytes, totalBytes > 0 {
            items[idx].totalBytes = totalBytes
        }

        let now = Date()
        if let tracker = speedTracker[id] {
            let dt = now.timeIntervalSince(tracker.lastTime)
            if dt >= 0.4 {
                let delta = max(0, bytesDownloaded - tracker.lastBytes)
                let instant = Double(delta) / dt
                let prev = items[idx].speedBytesPerSec
                items[idx].speedBytesPerSec = prev > 0 ? (prev * 0.6 + instant * 0.4) : instant
                speedTracker[id] = (bytesDownloaded, now)
            }
        } else {
            speedTracker[id] = (bytesDownloaded, now)
        }
        persistIndex(force: false)
    }

    private func markCompleted(id: UUID, relativePath: String, finalBytes: Int64) {
        activeTasks.removeValue(forKey: id)
        speedTracker.removeValue(forKey: id)
        if let idx = items.firstIndex(where: { $0.id == id }) {
            items[idx].status = .completed
            items[idx].progress = 1.0
            items[idx].localRelativePath = relativePath
            items[idx].bytesDownloaded = finalBytes
            items[idx].totalBytes = finalBytes
            items[idx].speedBytesPerSec = 0
            items[idx].errorMessage = nil
        }
        persistIndex(force: true)
        StorageManager.shared.refreshUsage()
        scheduleNext()
    }

    private func markFailed(id: UUID, message: String) {
        activeTasks.removeValue(forKey: id)
        speedTracker.removeValue(forKey: id)
        if let idx = items.firstIndex(where: { $0.id == id }), items[idx].status != .paused {
            items[idx].status = .failed
            items[idx].speedBytesPerSec = 0
            items[idx].errorMessage = message
        }
        persistIndex(force: true)
        scheduleNext()
    }

    private func removeFilesOnDisk(for item: DownloadItem) {
        if let rel = item.localRelativePath {
            let target = StoragePaths.downloadsDirectory.appendingPathComponent(rel)
            if rel.hasSuffix("/index.m3u8") {
                try? FileManager.default.removeItem(at: target.deletingLastPathComponent())
            } else {
                try? FileManager.default.removeItem(at: target)
            }
        }
        let hlsFolder = StoragePaths.downloadsDirectory
            .appendingPathComponent(safePathComponent(item.mediaID), isDirectory: true)
            .appendingPathComponent(item.id.uuidString, isDirectory: true)
        try? FileManager.default.removeItem(at: hlsFolder)
    }

    private func resumeDataURL(for id: UUID) -> URL {
        StoragePaths.appSupportDirectory.appendingPathComponent("resume-\(id.uuidString).dat")
    }

    private func safePathComponent(_ value: String) -> String {
        value.replacingOccurrences(of: #"[^A-Za-z0-9._-]"#, with: "_", options: .regularExpression)
    }

    private func loadIndex() {
        guard let data = try? Data(contentsOf: indexFileURL),
              let decoded = try? JSONDecoder().decode([DownloadItem].self, from: data) else { return }
        items = decoded
    }

    private func recoverInterruptedTasks() {
        var changed = false
        for idx in items.indices where items[idx].status == .downloading {
            items[idx].status = .paused
            items[idx].speedBytesPerSec = 0
            changed = true
        }
        if changed { persistIndex(force: true) }
    }

    private func persistIndex(force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastPersistDate) >= 1.5 else { return }
        lastPersistDate = now
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: indexFileURL, options: .atomic)
        }
    }
}

extension DownloadManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        Task { @MainActor in
            guard let id = taskIDToItemID[downloadTask.taskIdentifier] else { return }
            let expected: Int64? = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
            let progress = expected.map { Double(totalBytesWritten) / Double($0) } ?? 0
            updateProgress(id: id, progress: progress, bytesDownloaded: totalBytesWritten, totalBytes: expected)
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        let fm = FileManager.default
        let tempCopy = StoragePaths.downloadsDirectory.appendingPathComponent("tmp-\(UUID().uuidString)")
        try? fm.createDirectory(at: StoragePaths.downloadsDirectory, withIntermediateDirectories: true)
        do {
            try fm.moveItem(at: location, to: tempCopy)
        } catch {
            Task { @MainActor in
                if let id = taskIDToItemID.removeValue(forKey: downloadTask.taskIdentifier) {
                    directSessionTasks.removeValue(forKey: id)
                    markFailed(id: id, message: error.localizedDescription)
                }
            }
            return
        }

        Task { @MainActor in
            guard let id = taskIDToItemID.removeValue(forKey: downloadTask.taskIdentifier),
                  let item = items.first(where: { $0.id == id }) else {
                try? FileManager.default.removeItem(at: tempCopy)
                return
            }
            directSessionTasks.removeValue(forKey: id)

            let remoteExt = URL(string: item.remoteURL)?.pathExtension.lowercased() ?? ""
            let ext = ["mp4", "m4v", "mov", "mkv", "webm", "avi"].contains(remoteExt) ? remoteExt : "mp4"
            let mediaDir = safePathComponent(item.mediaID)
            let relPath = "\(mediaDir)/\(id.uuidString).\(ext)"
            let finalURL = StoragePaths.downloadsDirectory.appendingPathComponent(relPath)

            do {
                try FileManager.default.createDirectory(at: finalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: finalURL.path) {
                    try FileManager.default.removeItem(at: finalURL)
                }
                try FileManager.default.moveItem(at: tempCopy, to: finalURL)
                let size = (try? finalURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? item.bytesDownloaded
                markCompleted(id: id, relativePath: relPath, finalBytes: size)
            } catch {
                try? FileManager.default.removeItem(at: tempCopy)
                markFailed(id: id, message: error.localizedDescription)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let nsErr = error as NSError
        let resumeData = nsErr.userInfo[NSURLSessionDownloadTaskResumeData] as? Data

        Task { @MainActor in
            guard let id = taskIDToItemID.removeValue(forKey: task.taskIdentifier) else { return }
            directSessionTasks.removeValue(forKey: id)
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                if let resumeData {
                    try? resumeData.write(to: resumeDataURL(for: id), options: .atomic)
                }
                return
            }
            markFailed(id: id, message: error.localizedDescription)
        }
    }
}
