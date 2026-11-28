import AVFoundation
import AVKit
import KSPlayer
import MediaPlayer
import os
import SwiftUI
import UIKit

struct PlayerVariantMetadata {
    let source: String
    let preference: PlaybackVariantPreference?
}

enum PlayerSubtitlePreference: Equatable, Codable {
    case off
    case external(ExternalSubtitle)
    case externalLabel(String)
    case embedded(name: String, language: String?)

    fileprivate var externalName: String? {
        switch self {
        case .external(let subtitle): subtitle.label
        case .externalLabel(let label): label
        default: nil
        }
    }
}

@MainActor
enum PlayerSubtitlePreferences {
    private static let key = "player-title-subtitles-v1"
    private struct Entry: Codable {
        let id: String
        let preference: PlayerSubtitlePreference
    }

    private static func entries(_ defaults: UserDefaults) -> [Entry] {
        guard let data = defaults.data(forKey: key), data.count <= 64 * 1024 else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }

    static func load(for id: String?, from defaults: UserDefaults = .standard) -> PlayerSubtitlePreference? {
        guard let id else { return nil }
        return entries(defaults).first(where: { $0.id == id })?.preference
    }

    static func save(_ preference: PlayerSubtitlePreference, for id: String?, to defaults: UserDefaults = .standard) {
        guard let id else { return }
        // Remote subtitle URLs can be short-lived and signed. Persist only
        // the label and require an unambiguous match at the next launch.
        let saved = preference.externalName.map(PlayerSubtitlePreference.externalLabel) ?? preference
        let updated = [Entry(id: id, preference: saved)] + entries(defaults).filter { $0.id != id }
        if let data = try? JSONEncoder().encode(Array(updated.prefix(80))) { defaults.set(data, forKey: key) }
    }
}

struct PlayerNativeTrack: Identifiable {
    let id: Int
    let name: String
    let language: String?
    fileprivate let option: AVMediaSelectionOption
}

struct PlayerAudioPreference {
    let name: String
    let language: String?
}

struct PlaybackAlternative: StreamPickerVariant {
    let id: String
    let title: String
    let url: URL
    let voice: String?
    let quality: String?
    let subtitles: [ExternalSubtitle]
    var source: String? = nil
    var preference: PlaybackVariantPreference? = nil
    var headers: [String: String] = [:]
    var container: PlaybackContainer? = nil
    var skipMetadata: MediaSkipMetadata? = nil
    var subtitleFile: StremioSubtitleFile? = nil
    var subtitleReleaseName: String? = nil

    var sourceName: String { source ?? title }
    var group: DetailSourceGroup {
        let key: String
        if case .addon(let digest)? = preference?.source { key = "addon:\(digest)" }
        else { key = DisplayQualitySettings.sourceKey(sourceName) }
        return DetailSourceGroup(key: key, label: sourceName)
    }
    var pickerSource: PlaybackVariantPreference.Source? { preference?.source }
    var voiceKey: String { PlaybackVariantPreference.nonempty(voice)?.lowercased() ?? "" }
    var voiceLabel: String { PlaybackVariantPreference.nonempty(voice) ?? "Не указана" }
    var qualityKey: String { DisplayQualityFilter.renditionKey(quality ?? "") }
    var qualityLabel: String { quality ?? "Не указано" }
    var height: Int? { DisplayQualityFilter.height(from: quality) }
    var renditionLabel: String { title }
    var subtitleCount: Int { subtitles.count }
    var isDirect: Bool { true }

    func sameVariant(as other: Self) -> Bool {
        url == other.url && sourceName == other.sourceName && voice == other.voice && quality == other.quality
    }
}

extension PlaybackAlternative {
    init?(link: MediaLink, metadata: PlayerVariantMetadata?) {
        guard link.opensExternally != true,
              case .stream(let url)? = try? PlaybackLocation(link.url) else { return nil }
        let source = metadata?.source ?? link.sourceName ?? link.title
        self.init(id: "late-\(link.hashValue)", title: link.title, url: url, voice: link.voice,
                  quality: StreamQuality.declaredLabel(for: link), subtitles: link.nativeSubtitles,
                  source: source, preference: metadata?.preference,
                   headers: NetworkManager.playbackHeaders(for: url, hint: source), container: link.playbackContainer,
                    skipMetadata: link.skipMetadata, subtitleFile: link.subtitleFile,
                    subtitleReleaseName: link.subtitleReleaseName)
    }
}

struct PlayerLaunchItem: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
    let subtitle: String?
    let position: Double
    let context: WatchContext?
    var subtitles: [ExternalSubtitle] = []
    var alternatives: [PlaybackAlternative] = []
    var currentVoice: String? = nil
    var currentQuality: String? = nil
    var headers: [String: String] = [:]
    var stop: (() -> Void)? = nil
    var originalURL: URL? = nil
    var currentSource: String? = nil
    var container: PlaybackContainer? = nil
    var skipMetadata: MediaSkipMetadata? = nil
    var startupTrace: PlaybackStartupTrace? = nil
    var subtitleFile: StremioSubtitleFile? = nil
    var subtitleReleaseName: String? = nil
    var torrentSubtitleFile: (() async throws -> StremioSubtitleFile)? = nil

    var isOffline: Bool { url.isFileURL }

    var initialVariant: PlaybackAlternative {
        let original = originalURL ?? url
        let existing = alternatives.first { $0.url == original && $0.voice == currentVoice && $0.quality == currentQuality }
        let source = currentSource ?? existing?.sourceName ?? (isOffline ? "Загрузка" : stop != nil && url.pathExtension != "m3u8" ? "Торрент" : nil)
        return PlaybackAlternative(
            id: existing?.id ?? "launch", title: existing?.title ?? source ?? title,
            url: original, voice: currentVoice, quality: currentQuality ?? context?.declaredQuality,
            subtitles: subtitles, source: source, preference: context?.variant, headers: headers,
            container: container ?? existing?.container, skipMetadata: skipMetadata ?? existing?.skipMetadata,
            subtitleFile: subtitleFile ?? existing?.subtitleFile,
            subtitleReleaseName: subtitleReleaseName ?? existing?.subtitleReleaseName
        )
    }
}

/// A single displayed KSPlayer layer plus an optional paused staging layer.
/// The displayed layer and its route stay alive until the candidate has opened
/// and sought successfully; a failed candidate is thrown away without reloading
/// the original stream.
@MainActor
final class PlayerPlaybackSession: NSObject, ObservableObject {
    private static let playbackTrace = OSSignposter(subsystem: "com.steelsnake.ilampa.lite", category: "Playback")
    struct Times: Equatable {
        var current = 0.0
        var duration = 0.0
        var buffered = 0.0
    }

    enum Failure: Equatable {
        case playback, resume, selection
    }

    @MainActor final class Timeline: ObservableObject {
        @Published fileprivate(set) var times = Times()
    }

    let timeline = Timeline()
    private(set) var times: Times {
        get { timeline.times }
        set { if timeline.times != newValue { timeline.times = newValue } }
    }
    @Published private(set) var variant: PlaybackAlternative
    @Published private(set) var videoView: UIView?
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = true
    @Published private(set) var isReady = false
    @Published private(set) var isSwitching = false
    @Published private(set) var isFilling = false
    @Published private(set) var canSeek = false
    @Published private(set) var canUsePiP = false
    @Published private(set) var isPiPActive = false
    @Published private(set) var speed = 100
    @Published private(set) var failure: Failure?
    @Published private(set) var externalSubtitle: ExternalSubtitle?
    @Published private(set) var matchedSubtitles: [ExternalSubtitle] = []
    @Published private(set) var subtitleTracksReady = false
    @Published private(set) var externalCaption: String?
    @Published private(set) var assSubtitle: ASSSubtitleRenderer?
    @Published private(set) var subtitleDelaySteps = 0
    @Published private(set) var nativeSubtitles: [PlayerNativeTrack] = []
    @Published private(set) var selectedNativeSubtitle: Int?
    @Published private(set) var nativeAudio: [PlayerNativeTrack] = []
    @Published private(set) var selectedNativeAudio: Int?
    @Published private(set) var skipInterval: MediaSkipInterval?
    @Published private(set) var skipCountdown: Int?
    @Published private(set) var isNearEnd = false
    @Published private(set) var audioTrackID: Int32?

