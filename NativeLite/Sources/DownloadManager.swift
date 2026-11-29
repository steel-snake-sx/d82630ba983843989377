import CryptoKit
import Foundation
import Network
import UIKit

enum DownloadStatus: String, Codable, Hashable, Sendable {
    case queued
    case downloading
    case waitingForNetwork
    case paused
    case completed
    case failed

    var label: String {
        switch self {
        case .queued: return "В очереди"
        case .downloading: return "Загрузка"
        case .waitingForNetwork: return "Ожидание сети"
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
    var hdRezkaDownload: HDRezkaDownloadReference? = nil
    var resolveFromSeason: Int? = nil
    var historyEpisodeID: String? = nil
    var expectedDuration: Double? = nil
    var torrentFileIndex: Int? = nil
    var torrentFileName: String? = nil
    var torrentFileBytes: Int64? = nil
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
    var remoteURL: String
    var localRelativePath: String?
    var status: DownloadStatus
    var progress: Double
    var bytesDownloaded: Int64
    var totalBytes: Int64?
    var speedBytesPerSec: Double
    var errorMessage: String?
    let createdAt: Date
    var subtitles: [ExternalSubtitle]
    var hdRezkaDownload: HDRezkaDownloadReference?
    var resolveFromSeason: Int?
    var retryAttempt: Int?
    var retryAfter: Date?
    var refreshedURL: Bool?
    var fullTransfer: Bool?
    var usesLocalStaging: Bool?
    var historyEpisodeID: String?
    var expectedDuration: Double? = nil
    var referencePlaylist: String? = nil
    var verifiedDuration: Double? = nil
    var savedSubtitleTracks: [OfflineSubtitles.Track]? = nil
    var torrentFileIndex: Int? = nil
    var torrentFileName: String? = nil
    var torrentFileBytes: Int64? = nil

    var isHLS: Bool {
        guard !isTorrent, let url = URL(string: remoteURL) else { return false }
        return url.pathExtension.lowercased() == "m3u8" || remoteURL.lowercased().contains(".m3u8")
    }

    var isTorrent: Bool {
        if torrentFileIndex != nil || torrentFileName != nil { return true }
        if case .torrent? = try? PlaybackLocation(remoteURL) { return true }
        return false
    }

    var localPlaybackURL: URL? {
        guard status == .completed, let rel = localRelativePath else { return nil }
        let file = StoragePaths.downloadsDirectory.appendingPathComponent(rel)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        if verifiedDuration != nil, file.pathExtension.lowercased() != "m3u8",
           (try? OfflineByteCheckpoint.byteCount(at: file)) != bytesDownloaded { return nil }
        return file
    }

    var localPlaybackSubtitles: [ExternalSubtitle] {
        OfflineSubtitles.playbackTracks(for: self, in: StoragePaths.downloadsDirectory)
    }

    var storageMediaDirectoryName: String {
        mediaID.replacingOccurrences(of: #"[^A-Za-z0-9._-]"#, with: "_", options: .regularExpression)
    }

    var displaySeason: Int? {
        TitleMatching.legacyDisplayedSeason(for: toLibraryItem(), episodeID: historyEpisodeID, stored: season)
    }

    var episodeDisplayLabel: String? {
        switch (displaySeason, episode) {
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
        let grouped = Dictionary(grouping: items) { $0.displaySeason }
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
        let requiresSeparateAudio: Bool
        let name: String?
        let audioGroupID: String?

        init(bandwidth: Int, height: Int?, url: URL, requiresSeparateAudio: Bool, name: String?, audioGroupID: String? = nil) {
            self.bandwidth = bandwidth
            self.height = height
            self.url = url
            self.requiresSeparateAudio = requiresSeparateAudio
            self.name = name
            self.audioGroupID = audioGroupID
        }
    }

    struct AudioTrack: Equatable, Sendable {
        let groupID: String
        let name: String?
        let language: String?
        let isDefault: Bool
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
        var pendingAudio: String?
        var pendingName: String?
        let externalAudio = Set(parseMasterAudioTracks(content, baseURL: baseURL).map(\.groupID))

        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                pendingBandwidth = firstIntCapture(#"BANDWIDTH=(\d+)"#, in: line) ?? 0
                pendingHeight = firstIntCapture(#"RESOLUTION=\d+x(\d+)"#, in: line)
                pendingAudio = firstStringCapture(#"(?:[:,])AUDIO="([^"]+)""#, in: line)
                pendingName = firstStringCapture(#"(?:[:,])NAME="([^"]+)""#, in: line)
            } else if !line.isEmpty && !line.hasPrefix("#"), let bw = pendingBandwidth {
                if let resolved = URL(string: line, relativeTo: baseURL)?.absoluteURL {
                    variants.append(Variant(bandwidth: bw, height: pendingHeight, url: resolved,
                                            requiresSeparateAudio: pendingAudio.map(externalAudio.contains) ?? false,
                                            name: pendingName, audioGroupID: pendingAudio))
                }
                pendingBandwidth = nil
                pendingHeight = nil
                pendingAudio = nil
                pendingName = nil
            }
        }
        return variants
    }

    static func parseMasterAudioTracks(_ content: String, baseURL: URL) -> [AudioTrack] {
        let lines = content.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        return lines.compactMap { line -> AudioTrack? in
            guard line.hasPrefix("#EXT-X-MEDIA:"), line.contains("TYPE=AUDIO"),
                  let groupID = firstStringCapture(#"GROUP-ID="([^"]+)""#, in: line),
                  let uri = firstStringCapture(#"URI="([^"]+)""#, in: line),
                  let resolved = URL(string: uri, relativeTo: baseURL)?.absoluteURL else { return nil }
            let name = firstStringCapture(#"NAME="([^"]+)""#, in: line)
            let language = firstStringCapture(#"LANGUAGE="([^"]+)""#, in: line)
            let isDefault = line.range(of: #"(?:[:,])DEFAULT=YES\b"#, options: .regularExpression) != nil
            return AudioTrack(groupID: groupID, name: name, language: language, isDefault: isDefault, url: resolved)
        }
    }

    static func pickAudioTrack(for variant: Variant, tracks: [AudioTrack], preferredVoice: String) -> AudioTrack? {
        let matching = variant.audioGroupID.map { id in tracks.filter { $0.groupID == id } } ?? tracks
        guard !matching.isEmpty else { return nil }
        let generic = Set(["", "hls", "авто", "озвучка", "оригинал", "veoveo", "collaps"])
        let cleanVoice = preferredVoice.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !generic.contains(cleanVoice),
           let voiceMatch = matching.first(where: { ($0.name ?? "").localizedCaseInsensitiveContains(cleanVoice) }) {
            return voiceMatch
        }
        if let def = matching.first(where: \.isDefault) { return def }
        if let ru = matching.first(where: {
            let lang = ($0.language ?? "").lowercased()
            return lang == "ru" || lang == "rus" || lang.hasPrefix("ru-")
                || ($0.name?.unicodeScalars.contains { (0x0400...0x052F).contains($0.value) } == true)
        }) {
            return ru
        }
        return matching.first
    }

    static func pickMasterVariant(_ variants: [Variant], preferredQuality: String) -> Variant? {
        guard !variants.isEmpty else { return nil }
        if let targetHeight = DisplayQualityFilter.height(from: preferredQuality) {
            let key = DisplayQualityFilter.renditionKey(preferredQuality)
            return variants.filter { variant in
                variant.height == targetHeight && (key == String(targetHeight) || variant.name.map {
                    DisplayQualityFilter.renditionKey($0) == key
                } == true)
            }.max(by: { $0.bandwidth < $1.bandwidth })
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
    private var validationTasks: [UUID: Task<Void, Never>] = [:]
    private var directSessionTasks: [UUID: URLSessionDownloadTask] = [:]
    private var taskIDToItemID: [Int: UUID] = [:]
    private var speedTracker: [UUID: (lastBytes: Int64, lastTime: Date)] = [:]
    private var lastPersistDate = Date.distantPast
    private let pathMonitor = NWPathMonitor()
    private var networkAvailable = true
    private var recovering = false
    private var retryWakeup: Task<Void, Never>?
    private var pausing = Set<UUID>()
    private var activeObserver: NSObjectProtocol?
    private var backgroundCompletion: (() -> Void)?
    private var deliveredBackgroundEvents = false
    private var finishedDuringRecovery = Set<Int>()
    private var resumedTaskIDs = Set<Int>()
    private var backgroundDaemonUnavailable = false
    private var proxyStagingSessions: [UInt16: URLSession] = [:]
    static let backgroundIdentifier = "com.steelsnake.ilampa.lite.offline.downloads"

    private lazy var directSession: URLSession = {
        let config = useBackgroundSession
            ? URLSessionConfiguration.background(withIdentifier: Self.backgroundIdentifier)
            : URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = true
        config.sessionSendsLaunchEvents = true
        config.allowsCellularAccess = true
        config.isDiscretionary = false
        config.timeoutIntervalForResource = 6 * 60 * 60
        if !useBackgroundSession, let directProtocols { config.protocolClasses = directProtocols }
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    private lazy var stagingSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.allowsCellularAccess = true
        config.timeoutIntervalForResource = 6 * 60 * 60
        return URLSession(configuration: config)
    }()

    private func stagingSession(for url: URL, sourceHint: String?) -> URLSession {
        guard let httpPort = RoutedNetworkCore.shared.stagingProxyPort(for: url, sourceHint: sourceHint) else {
            return stagingSession
        }
        if let existing = proxyStagingSessions[httpPort] { return existing }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.allowsCellularAccess = true
        config.timeoutIntervalForResource = 6 * 60 * 60
        config.connectionProxyDictionary = [
            "HTTPEnable": 1,
            "HTTPProxy": "127.0.0.1",
            "HTTPPort": Int(httpPort),
            "HTTPSEnable": 1,
            "HTTPSProxy": "127.0.0.1",
            "HTTPSPort": Int(httpPort),
            "ProxyAutoConfigEnable": 0
        ]
        let session = URLSession(configuration: config)
        proxyStagingSessions[httpPort] = session
        return session
    }

    struct TorrentTransferProgress: Sendable {
        let bytesDownloaded: Int64
        let totalBytes: Int64?
        let speedBytesPerSec: Double
    }

    typealias TorrentTransfer = @Sendable (
        _ item: DownloadItem,
        _ scratchDirectory: URL,
        _ destinationFile: URL,
        _ onProgress: @MainActor @Sendable (TorrentTransferProgress) -> Void
    ) async throws -> (bytes: Int64, fileExtension: String)

    private let hlsSession: URLSession

    private let useBackgroundSession: Bool
    private let permitLoopback: Bool
    private let directProtocols: [AnyClass]?
    private let verifyMedia: @MainActor (URL, Double?) async throws -> Double
    private let torrentTransfer: TorrentTransfer

    init(indexFileURL: URL? = nil, useBackgroundSession: Bool = false, hlsSession: URLSession? = nil,
         permitLoopback: Bool = false, directProtocols: [AnyClass]? = nil,
         verifyMedia: (@MainActor (URL, Double?) async throws -> Double)? = nil,
         torrentTransfer: TorrentTransfer? = nil) {
        self.useBackgroundSession = useBackgroundSession
        self.hlsSession = hlsSession ?? NetworkManager.sourceSession
        self.permitLoopback = permitLoopback && !useBackgroundSession
        self.directProtocols = directProtocols
        self.verifyMedia = verifyMedia ?? { try await OfflineMediaIntegrity.validate($0, expected: $1) }
        self.torrentTransfer = torrentTransfer ?? { item, scratch, dest, onProgress in
            try await Self.defaultTorrentTransfer(item: item, scratchDirectory: scratch, destinationFile: dest,
                                                  session: hlsSession ?? NetworkManager.sourceSession, onProgress: onProgress)
        }
        let support = StoragePaths.appSupportDirectory
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        self.indexFileURL = indexFileURL ?? support.appendingPathComponent("downloads-index-v1.json")
        super.init()
        loadIndex()
        recoverInterruptedTasks()
        if useBackgroundSession {
            pathMonitor.pathUpdateHandler = { [weak self] path in
                let available = path.status == .satisfied
                Task { @MainActor in
                    self?.updateNetwork(available)
                }
            }
            pathMonitor.start(queue: DispatchQueue(label: "ilampa.offline.path"))
            activeObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleNext() }
            }
        }
    }

    private func mediaURL(_ raw: String) -> URL? {
        #if DEBUG
        if permitLoopback, let url = URL(string: raw), url.scheme == "http", url.host == "127.0.0.1" { return url }
        #endif
        return httpsURL(raw)
    }

    var activeCount: Int {
        items.filter { [.downloading, .queued, .waitingForNetwork].contains($0.status) }.count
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
                    && existing.displaySeason == req.season
                    && existing.episode == req.episode
                    && existing.sourceName == req.sourceName
                    && existing.voice == req.voice
                    && existing.quality == req.quality
                    && existing.torrentFileIndex == req.torrentFileIndex
                    && existing.torrentFileName == req.torrentFileName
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
                remoteURL: req.resolveFromSeason == nil ? (req.hdRezkaDownload?.mp4.first ?? req.remoteURL) : "",
                localRelativePath: nil,
                status: .queued,
                progress: 0,
                bytesDownloaded: 0,
                totalBytes: req.torrentFileBytes,
                speedBytesPerSec: 0,
                errorMessage: nil,
                createdAt: Date(),
                subtitles: req.subtitles,
                hdRezkaDownload: req.hdRezkaDownload,
                resolveFromSeason: req.resolveFromSeason,
                historyEpisodeID: req.historyEpisodeID,
                expectedDuration: req.expectedDuration,
                referencePlaylist: req.resolveFromSeason == nil && req.hdRezkaDownload?.mp4.isEmpty == false
                    ? req.remoteURL : nil,
                torrentFileIndex: req.torrentFileIndex,
                torrentFileName: req.torrentFileName,
                torrentFileBytes: req.torrentFileBytes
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
        if [.queued, .waitingForNetwork].contains(items[idx].status), directSessionTasks[id] == nil {
            items[idx].status = .paused
            items[idx].speedBytesPerSec = 0
            persistIndex(force: true)
            return
        }
        guard [.downloading, .waitingForNetwork].contains(items[idx].status) else { return }
        items[idx].status = .paused
        items[idx].speedBytesPerSec = 0

        if let task = activeTasks[id] {
            task.cancel()
        }
        validationTasks[id]?.cancel()
        if let dlTask = directSessionTasks.removeValue(forKey: id) {
            taskIDToItemID.removeValue(forKey: dlTask.taskIdentifier)
            resumedTaskIDs.remove(dlTask.taskIdentifier)
            let canStoreResume = items[idx].fullTransfer == true || (dlTask.response as? HTTPURLResponse)?.statusCode == 200
            if canStoreResume { items[idx].fullTransfer = true }
            pausing.insert(id)
            dlTask.cancel { [weak self] data in
                Task { @MainActor in
                    guard let self, self.pausing.remove(id) != nil else { return }
                    if let data, self.items.contains(where: { $0.id == id && $0.fullTransfer == true }) {
                        try? data.write(to: self.resumeDataURL(for: id), options: .atomic)
                    }
                    self.scheduleNext()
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
        items[idx].retryAttempt = nil
        items[idx].retryAfter = nil
        items[idx].refreshedURL = nil
        persistIndex(force: true)
        scheduleNext()
    }

    func retry(id: UUID) {
        resume(id: id)
    }

    func verifyLegacyPlayback(_ item: DownloadItem, at url: URL, expected: Double?) async throws {
        let expected = expected ?? expectedOfflineDuration(for: item)
        if let verified = item.verifiedDuration,
           OfflineMediaIntegrity.durationMatches(verified, expected: expected) {
            if url.pathExtension.lowercased() == "m3u8" {
                _ = try await Task.detached(priority: .utility) {
                    try OfflineMediaIntegrity.hlsDuration(String(contentsOf: url, encoding: .utf8), baseURL: url)
                }.value
            }
            return
        }
        let duration = try await verifyMedia(url, expected)
        try Task.checkCancellation()
        guard let index = items.firstIndex(where: { $0.id == item.id && $0.localPlaybackURL == url }) else {
            throw CancellationError()
        }
        items[index].verifiedDuration = duration
        persistIndex(force: true)
    }

    func cancelAndDelete(id: UUID) {
        pausing.remove(id)
        if let task = activeTasks[id] {
            task.cancel()
        }
        validationTasks[id]?.cancel()
        if let dlTask = directSessionTasks.removeValue(forKey: id) {
            taskIDToItemID.removeValue(forKey: dlTask.taskIdentifier)
            resumedTaskIDs.remove(dlTask.taskIdentifier)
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
        let ids = items.filter { $0.mediaID == mediaID && $0.displaySeason == season }.map(\.id)
        for id in ids { cancelAndDelete(id: id) }
    }

    func deleteTitle(mediaID: String) {
        let ids = items.filter { $0.mediaID == mediaID }.map(\.id)
        for id in ids { cancelAndDelete(id: id) }
    }

    // MARK: - Scheduling & Execution

    private func scheduleNext() {
        guard !recovering else { return }
        retryWakeup?.cancel()
        retryWakeup = nil
        let running = activeTasks.count + validationTasks.count + directSessionTasks.count + pausing.count
        let slots = maxConcurrent - running
        var changed = false
        if !networkAvailable {
            for idx in items.indices where items[idx].status == .queued {
                items[idx].status = .waitingForNetwork
                changed = true
            }
            if changed { persistIndex(force: true) }
            return
        }
        guard slots > 0 else { return }
        let now = Date()
        let eligible = items.reversed().filter {
            [.queued, .waitingForNetwork].contains($0.status) && activeTasks[$0.id] == nil && validationTasks[$0.id] == nil
                && directSessionTasks[$0.id] == nil && !pausing.contains($0.id)
                && (!useBackgroundSession || (!$0.isHLS && !$0.isTorrent && $0.resolveFromSeason == nil && $0.usesLocalStaging != true)
                    || UIApplication.shared.applicationState != .background)
        }
        for item in eligible.filter({ ($0.retryAfter ?? .distantPast) <= now }).prefix(slots) {
            startDownload(item)
        }
        if activeTasks.count + validationTasks.count + directSessionTasks.count + pausing.count < maxConcurrent,
           let retryAt = eligible.compactMap(\.retryAfter).filter({ $0 > now }).min() {
            let delay = min(3600, max(0.05, retryAt.timeIntervalSinceNow))
            retryWakeup = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                self?.scheduleNext()
            }
        }
    }

    private func startDownload(_ item: DownloadItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }),
              [.queued, .waitingForNetwork].contains(items[idx].status),
              activeTasks.count + validationTasks.count + directSessionTasks.count + pausing.count < maxConcurrent else { return }
        items[idx].status = .downloading
        items[idx].errorMessage = nil
        items[idx].retryAfter = nil
        speedTracker[item.id] = (items[idx].bytesDownloaded, Date())
        persistIndex(force: true)

        if let currentSeason = item.resolveFromSeason {
            activeTasks[item.id] = Task { [weak self] in
                guard let self else { return }
                defer {
                    activeTasks.removeValue(forKey: item.id)
                    scheduleNext()
                }
                do {
                    guard let reference = item.hdRezkaDownload, let season = item.season, let episode = item.episode else {
                        throw OfflineDownloadFailure.qualityUnavailable(item.quality)
                    }
                    let result = try await rezkaSource(reference).refreshDownload(
                        reference, quality: item.quality, episode: (season, episode, currentSeason)
                    )
                    guard let idx = items.firstIndex(where: { $0.id == item.id && $0.status == .downloading }), !Task.isCancelled else { return }
                    items[idx].remoteURL = result.reference.mp4.first ?? result.url
                    items[idx].referencePlaylist = result.reference.mp4.isEmpty ? nil : result.url
                    items[idx].hdRezkaDownload = result.reference
                    items[idx].subtitles = result.subtitles
                    items[idx].resolveFromSeason = nil
                    items[idx].status = .queued
                    items[idx].retryAttempt = nil
                    persistIndex(force: true)
                } catch {
                    await handleFailure(id: item.id, error: error)
                }
            }
        } else if item.isTorrent {
            let task = Task { [weak self] in
                guard let self else { return }
                await self.runTorrentDownload(itemID: item.id)
                self.activeTasks.removeValue(forKey: item.id)
                self.scheduleNext()
            }
            activeTasks[item.id] = task
        } else if item.isHLS {
            let task = Task { [weak self] in
                guard let self else { return }
                await self.runHLSDownload(itemID: item.id)
                self.activeTasks.removeValue(forKey: item.id)
                self.scheduleNext()
            }
            activeTasks[item.id] = task
        } else {
            startDirectDownload(item)
        }
    }

    private func startDirectDownload(_ item: DownloadItem) {
        guard let url = mediaURL(item.remoteURL) else {
            markFailed(id: item.id, message: "Некорректный URL загрузки.")
            return
        }
        let task: URLSessionDownloadTask
        do {
            let (final, relative) = finalDirectURL(item)
            if FileManager.default.fileExists(atPath: final.path) {
                let size = try OfflineByteCheckpoint.byteCount(at: final)
                guard size > 0 else { throw OfflineDownloadFailure.invalidResponse("Файл") }
                validateFinalDirect(item, url: final, relative: relative, size: size)
                return
            }
            let checkpoint = try loadCheckpoint(item)
            let resumeURL = resumeDataURL(for: item.id)
            if let checkpoint, checkpoint.committed == checkpoint.total {
                try finalizeDirect(item, from: partialDirectURL(item), size: checkpoint.total)
                return
            }
            if item.usesLocalStaging == true || (useBackgroundSession && backgroundDaemonUnavailable) {
                if item.usesLocalStaging != true,
                   let idx = items.firstIndex(where: { $0.id == item.id }) {
                    items[idx].usesLocalStaging = true
                    persistIndex(force: true)
                }
                let updatedItem = items.first(where: { $0.id == item.id }) ?? item
                let request = directRequest(url, item: updatedItem, checkpoint: checkpoint)
                let session = stagingSession(for: url, sourceHint: updatedItem.sourceName)
                activeTasks[item.id] = Task { [weak self] in
                    guard let self else { return }
                    await self.runStagedDownload(updatedItem, request: request, session: session)
                    self.activeTasks.removeValue(forKey: item.id)
                    self.scheduleNext()
                }
                return
            }
            if item.fullTransfer == true, let resumeData = try? Data(contentsOf: resumeURL), !resumeData.isEmpty {
                task = directSession.downloadTask(withResumeData: resumeData)
                resumedTaskIDs.insert(task.taskIdentifier)
                try? FileManager.default.removeItem(at: resumeURL)
            } else {
                task = directSession.downloadTask(with: directRequest(url, item: item, checkpoint: checkpoint))
            }
        } catch {
            markFailed(id: item.id, message: OfflineDownloadFailure.storageMessage(error) ?? error.localizedDescription)
            return
        }
        task.taskDescription = item.id.uuidString
        directSessionTasks[item.id] = task
        taskIDToItemID[task.taskIdentifier] = item.id
        task.resume()
    }

    private func directRequest(_ url: URL, item: DownloadItem, checkpoint: OfflineByteCheckpoint?) -> URLRequest {
        var request = transferRequest(url, item: item, timeout: 45)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if item.fullTransfer != true {
            let start = checkpoint?.committed ?? 0
            let count = min(OfflineByteCheckpoint.chunkSize, (checkpoint?.total ?? Int64.max) - start)
            request.setValue("bytes=\(start)-\(start + count - 1)", forHTTPHeaderField: "Range")
            request.setValue(checkpoint?.validator, forHTTPHeaderField: "If-Range")
        }
        return request
    }

    private func runStagedDownload(_ item: DownloadItem, request: URLRequest, session: URLSession? = nil) async {
        let id = item.id
        let background = beginLocalDownload(id: id)
        let directory = workDirectory(item)
        let incoming = directory.appendingPathComponent("direct-incoming.part")
        let transferSession = session ?? stagingSession
        defer {
            try? FileManager.default.removeItem(at: incoming)
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        }
        do {
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let response = try await OfflineStagedTransfer.write(request, session: transferSession, to: incoming) { [weak self] count, total in
                await self?.stagedProgress(id: id, count: count, total: total)
            }
            try Task.checkCancellation()
            try finishDirect(item, response: response, file: incoming)
        } catch {
            guard !Task.isCancelled else { return }
            await handleFailure(id: id, error: error)
        }
    }

    private func stagedProgress(id: UUID, count: Int64, total: Int64?) {
        guard items.contains(where: { $0.id == id && $0.status == .downloading }) else { return }
        let progress = total.map { Double(count) / Double($0) } ?? 0
        updateProgress(id: id, progress: min(0.999, progress), bytesDownloaded: count, totalBytes: total)
    }

    private func beginLocalDownload(id: UUID) -> UIBackgroundTaskIdentifier {
        UIApplication.shared.beginBackgroundTask(withName: "Offline-\(id.uuidString)") { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let idx = self.items.firstIndex(where: { $0.id == id && $0.status == .downloading }) else { return }
                self.items[idx].status = .queued
                self.items[idx].speedBytesPerSec = 0
                self.persistIndex(force: true)
                self.activeTasks[id]?.cancel()
            }
        }
    }

    private func runTorrentDownload(itemID: UUID) async {
        guard let item = items.first(where: { $0.id == itemID }), item.isTorrent else {
            markFailed(id: itemID, message: "Некорректная торрент-раздача.")
            return
        }
        let bgTaskID = beginLocalDownload(id: itemID)
        defer {
            if bgTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskID)
            }
        }

        let directory = workDirectory(item)
        let scratch = directory.appendingPathComponent("torrent-scratch", isDirectory: true)
        let incoming = directory.appendingPathComponent("torrent-incoming.part")
        do {
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let result = try await torrentTransfer(item, scratch, incoming) { [weak self] progress in
                guard let self, let idx = self.items.firstIndex(where: { $0.id == itemID && $0.status == .downloading }) else { return }
                let total = progress.totalBytes ?? self.items[idx].totalBytes
                let ratio = total.map { $0 > 0 ? Double(progress.bytesDownloaded) / Double($0) : 0 } ?? 0
                self.updateProgress(id: itemID, progress: min(0.999, ratio), bytesDownloaded: progress.bytesDownloaded, totalBytes: total)
                if progress.speedBytesPerSec > 0, let refreshedIdx = self.items.firstIndex(where: { $0.id == itemID }) {
                    self.items[refreshedIdx].speedBytesPerSec = progress.speedBytesPerSec
                }
            }
            try Task.checkCancellation()
            guard let idx = items.firstIndex(where: { $0.id == itemID && $0.status == .downloading }) else { return }
            if items[idx].torrentFileName == nil || ((items[idx].torrentFileName as NSString?)?.pathExtension.lowercased() != result.fileExtension.lowercased()) {
                let stem = ((items[idx].torrentFileName ?? "video") as NSString).deletingPathExtension
                items[idx].torrentFileName = "\(stem.isEmpty ? "video" : stem).\(result.fileExtension)"
                persistIndex(force: true)
            }
            let updatedItem = items[idx]
            try finalizeDirect(updatedItem, from: incoming, size: result.bytes)
        } catch {
            guard !Task.isCancelled else { return }
            try? FileManager.default.removeItem(at: incoming)
            await handleFailure(id: itemID, error: error)
        }
    }

    private static func defaultTorrentTransfer(
        item: DownloadItem,
        scratchDirectory: URL,
        destinationFile: URL,
        session: URLSession,
        onProgress: @MainActor @Sendable (TorrentTransferProgress) -> Void
    ) async throws -> (bytes: Int64, fileExtension: String) {
        #if NATIVE_TORRENT
        let torrentURL: URL
        if case .torrent(let url)? = try? PlaybackLocation(item.remoteURL) {
            torrentURL = url
        } else {
            throw OfflineDownloadFailure.invalidResponse("Торрент")
        }
        let configuredWait = UserDefaults.standard.integer(forKey: TorrentPeerWait.key)
        let peerWait = TorrentPeerWait.customRange.contains(configuredWait) ? configuredWait : TorrentPeerWait.defaultSeconds
        let trace = PlaybackStartupTrace()
        let loader = try await TorrentResourceLoader.open(torrentURL, session: session, trace: trace, scratchDirectory: scratchDirectory)
        defer { loader.close() }
        let rawFiles = try await loader.files(peerWaitSeconds: peerWait) { status in
            onProgress(TorrentTransferProgress(
                bytesDownloaded: 0,
                totalBytes: item.torrentFileBytes ?? item.totalBytes,
                speedBytesPerSec: 0
            ))
            _ = status
        }
        try Task.checkCancellation()
        let choices = rawFiles.map(\.choice)
        let matchedChoice: TorrentFileChoice?
        if let targetIndex = item.torrentFileIndex {
            matchedChoice = choices.first { Int($0.id) == targetIndex }
        } else if let targetName = item.torrentFileName {
            matchedChoice = choices.first { $0.path == targetName || $0.name == targetName }
                ?? TorrentEpisodeMatcher.preferredMovieFile(in: choices, preferredIndex: nil)
        } else {
            matchedChoice = TorrentEpisodeMatcher.preferredMovieFile(in: choices, preferredIndex: nil)
        }
        guard let target = matchedChoice, let file = rawFiles.first(where: { $0.id == target.id }) else {
            throw TorrentResourceLoader.Failure.unsupported
        }
        let selected = try await loader.selectFile(file)
        try await loader.downloadSelectedFile(peerWaitSeconds: max(90, peerWait), to: destinationFile) { prog in
            onProgress(TorrentTransferProgress(
                bytesDownloaded: prog.doneBytes,
                totalBytes: prog.totalBytes > 0 ? prog.totalBytes : selected.file.bytes,
                speedBytesPerSec: Double(max(0, prog.downloadRate))
            ))
        }
        return (selected.file.bytes, selected.ext)
        #else
        throw MediaLocationError.torrentNeedsEngine
        #endif
    }

    private func runHLSDownload(itemID: UUID) async {
        guard let item = items.first(where: { $0.id == itemID }),
              let masterURL = mediaURL(item.remoteURL) else {
            markFailed(id: itemID, message: "Некорректный HLS-адрес.")
            return
        }

        let bgTaskID = beginLocalDownload(id: itemID)
        defer {
            if bgTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskID)
            }
        }

        let folderRel = "\(item.storageMediaDirectoryName)/\(item.id.uuidString)"
        let folderURL = StoragePaths.downloadsDirectory.appendingPathComponent(folderRel, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)

            do {
                try await saveHLS(item: item, masterURL: masterURL, folderURL: folderURL, folderRel: folderRel)
            } catch let error as OfflineDownloadFailure where error.allowsRereadingPlaylist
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
            await handleFailure(id: itemID, error: error)
        }
    }

    private func saveHLS(item: DownloadItem, masterURL: URL, folderURL: URL, folderRel: String) async throws {
            let itemID = item.id
            let (masterText, resolvedMasterURL) = try await fetchTextWithFallback(url: masterURL, item: item, stage: "плейлист")
            let variants = HLSOfflinePlaylist.parseMasterVariants(masterText, baseURL: resolvedMasterURL)
            let audioTracks = HLSOfflinePlaylist.parseMasterAudioTracks(masterText, baseURL: resolvedMasterURL)

            let localPlaylistRel = "\(folderRel)/index.m3u8"
            let localPlaylistURL = StoragePaths.downloadsDirectory.appendingPathComponent(localPlaylistRel)

            if masterText.contains("#EXT-X-STREAM-INF:") {
                guard let chosen = HLSOfflinePlaylist.pickMasterVariant(variants, preferredQuality: item.quality) else {
                    throw OfflineDownloadFailure.qualityUnavailable(item.quality)
                }
                let videoFetched = try await fetchTextWithFallback(url: chosen.url, item: item, stage: "плейлист качества")
                if chosen.requiresSeparateAudio {
                    guard let audioTrack = HLSOfflinePlaylist.pickAudioTrack(for: chosen, tracks: audioTracks, preferredVoice: item.voice) else {
                        throw OfflineDownloadFailure.invalidResponse("HLS: отдельная аудиодорожка")
                    }
                    let audioFetched = try await fetchTextWithFallback(url: audioTrack.url, item: item, stage: "плейлист аудио")
                    let videoResult = try await downloadMediaPlaylistAssets(
                        mediaText: videoFetched.0, baseURL: videoFetched.1, filePrefix: "v_",
                        folderURL: folderURL, item: item,
                        progressOffset: 0, progressWeight: 0.85, baseBytes: 0
                    )
                    let audioResult = try await downloadMediaPlaylistAssets(
                        mediaText: audioFetched.0, baseURL: audioFetched.1, filePrefix: "a_",
                        folderURL: folderURL, item: item,
                        progressOffset: 0.85, progressWeight: 0.15, baseBytes: videoResult.bytes
                    )
                    let totalDownloadedBytes = videoResult.bytes + audioResult.bytes
                    guard totalDownloadedBytes > 0 else { throw URLError(.zeroByteResource) }

                    let videoLocalURL = folderURL.appendingPathComponent("video.m3u8")
                    let audioLocalURL = folderURL.appendingPathComponent("audio.m3u8")
                    try Task.checkCancellation()
                    try Data(videoResult.localPlaylist.utf8).write(to: videoLocalURL, options: .atomic)
                    try Data(audioResult.localPlaylist.utf8).write(to: audioLocalURL, options: .atomic)

                    let rawAudioName = (audioTrack.name ?? "Audio")
                        .replacingOccurrences(of: "\"", with: "")
                        .replacingOccurrences(of: "\n", with: " ")
                        .replacingOccurrences(of: "\r", with: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let audioName = rawAudioName.isEmpty ? "Audio" : rawAudioName
                    let resolutionAttr = chosen.height.map { ",RESOLUTION=\(max(1, Int($0 * 16 / 9)))x\($0)" } ?? ""
                    let masterLocal = """
                    #EXTM3U
                    #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="\(audioName)",DEFAULT=YES,AUTOSELECT=YES,URI="audio.m3u8"
                    #EXT-X-STREAM-INF:BANDWIDTH=\(max(chosen.bandwidth, 128_000))\(resolutionAttr),AUDIO="audio"
                    video.m3u8
                    """
                    try Data(masterLocal.utf8).write(to: localPlaylistURL, options: .atomic)
                    _ = try OfflineMediaIntegrity.hlsDuration(masterLocal, baseURL: localPlaylistURL)
                    let duration = try await verifyMedia(localPlaylistURL, item.expectedDuration)
                    try Task.checkCancellation()
                    await markCompleted(id: itemID, relativePath: localPlaylistRel,
                                        finalBytes: StorageManager.directorySize(at: folderURL), verifiedDuration: duration)
                    return
                }
                let result = try await downloadMediaPlaylistAssets(
                    mediaText: videoFetched.0, baseURL: videoFetched.1, filePrefix: "",
                    folderURL: folderURL, item: item,
                    progressOffset: 0, progressWeight: 1.0, baseBytes: 0
                )
                guard result.bytes > 0 else { throw URLError(.zeroByteResource) }
                try Task.checkCancellation()
                try Data(result.localPlaylist.utf8).write(to: localPlaylistURL, options: .atomic)
            } else {
                let result = try await downloadMediaPlaylistAssets(
                    mediaText: masterText, baseURL: resolvedMasterURL, filePrefix: "",
                    folderURL: folderURL, item: item,
                    progressOffset: 0, progressWeight: 1.0, baseBytes: 0
                )
                guard result.bytes > 0 else { throw URLError(.zeroByteResource) }
                try Task.checkCancellation()
                try Data(result.localPlaylist.utf8).write(to: localPlaylistURL, options: .atomic)
            }

            try Task.checkCancellation()
            let duration = try await verifyMedia(localPlaylistURL, item.expectedDuration)
            try Task.checkCancellation()
            await markCompleted(id: itemID, relativePath: localPlaylistRel,
                                finalBytes: StorageManager.directorySize(at: folderURL), verifiedDuration: duration)
    }

    private func downloadMediaPlaylistAssets(
        mediaText: String,
        baseURL: URL,
        filePrefix: String,
        folderURL: URL,
        item: DownloadItem,
        progressOffset: Double,
        progressWeight: Double,
        baseBytes: Int64
    ) async throws -> (localPlaylist: String, bytes: Int64) {
        let itemID = item.id
        let parsed = HLSOfflinePlaylist.parseMediaPlaylist(mediaText, baseURL: baseURL)
        guard !parsed.segmentURLs.isEmpty, mediaText.contains("#EXT-X-ENDLIST") else {
            throw URLError(.cannotParseResponse)
        }
        guard !mediaText.contains("#EXT-X-GAP"), !mediaText.contains("#EXT-X-DEFINE:"),
              !mediaText.contains("#EXT-X-PART:"),
              !mediaText.components(separatedBy: .newlines).contains(where: {
                  $0.hasPrefix("#EXT-X-KEY:") && !$0.contains("METHOD=NONE") &&
                      (!$0.contains("METHOD=AES-128,") || $0.contains("KEYFORMAT=") && !$0.contains(#"KEYFORMAT="identity""#))
              }) else { throw OfflineDownloadFailure.invalidResponse("Формат HLS для офлайн-загрузки") }

        var replacements: [URL: String] = [:]
        var totalDownloadedBytes: Int64 = 0

        for (i, keyURL) in parsed.keyURLs.enumerated() {
            try Task.checkCancellation()
            let name = "\(filePrefix)key_\(i).bin"
            let dest = folderURL.appendingPathComponent(name)
            totalDownloadedBytes += try await downloadSegmentIfNeeded(from: keyURL, to: dest, item: item, stage: "ключ")
            replacements[keyURL] = name
        }

        for (i, mapURL) in parsed.mapURLs.enumerated() {
            try Task.checkCancellation()
            let name = "\(filePrefix)init_\(i).mp4"
            let dest = folderURL.appendingPathComponent(name)
            totalDownloadedBytes += try await downloadSegmentIfNeeded(from: mapURL, to: dest, item: item, stage: "инициализация")
            replacements[mapURL] = name
        }

        let totalCount = parsed.segmentURLs.count
        for (index, segURL) in parsed.segmentURLs.enumerated() {
            try Task.checkCancellation()
            guard let current = items.first(where: { $0.id == itemID }), current.status == .downloading else {
                throw CancellationError()
            }
            if replacements[segURL] == nil {
                let ext = segURL.pathExtension.range(of: #"^[A-Za-z0-9]{1,8}$"#, options: .regularExpression) == nil ? "ts" : segURL.pathExtension
                let segName = String(format: "%@seg_%05d.%@", filePrefix, index, ext)
                let segDest = folderURL.appendingPathComponent(segName)
                totalDownloadedBytes += try await downloadSegmentIfNeeded(from: segURL, to: segDest, item: item, stage: "сегмент \(index + 1)")
                replacements[segURL] = segName
            }

            let progress = progressOffset + progressWeight * (Double(index + 1) / Double(totalCount))
            updateProgress(id: itemID, progress: progress, bytesDownloaded: baseBytes + totalDownloadedBytes, totalBytes: nil)
        }

        let localPlaylist = HLSOfflinePlaylist.rewriteLocalPlaylist(
            parsed.rawContent,
            baseURL: baseURL,
            replacements: replacements
        )
        let localCheckURL = folderURL.appendingPathComponent("\(filePrefix)index.m3u8")
        let rewritten = HLSOfflinePlaylist.parseMediaPlaylist(localPlaylist, baseURL: localCheckURL)
        guard (rewritten.segmentURLs + rewritten.keyURLs + rewritten.mapURLs).allSatisfy({
            $0.isFileURL && $0.deletingLastPathComponent().standardizedFileURL.path == folderURL.standardizedFileURL.path
        }) else { throw OfflineDownloadFailure.invalidResponse("Локальный HLS") }
        return (localPlaylist, totalDownloadedBytes)
    }

    private func fetchTextWithFallback(url: URL, item: DownloadItem, stage: String) async throws -> (String, URL) {
        let (data, finalURL) = try await fetchHLSResource(url: url, item: item, stage: stage)
        guard let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))),
              text.components(separatedBy: .newlines).first == "#EXTM3U" else {
            throw URLError(.cannotParseResponse)
        }
        return (text, finalURL)
    }

    private func downloadSegmentIfNeeded(from url: URL, to destination: URL, item: DownloadItem, stage: String) async throws -> Int64 {
        let digestURL = destination.appendingPathExtension("sha256")
        let identity = Data(SHA256.hash(data: Data(url.absoluteString.utf8)))
        if let saved = try? Data(contentsOf: digestURL), saved.prefix(32) == identity,
           let existing = try? Data(contentsOf: destination, options: .mappedIfSafe), !existing.isEmpty,
           saved.dropFirst(32) == Data(SHA256.hash(data: existing)) {
            return Int64(existing.count)
        }
        let (data, _) = try await fetchHLSResource(url: url, item: item, stage: stage)
        if stage == "ключ" {
            guard data.count == 16 else { throw OfflineDownloadFailure.invalidResponse(stage) }
        } else {
            try OfflineByteCheckpoint.validateMedia(data.prefix(512), mimeType: nil)
        }
        try Task.checkCancellation()
        try data.write(to: destination, options: .atomic)
        try (identity + Data(SHA256.hash(data: data))).write(to: digestURL, options: .atomic)
        resetRetryAfterProgress(id: item.id)
        return Int64(data.count)
    }

    private func fetchHLSResource(url: URL, item: DownloadItem, stage: String) async throws -> (Data, URL) {
        guard mediaURL(url.absoluteString) != nil else { throw URLError(.badURL) }
        var lastError: Error = URLError(.cannotLoadFromNetwork)
        let candidates = url.scheme == "http" ? [url] : StreamProxyServer.candidateURLs(for: url)
        for candidate in candidates {
            try Task.checkCancellation()
            let req = transferRequest(candidate, item: item, timeout: 20)
            do {
                let (data, response): (Data, URLResponse)
                if hlsSession === NetworkManager.sourceSession {
                    (data, response) = try await RoutedNetworkCore.shared.routedResponse(for: req, sourceHint: item.sourceName)
                } else {
                    (data, response) = try await hlsSession.data(for: req)
                }
                guard let http = response as? HTTPURLResponse, let final = http.url,
                       mediaURL(final.absoluteString) != nil else { throw URLError(.badServerResponse) }
                if let refusal = OfflineDownloadFailure.rejection(http, prefix: data.prefix(4096), stage: stage, requestedURL: candidate) {
                    throw refusal
                }
                guard http.statusCode == 200, !data.isEmpty else { throw OfflineDownloadFailure.invalidResponse(stage) }
                if http.expectedContentLength > 0, http.value(forHTTPHeaderField: "Content-Encoding") == nil,
                   http.expectedContentLength != Int64(data.count) { throw URLError(.networkConnectionLost) }
                let bodyPrefix = String(decoding: data.prefix(64), as: UTF8.self)
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
                let isPlaylistBody = bodyPrefix.hasPrefix("#EXTM3U")
                let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
                if !isPlaylistBody {
                    guard !contentType.contains("text/html"), !contentType.contains("application/json") else {
                        throw URLError(.cannotParseResponse)
                    }
                }
                return (data, final)
            } catch where NetworkManager.canRetryMediaTransport(error) {
                lastError = error
            }
        }
        throw lastError
    }

    private func transferRequest(_ url: URL, item: DownloadItem, timeout: TimeInterval) -> URLRequest {
        var request = NetworkManager.mediaRequest(for: url, sourceHint: item.sourceName, timeout: timeout)
        if item.hdRezkaDownload != nil || item.sourceName.localizedCaseInsensitiveContains("HDRezka") {
            request.httpShouldHandleCookies = false
            if let page = (item.hdRezkaDownload?.page).flatMap(httpsURL), let origin = HDRezkaSource.origin(of: page) {
                var referer = URLComponents(url: page, resolvingAgainstBaseURL: false)
                referer?.query = nil
                referer?.fragment = nil
                request.setValue(HDRezkaSource.origin(of: url) == origin ? referer?.string : origin + "/", forHTTPHeaderField: "Referer")
            }
        }
        return request
    }

    private func updateNetwork(_ available: Bool) {
        networkAvailable = available
        for idx in items.indices where directSessionTasks[items[idx].id] != nil {
            if !available && items[idx].status == .downloading {
                items[idx].status = .waitingForNetwork
                items[idx].speedBytesPerSec = 0
            } else if available && items[idx].status == .waitingForNetwork {
                items[idx].status = .downloading
            }
        }
        persistIndex(force: true)
        scheduleNext()
    }

    private func resetRetryAfterProgress(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].retryAttempt = nil
    }

    private func rezkaSource(_ reference: HDRezkaDownloadReference) throws -> HDRezkaSource {
        guard let page = httpsURL(reference.page), let origin = HDRezkaSource.origin(of: page) else {
            throw OfflineDownloadFailure.invalidResponse("HDRezka")
        }
        let login = AddonSettings.load("hdrezka-cookies-v1")
        let cookie = login.dropFirst().first == origin ? (login.first ?? "") : ""
        return HDRezkaSource(session: hlsSession, mirrorString: origin, cookieHeader: cookie)
    }

    private func handleFailure(id: UUID, error: Error) async {
        guard let idx = items.firstIndex(where: { $0.id == id }),
              [.downloading, .waitingForNetwork].contains(items[idx].status), !Task.isCancelled else { return }
        let item = items[idx]
        let ns = error as NSError
        if let reference = item.hdRezkaDownload,
           case OfflineDownloadFailure.http(let status, _, _, _) = error, [404, 410].contains(status),
           let used = reference.mp4.firstIndex(of: item.remoteURL), used + 1 < reference.mp4.count {
            items[idx].remoteURL = reference.mp4[used + 1]
            items[idx].fullTransfer = nil
            items[idx].status = .queued
            try? FileManager.default.removeItem(at: resumeDataURL(for: id))
            persistIndex(force: true)
            return
        }
        if let failure = error as? OfflineDownloadFailure, failure.isExpired,
           item.refreshedURL != true, item.resolveFromSeason == nil, let reference = item.hdRezkaDownload {
            do {
                let refreshed = try await rezkaSource(reference).refreshDownload(reference, quality: item.quality)
                guard let current = items.firstIndex(where: { $0.id == id && $0.status == .downloading }), !Task.isCancelled else { return }
                let replacement = refreshed.reference.mp4.first ?? refreshed.url
                guard replacement != item.remoteURL else { throw failure }
                items[current].remoteURL = replacement
                items[current].hdRezkaDownload = refreshed.reference
                items[current].subtitles = refreshed.subtitles
                items[current].refreshedURL = true
                items[current].fullTransfer = nil
                items[current].status = .queued
                items[current].errorMessage = nil
                try? FileManager.default.removeItem(at: resumeDataURL(for: id))
                persistIndex(force: true)
                return
            } catch {
                guard !Task.isCancelled else { return }
                retryOrFail(id: id, error: error)
                return
            }
        }
        DebugDiagnosticsStore.log("Загрузки", "id=\(id.uuidString.prefix(8)) error=\(ns.domain):\(ns.code) \(error.localizedDescription)")
        retryOrFail(id: id, error: error)
    }

    private func retryOrFail(id: UUID, error: Error) {
        guard let idx = items.firstIndex(where: { $0.id == id }),
              [.downloading, .waitingForNetwork].contains(items[idx].status) else { return }
        let attempt = (items[idx].retryAttempt ?? 0) + 1
        let offline = !networkAvailable && error is URLError
            && OfflineDownloadFailure.retryDelay(for: error, attempt: 1) != nil
        if offline || OfflineDownloadFailure.retryDelay(for: error, attempt: attempt) != nil {
            items[idx].status = .waitingForNetwork
            if !offline { items[idx].retryAttempt = attempt }
            items[idx].retryAfter = offline ? nil : OfflineDownloadFailure.retryDelay(for: error, attempt: attempt).map {
                Date().addingTimeInterval($0)
            }
            items[idx].speedBytesPerSec = 0
            items[idx].errorMessage = nil
            persistIndex(force: true)
        } else {
            let prefix = (error as NSError).domain == NSURLErrorDomain ? "Сеть iOS: " : ""
            markFailed(id: id, message: OfflineDownloadFailure.storageMessage(error) ?? prefix + error.localizedDescription)
        }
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

    private func markCompleted(id: UUID, relativePath: String, finalBytes: Int64, verifiedDuration: Double) async {
        guard !Task.isCancelled, let item = items.first(where: { $0.id == id && $0.status == .downloading }) else { return }
        let requests = OfflineSubtitles.requests(for: item.subtitles) { url in
            transferRequest(url, item: item, timeout: 10)
        }
        let fetched = await OfflineSubtitles.fetch(requests, session: hlsSession, sourceName: item.sourceName)
        guard !Task.isCancelled,
              let idx = items.firstIndex(where: { $0.id == id && $0.status == .downloading }) else { return }

        var completed = items[idx]
        let saved = OfflineSubtitles.save(fetched, item: completed, in: StoragePaths.downloadsDirectory)
        completed.savedSubtitleTracks = saved.isEmpty ? nil : saved
        completed.status = .completed
        completed.progress = 1
        completed.localRelativePath = relativePath
        completed.bytesDownloaded = finalBytes
        completed.totalBytes = finalBytes
        completed.speedBytesPerSec = 0
        completed.errorMessage = nil
        completed.retryAttempt = nil
        completed.retryAfter = nil
        completed.verifiedDuration = verifiedDuration
        items[idx] = completed
        activeTasks.removeValue(forKey: id)
        speedTracker.removeValue(forKey: id)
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
        } else if !item.isHLS {
            // The direct video has its final filename while media and subtitles are being validated.
            try? FileManager.default.removeItem(at: finalDirectURL(item).0)
        }
        try? FileManager.default.removeItem(at: workDirectory(item))
    }

    private func resumeDataURL(for id: UUID) -> URL {
        indexFileURL.deletingLastPathComponent().appendingPathComponent("resume-\(id.uuidString).dat")
    }

    private func workDirectory(_ item: DownloadItem) -> URL {
        StoragePaths.downloadsDirectory.appendingPathComponent(item.storageMediaDirectoryName, isDirectory: true)
            .appendingPathComponent(item.id.uuidString, isDirectory: true)
    }

    private func partialDirectURL(_ item: DownloadItem) -> URL {
        workDirectory(item).appendingPathComponent("direct.part")
    }

    private func checkpointURL(_ item: DownloadItem) -> URL {
        workDirectory(item).appendingPathComponent("direct-checkpoint.json")
    }

    private func loadCheckpoint(_ item: DownloadItem) throws -> OfflineByteCheckpoint? {
        let part = partialDirectURL(item)
        let record = checkpointURL(item)
        let fm = FileManager.default
        if let data = try? Data(contentsOf: record),
           let checkpoint = try? JSONDecoder().decode(OfflineByteCheckpoint.self, from: data),
           checkpoint.committed > 0, checkpoint.committed <= checkpoint.total,
           let actual = try? OfflineByteCheckpoint.byteCount(at: part), actual >= checkpoint.committed {
            if actual > checkpoint.committed {
                let handle = try FileHandle(forWritingTo: part)
                defer { try? handle.close() }
                try handle.truncate(atOffset: UInt64(checkpoint.committed))
            }
            return checkpoint
        }
        for file in [record, part] where fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
        return nil
    }

    private func finalDirectURL(_ item: DownloadItem) -> (URL, String) {
        let torrentExt = (item.torrentFileName as NSString?)?.pathExtension.lowercased() ?? ""
        let declared = !torrentExt.isEmpty ? torrentExt : (URL(string: item.remoteURL)?.pathExtension.lowercased() ?? "")
        let ext = ["mp4", "m4v", "mov", "mkv", "webm", "avi", "ts", "m2ts", "flv", "wmv", "mpg", "mpeg", "3gp"].contains(declared) ? declared : "mp4"
        let relative = "\(item.storageMediaDirectoryName)/\(item.id.uuidString).\(ext)"
        return (StoragePaths.downloadsDirectory.appendingPathComponent(relative), relative)
    }

    private func finalizeDirect(_ item: DownloadItem, from file: URL, size: Int64) throws {
        let fm = FileManager.default
        let (target, relative) = finalDirectURL(item)
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: file, to: target)
        try? fm.removeItem(at: workDirectory(item))
        try? fm.removeItem(at: resumeDataURL(for: item.id))
        validateFinalDirect(item, url: target, relative: relative, size: size)
    }

    private func validateFinalDirect(_ item: DownloadItem, url: URL, relative: String, size: Int64) {
        validationTasks[item.id] = Task { [weak self] in
            guard let self else { return }
            defer {
                validationTasks[item.id] = nil
                scheduleNext()
            }
            let background = UIApplication.shared.beginBackgroundTask(withName: "Validate offline video") { [weak self] in
                Task { @MainActor in
                    guard let self, let index = self.items.firstIndex(where: { $0.id == item.id && $0.status == .downloading }) else { return }
                    self.items[index].status = .queued
                    self.persistIndex(force: true)
                    self.validationTasks[item.id]?.cancel()
                }
            }
            defer { if background != .invalid { UIApplication.shared.endBackgroundTask(background) } }
            do {
                let expected = await expectedDirectDuration(for: item)
                try Task.checkCancellation()
                let duration = try await verifyMedia(url, expected)
                try Task.checkCancellation()
                guard items.contains(where: { $0.id == item.id && $0.status == .downloading }) else { return }
                await markCompleted(id: item.id, relativePath: relative, finalBytes: size, verifiedDuration: duration)
            } catch {
                guard !Task.isCancelled, items.contains(where: { $0.id == item.id && $0.status == .downloading }) else { return }
                try? FileManager.default.removeItem(at: url)
                await handleFailure(id: item.id, error: error)
            }
        }
    }

    private func expectedDirectDuration(for item: DownloadItem) async -> Double? {
        if let duration = item.expectedDuration { return duration }
        guard let raw = item.referencePlaylist, let playlist = mediaURL(raw),
              playlist.pathExtension.lowercased() == "m3u8",
              let (contents, location) = try? await fetchTextWithFallback(url: playlist, item: item, stage: "длительность") else {
            return verifiedPeerDuration(for: item)
        }
        if !contents.contains("#EXT-X-STREAM-INF:") {
            return (try? OfflineMediaIntegrity.advertisedHLSDuration(contents, baseURL: location)) ?? verifiedPeerDuration(for: item)
        }
        let variants = HLSOfflinePlaylist.parseMasterVariants(contents, baseURL: location)
        let exact = HLSOfflinePlaylist.pickMasterVariant(variants, preferredQuality: item.quality)
        // An unnamed rendition in the same master can establish duration.
        // It is never substituted for the selected download.
        guard let reference = exact ?? variants.first,
              let (media, mediaURL) = try? await fetchTextWithFallback(url: reference.url, item: item, stage: "длительность качества")
        else { return verifiedPeerDuration(for: item) }
        return (try? OfflineMediaIntegrity.advertisedHLSDuration(media, baseURL: mediaURL)) ?? verifiedPeerDuration(for: item)
    }

    func expectedOfflineDuration(for item: DownloadItem) -> Double? {
        item.expectedDuration ?? verifiedPeerDuration(for: item)
    }

    private func verifiedPeerDuration(for item: DownloadItem) -> Double? {
        items.first(where: { peer in
            peer.id != item.id && peer.mediaID == item.mediaID && peer.displaySeason == item.displaySeason
                && peer.episode == item.episode && peer.sourceName == item.sourceName && peer.voice == item.voice
                && peer.verifiedDuration != nil && peer.localPlaybackURL != nil
                && (peer.historyEpisodeID == nil || item.historyEpisodeID == nil || peer.historyEpisodeID == item.historyEpisodeID)
        })?.verifiedDuration
    }

    private func finishDirect(_ item: DownloadItem, response: URLResponse?, file: URL) throws {
        let invalid = OfflineDownloadFailure.invalidResponse("Медиа CDN")
        guard let http = response as? HTTPURLResponse, let resource = http.url,
              mediaURL(resource.absoluteString) != nil else { throw invalid }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let prefix = try input.read(upToCount: 4096) ?? Data()
        if let failure = OfflineDownloadFailure.rejection(http, prefix: prefix, stage: "Медиа CDN",
                                                         requestedURL: URL(string: item.remoteURL)) {
            throw failure
        }
        let size = try OfflineByteCheckpoint.byteCount(at: file)
        guard size > 0 else { throw invalid }
        func checkContainer() throws {
            try OfflineByteCheckpoint.validateMedia(prefix, mimeType: http.mimeType)
            if URL(string: item.remoteURL)?.pathExtension.lowercased() == "mp4" {
                let box = String(decoding: prefix.dropFirst(4).prefix(4), as: UTF8.self)
                guard ["ftyp", "moov", "free", "mdat", "styp", "wide", "uuid", "skip"].contains(box) else { throw invalid }
            }
        }
        if http.statusCode == 200 {
            try checkContainer()
            if http.expectedContentLength > 0, http.value(forHTTPHeaderField: "Content-Encoding") == nil,
               http.expectedContentLength != size { throw URLError(.networkConnectionLost) }
            try finalizeDirect(item, from: file, size: size)
            return
        }
        guard http.statusCode == 206,
              let range = OfflineByteCheckpoint.RangeReply(http.value(forHTTPHeaderField: "Content-Range")) else {
            throw invalid
        }
        if item.fullTransfer == true {
            guard size == range.total else { throw invalid } // Foundation must have assembled its resume file.
            try checkContainer()
            try finalizeDirect(item, from: file, size: size)
            return
        }
        let checkpoint = try loadCheckpoint(item)
        guard range.start == (checkpoint?.committed ?? 0),
              http.value(forHTTPHeaderField: "Content-Encoding").map({ $0.caseInsensitiveCompare("identity") == .orderedSame }) ?? true else {
            throw invalid
        }
        let expectedChunk = range.end - range.start + 1
        if size < expectedChunk { throw URLError(.networkConnectionLost) }
        guard size == expectedChunk, size <= OfflineByteCheckpoint.chunkSize else { throw invalid }
        if range.start == 0 {
            try checkContainer()
            if size == range.total {
                try finalizeDirect(item, from: file, size: size)
                return
            }
        }
        let validator = OfflineByteCheckpoint.validator(of: http)
        guard let validator, checkpoint.map({
            $0.validator == validator && $0.total == range.total &&
                ($0.resource == resource || (validator.hasPrefix("\"") &&
                    HDRezkaSource.origin(of: $0.resource) == HDRezkaSource.origin(of: resource) &&
                    $0.resource.path == resource.path))
        }) ?? true else {
            // No safe way to combine the bytes. Let Foundation do one whole-object transfer.
            guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
            items[idx].fullTransfer = true
            items[idx].status = .queued
            persistIndex(force: true)
            scheduleNext()
            return
        }
        let fm = FileManager.default
        let part = partialDirectURL(item)
        try fm.createDirectory(at: workDirectory(item), withIntermediateDirectories: true)
        if checkpoint == nil {
            try fm.moveItem(at: file, to: part)
            let output = try FileHandle(forWritingTo: part)
            defer { try? output.close() }
            try output.synchronize()
        } else {
            try input.seek(toOffset: 0)
            let output = try FileHandle(forWritingTo: part)
            defer { try? output.close() }
            try output.seek(toOffset: UInt64(range.start))
            while let data = try input.read(upToCount: 256 * 1024), !data.isEmpty { try output.write(contentsOf: data) }
            try output.synchronize()
        }
        let committed = range.end + 1
        let next = OfflineByteCheckpoint(committed: committed, total: range.total, validator: validator, resource: resource)
        try JSONEncoder().encode(next).write(to: checkpointURL(item), options: .atomic)
        if committed == range.total {
            try finalizeDirect(item, from: part, size: committed)
            return
        }
        resetRetryAfterProgress(id: item.id)
        updateProgress(id: item.id, progress: Double(committed) / Double(range.total), bytesDownloaded: committed, totalBytes: range.total)
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx].status = .queued
        persistIndex(force: true)
        scheduleNext()
    }

    private func loadIndex() {
        guard let data = try? Data(contentsOf: indexFileURL),
              let decoded = try? JSONDecoder().decode([DownloadItem].self, from: data) else { return }
        items = decoded
    }

    private func recoverInterruptedTasks() {
        if useBackgroundSession {
            recovering = true
            directSession.getAllTasks { [weak self] tasks in
                Task { @MainActor in self?.reconcile(tasks) }
            }
        } else {
            reconcile([])
        }
    }

    private func reconcile(_ tasks: [URLSessionTask]) {
        for task in tasks {
            if finishedDuringRecovery.contains(task.taskIdentifier) { continue }
            if taskIDToItemID[task.taskIdentifier] != nil { continue }
            guard let download = task as? URLSessionDownloadTask, let id = task.taskDescription.flatMap(UUID.init(uuidString:)),
                  items.contains(where: { $0.id == id && [.downloading, .waitingForNetwork].contains($0.status) }),
                  directSessionTasks[id] == nil else {
                task.cancel()
                continue
            }
            directSessionTasks[id] = download
            taskIDToItemID[task.taskIdentifier] = id
            if task.state == .suspended { task.resume() }
        }
        for idx in items.indices where items[idx].status == .downloading && directSessionTasks[items[idx].id] == nil {
            items[idx].status = .queued
            items[idx].speedBytesPerSec = 0
        }
        recovering = false
        finishedDuringRecovery.removeAll()
        persistIndex(force: true)
        scheduleNext()
        finishBackgroundDeliveryIfReady()
    }

    func acceptBackgroundEvents(completion: @escaping () -> Void) {
        backgroundCompletion = completion
        _ = directSession
        finishBackgroundDeliveryIfReady()
    }

    private func finishBackgroundDeliveryIfReady() {
        guard !recovering, deliveredBackgroundEvents, let completion = backgroundCompletion else { return }
        deliveredBackgroundEvents = false
        backgroundCompletion = nil
        completion()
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
    private func owner(of task: URLSessionTask) -> UUID? {
        if let id = taskIDToItemID[task.taskIdentifier] { return id }
        guard recovering, !finishedDuringRecovery.contains(task.taskIdentifier),
              let id = task.taskDescription.flatMap(UUID.init(uuidString:)),
              directSessionTasks[id] == nil,
              items.contains(where: { $0.id == id && [.downloading, .waitingForNetwork].contains($0.status) }),
              let download = task as? URLSessionDownloadTask else { return nil }
        directSessionTasks[id] = download
        taskIDToItemID[task.taskIdentifier] = id
        return id
    }

    private func detach(_ task: URLSessionTask) -> DownloadItem? {
        guard let id = owner(of: task) else { return nil }
        if recovering { finishedDuringRecovery.insert(task.taskIdentifier) }
        taskIDToItemID.removeValue(forKey: task.taskIdentifier)
        directSessionTasks.removeValue(forKey: id)
        return items.first { $0.id == id }
    }

    private func reportDirectFailure(_ item: DownloadItem, error: Error) {
        activeTasks[item.id] = Task { [weak self] in
            guard let self else { return }
            await handleFailure(id: item.id, error: error)
            activeTasks.removeValue(forKey: item.id)
            scheduleNext()
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        MainActor.assumeIsolated {
            guard let id = owner(of: downloadTask), let item = items.first(where: { $0.id == id }),
                  let http = downloadTask.response as? HTTPURLResponse, [200, 206].contains(http.statusCode) else { return }
            if item.status == .waitingForNetwork, let idx = items.firstIndex(where: { $0.id == id }) {
                items[idx].status = .downloading
            }
            let range = OfflineByteCheckpoint.RangeReply(http.value(forHTTPHeaderField: "Content-Range"))
            let expected = range?.total ?? (totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil)
            let count = totalBytesWritten + (item.fullTransfer == true ? 0 : range?.start ?? 0)
            let progress = expected.map { Double(count) / Double($0) } ?? 0
            updateProgress(id: id, progress: min(0.999, progress), bytesDownloaded: count, totalBytes: expected)
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        MainActor.assumeIsolated {
            guard let item = detach(downloadTask) else { return }
            resumedTaskIDs.remove(downloadTask.taskIdentifier)
            do { try finishDirect(item, response: downloadTask.response, file: location) }
            catch { reportDirectFailure(item, error: error) }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let nsErr = error as NSError
        let resumeData = nsErr.userInfo[NSURLSessionDownloadTaskResumeData] as? Data

        MainActor.assumeIsolated {
            guard let item = detach(task), let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
            let usedResumeData = resumedTaskIDs.remove(task.taskIdentifier) != nil
            let shouldFallbackToStaging = OfflineDownloadFailure.isSystemFileError(error)
                || (useBackgroundSession && OfflineDownloadFailure.isBackgroundDaemonError(error))
            if shouldFallbackToStaging, item.usesLocalStaging != true {
                if useBackgroundSession && OfflineDownloadFailure.isBackgroundDaemonError(error) {
                    backgroundDaemonUnavailable = true
                }
                let underlying = nsErr.userInfo[NSUnderlyingErrorKey] as? NSError
                DebugDiagnosticsStore.log("Загрузки", "id=\(item.id.uuidString.prefix(8)) stage=system download-file \(nsErr.domain):\(nsErr.code) underlying=\(underlying?.domain ?? "-"):\(underlying?.code ?? 0); app staging")
                items[idx].usesLocalStaging = true
                items[idx].fullTransfer = nil
                items[idx].status = .queued
                items[idx].errorMessage = nil
                items[idx].speedBytesPerSec = 0
                try? FileManager.default.removeItem(at: resumeDataURL(for: item.id))
                persistIndex(force: true)
                scheduleNext()
                return
            }
            let startedFullResponse = (task.response as? HTTPURLResponse)?.statusCode == 200
            if let resumeData, item.fullTransfer == true || startedFullResponse {
                items[idx].fullTransfer = true
                try? resumeData.write(to: resumeDataURL(for: item.id), options: .atomic)
            }
            if usedResumeData, resumeData == nil, let code = (error as? URLError)?.code,
               [.cannotOpenFile, .fileDoesNotExist, .cannotDecodeContentData, .downloadDecodingFailedToComplete].contains(code) {
                try? FileManager.default.removeItem(at: resumeDataURL(for: item.id))
                reportDirectFailure(item, error: URLError(.networkConnectionLost))
            } else {
                reportDirectFailure(item, error: error)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        MainActor.assumeIsolated {
            guard let id = owner(of: task), let idx = items.firstIndex(where: { $0.id == id }) else { return }
            items[idx].status = .waitingForNetwork
            items[idx].speedBytesPerSec = 0
            persistIndex(force: true)
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated {
            deliveredBackgroundEvents = true
            finishBackgroundDeliveryIfReady()
        }
    }
}
