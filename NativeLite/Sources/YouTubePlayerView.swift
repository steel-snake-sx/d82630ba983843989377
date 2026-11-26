import AVFoundation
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

struct PlaybackAlternative: Identifiable, Hashable {
    let id: String
    let title: String
    let url: URL
    let voice: String?
    let quality: String?
    let subtitles: [ExternalSubtitle]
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
}

/// YouTube-inspired dual-engine native player powered by KSPlayer (`KSAVPlayer` + `KSMEPlayer`).
/// Automatically picks Apple AVPlayer for native HLS/MP4 streams (with FFmpeg fallback)
/// and FFmpeg + VideoToolbox (`KSMEPlayer`) for MKV, AVI, WebM, MPEG-TS, and torrent streams.
struct YouTubePlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    let item: PlayerLaunchItem
    let session: URLSession
    let switchEpisode: (@escaping () -> Void) -> Void
    let reportProgress: (Double, Double) -> Void

    @StateObject private var coordinator = KSVideoPlayer.Coordinator()
    @State private var activeURL: URL
    @State private var options: KSOptions
    @State private var currentVoice: String?
    @State private var currentQuality: String?
    @State private var activeSubtitles: [ExternalSubtitle]

    @State private var controlsVisible = true
    @State private var isLocked = false
    @State private var hideTask: Task<Void, Never>?
    @State private var seekIndicator: SeekDirection?
    @State private var isScrubbing = false
    @State private var scrubTime: Double = 0
    @State private var currentTime: Double = 0
    @State private var totalTime: Double = 0
    @State private var isBuffering = true
    @State private var playbackFailed = false
    @State private var failureMessage: String?
    @State private var lastSaved = Date.distantPast
    @State private var initialSeekApplied = false

    @State private var selectedExternalSub: ExternalSubtitle?
    @State private var externalSubText: String?
    @State private var showSettingsSheet = false
    @State private var showEpisodesSheet = false

    private enum SeekDirection {
        case backward, forward
    }

    init(item: PlayerLaunchItem,
         session: URLSession,
         switchEpisode: @escaping (@escaping () -> Void) -> Void,
         reportProgress: @escaping (Double, Double) -> Void) {
        self.item = item
        self.session = session
        self.switchEpisode = switchEpisode
        self.reportProgress = reportProgress
        _activeURL = State(initialValue: item.url)
        _options = State(initialValue: Self.makeOptions(for: item.url, startTime: item.position, headers: item.headers))
        _currentVoice = State(initialValue: item.currentVoice)
        _currentQuality = State(initialValue: item.currentQuality ?? item.context?.declaredQuality)
        _activeSubtitles = State(initialValue: item.subtitles)
    }

    private static func makeOptions(for url: URL, startTime: Double, headers: [String: String] = [:]) -> KSOptions {
        let opts = KSOptions()
        opts.hardwareDecode = true
        opts.isSecondOpen = true
        opts.isAccurateSeek = true
        opts.isSeekedAutoPlay = true
        opts.startPlayTime = startTime > 1 ? startTime : 0

        let effectiveHeaders = headers.isEmpty ? NetworkManager.playbackHeaders(for: url) : headers
        opts.userAgent = effectiveHeaders["User-Agent"] ?? "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15"
        if let ref = effectiveHeaders["Referer"] {
            opts.referer = ref
        }
        opts.avOptions["AVURLAssetHTTPHeaderFieldsKey"] = effectiveHeaders
        let headerBlock = effectiveHeaders.map { "\($0.key): \($0.value)" }.joined(separator: "\r\n")
        if !headerBlock.isEmpty {
            opts.formatContextOptions["headers"] = headerBlock + "\r\n"
        }
        opts.formatContextOptions["user_agent"] = opts.userAgent
        opts.formatContextOptions["reconnect"] = 1
        opts.formatContextOptions["reconnect_streamed"] = 1
        opts.formatContextOptions["reconnect_delay_max"] = 5
        opts.formatContextOptions["rw_timeout"] = 15_000_000

        let ext = url.pathExtension.lowercased()
        let isLocalhost = url.host == "127.0.0.1" || url.host == "localhost"
        let isLocalTorrent = isLocalhost && ext != "m3u8"
        let isLocalFileHLS = url.isFileURL && ext == "m3u8"
        let nativeAppleContainers: Set<String> = ["m3u8", "mp4", "m4v", "mov"]
        if !isLocalTorrent && !isLocalFileHLS && nativeAppleContainers.contains(ext) {
            KSOptions.firstPlayerType = KSAVPlayer.self
            KSOptions.secondPlayerType = KSMEPlayer.self
            DebugDiagnosticsStore.log("Плеер", "engine=KSAVPlayer+KSMEPlayer urlHost=\(url.host ?? "file") ext=\(ext)")
        } else {
            KSOptions.firstPlayerType = KSMEPlayer.self
            KSOptions.secondPlayerType = KSAVPlayer.self
            DebugDiagnosticsStore.log("Плеер", "engine=KSMEPlayer(FFmpeg) urlHost=\(url.host ?? "file") ext=\(ext)")
        }
        return opts
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            KSVideoPlayer(coordinator: coordinator, url: activeURL, options: options)
                .ignoresSafeArea()

            // Double-tap left/right & single-tap gesture layer
            GeometryReader { geo in
                HStack(spacing: 0) {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            guard !isLocked else { return }
                            skip(by: -10, direction: .backward)
                        }
                        .onTapGesture(count: 1) {
                            toggleControls()
                        }
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            guard !isLocked else { return }
                            skip(by: 10, direction: .forward)
                        }
                        .onTapGesture(count: 1) {
                            toggleControls()
                        }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .ignoresSafeArea()

            // External subtitle overlay
            if let text = externalSubText, !playbackFailed {
                VStack {
                    Spacer()
                    Text(verbatim: text)
                        .font(.body.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 8))
                        .padding(.horizontal, 24)
                        .padding(.bottom, controlsVisible && !isLocked ? 92 : 34)
                }
                .allowsHitTesting(false)
            }

            // Double-tap seek feedback
            if let seekIndicator {
                HStack {
                    if seekIndicator == .forward { Spacer() }
                    VStack(spacing: 6) {
                        Image(systemName: seekIndicator == .backward ? "gobackward.10" : "goforward.10")
                            .font(.system(size: 30, weight: .semibold))
                        Text(seekIndicator == .backward ? "-10 сек" : "+10 сек")
                            .font(.caption.bold())
                    }
                    .foregroundStyle(.white)
                    .padding(18)
                    .background(.black.opacity(0.6), in: Circle())
                    .padding(.horizontal, 42)
                    if seekIndicator == .backward { Spacer() }
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            // Buffering indicator when controls are hidden
            if isBuffering && !controlsVisible && !playbackFailed {
                ProgressView()
                    .scaleEffect(1.25)
                    .tint(.white)
                    .padding(16)
                    .background(.black.opacity(0.5), in: Circle())
                    .allowsHitTesting(false)
            }

            // Lock badge when locked
            if isLocked {
                VStack {
                    HStack {
                        Spacer()
                        if controlsVisible {
                            Button {
                                isLocked = false
                                scheduleAutoHide()
                            } label: {
                                Label("Разблокировать", systemImage: "lock.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(.black.opacity(0.75), in: Capsule())
                            }
                            .padding(.top, 16)
                            .padding(.trailing, 20)
                        }
                    }
                    Spacer()
                }
            } else if controlsVisible && !playbackFailed {
                controlsOverlay
                    .transition(.opacity)
            }

            if playbackFailed {
                errorOverlay
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .onAppear {
            configureCoordinatorCallbacks()
            scheduleAutoHide()
        }
        .onDisappear {
            hideTask?.cancel()
            captureProgress()
            coordinator.resetPlayer()
            item.stop?()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { captureProgress() }
            if phase == .background, let stop = item.stop {
                stop()
                dismiss()
            }
        }
        .task(id: selectedExternalSub) {
            externalSubText = nil
            guard let selected = selectedExternalSub, let url = httpsURL(selected.url) else { return }
            do {
                let data = try await boundedHTTPSData(session: session, url: url, limit: 1024 * 1024)
                let timeline = try ExternalSubtitleTimeline(data: data)
                while !Task.isCancelled, selectedExternalSub == selected {
                    let t = coordinator.playerLayer?.player.currentPlaybackTime ?? currentTime
                    let sample = timeline.text(at: t)
                    if externalSubText != sample { externalSubText = sample }
                    try await Task.sleep(for: .milliseconds(160))
                }
            } catch {}
        }
        .sheet(isPresented: $showSettingsSheet) {
            settingsSheet
        }
        .sheet(isPresented: $showEpisodesSheet) {
            episodesSheet
        }
    }

    // MARK: - Controls Overlay

    private var controlsOverlay: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack(spacing: 12) {
                Button {
                    captureProgress()
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 40, height: 40)
                        .background(.black.opacity(0.45), in: Circle())
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.headline)
                        .lineLimit(1)
                    let sub = [item.subtitle, currentVoice, currentQuality].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                    if !sub.isEmpty {
                        Text(sub)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.8))
                            .lineLimit(1)
                    }
                }

                Spacer()

                Button {
                    isLocked = true
                    controlsVisible = true
                    scheduleAutoHide()
                } label: {
                    Image(systemName: "lock.open")
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: 38, height: 38)
                        .background(.black.opacity(0.45), in: Circle())
                }

                Button {
                    coordinator.isScaleAspectFill.toggle()
                    scheduleAutoHide()
                } label: {
                    Image(systemName: coordinator.isScaleAspectFill ? "rectangle.arrowtriangle.2.inward" : "rectangle.arrowtriangle.2.outward")
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: 38, height: 38)
                        .background(.black.opacity(0.45), in: Circle())
                }

                if let choices = item.context?.episodeChoices, choices.count > 1 {
                    Button {
                        showEpisodesSheet = true
                    } label: {
                        Image(systemName: "list.bullet")
                            .font(.system(size: 16, weight: .medium))
                            .frame(width: 38, height: 38)
                            .background(.black.opacity(0.45), in: Circle())
                    }
                }

                Button {
                    showSettingsSheet = true
                } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: 38, height: 38)
                        .background(.black.opacity(0.45), in: Circle())
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 24)
            .background(
                LinearGradient(colors: [.black.opacity(0.75), .clear], startPoint: .top, endPoint: .bottom)
                    .allowsHitTesting(false)
            )

            Spacer()

            // Center transport bar
            HStack(spacing: 34) {
                if let prev = item.context?.previousEpisode {
                    Button {
                        switchToEpisode(prev)
                    } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.system(size: 24))
                            .frame(width: 48, height: 48)
                    }
                }

                Button {
                    skip(by: -10, direction: .backward)
                } label: {
                    Image(systemName: "gobackward.10")
                        .font(.system(size: 26))
                        .frame(width: 48, height: 48)
                }

                Button {
                    if coordinator.state.isPlaying {
                        coordinator.playerLayer?.pause()
                    } else {
                        coordinator.playerLayer?.play()
                    }
                    scheduleAutoHide()
                } label: {
                    ZStack {
                        Circle()
                            .fill(.black.opacity(0.55))
                            .frame(width: 68, height: 68)
                        if isBuffering {
                            ProgressView()
                                .tint(.white)
                                .scaleEffect(1.2)
                        } else {
                            Image(systemName: coordinator.state.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 30))
                                .foregroundStyle(.white)
                        }
                    }
                }

                Button {
                    skip(by: 10, direction: .forward)
                } label: {
                    Image(systemName: "goforward.10")
                        .font(.system(size: 26))
                        .frame(width: 48, height: 48)
                }

                if let next = item.context?.nextEpisode {
                    Button {
                        switchToEpisode(next)
                    } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.system(size: 24))
                            .frame(width: 48, height: 48)
                    }
                }
            }
            .foregroundStyle(.white)

            Spacer()

            // Bottom scrubber & quick actions
            VStack(spacing: 8) {
                HStack(spacing: 10) {
                    Text(formatDuration(isScrubbing ? scrubTime : currentTime))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white)

                    Slider(
                        value: Binding(
                            get: { isScrubbing ? scrubTime : currentTime },
                            set: { newVal in
                                isScrubbing = true
                                scrubTime = newVal
                                scheduleAutoHide()
                            }
                        ),
                        in: 0...max(totalTime, 1),
                        onEditingChanged: { editing in
                            if !editing {
                                isScrubbing = false
                                currentTime = scrubTime
                                coordinator.seek(time: scrubTime)
                            }
                        }
                    )
                    .tint(.red)

                    Text(formatDuration(totalTime))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                }

                HStack(spacing: 16) {
                    Menu {
                        let rates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
                        ForEach(rates, id: \.self) { rate in
                            Button {
                                coordinator.playbackRate = rate
                            } label: {
                                HStack {
                                    Text(String(format: "%.2gx", rate))
                                    if abs(coordinator.playbackRate - rate) < 0.01 {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        Label(String(format: "%.2gx", coordinator.playbackRate), systemImage: "speedometer")
                            .font(.caption.weight(.semibold))
                    }

                    if !qualityOptions.isEmpty {
                        Button {
                            showSettingsSheet = true
                        } label: {
                            Label(currentQuality ?? "Качество", systemImage: "slider.horizontal.3")
                                .font(.caption.weight(.semibold))
                        }
                    }

                    if !activeSubtitles.isEmpty || !(coordinator.playerLayer?.player.tracks(mediaType: .subtitle).isEmpty ?? true) {
                        Button {
                            showSettingsSheet = true
                        } label: {
                            Label("Субтитры", systemImage: "captions.bubble")
                                .font(.caption.weight(.semibold))
                        }
                    }

                    Spacer()
                }
                .foregroundStyle(.white.opacity(0.92))
            }
            .padding(.horizontal, 18)
            .padding(.top, 20)
            .padding(.bottom, 16)
            .background(
                LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .top, endPoint: .bottom)
                    .allowsHitTesting(false)
            )
        }
    }

    private var errorOverlay: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 38))
                .foregroundStyle(.orange)
            Text("Не удалось открыть поток")
                .font(.headline)
                .foregroundStyle(.white)
            if let failureMessage, !failureMessage.isEmpty {
                Text(failureMessage)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
            }
            HStack(spacing: 12) {
                Button("Повторить") {
                    playbackFailed = false
                    failureMessage = nil
                    isBuffering = true
                    options = Self.makeOptions(for: activeURL, startTime: currentTime)
                    coordinator.playerLayer?.set(url: activeURL, options: options)
                }
                .buttonStyle(.borderedProminent)
                Button("Закрыть") { dismiss() }
                    .buttonStyle(.bordered)
                    .tint(.white)
            }
        }
        .padding(24)
        .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 24)
    }

    // MARK: - Settings Sheet (Quality, Voice, Audio Tracks, Subtitles)

    private var qualityOptions: [PlaybackAlternative] {
        let sameVoice = item.alternatives.filter {
            currentVoice == nil || $0.voice == nil || $0.voice == currentVoice
        }
        var seen = Set<String>()
        return sameVoice.filter {
            let key = ($0.quality ?? $0.title) + "|" + $0.url.absoluteString
            return seen.insert(key).inserted
        }
    }

    private var voiceOptions: [PlaybackAlternative] {
        var seen = Set<String>()
        return item.alternatives.filter { alt in
            let v = alt.voice ?? alt.title
            return seen.insert(v).inserted
        }
    }

    private var episodesSheet: some View {
        let choices = item.context?.episodeChoices ?? []
        return NavigationStack {
            List(choices) { choice in
                Button {
                    showEpisodesSheet = false
                    if !choice.isCurrent {
                        switchToEpisode(choice.select)
                    }
                } label: {
                    HStack {
                        Text(choice.label).foregroundStyle(.primary)
                        Spacer()
                        if choice.isCurrent {
                            Image(systemName: "checkmark").foregroundStyle(.blue)
                        }
                    }
                }
            }
            .navigationTitle("Серии")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Готово") { showEpisodesSheet = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var settingsSheet: some View {
        NavigationStack {
            List {
                qualitySection
                voiceSection
                audioTracksSection
                subtitlesSection
                playbackRateSection
            }
            .navigationTitle("Параметры плеера")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Готово") { showSettingsSheet = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder private var qualitySection: some View {
        if qualityOptions.count > 1 {
            Section("Качество") {
                ForEach(qualityOptions) { alt in
                    Button {
                        switchAlternative(alt)
                        showSettingsSheet = false
                    } label: {
                        HStack {
                            Text(alt.quality ?? alt.title).foregroundStyle(.primary)
                            Spacer()
                            if alt.url == activeURL {
                                Image(systemName: "checkmark").foregroundStyle(.blue)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var voiceSection: some View {
        if voiceOptions.count > 1 {
            Section("Озвучка") {
                ForEach(voiceOptions) { alt in
                    Button {
                        switchAlternative(alt)
                        showSettingsSheet = false
                    } label: {
                        HStack {
                            Text(alt.voice ?? alt.title).foregroundStyle(.primary)
                            Spacer()
                            if (alt.voice ?? alt.title) == currentVoice {
                                Image(systemName: "checkmark").foregroundStyle(.blue)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var audioTracksSection: some View {
        if let audioTracks = coordinator.playerLayer?.player.tracks(mediaType: .audio), !audioTracks.isEmpty {
            Section("Аудиодорожка") {
                ForEach(0..<audioTracks.count, id: \.self) { index in
                    let track = audioTracks[index]
                    Button {
                        coordinator.playerLayer?.player.select(track: track)
                        showSettingsSheet = false
                    } label: {
                        HStack {
                            Text(track.name.isEmpty ? "Дорожка \(track.trackID)" : track.name).foregroundStyle(.primary)
                            Spacer()
                            if track.isEnabled {
                                Image(systemName: "checkmark").foregroundStyle(.blue)
                            }
                        }
                    }
                }
            }
        }
    }

    private var subtitlesSection: some View {
        let embedded = coordinator.subtitleModel.subtitleInfos
        return Section("Субтитры") {
            Button {
                selectedExternalSub = nil
                coordinator.subtitleModel.selectedSubtitleInfo = nil
                showSettingsSheet = false
            } label: {
                HStack {
                    Text("Выкл").foregroundStyle(.primary)
                    Spacer()
                    if selectedExternalSub == nil && coordinator.subtitleModel.selectedSubtitleInfo == nil {
                        Image(systemName: "checkmark").foregroundStyle(.blue)
                    }
                }
            }

            ForEach(activeSubtitles, id: \.self) { sub in
                Button {
                    coordinator.subtitleModel.selectedSubtitleInfo = nil
                    selectedExternalSub = sub
                    showSettingsSheet = false
                } label: {
                    HStack {
                        Text(sub.label).foregroundStyle(.primary)
                        Spacer()
                        if selectedExternalSub == sub {
                            Image(systemName: "checkmark").foregroundStyle(.blue)
                        }
                    }
                }
            }

            ForEach(0..<embedded.count, id: \.self) { index in
                let info = embedded[index]
                Button {
                    selectedExternalSub = nil
                    coordinator.subtitleModel.selectedSubtitleInfo = info
                    if let track = info as? MediaPlayerTrack {
                        coordinator.playerLayer?.player.select(track: track)
                    }
                    showSettingsSheet = false
                } label: {
                    HStack {
                        Text(info.name).foregroundStyle(.primary)
                        Spacer()
                        if coordinator.subtitleModel.selectedSubtitleInfo?.subtitleID == info.subtitleID {
                            Image(systemName: "checkmark").foregroundStyle(.blue)
                        }
                    }
                }
            }
        }
    }

    private var playbackRateSection: some View {
        let rates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
        return Section("Скорость воспроизведения") {
            ForEach(rates, id: \.self) { rate in
                Button {
                    coordinator.playbackRate = rate
                    showSettingsSheet = false
                } label: {
                    HStack {
                        Text(String(format: "%.2gx", rate)).foregroundStyle(.primary)
                        Spacer()
                        if abs(coordinator.playbackRate - rate) < 0.01 {
                            Image(systemName: "checkmark").foregroundStyle(.blue)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func configureCoordinatorCallbacks() {
        coordinator.onStateChanged = { layer, state in
            DispatchQueue.main.async {
                switch state {
                case .preparing, .buffering:
                    isBuffering = true
                case .readyToPlay:
                    isBuffering = false
                    playbackFailed = false
                    let engineName = String(describing: type(of: layer.player))
                    DebugDiagnosticsStore.log("Плеер", "readyToPlay engine=\(engineName) host=\(activeURL.host ?? "file")")
                    if !initialSeekApplied && item.position > 1 {
                        initialSeekApplied = true
                        coordinator.seek(time: item.position)
                    }
                    if let subDS = layer.player.subtitleDataSouce {
                        coordinator.subtitleModel.addSubtitle(dataSouce: subDS)
                    }
                case .bufferFinished, .paused:
                    isBuffering = false
                case .playedToTheEnd:
                    isBuffering = false
                    captureProgress()
                    if let next = item.context?.nextEpisode {
                        switchToEpisode(next)
                    }
                case .error:
                    isBuffering = false
                    playbackFailed = true
                    DebugDiagnosticsStore.log("Плеер", "state=.error urlHost=\(activeURL.host ?? "file")")
                default:
                    break
                }
            }
        }

        coordinator.onPlay = { current, total in
            DispatchQueue.main.async {
                if !isScrubbing { currentTime = current }
                if total.isFinite && total > 0 { totalTime = total }
                if Date().timeIntervalSince(lastSaved) >= 5 {
                    captureProgress()
                    lastSaved = .now
                }
            }
        }

        coordinator.onFinish = { _, error in
            DispatchQueue.main.async {
                if let error {
                    isBuffering = false
                    playbackFailed = true
                    failureMessage = error.localizedDescription
                    DebugDiagnosticsStore.log("Плеер", "finishError host=\(activeURL.host ?? "file") err=\(error.localizedDescription)")
                }
            }
        }
    }

    private func switchAlternative(_ alt: PlaybackAlternative) {
        let resumeAt = currentTime
        activeURL = alt.url
        currentVoice = alt.voice ?? currentVoice
        currentQuality = alt.quality ?? currentQuality
        if !alt.subtitles.isEmpty { activeSubtitles = alt.subtitles }
        options = Self.makeOptions(for: alt.url, startTime: resumeAt, headers: NetworkManager.playbackHeaders(for: alt.url, hint: alt.voice ?? alt.title))
        initialSeekApplied = true
        isBuffering = true
        coordinator.playerLayer?.set(url: alt.url, options: options)
    }

    private func switchToEpisode(_ action: @escaping () -> Void) {
        captureProgress()
        switchEpisode(action)
        dismiss()
    }

    private func skip(by seconds: Int, direction: SeekDirection) {
        let target = max(0, min(totalTime > 0 ? totalTime : .greatestFiniteMagnitude, currentTime + Double(seconds)))
        currentTime = target
        coordinator.seek(time: target)
        withAnimation(.easeOut(duration: 0.15)) { seekIndicator = direction }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
            withAnimation { seekIndicator = nil }
        }
        scheduleAutoHide()
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.2)) {
            controlsVisible.toggle()
        }
        if controlsVisible { scheduleAutoHide() }
    }

    private func scheduleAutoHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, !isScrubbing, !showSettingsSheet else { return }
            if coordinator.state.isPlaying || isLocked {
                await MainActor.run {
                    withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = false }
                }
            }
        }
    }

    private func captureProgress() {
        guard totalTime >= 15, currentTime >= 3 else { return }
        reportProgress(currentTime, totalTime)
    }

    private func formatDuration(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}