    let subtitleModel = SubtitleModel()
    var onProgress: ((Double, Double) -> Void)?
    var onEnded: (() -> Void)?

    private final class Route {
        let url: URL
        let headers: [String: String]
        let trace: PlaybackStartupTrace
        var stop: (() -> Void)?

        init(url: URL, headers: [String: String], stop: (() -> Void)? = nil, trace: PlaybackStartupTrace) {
            self.url = url
            self.headers = headers
            self.stop = stop
            self.trace = trace
        }

        func close() {
            let release = stop
            stop = nil
            release?()
        }
    }

    private struct TrackSelection {
        let subtitles: PlayerSubtitlePreference?
        let audio: PlayerAudioPreference?
    }

    private final class LaneOptions: KSOptions {
        let audio: PlayerAudioPreference?

        init(audio: PlayerAudioPreference?) {
            self.audio = audio
            super.init()
        }

        override func wantedAudio(tracks: [MediaPlayerTrack]) -> Int? {
            guard let audio else { return nil }
            let matches = tracks.indices.filter { tracks[$0].name == audio.name && tracks[$0].languageCode == audio.language }
            return matches.count == 1 ? matches.first : nil
        }
    }

    private final class Lane {
        let layer: KSPlayerLayer
        let route: Route
        let variant: PlaybackAlternative
        let ffmpeg: Bool
        let attempt: Int
        let position: Double
        let selection: TrackSelection
        let signpostID: OSSignpostID
        let options: LaneOptions
        let openedAt = ProcessInfo.processInfo.systemUptime
        var lastMetricsAt = 0.0
        var sawDisplay = false
        var stableFrom: Double?
        var reportedStable = false
        var bufferingSince: TimeInterval?
        var ready = false
        var hasRead = false
        var positioning = false
        var seekableObservation: NSKeyValueObservation?
        var didEnd = false
        var attemptedAutoSkips = Set<MediaSkipInterval>()
        var skipMetadata: MediaSkipMetadata?
        var referenceSkipSegments: [ReferenceSkipSegment] = [] {
            didSet { checkedSkipDuration = nil }
        }
        private var checkedSkipDuration: Double?
        private var applicableSkipIntervals: [MediaSkipInterval] = []

        func referenceSkipInterval(at time: Double, duration: Double) -> MediaSkipInterval? {
            if checkedSkipDuration != duration {
                applicableSkipIntervals = ReferenceSkipSegment.verified(referenceSkipSegments, duration: duration)
                checkedSkipDuration = duration
            }
            return applicableSkipIntervals.first { $0.contains(time) }
        }

        @MainActor init(layer: KSPlayerLayer, route: Route, variant: PlaybackAlternative, ffmpeg: Bool, attempt: Int,
                         position: Double, selection: TrackSelection, options: LaneOptions) {
            self.layer = layer
            self.route = route
            self.variant = variant
            self.ffmpeg = ffmpeg
            self.attempt = attempt
            self.position = position
            self.selection = selection
            self.options = options
            skipMetadata = variant.skipMetadata
            signpostID = PlayerPlaybackSession.playbackTrace.makeSignpostID()
        }
    }

    private let item: PlayerLaunchItem
    private let startingSubtitles: PlayerSubtitlePreference?
    private var active: Lane?
    private var candidate: Lane?
    private var retryContext: (route: Route, variant: PlaybackAlternative, position: Double, selection: TrackSelection)?
    private var openTask: Task<Void, Never>?
    private var startupTimeout: Task<Void, Never>?
    private var switchTimeout: Task<Void, Never>?
    private var subtitleTask: Task<Void, Never>?
    private var audioTask: Task<Void, Never>?
    private var seekTimeout: Task<Void, Never>?
    private var nativeSubtitleGroup: (item: AVPlayerItem, group: AVMediaSelectionGroup)?
    private var nativeAudioGroup: (item: AVPlayerItem, group: AVMediaSelectionGroup)?
    private var externalTimeline: ExternalSubtitleTimeline?
    var subtitleDelay: Double { Double(subtitleDelaySteps) / 10 }
    private var skipPreferences = MediaSkipPreferences()
    private var skipTask: Task<Void, Never>?
    private var skipAutomationActive = true
    private var switchWasPlaying: Bool?
    private var switchID = UUID()
    private var seekID = UUID()
    private var queuedSeek: Double?
    private var isSeeking = false
    private var awaitingResumeTick: Double?
    private var wantsPlayback = true
    private var didStart = false
    private var didClose = false
    private var preserveSubtitles = false
    private var pip: AVPictureInPictureController?
    private var pipObservation: NSKeyValueObservation?
    private var startingPiP = false
    private var lastSaved = Date.distantPast

    init(item: PlayerLaunchItem) {
        self.item = item
        startingSubtitles = item.context?.startingSubtitles ?? PlayerSubtitlePreferences.load(for: item.context?.item.id)
        variant = item.initialVariant
        super.init()
        times.current = PlayerUXRules.absoluteTime(item.position, duration: 0)
        speed = PlayerUXRules.speed(item.context?.startingSpeed ?? 100, adding: 0)
        isFilling = item.context?.fillsVideo ?? false
    }

    var audioTracks: [any MediaPlayerTrack] { active?.layer.player.tracks(mediaType: .audio) ?? [] }
    var preferredAudio: PlayerAudioPreference? {
        if let native = nativeAudio.first(where: { $0.id == selectedNativeAudio }) {
            return PlayerAudioPreference(name: native.name, language: native.language)
        }
        return audioTracks.first { $0.trackID == audioTrackID || (audioTrackID == nil && $0.isEnabled) }
            .map { PlayerAudioPreference(name: $0.name, language: $0.languageCode) } ?? item.context?.startingAudio
    }
    var preferredSubtitles: PlayerSubtitlePreference? {
        if let externalSubtitle { return .external(externalSubtitle) }
        if let option = nativeSubtitles.first(where: { $0.id == selectedNativeSubtitle }) {
            return .embedded(name: option.name, language: option.language)
        }
        if let info = subtitleModel.selectedSubtitleInfo {
            return .embedded(name: info.name, language: (info as? any MediaPlayerTrack)?.languageCode)
        }
        return preserveSubtitles ? .off : startingSubtitles
    }
    var continuityPreference: PlaybackVariantPreference? {
        if let updated = item.context?.liveAlternatives?.playerOptions.first(where: { $0.sameVariant(as: variant) }) {
            return updated.preference
        }
        return variant.preference
    }

    private var trackSelection: TrackSelection {
        TrackSelection(subtitles: preferredSubtitles, audio: preferredAudio)
    }

    var requiresForeground: Bool {
        guard let route = active?.route ?? retryContext?.route, route.stop != nil else { return false }
        return Self.isTorrentRoute(route.url)
    }
    var isUsingOrStartingPiP: Bool { isPiPActive || startingPiP || pip?.isPictureInPictureActive == true }

    func start() {
        guard !didStart, !didClose else { return }
        didStart = true
        let trace = item.startupTrace ?? PlaybackStartupTrace()
        if item.startupTrace == nil { trace.mark(.selected); trace.mark(.routeReady) }
        let route = Route(url: item.url, headers: variant.headers.isEmpty
                          ? NetworkManager.playbackHeaders(for: variant.url, hint: variant.title) : variant.headers,
                          stop: item.stop, trace: trace)
        install(route: route, variant: variant, ffmpeg: Self.prefersFFmpeg(item.url, container: variant.container),
                at: times.current, selection: trackSelection)
    }

