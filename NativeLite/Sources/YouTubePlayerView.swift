import AVFoundation
import Combine
import KSPlayer
import SwiftUI

#if DEBUG
/// Uses the application's linked FFmpeg player, without linking a second
/// KSPlayer package product into the hosted test bundle.
@MainActor
enum OfflinePlaybackProbe {
    static func firstFrame(at url: URL) async throws -> StreamQuality.Resolution? {
        let options = KSOptions()
        options.hardwareDecode = false
        options.formatContextOptions["protocol_whitelist"] = "file,crypto,data"
        let player = KSMEPlayer(url: url, options: options)
        player.isMuted = true
        defer { player.shutdown() }
        player.prepareToPlay()
        player.play()
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            if let frame = await player.thumbnailImageAtCurrentTime() {
                return StreamQuality.Resolution(width: frame.width, height: frame.height)
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        return nil
    }
}
#endif

@MainActor
struct YouTubePlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @AppStorage(NextEpisodeSettings.legacyAutoplayKey) private var legacyAutoNext = true
    @AppStorage(NextEpisodeSettings.modeKey) private var nextModeValue = ""
    @AppStorage(NextEpisodeSettings.delayKey) private var autoNextDuration = 10
    @AppStorage("player-hide-controls-v1") private var autoHideControls = true
    @AppStorage(PlayerSideButtonAction.key) private var sideButtonAction = PlayerSideButtonAction.episodes
    @AppStorage(MediaSkipMode.key) private var mediaSkipMode = MediaSkipMode.manual
    @AppStorage(MediaSkipAccuracy.key) private var mediaSkipAccuracy = MediaSkipAccuracy.balanced
    @AppStorage(MediaSkipMode.endingKey) private var endingModeValue = ""
    @AppStorage(MediaSkipMode.openingDelayKey) private var openingSkipDelay = MediaSkipMode.defaultDelay
    @AppStorage(MediaSkipMode.endingDelayKey) private var endingSkipDelay = MediaSkipMode.defaultDelay
    @AppStorage(MediaSkipMode.recapKey) private var recapSkipMode = MediaSkipMode.manual
    @AppStorage(MediaSkipMode.creditsKey) private var creditsSkipMode = MediaSkipMode.manual
    @AppStorage(MediaSkipMode.recapDelayKey) private var recapSkipDelay = MediaSkipMode.defaultDelay
    @AppStorage(MediaSkipMode.creditsDelayKey) private var creditsSkipDelay = MediaSkipMode.defaultDelay
    @AppStorage(ExternalSubtitleLanguage.key) private var subtitleLanguage = ExternalSubtitleLanguage.any
    @AppStorage(ExternalSubtitleLanguage.autoSearchKey) private var autoSearchExternalSubtitles = false
    @AppStorage(DisplayQualitySettings.storageKey) private var qualityFilterData = Data()
    @State private var qualitySettings = DisplayQualitySettings.load()
    @State private var showsHiddenQuality = false

    let item: PlayerLaunchItem
    let session: URLSession
    let switchEpisode: (@escaping () -> Void) -> Void
    let reportProgress: (Double, Double) -> Void
    let reportVariantProgress: ((Double, Double, PlaybackVariantPreference?) -> Void)?

    @StateObject private var playback: PlayerPlaybackSession
    @ObservedObject private var liveAlternatives: PlaybackAlternatives
    @StateObject private var playerRotation: PlayerOrientation
    private let sharesRotation: Bool
    @State private var controlsVisible = true
    @State private var screenLocked = false
    @State private var sheet: Panel?
    @State private var queuedPanel: Panel?
    @State private var showsPlayerSheet = false
    @State private var showFineSpeed = false
    @State private var showQualityPicker = false
    @State private var presentedVideoSize: CGSize = .zero
    @State private var hlsResolutions: [StreamQuality.Resolution] = []
    @State private var hlsLimit: StreamQuality.Resolution?
    @State private var inspectedHLS = false
    @State private var scrubTime: Double?
    @State private var hideTask: Task<Void, Never>?
    @State private var feedbackTask: Task<Void, Never>?
    @State private var seekFeedback: Int?
    @State private var reachedEnd = false
    @State private var nextCountdown: Int?
    @State private var nextTask: Task<Void, Never>?
    @State private var switchingEpisode = false
    @State private var episodeRequest: PlayerEpisodeRequest?
    @State private var episodeFallback: EpisodeFallback?
    @State private var episodeError: String?
    @State private var subtitleLookup: Task<Void, Never>?
    @State private var subtitleLookupEmpty = false
    @State private var subtitleLookupUnavailable = false
    @State private var unavailableSubtitle: ExternalSubtitle?
    @State private var subtitleLoadAttempt = 0
    @State private var searchedSubtitleVariant: String?
    @State private var subtitleLanguageOverride: ExternalSubtitleLanguage?
    @State private var videoZoom: PlayerZoom?
    @GestureState private var pinch: MagnifyGesture.Value?

    private enum Panel: String, Identifiable {
        case settings, sources, quality, subtitles, episodes, episodeSources
        var id: Self { self }
    }

    private struct EpisodeFallback {
        let entries: [DetailVariant]
        let select: (DetailVariant) -> Void
    }

    private struct SkipLookupKey: Equatable {
        let variant: String
        let milliseconds: Int64
        let reference: MediaSkipMetadata?
    }

    private struct SubtitleLoadKey: Equatable {
        let selection: ExternalSubtitle?
        let attempt: Int
    }

    init(item: PlayerLaunchItem,
         session: URLSession,
         switchEpisode: @escaping (@escaping () -> Void) -> Void,
         rotation: PlayerOrientation? = nil,
         reportVariantProgress: ((Double, Double, PlaybackVariantPreference?) -> Void)? = nil,
         reportProgress: @escaping (Double, Double) -> Void) {
        self.item = item
        self.session = session
        self.switchEpisode = switchEpisode
        self.reportVariantProgress = reportVariantProgress
        self.reportProgress = reportProgress
        sharesRotation = rotation != nil
        _playerRotation = StateObject(wrappedValue: rotation ?? PlayerOrientation())
        _playback = StateObject(wrappedValue: PlayerPlaybackSession(item: item))
        _liveAlternatives = ObservedObject(wrappedValue: item.context?.liveAlternatives ?? PlaybackAlternatives())
    }

    var body: some View {
        playerSheets
            .onChange(of: skipPreferences, initial: true) { _, value in playback.setSkipPreferences(value) }
            .onChange(of: canAutomateSkip, initial: true) { _, active in playback.setSkipAutomationActive(active) }
            .alert("Не удалось открыть выбранный поток", isPresented: switchFailed) {
                Button("Вернуться к прежнему", role: .cancel) { playback.continueCurrent() }
            } message: {
                Text("Исходный поток остался доступен.")
            }
            .alert("Не удалось открыть серию", isPresented: Binding(
                get: { episodeError != nil }, set: { if !$0 { episodeError = nil } }
            )) {
                Button("OK", role: .cancel) { episodeError = nil }
            } message: { Text(episodeError ?? "") }
    }

