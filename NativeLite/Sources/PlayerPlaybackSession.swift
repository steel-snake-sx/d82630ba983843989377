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
                  headers: NetworkManager.playbackHeaders(for: url, hint: source), container: link.playbackContainer)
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

    var isOffline: Bool { url.isFileURL }

    var initialVariant: PlaybackAlternative {
        let original = originalURL ?? url
        let existing = alternatives.first { $0.url == original && $0.voice == currentVoice && $0.quality == currentQuality }
        let source = currentSource ?? existing?.sourceName ?? (isOffline ? "Загрузка" : stop != nil && url.pathExtension != "m3u8" ? "Торрент" : nil)
        return PlaybackAlternative(
            id: existing?.id ?? "launch", title: existing?.title ?? source ?? title,
            url: original, voice: currentVoice, quality: currentQuality ?? context?.declaredQuality,
            subtitles: subtitles, source: source, preference: context?.variant, headers: headers,
            container: container ?? existing?.container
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
    @Published private(set) var audioTrackID: Int32?

    let subtitleModel = SubtitleModel()
    var onProgress: ((Double, Double) -> Void)?
    var onEnded: (() -> Void)?

    private final class Route {
        let url: URL
        let headers: [String: String]
        var stop: (() -> Void)?

        init(url: URL, headers: [String: String], stop: (() -> Void)? = nil) {
            self.url = url
            self.headers = headers
            self.stop = stop
        }

        func close() {
            let release = stop
            stop = nil
            release?()
        }
    }

    private final class Lane {
        let layer: KSPlayerLayer
        let route: Route
        let variant: PlaybackAlternative
        let ffmpeg: Bool
        let attempt: Int
        let signpostID: OSSignpostID
        var lastMetricsAt = 0.0
        var sawDisplay = false
        var ready = false
        var resume: PlayerResumeRecovery?
        var resumeSeekStarted = false
        var didEnd = false

        @MainActor init(layer: KSPlayerLayer, route: Route, variant: PlaybackAlternative, ffmpeg: Bool, attempt: Int) {
            self.layer = layer
            self.route = route
            self.variant = variant
            self.ffmpeg = ffmpeg
            self.attempt = attempt
            signpostID = PlayerPlaybackSession.playbackTrace.makeSignpostID()
        }
    }

    private let item: PlayerLaunchItem
    private var active: Lane?
    private var candidate: Lane?
    private var openTask: Task<Void, Never>?
    private var readyTask: Task<Void, Never>?
    private var resumeTimeout: Task<Void, Never>?
    private var candidateReadyTask: Task<Void, Never>?
    private var switchTimeout: Task<Void, Never>?
    private var subtitleTask: Task<Void, Never>?
    private var switchOrigin: (seconds: Double, wasPlaying: Bool)?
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
        variant = item.initialVariant
        super.init()
        times.current = PlayerUXRules.absoluteTime(item.position, duration: 0)
        speed = PlayerUXRules.speed(item.context?.startingSpeed ?? 100, adding: 0)
    }

    var audioTracks: [any MediaPlayerTrack] { active?.layer.player.tracks(mediaType: .audio) ?? [] }
    var continuityPreference: PlaybackVariantPreference? {
        if let updated = item.context?.liveAlternatives?.playerOptions.first(where: { $0.sameVariant(as: variant) }) {
            return updated.preference
        }
        return variant.preference
    }
    var requiresForeground: Bool {
        guard let route = active?.route, route.stop != nil else { return false }
        return Self.isTorrentRoute(route.url)
    }
    var isUsingOrStartingPiP: Bool { isPiPActive || startingPiP || pip?.isPictureInPictureActive == true }

    func start() {
        guard !didStart, !didClose else { return }
        didStart = true
        let route = Route(url: item.url, headers: variant.headers.isEmpty
                          ? NetworkManager.playbackHeaders(for: variant.url, hint: variant.title) : variant.headers, stop: item.stop)
        install(route: route, variant: variant, ffmpeg: Self.prefersFFmpeg(item.url, container: variant.container),
                resume: PlayerResumeRecovery(position: item.position))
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
        candidate = nil
        active = nil
        videoView = nil
        isReady = false
        isSwitching = false
        isPlaying = false
        isBuffering = false
        canSeek = false
        openTask?.cancel()
        readyTask?.cancel()
        resumeTimeout?.cancel()
        candidateReadyTask?.cancel()
        switchTimeout?.cancel()
        subtitleTask?.cancel()
        detachPiP()
        subtitleModel.selectedSubtitleInfo = nil
        subtitleModel.url = nil
        retire(closingCandidate, staged: true)
        retire(closingActive)
        if !didStart { item.stop?() }
    }

    func retry() {
        guard failure == .playback || failure == .resume, let old = active else { return }
        failure = nil
        let resume = PlayerResumeRecovery(position: old.resume?.position ?? times.current)
        install(route: old.route, variant: old.variant,
                ffmpeg: Self.prefersFFmpeg(old.route.url, container: old.variant.container), resume: resume)
    }

    func continueCurrent() {
        if failure == .selection { failure = nil }
    }

    func captureProgress() {
        guard isReady, !isSeeking, awaitingResumeTick == nil, times.duration >= 15, times.current >= 3 else { return }
        onProgress?(times.current, times.duration)
    }

    func togglePlayback() {
        guard let active, switchOrigin == nil else { return }
        if active.didEnd && canSeek {
            wantsPlayback = true
            seek(to: 0)
            return
        }
        wantsPlayback = !(isReady ? isPlaying : wantsPlayback)
        if wantsPlayback {
            if isReady { active.layer.play() }
        } else {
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

    func seek(to proposedTime: Double) {
        guard let active, canSeek, switchOrigin == nil else { return }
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
        lane.layer.seek(time: seekTime, autoPlay: false) { [weak self, weak lane] success in
            Task { @MainActor [weak self, weak lane] in
                guard let self, let lane, active === lane, seekID == id else { return }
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
                        return
                    }
                } else if let protected = awaitingResumeTick {
                    times.current = protected
                } else {
                    times.current = PlayerUXRules.absoluteTime(lane.layer.player.currentPlaybackTime, duration: times.duration)
                }
                if wantsPlayback { lane.layer.play() } else { lane.layer.pause() }
                _ = subtitleModel.subtitle(currentTime: times.current)
            }
        }
    }

    private func finishPlayback(in lane: Lane) {
        guard active === lane, isReady, !isSeeking, switchOrigin == nil, !lane.didEnd else { return }
        lane.didEnd = true
        awaitingResumeTick = nil
        isPlaying = false
        isBuffering = false
        wantsPlayback = false
        let duration = times.duration > 0 ? times.duration : lane.layer.player.duration
        if duration.isFinite, duration > 0 {
            times = Times(current: duration, duration: duration, buffered: duration)
            onProgress?(duration, duration)
        }
        lane.layer.pause()
        onEnded?()
    }

    func selectAudio(_ track: any MediaPlayerTrack) {
        guard let active, switchOrigin == nil else { return }
        let position = times.current
        active.layer.player.select(track: track)
        audioTrackID = track.trackID
        if canSeek { seek(to: position) }
    }

    func selectSubtitle(_ info: (any SubtitleInfo)? = nil, external: ExternalSubtitle? = nil) {
        preserveSubtitles = true
        externalSubtitle = external
        subtitleModel.selectedSubtitleInfo = info
        if let track = info as? any MediaPlayerTrack, let active {
            let position = times.current
            active.layer.player.select(track: track)
            if canSeek { seek(to: position) }
        }
        _ = subtitleModel.subtitle(currentTime: times.current)
    }

    func beginSwitch(to alternative: PlaybackAlternative) {
        guard isReady, !isSwitching, !isUsingOrStartingPiP, !item.isOffline,
              !alternative.sameVariant(as: variant) else { return }
        failure = nil
        isSwitching = true
        switchID = UUID()
        let id = switchID
        openTask = Task { @MainActor [weak self] in
            let route = await Self.openRoute(for: alternative)
            guard let self, !Task.isCancelled, switchID == id else { route?.close(); return }
            guard let route else { failSwitch(); return }
            let lane = makeLane(route: route, variant: alternative,
                                ffmpeg: Self.prefersFFmpeg(route.url, container: alternative.container), attempt: 0)
            candidate = lane
            lane.layer.prepareToPlay()
        }
        switchTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(35))
            guard let self, !Task.isCancelled, switchID == id else { return }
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
        candidateReadyTask?.cancel()
        switchTimeout?.cancel()
        if let candidate {
            Self.playbackTrace.emitEvent("Switch rollback", id: candidate.signpostID, "failed=\(failed)")
        }
        retire(candidate, staged: true)
        candidate = nil
        if switchOrigin?.wasPlaying == true { active?.layer.play() }
        switchOrigin = nil
        isSwitching = false
        if failed { failure = .selection }
        if restoreCommands { restoreRemoteState() }
    }

    private func beginHandoff(to lane: Lane) {
        guard isSwitching, candidate === lane else { return }
        if switchOrigin == nil {
            let oldTime = (isSeeking || awaitingResumeTick != nil)
                ? times.current : active?.layer.player.currentPlaybackTime ?? times.current
            switchOrigin = (oldTime.isFinite ? oldTime : times.current, wantsPlayback && isReady)
            captureProgress()
            active?.layer.pause()
            seekID = UUID()
            queuedSeek = nil
            isSeeking = false
        }
        let time = PlayerUXRules.absoluteTime(switchOrigin?.seconds ?? times.current, duration: lane.layer.player.duration)
        Self.playbackTrace.emitEvent("Switch seek", id: lane.signpostID, "position=\(time)")
        guard time > 0 else { completeHandoff(to: lane, at: 0); return }
        guard lane.layer.player.seekable else { failSwitch(); return }
        let id = switchID
        lane.layer.seek(time: time, autoPlay: false) { [weak self, weak lane] success in
            Task { @MainActor [weak self, weak lane] in
                guard let self, let lane, candidate === lane, switchID == id else { return }
                if success { completeHandoff(to: lane, at: time) } else { failSwitch() }
            }
        }
    }

    private func completeHandoff(to lane: Lane, at time: Double) {
        Self.playbackTrace.emitEvent("Switch committed", id: lane.signpostID, "position=\(time)")
        let desiredAudio = audioTracks.first { $0.trackID == audioTrackID || (audioTrackID == nil && $0.isEnabled) }
        let desiredText = subtitleModel.selectedSubtitleInfo?.name
        let desiredExternal = externalSubtitle
        wantsPlayback = switchOrigin?.wasPlaying ?? wantsPlayback
        switchOrigin = nil
        switchTimeout?.cancel()
        detachPiP()
        retire(active)
        active = lane
        candidate = nil
        variant = lane.variant
        failure = nil
        isSwitching = false
        if awaitingResumeTick != nil { awaitingResumeTick = time }
        times = makeTimes(for: lane, current: time, duration: lane.layer.player.duration)
        videoView = lane.layer.player.view
        adoptReadyLane(lane, embeddedName: desiredText, external: desiredExternal, audio: desiredAudio)
        restoreRemoteState()
    }

    private func install(route: Route, variant: PlaybackAlternative, ffmpeg: Bool, attempt: Int = 0,
                         resume: PlayerResumeRecovery? = nil) {
        detachPiP()
        readyTask?.cancel()
        resumeTimeout?.cancel()
        retire(active, keepRoute: true)
        isReady = false
        canSeek = false
        isBuffering = true
        isPlaying = false
        seekID = UUID()
        isSeeking = false
        queuedSeek = nil
        awaitingResumeTick = nil
        let lane = makeLane(route: route, variant: variant, ffmpeg: ffmpeg, attempt: attempt)
        lane.resume = resume
        active = lane
        videoView = lane.layer.player.view
        if let resume {
            times = Times(current: resume.position)
            // Bound a recovery lane even if KS never reports readiness/error.
            resumeTimeout = Task { @MainActor [weak self, weak lane] in
                try? await Task.sleep(for: .seconds(20))
                guard let self, let lane, !Task.isCancelled else { return }
                recoverResume(in: lane, afterSeekFailure: false)
            }
        }
        lane.layer.prepareToPlay()
    }

    private func makeLane(route: Route, variant: PlaybackAlternative, ffmpeg: Bool, attempt: Int) -> Lane {
        // The pin has global engine selectors. Choose the primary synchronously
        // at construction and let this session do a per-lane fallback instead
        // of racing both layers against a shared secondary engine.
        KSOptions.firstPlayerType = ffmpeg ? KSMEPlayer.self : KSAVPlayer.self
        KSOptions.secondPlayerType = nil
        let options = KSOptions()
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
        let layer = KSPlayerLayer(url: route.url, isAutoPlay: false, options: options, delegate: self)
        DebugDiagnosticsStore.log("Плеер", "engine=\(ffmpeg ? "KSMEPlayer" : "KSAVPlayer") urlHost=\(route.url.host ?? "file") ext=\(route.url.pathExtension)")
        let lane = Lane(layer: layer, route: route, variant: variant, ffmpeg: ffmpeg, attempt: attempt)
        let transport = route.url.isFileURL ? "file" : Self.isLoopback(route.url) ? "loopback" : "system"
        Self.playbackTrace.emitEvent("Open", id: lane.signpostID,
                                     "engine=\(ffmpeg ? "FFmpeg" : "AVPlayer", privacy: .public) transport=\(transport, privacy: .public) retry=\(attempt)")
        return lane
    }

    private func adoptReadyLane(_ lane: Lane, embeddedName: String?, external: ExternalSubtitle?, audio: (any MediaPlayerTrack)?) {
        isReady = true
        canSeek = lane.layer.player.seekable
        lane.layer.player.contentMode = isFilling ? .scaleAspectFill : .scaleAspectFit
        lane.layer.player.playbackRate = Float(speed) / 100
        if let audio {
            let matches = lane.layer.player.tracks(mediaType: .audio).filter { $0.name == audio.name && $0.language == audio.language }
            if matches.count == 1, let match = matches.first {
                lane.layer.player.select(track: match)
            }
        }
        audioTrackID = lane.layer.player.tracks(mediaType: .audio).first { $0.isEnabled }?.trackID
        setupSubtitles(in: lane, embeddedName: embeddedName, external: external)
        attachPiP(to: lane)
        if wantsPlayback { lane.layer.play() } else { lane.layer.pause() }
        isPlaying = wantsPlayback
        isBuffering = wantsPlayback && lane.layer.player.loadState != .playable
    }

    private func setupSubtitles(in lane: Lane, embeddedName: String?, external: ExternalSubtitle?) {
        subtitleTask?.cancel()
        subtitleModel.selectedSubtitleInfo = nil
        subtitleModel.url = lane.route.url
        let replacements = lane.variant.subtitles.filter { $0.label == external?.label }
        externalSubtitle = lane.variant.subtitles.first { $0 == external }
            ?? (replacements.count == 1 ? replacements.first : nil)
        subtitleTask = Task { @MainActor [weak self, weak lane] in
            // Some embedded tracks are not described until shortly after ready.
            try? await Task.sleep(for: .milliseconds(750))
            guard let self, let lane, !Task.isCancelled, active === lane,
                  let source = lane.layer.player.subtitleDataSouce else { return }
            subtitleModel.addSubtitle(dataSouce: source)
            if externalSubtitle == nil && subtitleModel.selectedSubtitleInfo == nil {
                let sameName = source.infos.filter { $0.name == embeddedName }
                if sameName.count == 1 {
                    subtitleModel.selectedSubtitleInfo = sameName.first
                } else if !preserveSubtitles && lane.layer.options.autoSelectEmbedSubtitle {
                    subtitleModel.selectedSubtitleInfo = source.infos.first { $0.isEnabled }
                }
            }
        }
    }

    private func prepareActive(_ lane: Lane) {
        guard active === lane, !isReady, !lane.resumeSeekStarted, failure == nil else { return }
        let duration = lane.layer.player.duration
        let target = lane.resume?.target(duration: duration) ?? 0
        times = makeTimes(for: lane, current: target, duration: duration)
        guard target > 0 else {
            completePreparation(in: lane, resumeTarget: nil)
            return
        }
        guard lane.layer.player.seekable else {
            recoverResume(in: lane, afterSeekFailure: true)
            return
        }

        lane.resumeSeekStarted = true
        resumeTimeout?.cancel()
        resumeTimeout = Task { @MainActor [weak self, weak lane] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, let lane, !Task.isCancelled else { return }
            recoverResume(in: lane, afterSeekFailure: true)
        }
        lane.layer.seek(time: target, autoPlay: false) { [weak self, weak lane] success in
            Task { @MainActor [weak self, weak lane] in
                guard let self, let lane, active === lane, lane.resume != nil, !isReady, failure == nil else { return }
                if success { completePreparation(in: lane, resumeTarget: target) }
                else { recoverResume(in: lane, afterSeekFailure: true) }
            }
        }
    }

    private func completePreparation(in lane: Lane, resumeTarget: Double?) {
        resumeTimeout?.cancel()
        lane.resume = nil
        awaitingResumeTick = resumeTarget
        adoptReadyLane(lane, embeddedName: subtitleModel.selectedSubtitleInfo?.name,
                       external: externalSubtitle, audio: nil)
        restoreRemoteState()
    }

    private func recoverResume(in lane: Lane, afterSeekFailure: Bool) {
        guard active === lane, !isReady, failure == nil, let resume = lane.resume else { return }
        resumeTimeout?.cancel()
        readyTask?.cancel()
        switch resume.retry(afterSeekFailure: afterSeekFailure) {
        case .reopenSameEngine?:
            // Never stack seeks on FFmpeg's single completion slot. A stale
            // completion belongs to the retired lane and cannot start playback.
            install(route: lane.route, variant: lane.variant, ffmpeg: lane.ffmpeg, attempt: lane.attempt,
                    resume: PlayerResumeRecovery(position: resume.position, stage: .sameEngineRetry))
        case .useAlternateEngine?:
            install(route: lane.route, variant: lane.variant, ffmpeg: !lane.ffmpeg, attempt: 1,
                    resume: PlayerResumeRecovery(position: resume.position, stage: .alternateEngine))
        case nil:
            isBuffering = false
            isPlaying = false
            times.current = resume.position
            failure = .resume
            lane.layer.pause()
            DebugDiagnosticsStore.log("Плеер", "resume failed after bounded recovery host=\(lane.route.url.host ?? "file")")
        }
    }

    private func waitForSeekRange(in lane: Lane, staging: Bool) {
        let expectedPosition = staging ? times.current : lane.resume?.position ?? 0
        if expectedPosition <= 0 || (!lane.ffmpeg && lane.layer.player.seekable) {
            if staging { beginHandoff(to: lane) } else { prepareActive(lane) }
            return
        }
        // AVPlayer may publish readyToPlay a little before its HLS seekable
        // time ranges. Don't reject a valid variant during that interval.
        let task = Task { @MainActor [weak self, weak lane] in
            guard let self, let lane else { return }
            // FFmpeg signals readiness just before its read operation starts.
            // After reopening FFmpeg, prefer a buffered sample to a fixed
            // delay as evidence that this decoder has entered its read loop.
            let waitForRead = lane.ffmpeg && lane.resume?.stage == .sameEngineRetry
            for _ in 0..<(lane.ffmpeg && !waitForRead ? 1 : 12) {
                try? await Task.sleep(for: .milliseconds(125))
                guard !Task.isCancelled, (staging ? candidate : active) === lane else { return }
                let player = lane.layer.player
                if player.seekable && (!waitForRead || player.loadState == .playable || player.playableTime > 0) { break }
            }
            if staging { beginHandoff(to: lane) } else { prepareActive(lane) }
        }
        if staging { candidateReadyTask = task } else { readyTask = task }
    }

    private func makeTimes(for lane: Lane, current: Double, duration: Double) -> Times {
        let duration = duration.isFinite && duration > 0 ? duration : 0
        return Times(current: PlayerUXRules.absoluteTime(current, duration: duration), duration: duration,
                     buffered: PlayerUXRules.absoluteTime(lane.layer.player.playableTime, duration: duration))
    }

    private func retire(_ lane: Lane?, keepRoute: Bool = false, staged: Bool = false) {
        guard let lane else { return }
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

    private static func openRoute(for alternative: PlaybackAlternative) async -> Route? {
        let url = alternative.url
        let hint = alternative.sourceName
        let headers = alternative.headers.isEmpty ? NetworkManager.playbackHeaders(for: url, hint: hint) : alternative.headers
        if StreamProxyServer.shouldProxy(url: url, sourceHint: hint) {
            let routedSession = RoutedNetworkCore.shared.playbackSession(for: url, sourceHint: hint)
            do {
                let proxy = try await StreamProxyServer.start(streamURL: url, sourceHint: hint, session: routedSession,
                                                              container: alternative.container)
                return Route(url: proxy.localMasterURL, headers: headers, stop: { proxy.stop() })
            } catch {
                // Do not bypass a selected network route when a staged stream
                // fails to obtain its loopback proxy.
                return nil
            }
        }
        return Route(url: url, headers: headers)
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
        guard trace.isEnabled else { return }
        let player = lane.layer.player
        let av = player as? KSAVPlayer
        let info = player.dynamicInfo
        if !lane.sawDisplay && (av?.playerLayer.isReadyForDisplay == true || (info?.displayFPS ?? 0) > 0) {
            lane.sawDisplay = true
            trace.emitEvent("Display observed", id: lane.signpostID)
        }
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
                    waitForSeekRange(in: candidate, staging: true)
                }
                return
            }
            guard let active, active.layer === layer else { return }
            switch state {
            case .readyToPlay where !active.ready:
                active.ready = true
                waitForSeekRange(in: active, staging: false)
            case .buffering, .bufferFinished:
                guard isReady, !active.didEnd else { return }
                isPlaying = true
                isBuffering = state == .buffering
                if switchOrigin == nil { wantsPlayback = true }
            case .paused:
                isPlaying = false
                isBuffering = false
                if isReady, switchOrigin == nil, !isSeeking { wantsPlayback = false }
            case .playedToTheEnd:
                if seekID == currentSeek { finishPlayback(in: active) }
            default: break
            }
        }
    }

    func player(layer: KSPlayerLayer, currentTime: TimeInterval, totalTime: TimeInterval) {
        guard let active, active.layer === layer, isReady, !active.didEnd, !isSeeking, switchOrigin == nil else { return }
        if let target = awaitingResumeTick {
            guard PlayerResumeRecovery.confirmsTick(currentTime, target: target) else { return }
            awaitingResumeTick = nil
        }
        let newTimes = makeTimes(for: active, current: currentTime, duration: totalTime)
        if times != newTimes { times = newTimes }
        samplePlayback(active, times: newTimes)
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
        _ = subtitleModel.subtitle(currentTime: times.current)
        if Date().timeIntervalSince(lastSaved) >= 5 {
            captureProgress()
            lastSaved = .now
        }
    }

    func player(layer: KSPlayerLayer, finish error: Error?) {
        let currentSeek = seekID
        Task { @MainActor [weak self, weak layer] in
            guard let self, let layer else { return }
            guard error != nil else {
                if let active, active.layer === layer, seekID == currentSeek { finishPlayback(in: active) }
                return
            }
            if let lane = candidate, lane.layer === layer {
                if lane.attempt == 0 {
                    retire(lane, keepRoute: true, staged: true)
                    candidateReadyTask?.cancel()
                    let alternate = makeLane(route: lane.route, variant: lane.variant, ffmpeg: !lane.ffmpeg, attempt: 1)
                    candidate = alternate
                    alternate.layer.prepareToPlay()
                } else {
                    failSwitch()
                }
            } else if let active, active.layer === layer {
                guard failure != .playback, failure != .resume else { return }
                if isSwitching {
                    // Do not let cancellation resume a failed engine or let
                    // a staged handoff race this decoder's recovery.
                    switchOrigin = nil
                    cancelSwitch()
                }
                if failure == .selection { failure = nil }
                if active.resume != nil {
                    recoverResume(in: active, afterSeekFailure: active.resumeSeekStarted)
                } else if active.attempt == 0 {
                    let resume = PlayerResumeRecovery(position: times.current, stage: .alternateEngine)
                    install(route: active.route, variant: active.variant, ffmpeg: !active.ffmpeg, attempt: 1, resume: resume)
                } else {
                    captureProgress()
                    isReady = false
                    canSeek = false
                    isPlaying = false
                    isBuffering = false
                    failure = .playback
                    DebugDiagnosticsStore.log("Плеер", "state=.error urlHost=\(active.route.url.host ?? "file")")
                }
            }
        }
    }

    func player(layer: KSPlayerLayer, bufferedCount: Int, consumeTime: TimeInterval) {
        let trace = Self.playbackTrace
        guard trace.isEnabled,
              let lane = active?.layer === layer ? active : candidate,
              lane.layer === layer else { return }
        trace.emitEvent("Buffer ready", id: lane.signpostID, "count=\(bufferedCount) elapsed=\(consumeTime)")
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