    func close() {
        guard !didClose else { return }
        didClose = true
        captureProgress()
        onProgress = nil
        onEnded = nil
        switchID = UUID()
        seekID = UUID()
        let closingCandidate = candidate
        let closingActive = active
        if let closingActive, !closingActive.reportedStable { closingActive.route.trace.mark(.cancelled) }
        candidate = nil
        active = nil
        videoView = nil
        isReady = false
        isSwitching = false
        isPlaying = false
        isBuffering = false
        isNearEnd = false
        canSeek = false
        openTask?.cancel()
        startupTimeout?.cancel()
        switchTimeout?.cancel()
        subtitleTask?.cancel()
        audioTask?.cancel()
        seekTimeout?.cancel()
        detachPiP()
        subtitleModel.selectedSubtitleInfo = nil
        subtitleModel.url = nil
        nativeSubtitleGroup = nil
        nativeSubtitles = []
        selectedNativeSubtitle = nil
        nativeAudioGroup = nil
        nativeAudio = []
        selectedNativeAudio = nil
        externalTimeline = nil
        suspendSkipCountdown()
        skipInterval = nil
        retire(closingCandidate, staged: true)
        retire(closingActive)
        retryContext?.route.close()
        retryContext = nil
        if !didStart { item.stop?() }
    }

    func retry() {
        guard failure == .playback || failure == .resume, let retryContext else { return }
        self.retryContext = nil
        failure = nil
        install(route: retryContext.route, variant: retryContext.variant,
                ffmpeg: Self.prefersFFmpeg(retryContext.route.url, container: retryContext.variant.container),
                at: retryContext.position, selection: retryContext.selection)
    }

    func continueCurrent() {
        if failure == .selection { failure = nil }
    }

    func captureProgress() {
        guard isReady, !isSeeking, awaitingResumeTick == nil || !wantsPlayback,
              times.duration >= 15, times.current >= 3 else { return }
        onProgress?(times.current, times.duration)
    }

    func togglePlayback() {
        guard let active, switchWasPlaying == nil else { return }
        if active.didEnd && canSeek {
            wantsPlayback = true
            seek(to: 0)
            return
        }
        wantsPlayback = !(isReady ? isPlaying : wantsPlayback)
        if wantsPlayback {
            if isReady { active.layer.play() }
        } else {
            suspendSkipCountdown()
            active.layer.pause()
        }
    }

    func setSpeed(_ value: Int) {
        let clamped = PlayerUXRules.speed(value, adding: 0)
        guard clamped != speed else { return }
        speed = clamped
        active?.layer.player.playbackRate = Float(clamped) / 100
    }

    func setFill(_ fill: Bool) {
        guard isFilling != fill else { return }
        isFilling = fill
        active?.layer.player.contentMode = fill ? .scaleAspectFill : .scaleAspectFit
        candidate?.layer.player.contentMode = fill ? .scaleAspectFill : .scaleAspectFit
    }

    var presentationSize: CGSize {
        guard let player = active?.layer.player else { return .zero }
        if let size = activePlayerItem?.presentationSize, size.width > 0, size.height > 0 { return size }
        return player.naturalSize
    }

    var activePlayerItem: AVPlayerItem? { (active?.layer.player as? KSAVPlayer)?.player.currentItem }

    func seek(to proposedTime: Double) {
        guard let active, canSeek, switchWasPlaying == nil else { return }
        suspendSkipCountdown()
        skipInterval = nil
        let target = PlayerUXRules.absoluteTime(proposedTime, duration: times.duration)
        times.current = target
        if isSeeking {
            queuedSeek = target
            return
        }
        performSeek(target, in: active)
    }

    private func performSeek(_ target: Double, in lane: Lane) {
        isSeeking = true
        queuedSeek = nil
        seekID = UUID()
        let id = seekID
        let atEnd = times.duration > 0 && target >= times.duration
        let seekTime = atEnd ? max(0, target - 0.1) : target
        seekTimeout?.cancel()
        seekTimeout = Task { @MainActor [weak self, weak lane] in
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            guard let self, let lane, active === lane, seekID == id else { return }
            seekID = UUID()
            isSeeking = false
            queuedSeek = nil
            DebugDiagnosticsStore.log("Плеер", "seek=timeout engine=\(lane.ffmpeg ? "FFmpeg" : "AVPlayer")")
            let position = awaitingResumeTick ?? lane.layer.player.currentPlaybackTime
            times.current = PlayerUXRules.absoluteTime(position, duration: times.duration)
            if wantsPlayback { lane.layer.play() } else { lane.layer.pause() }
            if isSwitching { failSwitch() }
        }
        lane.layer.seek(time: seekTime, autoPlay: false) { [weak self, weak lane] success in
            Task { @MainActor [weak self, weak lane] in
                guard let self, let lane, active === lane, seekID == id else { return }
                seekTimeout?.cancel()
                if let queuedSeek {
                    performSeek(queuedSeek, in: lane)
                    return
                }
                isSeeking = false
                if success {
                    awaitingResumeTick = nil
                    lane.didEnd = false
                    if atEnd {
                        finishPlayback(in: lane)
                        if let candidate { advancePreparation(in: candidate) }
                        return
                    }
                } else if let protected = awaitingResumeTick {
                    times.current = protected
                } else {
                    times.current = PlayerUXRules.absoluteTime(lane.layer.player.currentPlaybackTime, duration: times.duration)
                }
                if wantsPlayback { lane.layer.play() } else { lane.layer.pause() }
                updateCaption()
                updateSkipInterval()
                if let candidate { advancePreparation(in: candidate) }
            }
        }
    }

    private func finishPlayback(in lane: Lane) {
        guard active === lane, isReady, !isSeeking, switchWasPlaying == nil, !lane.didEnd else { return }
        lane.didEnd = true
        isNearEnd = false
        awaitingResumeTick = nil
        isPlaying = false
        isBuffering = false
        wantsPlayback = false
        suspendSkipCountdown()
        skipInterval = nil
        let duration = times.duration > 0 ? times.duration : lane.layer.player.duration
        if duration.isFinite, duration > 0 {
            times = Times(current: duration, duration: duration, buffered: duration)
            onProgress?(duration, duration)
        }
        lane.layer.pause()
        onEnded?()
    }

    func selectAudio(_ track: any MediaPlayerTrack) {
        guard let active, !isSwitching, !isSeeking, audioTrackID != track.trackID else { return }
        // FFmpeg already seeks when changing an audio track. Another seek
        // would replace the engine's single pending completion handler.
        active.layer.player.select(track: track)
        audioTrackID = track.trackID
    }

    func selectNativeAudio(_ track: PlayerNativeTrack) {
        guard !isSwitching, let nativeAudioGroup, nativeAudio.contains(where: { $0.option == track.option }) else { return }
        nativeAudioGroup.item.select(track.option, in: nativeAudioGroup.group)
        selectedNativeAudio = track.id
    }

    func selectSubtitle(_ info: (any SubtitleInfo)? = nil, external: ExternalSubtitle? = nil) {
        preserveSubtitles = true
        applyNativeSubtitle(nil)
        setExternalSubtitle(external)
        if let track = info as? any MediaPlayerTrack, let active, !isSeeking {
            active.layer.player.select(track: track)
        }
        subtitleModel.selectedSubtitleInfo = info
        updateCaption()
        if let preference = preferredSubtitles { PlayerSubtitlePreferences.save(preference, for: item.context?.item.id) }
    }

    func selectNativeSubtitle(_ option: PlayerNativeTrack) {
        preserveSubtitles = true
        setExternalSubtitle(nil)
        subtitleModel.selectedSubtitleInfo = nil
        applyNativeSubtitle(option)
        updateCaption()
        if let preference = preferredSubtitles { PlayerSubtitlePreferences.save(preference, for: item.context?.item.id) }
    }

    private func applyNativeSubtitle(_ option: PlayerNativeTrack?) {
        if let nativeSubtitleGroup {
            nativeSubtitleGroup.item.select(option?.option, in: nativeSubtitleGroup.group)
        }
        selectedNativeSubtitle = option?.id
    }

    private func setExternalSubtitle(_ subtitle: ExternalSubtitle?, reset: Bool = false) {
        if reset || externalSubtitle != subtitle {
            externalTimeline = nil
            assSubtitle = nil
            if externalCaption != nil { externalCaption = nil }
            externalSubtitle = subtitle
        }
    }