    private var playerTasks: some View {
        episodeEvents
            .task(id: SubtitleLoadKey(selection: playback.externalSubtitle, attempt: subtitleLoadAttempt)) {
                await showExternalSubtitle(playback.externalSubtitle)
            }
            .task(id: skipLookupKey, priority: .utility) {
                if let key = skipLookupKey { await findSkipSegments(key) }
            }
            .task(id: activeItemID) {
                presentedVideoSize = .zero
                guard let media = playback.activePlayerItem else { return }
                for await size in media.publisher(for: \.presentationSize, options: [.initial, .new]).values {
                    guard !Task.isCancelled, playback.activePlayerItem === media else { return }
                    presentedVideoSize = size
                }
            }
            .onChange(of: activeItemID) {
                hlsResolutions = []
                hlsLimit = nil
                inspectedHLS = false
            }
            .onChange(of: playback.isSwitching) { _, switching in
                if switching { cancelSubtitleLookup() }
            }
            .onChange(of: automaticSubtitleVariant, initial: true) { _, id in
                if id != nil { findSubtitles(automatic: true) }
            }
            .onChange(of: selectedSubtitleLanguage) {
                cancelSubtitleLookup()
                searchedSubtitleVariant = nil
                playback.installMatchingSubtitles([], for: playback.variant)
                if sheet == .subtitles { findSubtitles() }
            }
            .task(id: prefetchPreference, priority: .utility) {
                guard let preference = prefetchPreference,
                      let prefetch = item.context?.prefetchNext else { return }
                await prefetch(preference)
            }
    }

    private var playerSheets: some View {
        playerTasks
            .onChange(of: qualityFilterData) { _, _ in
                qualitySettings = DisplayQualitySettings.load()
                showsHiddenQuality = false
            }
            .sheet(item: $sheet, onDismiss: {
                showsPlayerSheet = false
                if queuedPanel == .quality {
                    showsHiddenQuality = false
                    showQualityPicker = true
                } else if let queuedPanel {
                    sheet = queuedPanel
                } else if episodeFallback != nil && sheet == nil {
                    episodeFallback = nil
                    episodeRequest?.cancel()
                    episodeRequest = nil
                }
                queuedPanel = nil
            }) { panel in
                panelView(panel).presentationCompactAdaptation(.none)
                    .onAppear { showsPlayerSheet = true }
            }
    }

    private var skipPreferences: MediaSkipPreferences {
        .init(openingMode: mediaSkipMode, endingMode: MediaSkipMode(rawValue: endingModeValue) ?? mediaSkipMode,
              openingDelay: openingSkipDelay, endingDelay: endingSkipDelay, accuracy: mediaSkipAccuracy,
              recapMode: recapSkipMode, creditsMode: creditsSkipMode, recapDelay: recapSkipDelay, creditsDelay: creditsSkipDelay)
    }

    private var skipReference: PlaybackAlternative? {
        let candidates = (item.alternatives + liveAlternatives.playerOptions).filter { $0.skipMetadata != nil }
        guard let first = candidates.first?.skipMetadata,
              candidates.allSatisfy({ source in
                  guard let metadata = source.skipMetadata else { return false }
                  return metadata.provider == first.provider && metadata.episodeID == first.episodeID &&
                      metadata.referenceDuration == first.referenceDuration && metadata.intervals == first.intervals
              }) else { return nil }
        return candidates.first(where: { $0.url == playback.variant.url && $0.headers == playback.variant.headers })
            ?? candidates.min(by: { ($0.height ?? Int.max) < ($1.height ?? Int.max) })
    }

    private var skipLookupKey: SkipLookupKey? {
        let candidate = skipReference
        let reference = candidate?.skipMetadata
        let sharedStream = candidate?.url == playback.variant.url && candidate?.headers == playback.variant.headers
        guard playback.canUseReferenceSkipSegments,
               sharedStream || (skipPreferences.usesExternalSegments && (reference != nil ||
                   item.context?.metadataLookup != nil || item.context?.subtitleVideo.flatMap(SkipDBSource.Target.init) != nil)),
               let milliseconds = ReferenceSkipSegment.Evidence.milliseconds(playback.times.duration),
               milliseconds > 0 else { return nil }
        return .init(variant: playback.variant.id, milliseconds: milliseconds, reference: reference)
    }

    private func findSkipSegments(_ key: SkipLookupKey) async {
        let source = playback.variant
        let duration = Double(key.milliseconds) / 1000
        if let reference = skipReference, reference.skipMetadata == key.reference {
            await playback.verifyReferenceSkipSegments(reference, for: source, duration: duration)
            return
        }
        guard let context = item.context else { return }
        let direct = context.subtitleVideo.flatMap(SkipDBSource.Target.init)
        let isAnime = PlaybackDiscoveryTarget.isReleaseCard(context.item) || context.item.anime == true
        let plan = if isAnime || direct == nil { await context.metadataLookup?.load(session: session) }
                   else { nil as PlaybackDiscoveryPlan? }
        guard !Task.isCancelled, skipLookupKey == key else { return }
        let release = plan?.release
        let skipTarget = direct ?? plan?.subtitleVideos.compactMap(SkipDBSource.Target.init).first
        async let aniSkip: [ReferenceSkipSegment] = {
            guard let release else { return [] }
            return (try? await AniSkipSource(session: session).segments(for: release, duration: duration)) ?? []
        }()
        async let skipDB: [ReferenceSkipSegment] = {
            guard let skipTarget else { return [] }
            return (try? await SkipDBSource(session: session).segments(for: skipTarget, milliseconds: key.milliseconds)) ?? []
        }()
        let (anime, general) = await (aniSkip, skipDB)
        guard !Task.isCancelled, skipLookupKey == key else { return }
        DebugDiagnosticsStore.log("Пропуск", "AniSkip=\(anime.count) SkipDB=\(general.count) evidence=duration-only")
    }

    private var nextMode: MediaSkipMode { NextEpisodeSettings.mode(nextModeValue, fallback: legacyAutoNext) }
    private var autoNext: Bool { nextMode.automaticDelay(autoNextDuration) != nil }
    private var canAutomateSkip: Bool { scenePhase == .active && scrubTime == nil && !screenLocked && sheet == nil }
    private var prefetchPreference: PlaybackVariantPreference? {
        guard autoNext, scenePhase == .active, playback.isNearEnd, playback.isReady,
              playback.isPlaying, !playback.isBuffering, !playback.isSwitching, !switchingEpisode else { return nil }
        return playback.continuityPreference
    }

    private var switchFailed: Binding<Bool> {
        Binding(
            get: { playback.failure == .selection },
            set: { if !$0 { playback.continueCurrent() } }
        )
    }

    private var playerCanvas: some View {
        GeometryReader { safeArea in
            GeometryReader { geometry in
                let turns = playerRotation.quarterTurns
                let layout = PlayerViewport.size(geometry.size, rotatedBy: turns)
                let landscape = playerRotation.direction.isLandscape
                let safe = PlayerViewport.insets(safeArea.safeAreaInsets, rotatedBy: turns)
                let video = presentedVideoSize.width > 0 && presentedVideoSize.height > 0
                    ? presentedVideoSize : playback.presentationSize
                let zoom = PlayerZoom.Geometry(viewport: layout, video: video, landscape: layout.width > layout.height)
                videoStage(landscape: landscape, width: max(0, layout.width - safe.leading - safe.trailing), safe: safe, zoom: zoom)
                .frame(width: layout.width, height: layout.height)
                .rotationEffect(.degrees(Double(turns) * 90))
                .frame(width: geometry.size.width, height: geometry.size.height)
            }
            .ignoresSafeArea(.container, edges: .all)
        }
        .background(Color.black.ignoresSafeArea())
        .background(PlayerSceneProbe { playerRotation.attach(to: $0) }.allowsHitTesting(false))
        .statusBarHidden(true)
        .persistentSystemOverlays(playerRotation.direction.isLandscape ? .hidden : .visible)
    }