    func installExternalTimeline(_ timeline: ExternalSubtitleTimeline, for subtitle: ExternalSubtitle) {
        guard !didClose, externalSubtitle == subtitle else { return }
        externalTimeline = timeline
        updateCaption()
    }

    func installASSSubtitle(_ renderer: ASSSubtitleRenderer, for subtitle: ExternalSubtitle) {
        guard !didClose, externalSubtitle == subtitle else { return }
        assSubtitle = renderer
    }

    func installMatchingSubtitles(_ tracks: [ExternalSubtitle], for source: PlaybackAlternative) {
        guard !didClose, !isSwitching, variant.sameVariant(as: source), variant.subtitleFile == source.subtitleFile else { return }
        matchedSubtitles = tracks
    }

    func setSubtitleDelaySteps(_ steps: Int) {
        let validated = min(300, max(-300, steps))
        guard subtitleDelaySteps != validated else { return }
        subtitleDelaySteps = validated
        subtitleModel.subtitleDelay = subtitleDelay
        updateCaption()
    }

    private func updateCaption() {
        let text = externalTimeline?.text(at: times.current - subtitleDelay)
        if externalCaption != text { externalCaption = text }
        _ = subtitleModel.subtitle(currentTime: times.current)
    }

    func setSkipPreferences(_ preferences: MediaSkipPreferences) {
        guard preferences != skipPreferences else { return }
        skipPreferences = preferences
        suspendSkipCountdown()
        updateSkipInterval()
    }

    var canUseReferenceSkipSegments: Bool {
        isReady && !isSwitching && active?.sawDisplay == true && active?.skipMetadata == nil &&
            !Self.isTorrentRoute(active?.route.url ?? item.url)
    }

    func verifyReferenceSkipSegments(_ reference: PlaybackAlternative, for source: PlaybackAlternative,
                                     duration: Double) async {
        guard !didClose, canUseReferenceSkipSegments, variant.sameVariant(as: source),
              let lane = active, let metadata = reference.skipMetadata,
              metadata.trust(for: reference.url.absoluteString, duration: metadata.referenceDuration) == .providerMatched,
              httpsURL(source.url.absoluteString) != nil else { return }
        if metadata.trust(for: source.url.absoluteString, duration: duration) == .providerMatched,
           reference.headers == source.headers {
            lane.skipMetadata = metadata
            updateSkipInterval()
            return
        }
        guard skipPreferences.usesExternalSegments, abs(metadata.referenceDuration - duration) <= 2,
              let route = await Self.openRoute(for: reference, trace: PlaybackStartupTrace()) else { return }
        defer { route.close() }
        guard !Task.isCancelled, active === lane, !isSwitching else { return }
        let referenceAsset = AVURLAsset(url: route.url, options: ["AVURLAssetHTTPHeaderFieldsKey": route.headers])
        let streamAsset = AVURLAsset(url: lane.route.url, options: ["AVURLAssetHTTPHeaderFieldsKey": lane.route.headers])
        let intervals = await SkipTimelineComparison.verify(reference: referenceAsset, stream: streamAsset,
                                                            metadata: metadata, duration: duration)
        guard !Task.isCancelled, active === lane, !isSwitching else { return }
        DebugDiagnosticsStore.log("Пропуск", "stream=\(source.sourceName) evidence=frame-comparison confirmed=\(intervals.count)")
        lane.referenceSkipSegments = intervals.map { .init(interval: $0, comparedDuration: duration) }
        updateSkipInterval()
    }

    func setSkipAutomationActive(_ active: Bool) {
        skipAutomationActive = active
        if active { updateSkipInterval() } else { suspendSkipCountdown() }
    }

    func skipCurrentInterval() {
        guard let interval = skipInterval, canSeek, !isSeeking, !isSwitching else { return }
        active?.attemptedAutoSkips.insert(interval)
        seek(to: interval.end)
    }

    func cancelAutomaticSkip() {
        guard let interval = skipInterval else { return }
        active?.attemptedAutoSkips.insert(interval)
        suspendSkipCountdown()
    }

    private func suspendSkipCountdown() {
        skipTask?.cancel()
        skipTask = nil
        if skipCountdown != nil { skipCountdown = nil }
    }

    private func updateSkipInterval() {
        let eligible = canSeek && !isSwitching && !isSeeking
        let confirmed = active?.skipMetadata
        let matched: MediaSkipInterval?
        if !eligible {
            matched = nil
        } else if let confirmed {
            matched = confirmed.activeInterval(at: times.current, streamURL: variant.url.absoluteString, duration: times.duration)
        } else if skipPreferences.usesExternalSegments, let active, !active.referenceSkipSegments.isEmpty {
            matched = active.referenceSkipInterval(at: times.current, duration: times.duration)
        } else {
            matched = nil
        }
        let interval = matched.flatMap { skipPreferences.mode(for: $0.kind) == .off ? nil : $0 }
        if interval != skipInterval {
            suspendSkipCountdown()
            skipInterval = interval
        }
        guard let interval, skipPreferences.accuracy.allowsAutomaticSkip(confirmed: confirmed != nil),
              let lane = active, !lane.attemptedAutoSkips.contains(interval),
              let delay = skipPreferences.delay(for: interval.kind), canAutoSkip(in: lane) else {
            suspendSkipCountdown()
            return
        }
        guard skipTask == nil else { return }
        if delay == 0 {
            skipCurrentInterval()
            return
        }
        skipCountdown = delay
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(delay))
        skipTask = Task { @MainActor [weak self, weak lane] in
            for seconds in stride(from: delay - 1, through: 0, by: -1) {
                do { try await clock.sleep(until: deadline.advanced(by: .seconds(-seconds))) } catch { return }
                guard let self, let lane, !Task.isCancelled else { return }
                guard skipInterval == interval, interval.contains(lane.layer.player.currentPlaybackTime), canAutoSkip(in: lane) else {
                    suspendSkipCountdown()
                    return
                }
                if seconds == 0 { skipCurrentInterval() } else { skipCountdown = seconds }
            }
        }
    }

    private func canAutoSkip(in lane: Lane) -> Bool {
        skipAutomationActive && active === lane && isReady && wantsPlayback && isPlaying &&
            !isBuffering && !isSeeking && !isSwitching && !lane.didEnd
    }

    func beginSwitch(to alternative: PlaybackAlternative) {
        guard isReady, !isSwitching, !isUsingOrStartingPiP, !item.isOffline,
              !alternative.sameVariant(as: variant) else { return }
        failure = nil
        suspendSkipCountdown()
        skipInterval = nil
        isSwitching = true
        switchID = UUID()
        let id = switchID
        let trace = PlaybackStartupTrace()
        trace.mark(.selected)
        let selection = trackSelection
        openTask = Task { @MainActor [weak self] in
            let route = await Self.openRoute(for: alternative, trace: trace)
            guard let self, !Task.isCancelled, switchID == id else { trace.mark(.cancelled); route?.close(); return }
            guard let route else { failSwitch(); return }
            let lane = makeLane(route: route, variant: alternative,
                                ffmpeg: Self.prefersFFmpeg(route.url, container: alternative.container), attempt: 0,
                                position: 0, selection: selection)
            candidate = lane
            lane.layer.prepareToPlay()
        }
        switchTimeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(35)) } catch { return }
            guard let self, !Task.isCancelled, isSwitching, switchID == id else { return }
            let phase = candidate.map { preparationPhase(in: $0) } ?? "route"
            trace.mark(.engineFailed, count: URLError.timedOut.rawValue)
            DebugDiagnosticsStore.log("Плеер", "switch=timeout phase=\(phase)")
            failSwitch()
        }
    }

    func cancelSwitch() {
        guard isSwitching else { return }
        finishSwitchWithoutReplacement(failed: false)
    }

    private func failSwitch() {
        finishSwitchWithoutReplacement(failed: true)
    }

    private func finishSwitchWithoutReplacement(failed: Bool) {
        // KSPlayerLayer clears shared remote command targets on deinit. Only
        // re-register if a staging layer actually existed.
        let restoreCommands = candidate != nil
        switchID = UUID()
        openTask?.cancel()
        switchTimeout?.cancel()
        if let lane = candidate {
            candidate = nil
            Self.playbackTrace.emitEvent("Switch rollback", id: lane.signpostID, "failed=\(failed)")
            retire(lane, staged: true)
        }
        resumeAfterAbandonedHandoff()
        isSwitching = false
        if failed { failure = .selection }
        if restoreCommands { restoreRemoteState() }
    }

    private func resumeAfterAbandonedHandoff() {
        let wasPlaying = switchWasPlaying
        switchWasPlaying = nil
        if wasPlaying == true { active?.layer.play() }
    }

    private func completeHandoff(to lane: Lane, at time: Double) {
        Self.playbackTrace.emitEvent("Switch committed", id: lane.signpostID, "position=\(time)")
        let desiredSubtitles = preferredSubtitles
        preserveSubtitles = desiredSubtitles != nil
        wantsPlayback = switchWasPlaying ?? wantsPlayback
        switchWasPlaying = nil
        switchTimeout?.cancel()
        detachPiP()
        if let active, let before = active.skipMetadata, let after = lane.skipMetadata,
           before.provider == after.provider, before.episodeID == after.episodeID,
           before.referenceDuration == after.referenceDuration, before.intervals == after.intervals {
            lane.attemptedAutoSkips = active.attemptedAutoSkips
        }
        retire(active)
        active = lane
        candidate = nil
        matchedSubtitles = []
        variant = lane.variant
        setSubtitleDelaySteps(0)
        failure = nil
        isSwitching = false
        awaitingResumeTick = time > 0 ? time : nil
        times = makeTimes(for: lane, current: time, duration: lane.layer.player.duration)
        videoView = lane.layer.player.view
        adoptReadyLane(lane, subtitles: desiredSubtitles, audio: lane.selection.audio)
        updateSkipInterval()
        restoreRemoteState()
    }

    private func install(route: Route, variant: PlaybackAlternative, ffmpeg: Bool, attempt: Int = 0,
                         at position: Double, selection: TrackSelection) {
        detachPiP()
        suspendSkipCountdown()
        skipInterval = nil
        startupTimeout?.cancel()
        retire(active, keepRoute: active?.route === route)
        isReady = false
        canSeek = false
        isBuffering = true
        isPlaying = false
        seekID = UUID()
        seekTimeout?.cancel()
        isSeeking = false
        queuedSeek = nil
        awaitingResumeTick = nil
        let lane = makeLane(route: route, variant: variant, ffmpeg: ffmpeg, attempt: attempt,
                            position: position, selection: selection)
        active = lane
        videoView = lane.layer.player.view
        times = Times(current: position)
        startupTimeout = preparationDeadline(in: lane, after: .seconds(25))
        lane.layer.prepareToPlay()
    }

    private func makeLane(route: Route, variant: PlaybackAlternative, ffmpeg: Bool, attempt: Int,
                          position: Double, selection: TrackSelection) -> Lane {
        // The pin has global engine selectors. Choose the primary synchronously
        // at construction and let this session do a per-lane fallback instead
        // of racing both layers against a shared secondary engine.
        KSOptions.firstPlayerType = ffmpeg ? KSMEPlayer.self : KSAVPlayer.self
        KSOptions.secondPlayerType = nil
        // FFmpeg's select(track:) seeks and replaces the pending seek callback.
        // Choose the desired track before opening, so restoration only seeks once.
        let options = LaneOptions(audio: selection.audio)
        options.hardwareDecode = true
        options.isSecondOpen = true
        options.isAccurateSeek = true
        options.isSeekedAutoPlay = false
        options.startPlayRate = Float(speed) / 100
        options.registerRemoteControll = false
        options.userAgent = route.headers["User-Agent"] ?? "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15"
        if let referer = route.headers["Referer"] { options.referer = referer }
        options.avOptions["AVURLAssetHTTPHeaderFieldsKey"] = route.headers
        let headerBlock = route.headers.map { "\($0.key): \($0.value)" }.joined(separator: "\r\n")
        if !headerBlock.isEmpty { options.formatContextOptions["headers"] = headerBlock + "\r\n" }
        options.formatContextOptions["user_agent"] = options.userAgent
        options.formatContextOptions["reconnect"] = 1
        options.formatContextOptions["reconnect_streamed"] = 1
        options.formatContextOptions["reconnect_delay_max"] = 5
        options.formatContextOptions["rw_timeout"] = 15_000_000
        if route.url.isFileURL { options.formatContextOptions["protocol_whitelist"] = "file,crypto,data" }
        route.trace.mark(.engineOpen, count: ffmpeg ? 1 : 0)
        let layer = KSPlayerLayer(url: route.url, isAutoPlay: false, options: options, delegate: self)
        DebugDiagnosticsStore.log("Плеер", "engine=\(ffmpeg ? "KSMEPlayer" : "KSAVPlayer") urlHost=\(route.url.host ?? "file") ext=\(route.url.pathExtension)")
        let lane = Lane(layer: layer, route: route, variant: variant, ffmpeg: ffmpeg,
                        attempt: attempt, position: position, selection: selection, options: options)
        if lane.skipMetadata == nil {
            let candidates = item.alternatives + (item.context?.liveAlternatives?.playerOptions ?? [])
            lane.skipMetadata = MediaSkipMetadata.shared(for: variant.url.absoluteString, among: candidates.compactMap(\.skipMetadata))
        }
        let transport = route.url.isFileURL ? "file" : Self.isLoopback(route.url) ? "loopback" : "system"
        Self.playbackTrace.emitEvent("Open", id: lane.signpostID,
                                     "engine=\(ffmpeg ? "FFmpeg" : "AVPlayer", privacy: .public) transport=\(transport, privacy: .public) retry=\(attempt)")
        return lane
    }

    private func adoptReadyLane(_ lane: Lane, subtitles: PlayerSubtitlePreference?, audio: PlayerAudioPreference?) {
        isReady = true
        canSeek = lane.layer.player.seekable
        lane.layer.player.contentMode = isFilling ? .scaleAspectFill : .scaleAspectFit
        lane.layer.player.playbackRate = Float(speed) / 100
        if !lane.ffmpeg, let audio {
            let matches = lane.layer.player.tracks(mediaType: .audio).filter { $0.name == audio.name && $0.languageCode == audio.language }
            if matches.count == 1, let match = matches.first {
                lane.layer.player.select(track: match)
            }
        }
        audioTrackID = lane.layer.player.tracks(mediaType: .audio).first { $0.isEnabled }?.trackID
        setupNativeAudio(in: lane, preference: audio)
        setupSubtitles(in: lane, preference: subtitles)
        attachPiP(to: lane)
        if wantsPlayback { lane.layer.play() } else { lane.layer.pause() }
        isPlaying = wantsPlayback
        isBuffering = wantsPlayback && lane.layer.player.loadState != .playable
    }

    private func setupNativeAudio(in lane: Lane, preference: PlayerAudioPreference?) {
        audioTask?.cancel()
        nativeAudioGroup = nil
        nativeAudio = []
        selectedNativeAudio = nil
        guard let item = (lane.layer.player as? KSAVPlayer)?.player.currentItem else { return }
        audioTask = Task { @MainActor [weak self, weak lane] in
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .audible),
                  let self, let lane, !Task.isCancelled, active === lane else { return }
            nativeAudioGroup = (item, group)
            nativeAudio = Self.nativeTracks(group)
            let match = nativeAudio.filter { $0.name == preference?.name && $0.language == preference?.language }
            if match.count == 1, let track = match.first {
                item.select(track.option, in: group)
                selectedNativeAudio = track.id
            } else {
                let selected = item.currentMediaSelection.selectedMediaOption(in: group)
                selectedNativeAudio = nativeAudio.first { $0.option == selected }?.id
            }
        }
    }

    private static func nativeTracks(_ group: AVMediaSelectionGroup) -> [PlayerNativeTrack] {
        group.options.enumerated().map { index, option in
            PlayerNativeTrack(id: index, name: option.displayName, language: option.extendedLanguageTag, option: option)
        }
    }

    private func setupSubtitles(in lane: Lane, preference: PlayerSubtitlePreference?) {
        subtitleTask?.cancel()
        subtitleTracksReady = false
        subtitleModel.selectedSubtitleInfo = nil
        subtitleModel.url = lane.route.url
        nativeSubtitleGroup = nil
        nativeSubtitles = []
        selectedNativeSubtitle = nil
        let external: ExternalSubtitle? = if case .external(let subtitle) = preference { subtitle } else { nil }
        // Labels can identify a language or a fansub group, not a file.
        // Inherit only a track independently advertised for the new rendition.
        setExternalSubtitle(lane.variant.subtitles.first { $0.url == external?.url })
        subtitleTask = Task { @MainActor [weak self, weak lane] in
            defer {
                if let self, let lane, !Task.isCancelled, active === lane { subtitleTracksReady = true }
            }
            if let item = (lane?.layer.player as? KSAVPlayer)?.player.currentItem {
                guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
                      let self, let lane, !Task.isCancelled, active === lane else { return }
                nativeSubtitleGroup = (item, group)
                nativeSubtitles = Self.nativeTracks(group)
                if case .embedded(let name, let language) = preference, externalSubtitle == nil {
                    let match = nativeSubtitles.filter { $0.name == name && $0.language == language }
                    applyNativeSubtitle(match.count == 1 ? match.first : nil)
                } else if preserveSubtitles || externalSubtitle != nil {
                    applyNativeSubtitle(nil)
                } else {
                    let selected = item.currentMediaSelection.selectedMediaOption(in: group)
                    selectedNativeSubtitle = nativeSubtitles.first { $0.option == selected }?.id
                }
                return
            }
            // Some embedded tracks are not described until shortly after ready.
            try? await Task.sleep(for: .milliseconds(750))
            guard let self, let lane, !Task.isCancelled, active === lane,
                  let source = lane.layer.player.subtitleDataSouce else { return }
            subtitleModel.addSubtitle(dataSouce: source)
            if externalSubtitle == nil && subtitleModel.selectedSubtitleInfo == nil {
                if case .embedded(let name, let language) = preference {
                    let matching = source.infos.filter {
                        $0.name == name && ($0 as? any MediaPlayerTrack)?.languageCode == language
                    }
                    if matching.count == 1, let track = matching.first {
                        if let track = track as? any MediaPlayerTrack { lane.layer.player.select(track: track) }
                        subtitleModel.selectedSubtitleInfo = track
                    }
                } else if !preserveSubtitles && lane.layer.options.autoSelectEmbedSubtitle {
                    subtitleModel.selectedSubtitleInfo = source.infos.first { $0.isEnabled }
                }
            }
        }
    }

    private func advancePreparation(in lane: Lane) {
        let staging = candidate === lane
        guard lane.ready, !lane.positioning,
              staging ? isSwitching && !isSeeking : active === lane && !isReady else { return }
        let player = lane.layer.player
        let target = PlayerResumeRecovery.seekTime(staging ? positionForSwitch : lane.position, duration: player.duration)
        if target > 0 {
            if lane.ffmpeg {
                guard player.seekable else { failPreparation(in: lane); return }
                // KSME publishes ready while its demuxer is .opened, where
                // seeking does nothing. A buffered callback proves it has read.
                guard lane.hasRead || player.loadState == .playable else { return }
            } else if !player.seekable {
                // HLS can publish ready before its seekable ranges are known.
                if lane.seekableObservation == nil, let item = (player as? KSAVPlayer)?.player.currentItem {
                    lane.seekableObservation = item.observe(\.seekableTimeRanges, options: [.initial, .new]) { [weak self, weak lane] _, _ in
                        Task { @MainActor [weak self, weak lane] in
                            guard let self, let lane else { return }
                            advancePreparation(in: lane)
                        }
                    }
                }
                return
            }
        }

        lane.seekableObservation = nil
        lane.positioning = true
        if staging {
            Self.playbackTrace.emitEvent("Switch seek", id: lane.signpostID, "position=\(target)")
            captureProgress()
            switchWasPlaying = wantsPlayback
            active?.layer.pause()
        }
        guard target > 0 else { completePreparation(in: lane, at: 0); return }
        // A freshly started seek needs its own budget. Otherwise a valid
        // response near the opening deadline can be discarded mid-handoff.
        if staging {
            switchTimeout?.cancel()
            switchTimeout = preparationDeadline(in: lane, after: .seconds(10))
        } else {
            startupTimeout?.cancel()
            startupTimeout = preparationDeadline(in: lane, after: .seconds(10))
        }
        lane.layer.seek(time: target, autoPlay: false) { [weak self, weak lane] success in
            Task { @MainActor [weak self, weak lane] in
                guard let self, let lane, staging ? candidate === lane : active === lane && !isReady else { return }
                if success {
                    completePreparation(in: lane, at: target)
                } else {
                    DebugDiagnosticsStore.log("Плеер", "prepare=seek_rejected engine=\(lane.ffmpeg ? "FFmpeg" : "AVPlayer")")
                    handleLaneFailure(lane, error: (lane.layer.player as? KSAVPlayer)?.player.currentItem?.error)
                }
            }
        }
    }

    private var positionForSwitch: Double {
        if awaitingResumeTick != nil { return times.current }
        let position = active?.layer.player.currentPlaybackTime ?? times.current
        return position.isFinite ? max(0, position) : times.current
    }

    private func preparationPhase(in lane: Lane) -> String {
        if lane.positioning { return "seek" }
        if lane.seekableObservation != nil { return "seekable_range" }
        return lane.ready ? "read" : "metadata"
    }

    private func preparationDeadline(in lane: Lane, after budget: Duration) -> Task<Void, Never> {
        Task { @MainActor [weak self, weak lane] in
            do { try await Task.sleep(for: budget) } catch { return }
            guard let self, let lane, !Task.isCancelled,
                  candidate === lane || (active === lane && !isReady) else { return }
            let operation = candidate === lane ? "switch" : "open"
            let phase = preparationPhase(in: lane)
            DebugDiagnosticsStore.log("Плеер", "\(operation)=timeout phase=\(phase) engine=\(lane.ffmpeg ? "FFmpeg" : "AVPlayer")")
            lane.route.trace.mark(.engineFailed, count: URLError.timedOut.rawValue)
            failPreparation(in: lane)
        }
    }

    private func completePreparation(in lane: Lane, at time: Double) {
        if candidate === lane {
            completeHandoff(to: lane, at: time)
            return
        }
        startupTimeout?.cancel()
        awaitingResumeTick = time > 0 ? time : nil
        preserveSubtitles = lane.selection.subtitles != nil
        times = makeTimes(for: lane, current: time, duration: lane.layer.player.duration)
        adoptReadyLane(lane, subtitles: lane.selection.subtitles, audio: lane.selection.audio)
        restoreRemoteState()
    }

    private func handleLaneFailure(_ lane: Lane, error: Error?) {
        lane.route.trace.mark(.engineFailed, count: (error as NSError?)?.code)
        if let error = error as NSError? {
            DebugDiagnosticsStore.log("Плеер", "engine=\(lane.ffmpeg ? "FFmpeg" : "AVPlayer") error=\(error.domain):\(error.code)")
        }
        // An HTTP/transport error or a silent timeout will affect either
        // engine. Try the alternate only for an identified media error.
        let alternate = lane.attempt == 0 && error.map(Self.isMediaEngineError) == true
        if alternate { lane.route.trace.mark(.engineRetry) }
        if candidate === lane {
            guard alternate else { failSwitch(); return }
            let replacement = makeLane(route: lane.route, variant: lane.variant, ffmpeg: !lane.ffmpeg,
                                       attempt: 1, position: 0, selection: lane.selection)
            candidate = replacement
            retire(lane, keepRoute: true, staged: true)
            switchTimeout?.cancel()
            switchTimeout = preparationDeadline(in: replacement, after: .seconds(25))
            resumeAfterAbandonedHandoff()
            restoreRemoteState()
            replacement.layer.prepareToPlay()
            return
        }
        guard active === lane else { return }
        if isSwitching {
            // The displayed engine has failed. Cancellation must not resume it.
            switchWasPlaying = nil
            cancelSwitch()
        }
        let position = isReady ? times.current : lane.position
        let selection = isReady ? trackSelection : lane.selection
        captureProgress()
        if alternate {
            failure = nil
            install(route: lane.route, variant: lane.variant, ffmpeg: !lane.ffmpeg,
                    attempt: 1, at: position, selection: selection)
        } else {
            failPreparation(in: lane, at: position, selection: selection)
        }
    }

    private static func isMediaEngineError(_ error: Error) -> Bool {
        if let avError = error as? AVFoundation.AVError {
            switch avError.code {
            case .fileFormatNotRecognized, .fileFailedToParse, .decoderNotFound, .decodeFailed,
                 .invalidSourceMedia, .operationNotSupportedForAsset:
                return true
            default: return false
            }
        }
        let error = error as NSError
        guard error.domain == KSPlayerErrorDomain, let code = KSPlayerErrorCode(rawValue: error.code) else { return false }
        switch code {
        case .videoTracksUnplayable, .codecContextFindDecoder, .codesContextOpen,
             .codecVideoSendPacket, .codecAudioSendPacket, .codecVideoReceiveFrame, .codecAudioReceiveFrame:
            return true
        case .formatOpenInput, .formatFindStreamInfo:
            guard let cause = error.userInfo[NSUnderlyingErrorKey] as? KSPlayer.AVError else { return false }
            return [KSPlayer.AVError.invalidData.code, KSPlayer.AVError.demuxerNotFound.code,
                    KSPlayer.AVError.decoderNotFound.code, KSPlayer.AVError.streamNotFound.code].contains(cause.code)
        default: return false
        }
    }

    private func failPreparation(in lane: Lane, at position: Double? = nil, selection: TrackSelection? = nil) {
        if candidate === lane { failSwitch(); return }
        guard active === lane else { return }
        let failure: Failure = !isReady && lane.position > 0 ? .resume : .playback
        stopFailedLane(lane, at: position ?? lane.position, selection: selection ?? lane.selection, failure: failure)
    }

    private func stopFailedLane(_ lane: Lane, at position: Double, selection: TrackSelection, failure: Failure) {
        retryContext = (lane.route, lane.variant, position, selection)
        active = nil
        times.current = position
        videoView = nil
        isReady = false
        canSeek = false
        isPlaying = false
        isBuffering = false
        suspendSkipCountdown()
        skipInterval = nil
        self.failure = failure
        startupTimeout?.cancel()
        seekTimeout?.cancel()
        audioTask?.cancel()
        subtitleTask?.cancel()
        nativeSubtitleGroup = nil
        nativeAudioGroup = nil
        nativeSubtitles = []
        nativeAudio = []
        subtitleModel.selectedSubtitleInfo = nil
        subtitleModel.url = nil
        externalCaption = nil
        assSubtitle = nil
        detachPiP()
        retire(lane, keepRoute: true)
    }

    private func makeTimes(for lane: Lane, current: Double, duration: Double) -> Times {
        let duration = duration.isFinite && duration > 0 ? duration : 0
        return Times(current: PlayerUXRules.absoluteTime(current, duration: duration), duration: duration,
                     buffered: PlayerUXRules.absoluteTime(lane.layer.player.playableTime, duration: duration))
    }

    private func retire(_ lane: Lane?, keepRoute: Bool = false, staged: Bool = false) {
        guard let lane else { return }
        lane.seekableObservation = nil
        lane.layer.delegate = nil
        if staged {
            lane.layer.player.pause()
            lane.layer.player.shutdown()
        } else {
            lane.layer.pause()
            lane.layer.stop()
        }
        if !keepRoute { lane.route.close() }
    }

    private func restoreRemoteState() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let active, isReady else { return }
            active.layer.registerRemoteControllEvent()
            MPNowPlayingInfoCenter.default().nowPlayingInfo = [
                MPMediaItemPropertyTitle: item.title, MPMediaItemPropertyPlaybackDuration: times.duration,
                MPNowPlayingInfoPropertyElapsedPlaybackTime: times.current,
                MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(speed) / 100 : 0
            ]
        }
    }

    private static func openRoute(for alternative: PlaybackAlternative, trace: PlaybackStartupTrace) async -> Route? {
        trace.mark(.routeStarted)
        let url = alternative.url
        let hint = alternative.sourceName
        let headers = alternative.headers.isEmpty ? NetworkManager.playbackHeaders(for: url, hint: hint) : alternative.headers
        if StreamProxyServer.shouldProxy(url: url, sourceHint: hint) {
            do {
                let proxy = try await StreamProxyServer.start(streamURL: url, sourceHint: hint,
                                                              container: alternative.container, trace: trace)
                trace.mark(.routeReady)
                return Route(url: proxy.localMasterURL, headers: headers, stop: { proxy.stop() }, trace: trace)
            } catch {
                // Do not bypass a selected network route when a staged stream
                // fails to obtain its loopback proxy.
                trace.mark(.routeFailed, count: (error as NSError).code)
                return nil
            }
        }
        trace.mark(.routeReady)
        return Route(url: url, headers: headers, trace: trace)
    }

    private static func isLoopback(_ url: URL) -> Bool {
        url.host == "127.0.0.1" || url.host == "localhost"
    }

    private static func isTorrentRoute(_ url: URL) -> Bool {
        isLoopback(url) && url.deletingPathExtension().lastPathComponent == "video"
    }

    static func prefersFFmpeg(_ url: URL, container: PlaybackContainer? = nil) -> Bool {
        let ext = url.pathExtension.lowercased()
        if url.isFileURL && ext == "m3u8" || isTorrentRoute(url) { return true }
        if container != nil { return false }
        return !["m3u8", "mp4", "m4v", "mov"].contains(ext)
    }

    func togglePiP() {
        guard !isSwitching, let pip else { return }
        if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        } else if pip.isPictureInPicturePossible {
            startingPiP = true
            pip.startPictureInPicture()
        }
    }

    private func attachPiP(to lane: Lane) {
        guard !requiresForeground, AVPictureInPictureController.isPictureInPictureSupported(),
              let controller = lane.layer.player.pipController else { return }
        // Use AVKit directly: the package convenience start also calls an
        // application suspend selector and changes the view-controller stack.
        pip = controller
        controller.delegate = self
        canUsePiP = controller.isPictureInPicturePossible
        pipObservation = controller.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] controller, _ in
            Task { @MainActor [weak self] in
                guard let self, pip === controller else { return }
                canUsePiP = controller.isPictureInPicturePossible || controller.isPictureInPictureActive
            }
        }
    }

    private func detachPiP() {
        pipObservation = nil
        pip?.delegate = nil
        if pip?.isPictureInPictureActive == true || startingPiP { pip?.stopPictureInPicture() }
        pip = nil
        startingPiP = false
        canUsePiP = false
        isPiPActive = false
    }

    private func samplePlayback(_ lane: Lane, times: Times) {
        let trace = Self.playbackTrace
        guard !lane.reportedStable || trace.isEnabled else { return }
        let player = lane.layer.player
        let av = player as? KSAVPlayer
        let info = player.dynamicInfo
        if !lane.sawDisplay && (av?.playerLayer.isReadyForDisplay == true || (info?.displayFPS ?? 0) > 0) {
            lane.sawDisplay = true
            lane.route.trace.mark(.firstFrame)
            if lane.ffmpeg { recordFFmpegStartup(lane) }
            let milliseconds = Int((ProcessInfo.processInfo.systemUptime - lane.openedAt) * 1_000)
            DebugDiagnosticsStore.log("Плеер", "first_frame_ms=\(milliseconds) engine=\(lane.ffmpeg ? "FFmpeg" : "AVPlayer")")
            trace.emitEvent("Display observed", id: lane.signpostID)
        }
        if !lane.reportedStable {
            if lane.sawDisplay, player.isPlaying, player.loadState == .playable {
                if let from = lane.stableFrom, times.current >= from, times.current - from >= 0.75 {
                    lane.reportedStable = true
                    lane.route.trace.mark(.stablePlayback)
                } else if lane.stableFrom == nil || times.current < (lane.stableFrom ?? 0) {
                    lane.stableFrom = times.current
                }
            } else {
                lane.stableFrom = nil
            }
        }
        guard trace.isEnabled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lane.lastMetricsAt >= 10 else { return }
        lane.lastMetricsAt = now
        let ahead = max(0, times.buffered - times.current)
        if let info {
            trace.emitEvent("FFmpeg metrics", id: lane.signpostID,
                            "buffer=\(ahead) bytes=\(info.bytesRead) fps=\(info.displayFPS) droppedVideo=\(info.droppedVideoFrameCount) sync=\(info.audioVideoSyncDiff)")
        } else if let event = av?.player.currentItem?.accessLog()?.events.last {
            trace.emitEvent("AVPlayer metrics", id: lane.signpostID,
                            "buffer=\(ahead) bytes=\(event.numberOfBytesTransferred) observedBitrate=\(event.observedBitrate) droppedVideo=\(event.numberOfDroppedVideoFrames) stalls=\(event.numberOfStalls)")
        }
    }

    private func recordFFmpegStartup(_ lane: Lane) {
        #if DEBUG
        let options = lane.options
        let phases: [(PlaybackStartupTrace.Stage, Double, Double)] = [
            (.dns, options.dnsStartTime, options.tcpStartTime),
            (.tcp, options.tcpStartTime, options.tcpConnectedTime),
            (.demuxOpen, options.tcpConnectedTime, options.openTime),
            (.streamInfo, options.openTime, options.findTime),
            (.readVideo, options.readyTime, options.readVideoTime),
            (.decodeVideo, options.readVideoTime, options.decodeVideoTime)
        ]
        for (stage, start, end) in phases where start > 0 && end >= start {
            lane.route.trace.mark(stage, count: Int((end - start) * 1_000))
        }
        #endif
    }
}