    private var playbackLifecycle: some View {
        playerCanvas
            .onAppear(perform: startPlayback)
            .onDisappear(perform: stopPlayback)
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    startCountdown()
                    return
                }
                playback.captureProgress()
                suspendCountdown()
                if phase == .background {
                    playback.cancelSwitch()
                    if playback.requiresForeground && !playback.isUsingOrStartingPiP { dismiss() }
                }
            }
    }

    private var playerEvents: some View {
        playbackLifecycle
            .onChange(of: playback.isPlaying) { _, playing in
                if playing { scheduleHide() }
                else if !screenLocked { showControls() }
            }
            .onChange(of: playback.isBuffering) { _, buffering in
                if buffering { hideTask?.cancel() } else { scheduleHide() }
            }
            .onChange(of: voiceOver) { _, enabled in
                if enabled { showControls() } else { scheduleHide() }
            }
            .onChange(of: autoHideControls) { _, enabled in
                if enabled { scheduleHide() } else { showControls() }
            }
            .onChange(of: playback.isSwitching) { _, switching in
                if switching { cancelCountdown(); showControls() }
                else { scheduleHide(); startCountdown() }
            }
            .onChange(of: playerRotation.direction.isLandscape) { videoZoom = nil }
    }

    private var episodeEvents: some View {
        playerEvents
            .onChange(of: nextMode) {
                suspendCountdown()
                startCountdown()
            }
            .onChange(of: autoNextDuration) {
                suspendCountdown()
                startCountdown()
            }
            .onChange(of: playback.isPiPActive) { _, active in
                if active { suspendCountdown() } else { startCountdown() }
            }
            .onChange(of: sheet) { _, value in
                if value == nil { scheduleHide(); startCountdown() }
                else { hideTask?.cancel(); suspendCountdown() }
            }
            .onChange(of: showFineSpeed) { _, visible in
                if visible { hideTask?.cancel(); suspendCountdown() }
                else { scheduleHide(); startCountdown() }
            }
            .onChange(of: showQualityPicker) { _, visible in
                if visible { hideTask?.cancel(); suspendCountdown() }
                else { scheduleHide(); startCountdown() }
            }
    }

    private func startPlayback() {
        if !sharesRotation { playerRotation.start() }
        let reportVariantProgress = self.reportVariantProgress
        let reportProgress = self.reportProgress
        playback.onProgress = { [weak playback] time, duration in
            if let reportVariantProgress { reportVariantProgress(time, duration, playback?.continuityPreference) }
            else { reportProgress(time, duration) }
        }
        playback.onEnded = {
            reachedEnd = true
            showControls()
            startCountdown()
        }
        playback.start()
    }

    private func stopPlayback() {
        hideTask?.cancel()
        feedbackTask?.cancel()
        nextTask?.cancel()
        episodeRequest?.cancel()
        cancelSubtitleLookup()
        if let lookup = item.context?.metadataLookup { Task { await lookup.cancel() } }
        if !sharesRotation { playerRotation.stop() }
        playback.close()
    }

    private func videoStage(landscape: Bool, width: CGFloat, safe: EdgeInsets, zoom: PlayerZoom.Geometry) -> some View {
        let transform = videoTransform(in: zoom, pinch: screenLocked ? nil : pinch)
        return ZStack {
            PlayerVideoSurface(video: playback.videoView)
                .frame(width: zoom.fitted.width, height: zoom.fitted.height)
                .overlay {
                    if let renderer = playback.assSubtitle {
                        ASSSubtitleOverlay(renderer: renderer, time: playback.times.current - playback.subtitleDelay)
                    }
                }
                .scaleEffect(transform.scale)
                .offset(transform.offset)
                .accessibilityHidden(true)
            gestureSurface
            PlayerSubtitleOverlay(model: playback.subtitleModel, external: playback.externalCaption,
                                  padding: (controlsVisible && !screenLocked ? 92 : 18) + safe.bottom)
                .padding(.leading, safe.leading)
                .padding(.trailing, safe.trailing)
                .allowsHitTesting(false)
            if let seekFeedback {
                HStack {
                    if seekFeedback > 0 { Spacer() }
                    Label(playerSeekLabel(seekFeedback), systemImage: seekFeedback < 0 ? "gobackward.10" : "goforward.10")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .padding(10)
                        .background(.black.opacity(0.55), in: Capsule())
                        .padding(.horizontal, landscape ? 88 : 22)
                    if seekFeedback < 0 { Spacer() }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .transition(.opacity)
            }
            if playback.failure == .playback || playback.failure == .resume {
                failureView
            } else if controlsVisible {
                if screenLocked {
                    unlockControl.padding(safe)
                } else {
                    controls(landscape: landscape, width: width)
                        .padding(safe)
                        .transition(.opacity)
                }
            } else if playback.isBuffering {
                ProgressView().tint(.white).allowsHitTesting(false)
                    .accessibilityLabel("Буферизация")
            }
            if !screenLocked, playback.failure != .playback, playback.failure != .resume {
                let content = CGRect(x: safe.leading, y: safe.top,
                                     width: max(0, zoom.viewport.width - safe.leading - safe.trailing),
                                     height: max(0, zoom.viewport.height - safe.top - safe.bottom))
                let target = PlayerUXRules.transportTarget(in: content)
                playbackTarget.position(x: target.midX, y: target.midY)
            }
            if !switchingEpisode && (nextCountdown != nil || !screenLocked && reachedEnd && hasNextEpisode && nextMode == .manual) {
                nextPrompt(nextCountdown)
            } else if let interval = playback.skipInterval, !screenLocked, !playback.isSwitching {
                HStack(spacing: 8) {
                    Button {
                        playback.skipCurrentInterval()
                    } label: {
                        Label(playback.skipCountdown.map { "\(interval.kind.action) · \($0) с" } ?? interval.kind.action,
                              systemImage: "forward.end")
                    }
                    if playback.skipCountdown != nil {
                        Button("Отмена", systemImage: "xmark") { playback.cancelAutomaticSkip() }
                            .labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(.black.opacity(0.72), in: Capsule())
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(.trailing, safe.trailing + 16)
                .padding(.bottom, safe.bottom + (controlsVisible ? 112 : 24))
            }
            if playback.isSwitching {
                switchingPrompt.padding(safe)
            } else if switchingEpisode {
                openingEpisodePrompt.padding(safe)
            }
        }
        .frame(width: zoom.viewport.width, height: zoom.viewport.height)
        .simultaneousGesture(viewportGestures(zoom: zoom, safe: safe))
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .clipped()
    }

    private func videoTransform(in geometry: PlayerZoom.Geometry, pinch: MagnifyGesture.Value?) -> PlayerZoom {
        let initial = geometry.clamped(videoZoom ?? PlayerZoom(scale: playback.isFilling ? geometry.fillScale : 1))
        guard let pinch else { return initial }
        let firstFill = videoZoom == nil && !playback.isFilling && geometry.fillScale > 1.02
        let amount = firstFill ? min(pinch.magnification, geometry.fillScale) : pinch.magnification
        return geometry.magnify(initial, by: amount, at: CGPoint(x: pinch.startAnchor.x, y: pinch.startAnchor.y))
    }

    private func finishPinch(_ pinch: MagnifyGesture.Value, in geometry: PlayerZoom.Geometry) {
        let transform = videoTransform(in: geometry, pinch: pinch)
        let result = geometry.settled(transform, by: pinch.magnification,
                                      wasFit: videoZoom == nil && !playback.isFilling,
                                      wasFill: videoZoom == nil && playback.isFilling)
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
            switch result {
            case .fit, .fill:
                videoZoom = nil
                playback.setFill(result == .fill)
            case .detail(let zoom):
                videoZoom = zoom
            }
        }
    }

    private var gestureSurface: some View {
        GeometryReader { geometry in
            Rectangle().fill(.clear).contentShape(Rectangle())
                .gesture(playerTaps(midX: geometry.size.width / 2) { step in
                    if !screenLocked, let seekFeedback, (seekFeedback > 0) == (step > 0) {
                        skip(step)
                    } else {
                        toggleControls()
                    }
                })
        }
        .accessibilityHidden(true)
    }

    private func playerTaps(midX: CGFloat, singleTap: @escaping (Int) -> Void) -> some Gesture {
        SpatialTapGesture(count: 2).exclusively(before: SpatialTapGesture()).onEnded { tap in
            switch tap {
            case .first(let value):
                if !screenLocked { skip(value.location.x < midX ? -10 : 10) }
            case .second(let value):
                singleTap(value.location.x < midX ? -10 : 10)
            }
        }
    }

    private func viewportGestures(zoom: PlayerZoom.Geometry, safe: EdgeInsets) -> some Gesture {
        // Both fingers may land over controls, so the stage owns the pinch.
        // Combining it with the drag prevents a vertical pinch from rotating.
        MagnifyGesture().simultaneously(with: DragGesture(minimumDistance: 26))
            .updating($pinch) { value, pinch, _ in
                if let value = value.first { pinch = value }
            }
            .onChanged { _ in hideTask?.cancel() }
            .onEnded { value in
                defer { scheduleHide() }
                guard !screenLocked else { return }
                if let pinch = value.first {
                    finishPinch(pinch, in: zoom)
                    return
                }
                guard let drag = value.second, abs(drag.translation.height) > 42,
                      abs(drag.translation.height) > 1.45 * abs(drag.translation.width) else { return }
                if controlsVisible {
                    // Reserve the top controls and the whole scrubber/footer.
                    let start = drag.startLocation.y
                    guard scrubTime == nil, start > safe.top + 68,
                          start < zoom.viewport.height - safe.bottom - 120 else { return }
                }
                playerRotation.setLandscape(drag.translation.height < 0)
            }
    }

    private func controls(landscape: Bool, width: CGFloat) -> some View {
        let gutter: CGFloat = landscape ? 18 : 8
        return ZStack {
            transport
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            if playback.isBuffering {
                ProgressView().tint(.white).offset(y: PlayerUXRules.transportTargetSize * 0.8)
                    .allowsHitTesting(false)
                    .accessibilityLabel("Буферизация")
            }

            speedCapsule
                .padding(.leading, gutter + (landscape ? 8 : 1))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)

            VStack(spacing: 0) {
                topBar(width: width, landscape: landscape)
                    .background(alignment: .top) {
                        LinearGradient(colors: [.black.opacity(0.66), .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: 68)
                            .allowsHitTesting(false)
                    }
                Spacer(minLength: 0)
                bottomBar(landscape: landscape)
            }
            .padding(.horizontal, gutter)
        }
    }

    private func topBar(width: CGFloat, landscape: Bool) -> some View {
        HStack(alignment: .top, spacing: landscape ? 7 : 0) {
            icon("chevron.down", label: "Закрыть плеер") {
                cancelCountdown()
                playback.captureProgress()
                dismiss()
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.subheadline.weight(.bold)).lineLimit(1)
                if let label = item.subtitle ?? playback.variant.voice {
                    Text(label).font(.caption2).foregroundStyle(.white.opacity(0.85)).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .layoutPriority(1)

            if hasNextEpisode && (landscape || width >= 390) {
                icon(autoNext ? "play.rectangle.fill" : "play.rectangle",
                     label: autoNext ? "Выключить автопереход" : "Включить автопереход") {
                    if autoNext { cancelCountdown(); nextModeValue = MediaSkipMode.off.rawValue }
                    else { nextModeValue = MediaSkipMode.countdown.rawValue }
                }
            }
            if landscape || width >= 350 {
                PlayerSubtitleButton(model: playback.subtitleModel,
                                     hasOtherTracks: !playback.nativeSubtitles.isEmpty || !playback.variant.subtitles.isEmpty ||
                                     !playback.matchedSubtitles.isEmpty || canFindSubtitles) {
                    sheet = .subtitles
                }
            }
            qualityControl
            if playback.canUsePiP {
                icon(playback.isPiPActive ? "pip.exit" : "pip.enter", label: "Картинка в картинке") {
                    playback.togglePiP()
                    scheduleHide()
                }
            }
            VStack(spacing: 0) {
                icon("gearshape", label: "Параметры плеера", size: 18) { sheet = .settings }
                Button { showFineSpeed = true } label: {
                    Text(speedText(playback.speed))
                        .font(.caption.weight(.bold).monospacedDigit())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Точная скорость: \(speedText(playback.speed))")
                .accessibilityIdentifier("ux-speed-open")
                .popover(isPresented: $showFineSpeed, arrowEdge: .trailing) {
                    PlayerSpeedCard(playback: playback)
                        .presentationCompactAdaptation(landscape ? .popover : .sheet)
                        .presentationSizing(.fitted)
                }
            }
        }
    }

    private var transport: some View {
        HStack(spacing: 24) {
            sideTransport(next: false)
            Color.clear
                .frame(width: PlayerUXRules.transportTargetSize, height: PlayerUXRules.transportTargetSize)
                .allowsHitTesting(false)
            sideTransport(next: true)
        }
    }

    // Keep the same recognizer when the surrounding controls animate in or out.
    private var playbackTarget: some View {
        Color.clear
            .frame(width: PlayerUXRules.transportTargetSize, height: PlayerUXRules.transportTargetSize)
            .overlay {
                if controlsVisible {
                    Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 29, weight: .semibold))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.black.opacity(0.60), in: Circle())
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
            .gesture(playerTaps(midX: PlayerUXRules.transportTargetSize / 2) { _ in togglePlayback() })
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(playback.isPlaying ? "Пауза" : "Воспроизвести")
            .accessibilityIdentifier("ux-player-toggle-playback")
            .accessibilityAction { togglePlayback() }
    }

    private func togglePlayback() {
        cancelCountdown()
        playback.togglePlayback()
        scheduleHide()
    }

    @ViewBuilder private func sideTransport(next: Bool) -> some View {
        if sideButtonAction.forPlayback(hasEpisodes: hasEpisodes) == .episodes {
            icon(next ? "forward.end.fill" : "backward.end.fill",
                 label: next ? "Следующая серия" : "Предыдущая серия", size: 21) {
                stepEpisode(next: next)
            }
            .accessibilityIdentifier(next ? "ux-player-side-next" : "ux-player-side-previous")
            .disabled(!(next ? hasNextEpisode : hasPreviousEpisode) || switchingEpisode || playback.isSwitching ||
                      playback.isUsingOrStartingPiP)
        } else {
            icon(next ? "goforward.10" : "gobackward.10",
                 label: next ? "Вперёд 10 секунд" : "Назад 10 секунд", size: 21) {
                skip(next ? 10 : -10)
            }
            .accessibilityIdentifier(next ? "ux-player-side-forward" : "ux-player-side-back")
            .disabled(!playback.canSeek)
        }
    }

    private var speedCapsule: some View {
        let height: CGFloat = 44
        return VStack(spacing: 0) {
            speedStep("plus", label: "Ускорить на 0,25", amount: 25, height: height)
            Button {
                playback.setSpeed(100)
                scheduleHide()
            } label: {
                Text(speedText(playback.speed)).font(.caption2.weight(.bold).monospacedDigit())
                    .frame(width: 44, height: height).contentShape(Rectangle())
            }
            .accessibilityLabel("Сбросить скорость: \(speedText(playback.speed))")
            .accessibilityIdentifier("ux-speed-rail-value")
            speedStep("minus", label: "Замедлить на 0,25", amount: -25, height: height)
        }
        .background(.black.opacity(0.57), in: Capsule())
    }

    private func speedStep(_ name: String, label: String, amount: Int, height: CGFloat) -> some View {
        Button {
            playback.setSpeed(PlayerUXRules.speed(playback.speed, adding: amount))
            scheduleHide()
        } label: {
            Image(systemName: name).font(.system(size: 13, weight: .semibold))
                .frame(width: 44, height: height).contentShape(Rectangle())
        }
        .accessibilityLabel(label)
        .accessibilityIdentifier(amount > 0 ? "ux-speed-rail-plus" : "ux-speed-rail-minus")
        .disabled(PlayerUXRules.speed(playback.speed, adding: amount) == playback.speed)
    }

    private func bottomBar(landscape: Bool) -> some View {
        VStack(spacing: 0) {
            PlayerTimelineControls(timeline: playback.timeline, landscape: landscape, canSeek: playback.canSeek && !playback.isSwitching,
                                   scrubTime: scrubTime, change: { time in
                scrubTime = time
                suspendCountdown()
                hideTask?.cancel()
            }, finish: { time in
                reachedEnd = false
                scrubTime = nil
                playback.seek(to: time)
                scheduleHide()
            }) {
                icon(playerRotation.direction.isLandscape ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                     label: orientationLabel, size: 14) { toggleOrientation() }
                    .accessibilityIdentifier("ux-player-rotate")
            }
            HStack(spacing: 0) {
                if canPickSource {
                    Button { sheet = .sources } label: {
                        HStack(spacing: 4) {
                            Text(sourceLine).lineLimit(1)
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .medium))
                        }
                        .padding(.horizontal, 6)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Источник: \(sourceLine)")
                } else {
                    Text(sourceLine).lineLimit(1).padding(.leading, 6)
                }
                Spacer(minLength: 5)
                if !episodes.isEmpty {
                    Button { sheet = .episodes } label: {
                        Label("Серии", systemImage: "list.bullet")
                            .labelStyle(.titleAndIcon).lineLimit(1)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                }
            }
            .foregroundStyle(.white.opacity(0.92))
            .font(.caption2.weight(.medium))
            .frame(height: landscape ? 36 : 31)
        }
    }

    private var failureView: some View {
        VStack(spacing: 7) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            Text(playback.failure == .resume ? "Не удалось продолжить с сохранённой позиции" : "Не удалось открыть поток")
                .font(.subheadline.weight(.semibold))
                .multilineTextAlignment(.center)
            HStack(spacing: 14) {
                Button("Повторить") { playback.retry() }
                Button("Закрыть") { dismiss() }
            }
            .buttonStyle(.bordered)
            .tint(.white)
        }
        .padding(14)
        .background(.black.opacity(0.9), in: RoundedRectangle(cornerRadius: 14))
    }

    private var switchingPrompt: some View {
        VStack {
            HStack(spacing: 8) {
                ProgressView().tint(.white)
                Text("Открываем источник…").font(.caption.weight(.medium))
                Button("Отмена") { playback.cancelSwitch() }.font(.caption.weight(.semibold))
                    .frame(minHeight: 44)
            }
            .padding(.horizontal, 10)
            .background(.black.opacity(0.84), in: Capsule())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, 46)
    }

    private var openingEpisodePrompt: some View {
        HStack(spacing: 8) {
            ProgressView().tint(.white)
            Text("Открываем серию…").font(.caption.weight(.medium))
            Button("Отмена") {
                episodeRequest?.cancel()
                episodeRequest = nil
                switchingEpisode = false
            }
            .font(.caption.weight(.semibold))
            .frame(minHeight: 44)
        }
        .padding(.horizontal, 10)
        .background(.black.opacity(0.84), in: Capsule())
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, 46)
    }

    private var unlockControl: some View {
        VStack {
            HStack {
                Spacer()
                Button {
                    screenLocked = false
                    scheduleHide()
                } label: {
                    Label("Разблокировать", systemImage: "lock.fill")
                        .font(.caption.weight(.semibold)).padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .background(.black.opacity(0.74), in: Capsule())
                }
            }
            Spacer()
        }
        .padding(10)
    }

    private func nextPrompt(_ seconds: Int?) -> some View {
        VStack(spacing: 5) {
            Text(seconds.map { "Следующая серия через \($0) с" } ?? "Следующая серия")
                .font(.subheadline.weight(.semibold))
            HStack {
                Button("Отмена") { cancelCountdown() }
                Button("Смотреть") { stepEpisode(next: true) }
            }
            .buttonStyle(.bordered)
            .tint(.white)
        }
        .padding(12)
        .background(.black.opacity(0.9), in: RoundedRectangle(cornerRadius: 14))
    }

    private func icon(_ name: String, label: String, size: CGFloat = 16, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: size, weight: .medium))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }

    private var episodes: [PlayerEpisodeChoice] { item.context?.episodeChoices ?? [] }
    private var hasEpisodes: Bool {
        item.context?.item.kind == .series || item.context?.episodeID != nil || hasNextEpisode || hasPreviousEpisode || !episodes.isEmpty
    }
    private var hasNextEpisode: Bool { item.context?.nextEpisodeWithVariant != nil || item.context?.nextEpisode != nil }
    private var hasPreviousEpisode: Bool { item.context?.previousEpisodeWithVariant != nil || item.context?.previousEpisode != nil }
    private var orientationLabel: String { playerRotation.direction.isLandscape ? "Вернуть портретный режим" : "Развернуть видео" }
    private var variants: [PlaybackAlternative] {
        guard !item.isOffline else { return [playback.variant] }
        let options = liveAlternatives.playerOptions.isEmpty ? item.alternatives : liveAlternatives.playerOptions
        return [playback.variant] + options.filter { !$0.sameVariant(as: playback.variant) }
    }
    private var canPickSource: Bool {
        playback.isReady && !playback.isSwitching && !playback.isUsingOrStartingPiP && !item.isOffline && variants.count > 1
    }
    private var qualityVariants: [PlaybackAlternative] {
        variants.filter { $0.group == playback.variant.group && $0.voiceKey == playback.variant.voiceKey }
    }
    private var sourceLine: String {
        [playback.variant.sourceName, playback.variant.voice, playback.variant.quality].compactMap { $0 }.joined(separator: " · ")
    }

    private var qualityControl: some View {
        Button {
            showsHiddenQuality = false
            showQualityPicker = true
        } label: {
            Group {
                if let label = hlsLimit.map({ "\($0.height)p" }) ?? playback.variant.quality {
                    Text(label).font(.caption2.weight(.bold)).lineLimit(1)
                } else {
                    Image(systemName: "waveform").font(.system(size: 16, weight: .medium))
                }
            }
            .frame(minWidth: 44, maxWidth: 65, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Качество")
        .accessibilityValue(hlsLimit?.dimensions ?? playback.variant.quality ?? "Не указано")
        .accessibilityIdentifier("ux-player-quality")
        .disabled(playback.isSwitching)
        .popover(isPresented: $showQualityPicker, arrowEdge: .top) {
            qualityPicker
                .presentationCompactAdaptation(.popover)
                .task(id: playback.isReady ? activeItemID : nil) { await loadAdaptiveQuality() }
                .onDisappear {
                    if queuedPanel == .sources {
                        queuedPanel = nil
                        sheet = .sources
                    }
                }
        }
    }

    private var qualityPicker: some View {
        let candidates = qualityVariants
        let allowed = filteredVariants(candidates)
        let selected = playback.variant
        let options = showsHiddenQuality ? candidates : [selected] + allowed.filter { !$0.sameVariant(as: selected) }
        let adaptive = DisplayQualityFilter.filterBySettings(
            hlsResolutions, settings: qualitySettings,
            source: { _ in selected.sourceName }, voice: { _ in selected.voice },
            quality: { "\($0.height)p" }, sourceIdentity: { _ in selected.group.key }
        )
        let limits = showsHiddenQuality ? hlsResolutions : adaptive
        let hasHidden = options.count < candidates.count || limits.count < hlsResolutions.count
        return VStack(alignment: .leading, spacing: 4) {
            Text("Качество")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.top, 9)
                .accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .vertical) {
                qualityRows(options, limits: limits, hasHidden: hasHidden)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView { qualityRows(options, limits: limits, hasHidden: hasHidden) }
            }
        }
        .padding(5)
        .frame(width: 248)
        .frame(maxHeight: 270)
        .foregroundStyle(.primary)
        .buttonStyle(.plain)
    }

    private func qualityRows(_ options: [PlaybackAlternative], limits: [StreamQuality.Resolution],
                             hasHidden: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(options) { option in
                let selected = option.sameVariant(as: playback.variant)
                if !selected || hlsResolutions.isEmpty {
                    Button {
                        showQualityPicker = false
                        if !selected { playback.beginSwitch(to: option) }
                    } label: {
                        playerSelectionRow(option.qualityLabel, selected: selected)
                            .padding(.horizontal, 12).frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("ux-player-quality-\(option.qualityKey)")
                    .disabled(!selected && (!playback.isReady || playback.isUsingOrStartingPiP))
                }
            }
            if activeHLSAsset != nil && !inspectedHLS {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Читаем варианты HLS…")
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12).frame(minHeight: 44)
            }
            if !hlsResolutions.isEmpty {
                Button { setHLSLimit(nil) } label: {
                    playerSelectionRow("Авто (HLS)", selected: hlsLimit == nil)
                        .padding(.horizontal, 12).frame(minHeight: 44)
                }
                ForEach(limits.reversed()) { limit in
                    Button { setHLSLimit(limit) } label: {
                        playerSelectionRow("До \(limit.dimensions)", selected: hlsLimit == limit)
                            .padding(.horizontal, 12).frame(minHeight: 44)
                    }
                }
            }
            if hasHidden || showsHiddenQuality {
                Divider()
                Button(showsHiddenQuality ? "Убрать скрытые" : "Показать скрытые") { showsHiddenQuality.toggle() }
                    .foregroundStyle(.tint)
                    .padding(.horizontal, 12).frame(minHeight: 44)
            }
            if canPickSource && variants.count > qualityVariants.count {
                Divider()
                Button("Другие источники…") {
                    queuedPanel = .sources
                    showQualityPicker = false
                }
                .foregroundStyle(.tint)
                .padding(.horizontal, 12).frame(minHeight: 44)
            }
        }
        .font(.subheadline)
    }

    private var activeItemID: ObjectIdentifier? { playback.activePlayerItem.map(ObjectIdentifier.init) }

    private var activeHLSAsset: AVURLAsset? {
        guard let asset = playback.activePlayerItem?.asset as? AVURLAsset,
              playback.variant.container == .hls || asset.url.pathExtension.lowercased() == "m3u8" else { return nil }
        return asset
    }

    private func loadAdaptiveQuality() async {
        guard !inspectedHLS, playback.isReady, let asset = activeHLSAsset else { return }
        let itemID = activeItemID
        let variants = try? await asset.load(.variants)
        guard !Task.isCancelled, activeItemID == itemID else { return }
        inspectedHLS = true
        guard let variants else { return }
        let sizes = variants.compactMap { variant -> StreamQuality.Resolution? in
            guard let size = variant.videoAttributes?.presentationSize else { return nil }
            return StreamQuality.presentedResolution(width: Double(size.width), height: Double(size.height))
        }
        hlsResolutions = Array(Set(sizes).sorted { ($0.height, $0.width) < ($1.height, $1.width) }.suffix(40))
    }

    private func setHLSLimit(_ limit: StreamQuality.Resolution?) {
        guard let media = playback.activePlayerItem else { return }
        media.preferredMaximumResolution = limit.map { CGSize(width: CGFloat($0.width), height: CGFloat($0.height)) } ?? .zero
        hlsLimit = limit
        showQualityPicker = false
    }

    @ViewBuilder private func panelView(_ panel: Panel) -> some View {
        switch panel {
        case .episodes:
            PlayerEpisodesPanel(choices: episodes) { choice in
                guard !choice.isCurrent else { sheet = nil; return }
                if let select = choice.selectWithVariant {
                    openEpisode(select)
                } else {
                    leaveForEpisode(choice.select)
                }
            }
        case .sources:
            streamPicker("Источники", candidates: variants)
        case .quality:
            EmptyView()
        case .subtitles:
            panelNavigation("Субтитры") {
                PlayerSubtitlesRows(playback: playback, model: playback.subtitleModel) { sheet = nil }
                if let unavailableSubtitle, playback.externalSubtitle == unavailableSubtitle {
                    Section {
                        Text("Не удалось загрузить выбранную дорожку.").foregroundStyle(.secondary)
                        Button("Загрузить дорожку снова") { subtitleLoadAttempt += 1 }
                    }
                }
                if canFindSubtitles {
                    Section("Внешние субтитры") {
                        Picker("Язык поиска", selection: Binding(
                            get: { selectedSubtitleLanguage }, set: { subtitleLanguageOverride = $0 }
                        )) {
                            ForEach(ExternalSubtitleLanguage.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        if subtitleLookup != nil { ProgressView("Ищем субтитры…") }
                        else if subtitleLookupUnavailable {
                            Text("Часть каталогов недоступна. Можно повторить поиск.").foregroundStyle(.secondary)
                        } else if subtitleLookupEmpty {
                            Text("Подходящих субтитров не найдено.").foregroundStyle(.secondary)
                        }
                        Button(playback.matchedSubtitles.isEmpty ? "Найти субтитры" : "Повторить поиск") { findSubtitles() }
                            .disabled(subtitleLookup != nil)
                        if !playback.matchedSubtitles.isEmpty {
                            Text("Для дорожек без точного хеша проверьте синхронизацию вручную.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        case .episodeSources:
            if let fallback = episodeFallback {
                DetailSourceSheet(title: "Источники серии", subtitle: "Текущая озвучка недоступна",
                                  candidates: fallback.entries, initial: fallback.entries.first, best: { $0.first },
                                  onPlay: { choice in
                    episodeFallback = nil
                    switchingEpisode = true
                    sheet = nil
                    fallback.select(choice)
                }, playTitle: { _ in "Смотреть серию" }, playSymbol: { _ in "play.fill" })
            }
        case .settings:
            panelNavigation("Параметры плеера") {
                Section {
                    Picker("Действие боковых кнопок", selection: $sideButtonAction) {
                        ForEach(PlayerSideButtonAction.allCases, id: \.self) { action in Text(action.title).tag(action) }
                    }
                    .accessibilityIdentifier("ux-player-side-button-action")
                    if playback.isSwitching {
                        Button("Отменить смену источника", role: .cancel) { playback.cancelSwitch(); sheet = nil }
                    }
                    Button(orientationLabel, systemImage: "rectangle.landscape.rotate") { sheet = nil; toggleOrientation() }
                    Button(videoZoom != nil || playback.isFilling ? "Вписать видео" : "Заполнить кадр",
                           systemImage: "arrow.up.left.and.arrow.down.right") {
                        playback.setFill(videoZoom == nil && !playback.isFilling)
                        videoZoom = nil
                        sheet = nil
                    }
                    .accessibilityValue(videoZoom != nil ? "Приближено" : playback.isFilling ? "Заполнен экран" : "Исходный размер")
                    Button("Блокировка управления", systemImage: "lock") { sheet = nil; screenLocked = true; scheduleHide() }
                    if canPickSource {
                        Button("Источник", systemImage: "point.3.connected.trianglepath.dotted") { openPanelAfterSettings(.sources) }
                    }
                    if !playback.isSwitching {
                        Button("Качество", systemImage: "waveform") { openPanelAfterSettings(.quality) }
                    }
                    if canFindSubtitles {
                        Button("Внешние субтитры", systemImage: "captions.bubble") { openPanelAfterSettings(.subtitles) }
                    }
                    if hasNextEpisode {
                        PlaybackAutomationPicker(title: "Переход к следующей серии", mode: Binding(
                            get: { nextMode }, set: { nextModeValue = $0.rawValue }
                        ), delay: $autoNextDuration, delays: NextEpisodeSettings.delays)
                        Button("Следующая серия") { stepEpisode(next: true) }
                    }
                    if hasPreviousEpisode {
                        Button("Предыдущая серия") { stepEpisode(next: false) }
                    }
                    if playback.variant.skipMetadata != nil || item.context?.metadataLookup != nil ||
                        item.context?.subtitleVideo.flatMap(SkipDBSource.Target.init) != nil {
                        MediaSkipAccuracyPicker(accuracy: $mediaSkipAccuracy)
                        PlaybackAutomationPicker(title: "Опенинги и заставки", mode: $mediaSkipMode,
                                                 delay: $openingSkipDelay, delays: MediaSkipMode.delays)
                        PlaybackAutomationPicker(title: "Эндинги", mode: Binding(
                            get: { skipPreferences.endingMode }, set: { endingModeValue = $0.rawValue }
                        ), delay: $endingSkipDelay, delays: MediaSkipMode.delays)
                        PlaybackAutomationPicker(title: "Повтор предыдущих событий", mode: $recapSkipMode,
                                                 delay: $recapSkipDelay, delays: MediaSkipMode.delays)
                        PlaybackAutomationPicker(title: "Титры", mode: $creditsSkipMode,
                                                 delay: $creditsSkipDelay, delays: MediaSkipMode.delays)
                    }
                }
                if !playback.nativeAudio.isEmpty {
                    Section("Аудиодорожка") {
                        ForEach(playback.nativeAudio) { track in
                            Button {
                                playback.selectNativeAudio(track)
                                sheet = nil
                            } label: {
                                playerSelectionRow(track.name, selected: playback.selectedNativeAudio == track.id)
                            }
                        }
                    }
                } else if !playback.audioTracks.isEmpty {
                    Section("Аудиодорожка") {
                        ForEach(playback.audioTracks, id: \.trackID) { track in
                            Button {
                                playback.selectAudio(track)
                                sheet = nil
                            } label: {
                                playerSelectionRow(track.name.isEmpty ? "Дорожка \(track.trackID)" : track.name,
                                                   selected: playback.audioTrackID == track.trackID)
                            }
                        }
                    }
                }
                PlayerSubtitlesRows(playback: playback, model: playback.subtitleModel) { sheet = nil }
            }
        }
    }

    private func filteredVariants(_ candidates: [PlaybackAlternative]) -> [PlaybackAlternative] {
        DisplayQualityFilter.filterBySettings(candidates, settings: qualitySettings,
                                              source: \.sourceName, voice: \.voice, quality: \.quality,
                                              sourceIdentity: { $0.group.key })
    }

    private func streamPicker(_ title: String, candidates: [PlaybackAlternative]) -> some View {
        let visible = filteredVariants(candidates)
        let selected = playback.variant
        let hasHidden = candidates.contains { candidate in
            candidate != selected && !visible.contains(candidate)
        }
        let options = showsHiddenQuality ? candidates : [selected] + visible.filter { $0 != selected }
        return DetailSourceSheet(title: title, subtitle: "Сейчас: \(sourceLine)", candidates: options,
                          initial: playback.variant, best: { $0.first }, active: playback.variant,
                          onPlay: { choice in
                              sheet = nil
                              playback.beginSwitch(to: choice)
                          },
                          playTitle: { _ in "Переключить" }, playSymbol: { _ in "arrow.triangle.2.circlepath" },
                          toggleHidden: hasHidden ? { showsHiddenQuality.toggle() } : nil, showingHidden: showsHiddenQuality)
    }

    private func panelNavigation<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        NavigationStack {
            List { content() }
                .scrollContentBackground(.hidden)
                .background(UXColor.background)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Готово") { sheet = nil } } }
        }
        .presentationDetents([.medium, .large])
        .presentationCornerRadius(24)
        .tint(UXColor.accent)
    }

    private func toggleOrientation() {
        playerRotation.setLandscape(!playerRotation.direction.isLandscape)
        scheduleHide()
    }

    private func showControls() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.17)) { controlsVisible = true }
        scheduleHide()
    }

    private func toggleControls() {
        if controlsVisible {
            hideTask?.cancel()
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.17)) { controlsVisible = false }
        } else { showControls() }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        guard autoHideControls, controlsVisible, playback.isPlaying, !voiceOver,
              sheet == nil, !showFineSpeed, !showQualityPicker, scrubTime == nil,
              !playback.isBuffering, !playback.isSwitching, nextCountdown == nil else { return }
        hideTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, autoHideControls, !voiceOver, sheet == nil, !showFineSpeed, !showQualityPicker, scrubTime == nil,
                  playback.isPlaying, !playback.isBuffering, !playback.isSwitching, nextCountdown == nil else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.17)) { controlsVisible = false }
        }
    }

    private func skip(_ amount: Int) {
        guard playback.canSeek else { return }
        cancelCountdown()
        reachedEnd = false
        playback.seek(to: playback.times.current + Double(amount))
        let previous = seekFeedback ?? 0
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
            seekFeedback = (previous > 0) == (amount > 0) ? previous + amount : amount
        }
        feedbackTask?.cancel()
        feedbackTask = Task {
            try? await Task.sleep(for: .milliseconds(760))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { seekFeedback = nil }
        }
        scheduleHide()
    }

    private func startCountdown() {
        guard reachedEnd, let duration = nextMode.automaticDelay(autoNextDuration),
              scenePhase == .active, sheet == nil, !showFineSpeed, !showQualityPicker,
              scrubTime == nil, !playback.isSwitching,
              !playback.isUsingOrStartingPiP, hasNextEpisode, nextTask == nil, !switchingEpisode else { return }
        if duration == 0 { stepEpisode(next: true, automatically: true); return }
        nextCountdown = duration
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(duration))
        nextTask = Task {
            for seconds in stride(from: duration - 1, through: 0, by: -1) {
                do { try await clock.sleep(until: deadline.advanced(by: .seconds(-seconds))) } catch { return }
                guard !Task.isCancelled, reachedEnd else { return }
                guard scenePhase == .active, sheet == nil, !playback.isUsingOrStartingPiP else {
                    suspendCountdown()
                    return
                }
                if seconds > 0 { nextCountdown = seconds }
            }
            nextCountdown = nil
            nextTask = nil
            if autoNext && hasNextEpisode { stepEpisode(next: true, automatically: true) }
        }
    }

    private var episodeTransition: EpisodePlaybackTransition {
        EpisodePlaybackTransition(preference: playback.continuityPreference, source: playback.variant.sourceName,
                                  voice: playback.variant.voice, quality: playback.variant.quality, speed: playback.speed)
    }

    private func openPanelAfterSettings(_ panel: Panel) {
        queuedPanel = panel
        sheet = nil
    }

    private func suspendCountdown() {
        nextTask?.cancel()
        nextTask = nil
        nextCountdown = nil
    }

    private func cancelCountdown() {
        suspendCountdown()
        reachedEnd = false
    }

    private func stepEpisode(next: Bool, automatically: Bool = false) {
        let modern = next ? item.context?.nextEpisodeWithVariant : item.context?.previousEpisodeWithVariant
        let legacy = next ? item.context?.nextEpisode : item.context?.previousEpisode
        if let modern {
            openEpisode(modern, automatically: automatically)
        } else if let legacy { leaveForEpisode(legacy) }
    }

    private func openEpisode(_ select: @escaping (EpisodePlaybackTransition) -> Void, automatically: Bool = false) {
        guard !switchingEpisode, !playback.isSwitching, !playback.isUsingOrStartingPiP else { return }
        var transition = episodeTransition
        transition.automaticAdvance = automatically
        guard sharesRotation else {
            leaveForEpisode { select(transition) }
            return
        }
        episodeRequest?.cancel()
        let request = PlayerEpisodeRequest()
        request.trace.mark(.selected)
        episodeRequest = request
        transition.request = request
        transition.subtitles = playback.preferredSubtitles
        transition.audio = playback.preferredAudio
        transition.fillsVideo = playback.isFilling
        request.onFailure = { message in
            switchingEpisode = false
            episodeError = message
        }
        request.onUnavailable = { entries, select in
            switchingEpisode = false
            episodeFallback = EpisodeFallback(entries: entries, select: select)
            if showsPlayerSheet { openPanelAfterSettings(.episodeSources) }
            else { sheet = .episodeSources }
        }
        switchingEpisode = true
        sheet = nil
        cancelCountdown()
        playback.captureProgress()
        select(transition)
    }

    private func leaveForEpisode(_ action: @escaping () -> Void) {
        guard !switchingEpisode else { return }
        switchingEpisode = true
        cancelCountdown()
        playback.captureProgress()
        switchEpisode(action)
        dismiss()
    }

    private func showExternalSubtitle(_ subtitle: ExternalSubtitle?) async {
        unavailableSubtitle = nil
        guard let subtitle else { return }
        do {
            let text = try await ExternalSubtitleTimeline.loadText(subtitle, session: session)
            try Task.checkCancellation()
            if ASSSubtitleRenderer.recognizes(text) {
                playback.installASSSubtitle(try .init(text: text), for: subtitle)
            } else {
                playback.installExternalTimeline(try .init(text: text), for: subtitle)
            }
        } catch {
            if !Task.isCancelled, playback.externalSubtitle == subtitle {
                unavailableSubtitle = subtitle
                DebugDiagnosticsStore.log("Плеер", "subtitle error code=\((error as NSError).code)")
            }
        }
    }

    private var canFindSubtitles: Bool {
        guard let context = item.context, context.subtitleVideo != nil || context.metadataLookup != nil else { return false }
        return playback.isReady && !playback.isSwitching
    }

    private var selectedSubtitleLanguage: ExternalSubtitleLanguage { subtitleLanguageOverride ?? subtitleLanguage }

    private var automaticSubtitleVariant: String? {
        guard autoSearchExternalSubtitles, canFindSubtitles, playback.subtitleTracksReady,
              playback.isPlaying, !playback.isBuffering, playback.variant.subtitles.isEmpty,
              playback.nativeSubtitles.isEmpty, playback.subtitleModel.subtitleInfos.isEmpty,
              searchedSubtitleVariant != playback.variant.id else { return nil }
        return playback.variant.id
    }

    private var torrentSubtitleProbe: (() async throws -> StremioSubtitleFile)? {
        playback.variant.sameVariant(as: item.initialVariant) ? item.torrentSubtitleFile : nil
    }

    private func findSubtitles(automatic: Bool = false) {
        guard subtitleLookup == nil, canFindSubtitles, let context = item.context else { return }
        let source = playback.variant
        let language = selectedSubtitleLanguage
        let session = session
        let torrentProbe = torrentSubtitleProbe
        let endpoints = ([try? StremioEndpoint(StremioEndpoint.openSubtitlesURL)].compactMap { $0 } + context.subtitleEndpoints)
        var manifests = Set<URL>()
        let search = ExternalSubtitleSearch(session: session,
                                            endpoints: Array(endpoints.filter { manifests.insert($0.manifest).inserted }.prefix(4)),
                                            directVideo: context.subtitleVideo, metadata: context.metadataLookup,
                                            language: language, releaseName: source.subtitleReleaseName,
                                            duration: playback.times.duration, suppliedHash: source.subtitleFile)
        let probe: (() async -> StremioSubtitleFile?)? = if source.subtitleFile != nil {
            nil
        } else if let torrentProbe {
            { try? await torrentProbe() }
        } else if !automatic, source.container != .hls, source.url.pathExtension.lowercased() != "m3u8",
                  httpsURL(source.url.absoluteString) != nil {
            { try? await StremioSubtitleFile.probe(source.url, headers: source.headers, sourceHint: source.sourceName, session: session) }
        } else {
            nil
        }
        subtitleLookupEmpty = false
        subtitleLookupUnavailable = false
        searchedSubtitleVariant = source.id
        subtitleLookup = Task {
            var results: [SubtitleSearchResult] = []
            let suppliedURLs = Set(source.subtitles.map(\.url))
            for await update in search.updates(probe: probe) {
                guard !Task.isCancelled, !playback.isSwitching, playback.variant.sameVariant(as: source) else { return }
                switch update {
                case .tracks(let tracks):
                    results += tracks
                    playback.installMatchingSubtitles(SubtitleSearchResult.tracks(from: results, excluding: suppliedURLs), for: source)
                case .failed:
                    subtitleLookupUnavailable = true
                }
            }
            guard !Task.isCancelled else { return }
            subtitleLookupEmpty = results.isEmpty
            subtitleLookup = nil
        }
    }

    private func cancelSubtitleLookup() {
        subtitleLookup?.cancel()
        subtitleLookup = nil
        subtitleLookupEmpty = false
        subtitleLookupUnavailable = false
    }
}

/// The cover and its orientation owner survive episode replacements. Each
/// launch still owns a separate engine, route, subtitle state and history target.
@MainActor
struct ContinuousPlayerPresentation: View {
    @Binding var item: PlayerLaunchItem?
    let session: URLSession
    let switchEpisode: (@escaping () -> Void) -> Void
    let reportProgress: (WatchContext?, Double, Double, PlaybackVariantPreference?) -> Void
    @StateObject private var rotation = PlayerOrientation()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let item {
                YouTubePlayerView(item: item, session: session, switchEpisode: switchEpisode, rotation: rotation,
                                  reportVariantProgress: { seconds, duration, variant in
                    reportProgress(item.context, seconds, duration, variant)
                }) { seconds, duration in
                    reportProgress(item.context, seconds, duration, item.context?.variant)
                }
                .id(item.id)
            }
        }
        .onAppear { rotation.start() }
        .onDisappear { rotation.stop() }
    }
}

private func playerSeekLabel(_ seconds: Int) -> String {
    "\(seconds > 0 ? "+" : "−")\(abs(seconds)) сек"
}