extension PlayerPlaybackSession: KSPlayerLayerDelegate {
    func player(layer: KSPlayerLayer, state: KSPlayerState) {
        // KS publishes in willSet; leave that stack before calling back into it.
        let currentSeek = seekID
        Task { @MainActor [weak self, weak layer] in
            guard let self, let layer else { return }
            if let candidate, candidate.layer === layer {
                if state == .readyToPlay && !candidate.ready {
                    candidate.ready = true
                    candidate.route.trace.mark(.engineReady)
                    advancePreparation(in: candidate)
                }
                return
            }
            guard let active, active.layer === layer else { return }
            switch state {
            case .readyToPlay where !active.ready:
                active.ready = true
                active.route.trace.mark(.engineReady)
                let milliseconds = Int((ProcessInfo.processInfo.systemUptime - active.openedAt) * 1_000)
                DebugDiagnosticsStore.log("Плеер", "metadata_ms=\(milliseconds) engine=\(active.ffmpeg ? "FFmpeg" : "AVPlayer")")
                if active.position > 0 {
                    startupTimeout?.cancel()
                    startupTimeout = preparationDeadline(in: active, after: .seconds(8))
                }
                advancePreparation(in: active)
            case .buffering, .bufferFinished:
                guard isReady, !active.didEnd, layer.state == state else { return }
                if !isPlaying { isPlaying = true }
                let buffering = state == .buffering
                if isBuffering != buffering { isBuffering = buffering }
                if buffering { suspendSkipCountdown() }
                let uptime = ProcessInfo.processInfo.systemUptime
                if buffering {
                    if active.bufferingSince == nil { active.bufferingSince = uptime }
                } else if let started = active.bufferingSince {
                    active.bufferingSince = nil
                    if active.sawDisplay, uptime - started >= 0.75 {
                        DebugDiagnosticsStore.log("Плеер", "rebuffer_ms=\(Int((uptime - started) * 1_000))")
                    }
                }
                if switchWasPlaying == nil { wantsPlayback = true }
            case .paused:
                guard layer.state == .paused else { return }
                if isPlaying { isPlaying = false }
                if isBuffering { isBuffering = false }
                active.bufferingSince = nil
                suspendSkipCountdown()
                if isReady, switchWasPlaying == nil, !isSeeking { wantsPlayback = false }
            case .playedToTheEnd:
                if seekID == currentSeek { finishPlayback(in: active) }
            default: break
            }
        }
    }

    func player(layer: KSPlayerLayer, currentTime: TimeInterval, totalTime: TimeInterval) {
        guard let active, active.layer === layer, isReady, !active.didEnd, !isSeeking, switchWasPlaying == nil else { return }
        if let target = awaitingResumeTick {
            guard PlayerResumeRecovery.confirmsTick(currentTime, target: target) else { return }
            awaitingResumeTick = nil
        }
        let newTimes = makeTimes(for: active, current: currentTime, duration: totalTime)
        if times != newTimes { times = newTimes }
        samplePlayback(active, times: newTimes)
        let remaining = (newTimes.duration - newTimes.current) * 100 / Double(speed)
        let nearEnd = active.reportedStable && remaining > 3 && remaining <= 35
        if nearEnd != isNearEnd { isNearEnd = nearEnd }
        let player = layer.player
        let actualRate = player.playbackRate
        if actualRate.isFinite, actualRate >= 0.5, actualRate <= 2 {
            let hundredths = Int((actualRate * 100).rounded())
            if speed != hundredths { speed = hundredths }
        }
        if canSeek != player.seekable { canSeek = player.seekable }
        if layer.state == .bufferFinished, isPlaying != player.isPlaying {
            isPlaying = player.isPlaying
            wantsPlayback = isPlaying
        }
        updateCaption()
        updateSkipInterval()
        if Date().timeIntervalSince(lastSaved) >= 5 {
            captureProgress()
            lastSaved = .now
        }
    }

    func player(layer: KSPlayerLayer, finish error: Error?) {
        let currentSeek = seekID
        Task { @MainActor [weak self, weak layer] in
            guard let self, let layer else { return }
            if let candidate, candidate.layer === layer {
                handleLaneFailure(candidate, error: error)
                return
            }
            guard let active, active.layer === layer else { return }
            if error == nil && isReady {
                if seekID == currentSeek { finishPlayback(in: active) }
            } else {
                handleLaneFailure(active, error: error)
            }
        }
    }

    func player(layer: KSPlayerLayer, bufferedCount: Int, consumeTime: TimeInterval) {
        guard let lane = active?.layer === layer ? active : candidate,
              lane.layer === layer else { return }
        Self.playbackTrace.emitEvent("Buffer ready", id: lane.signpostID, "count=\(bufferedCount) elapsed=\(consumeTime)")
        if bufferedCount == 0 { lane.route.trace.mark(.bufferReady, count: Int(consumeTime * 1_000)) }
        if lane.ffmpeg && !lane.hasRead {
            lane.hasRead = true
            Task { @MainActor [weak self, weak lane] in
                guard let self, let lane else { return }
                advancePreparation(in: lane)
            }
        }
    }
}

extension PlayerPlaybackSession: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard pip === controller else { return }
        startingPiP = false
        isPiPActive = true
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        guard pip === controller else { return }
        startingPiP = false
        isPiPActive = false
        canUsePiP = controller.isPictureInPicturePossible
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError _: Error) {
        guard pip === controller else { return }
        startingPiP = false
        isPiPActive = false
        canUsePiP = controller.isPictureInPicturePossible
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completion: @escaping (Bool) -> Void) {
        completion(pip === controller && active != nil)
    }
}

struct PlayerVideoSurface: UIViewRepresentable {
    let video: UIView?

    func makeUIView(context _: Context) -> UIView {
        let container = UIView()
        container.clipsToBounds = true
        container.backgroundColor = .black
        return container
    }

    func updateUIView(_ container: UIView, context _: Context) {
        guard container.subviews.first !== video else { return }
        for subview in container.subviews { subview.removeFromSuperview() }
        guard let video else { return }
        video.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(video)
        NSLayoutConstraint.activate([
            video.topAnchor.constraint(equalTo: container.topAnchor),
            video.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            video.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            video.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        ])
    }
}
