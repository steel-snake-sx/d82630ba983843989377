import KSPlayer
import SwiftUI

struct PlaybackAutomationPicker: View {
    let title: String
    @Binding var mode: MediaSkipMode
    @Binding var delay: Int
    let delays: [Int]

    var body: some View {
        Picker(title, selection: $mode) {
            ForEach(MediaSkipMode.allCases, id: \.self) { mode in Text(mode.label).tag(mode) }
        }
        if mode == .countdown {
            Picker("Задержка · \(title)", selection: $delay) {
                ForEach(delays.contains(delay) ? delays : (delays + [delay]).sorted(), id: \.self) { seconds in
                    Text("\(seconds) с").tag(seconds)
                }
            }
        }
    }
}

struct MediaSkipAccuracyPicker: View {
    @Binding var accuracy: MediaSkipAccuracy

    var body: some View {
        Picker("Точность сопоставления заставок", selection: $accuracy) {
            ForEach(MediaSkipAccuracy.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        Text(MediaSkipAccuracy.explanation)
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}

func playerClock(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "0:00" }
    let seconds = Int(seconds)
    let hours = seconds / 3600
    let minutes = (seconds % 3600) / 60
    let remainder = seconds % 60
    return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, remainder) : String(format: "%d:%02d", minutes, remainder)
}

func speedText(_ value: Int) -> String {
    let integral = value / 100
    let fraction = value % 100
    if fraction == 0 { return "\(integral)×" }
    if value % 25 == 0 && fraction % 10 == 0 { return "\(integral),\(fraction / 10)×" }
    return String(format: "%d,%02d×", integral, fraction)
}

@MainActor
struct PlayerTimelineControls<OrientationButton: View>: View {
    @ObservedObject var timeline: PlayerPlaybackSession.Timeline
    let landscape: Bool
    let canSeek: Bool
    let scrubTime: Double?
    let change: (Double) -> Void
    let finish: (Double) -> Void
    @ViewBuilder let orientation: OrientationButton

    var body: some View {
        let times = timeline.times
        let position = scrubTime ?? times.current
        VStack(spacing: 0) {
            HStack {
                Text("\(playerClock(position)) / \(playerClock(times.duration))")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .accessibilityIdentifier("ux-player-clock")
                Spacer()
                orientation
            }
            .padding(.leading, 5)
            .frame(height: landscape ? 40 : 34)
            PlayerScrubber(times: times, time: position, canSeek: canSeek, scrubbing: scrubTime != nil,
                           hitHeight: landscape ? 44 : 34, change: change, finish: finish)
                .padding(.horizontal, 5)
        }
    }
}

@MainActor
struct PlayerScrubber: View {
    let times: PlayerPlaybackSession.Times
    let time: Double
    let canSeek: Bool
    let scrubbing: Bool
    let hitHeight: CGFloat
    var change: (Double) -> Void
    var finish: (Double) -> Void

    private let trackHeight: CGFloat = 2
    private let maximumThumb: CGFloat = 9

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width - maximumThumb)
            let progress = width * fraction(time)
            let buffered = width * fraction(times.buffered)
            let thumb: CGFloat = scrubbing ? maximumThumb : 5
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.28)).frame(width: width, height: trackHeight)
                Capsule().fill(.white.opacity(0.52)).frame(width: buffered, height: trackHeight)
                Capsule().fill(UXColor.accent).frame(width: progress, height: trackHeight)
                Circle().fill(UXColor.accent)
                    .frame(width: thumb, height: thumb).offset(x: progress - thumb / 2)
                    .opacity(times.duration > 0 ? 1 : 0)
            }
            .frame(width: width, height: geometry.size.height, alignment: .leading)
            .padding(.horizontal, maximumThumb / 2)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                guard canSeek, times.duration > 0 else { return }
                change(seconds(at: value.location.x, in: width))
            }.onEnded { value in
                guard canSeek, times.duration > 0 else { return }
                finish(seconds(at: value.location.x, in: width))
            })
        }
        .environment(\.colorScheme, .dark)
        .frame(height: hitHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Позиция воспроизведения")
        .accessibilityIdentifier("ux-player-scrubber")
        .accessibilityValue("\(playerClock(time)) из \(playerClock(times.duration))")
        .accessibilityAdjustableAction { direction in
            guard canSeek else { return }
            switch direction {
            case .increment: finish(PlayerUXRules.absoluteTime(time + 10, duration: times.duration))
            case .decrement: finish(PlayerUXRules.absoluteTime(time - 10, duration: times.duration))
            @unknown default: break
            }
        }
    }

    private func fraction(_ seconds: Double) -> CGFloat {
        guard times.duration > 0 else { return 0 }
        return CGFloat(PlayerUXRules.absoluteTime(seconds, duration: times.duration) / times.duration)
    }

    private func seconds(at x: CGFloat, in width: CGFloat) -> Double {
        Double(min(1, max(0, (x - maximumThumb / 2) / width))) * times.duration
    }
}

@MainActor
struct PlayerSubtitleOverlay: View {
    @ObservedObject var model: SubtitleModel
    @AppStorage("player-subtitle-size-v1") private var size = 16
    @AppStorage("player-subtitle-background-v1") private var background = true
    let external: String?
    let padding: CGFloat

    var body: some View {
        VStack {
            Spacer()
            if let external {
                caption(Text(verbatim: external))
            } else {
                ForEach(model.parts) { part in
                    if let image = part.image {
                        Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 90)
                    } else if let text = part.text {
                        caption(Text(AttributedString(text)))
                    }
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, padding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func caption(_ text: Text) -> some View {
        text.font(.system(size: CGFloat(min(26, max(12, size))), weight: .semibold))
            .multilineTextAlignment(.center)
            .foregroundStyle(.white)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(.black.opacity(background ? 0.78 : 0), in: RoundedRectangle(cornerRadius: 4))
            .shadow(color: .black.opacity(background ? 0 : 0.95), radius: 2)
    }
}

func playerSelectionRow(_ title: String, selected: Bool) -> some View {
    HStack {
        Text(title).foregroundStyle(.primary)
        Spacer(minLength: 6)
        if selected { Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true) }
    }
    .contentShape(Rectangle())
    .accessibilityAddTraits(selected ? .isSelected : [])
}

@MainActor
struct PlayerSubtitlesRows: View {
    @ObservedObject var playback: PlayerPlaybackSession
    @ObservedObject var model: SubtitleModel
    @AppStorage("player-subtitle-size-v1") private var size = 16
    @AppStorage("player-subtitle-background-v1") private var background = true
    var done: () -> Void

    var body: some View {
        let external = playback.variant.subtitles + playback.matchedSubtitles
        if !external.isEmpty || !model.subtitleInfos.isEmpty || !playback.nativeSubtitles.isEmpty {
        Section("Субтитры") {
            Button {
                playback.selectSubtitle()
                done()
            } label: {
                playerSelectionRow("Выкл", selected: playback.externalSubtitle == nil
                                   && model.selectedSubtitleInfo == nil && playback.selectedNativeSubtitle == nil)
            }
            ForEach(external, id: \.self) { subtitle in
                Button {
                    playback.selectSubtitle(external: subtitle)
                    done()
                } label: {
                    playerSelectionRow(subtitle.label, selected: playback.externalSubtitle?.url == subtitle.url)
                }
            }
            ForEach(model.subtitleInfos, id: \.subtitleID) { info in
                Button {
                    playback.selectSubtitle(info)
                    done()
                } label: {
                    playerSelectionRow(info.name, selected: model.selectedSubtitleInfo?.subtitleID == info.subtitleID)
                }
            }
            ForEach(playback.nativeSubtitles) { option in
                Button {
                    playback.selectNativeSubtitle(option)
                    done()
                } label: {
                    playerSelectionRow(option.name, selected: playback.selectedNativeSubtitle == option.id)
                }
            }
        }
        if (playback.externalSubtitle != nil && playback.assSubtitle == nil) || model.selectedSubtitleInfo != nil {
            Section("Оформление субтитров") {
                Stepper("Размер текста: \(size)", value: $size, in: 12...26, step: 2)
                Toggle("Тёмный фон", isOn: $background)
            }
        }
        if playback.externalSubtitle != nil || model.selectedSubtitleInfo != nil {
            Section("Синхронизация") {
                Stepper(value: Binding(get: { playback.subtitleDelaySteps }, set: playback.setSubtitleDelaySteps),
                        in: -300...300) {
                    Text("Смещение: \(playback.subtitleDelay.formatted(.number.sign(strategy: .always()).precision(.fractionLength(1)))) с")
                }
                Button("Сбросить смещение") { playback.setSubtitleDelaySteps(0) }
                    .disabled(playback.subtitleDelaySteps == 0)
                Text("Положительное смещение показывает реплики позже. Шаг 0,1 с.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        }
    }
}

@MainActor
struct PlayerSubtitleButton: View {
    @ObservedObject var model: SubtitleModel
    let hasOtherTracks: Bool
    let action: () -> Void

    var body: some View {
        if hasOtherTracks || !model.subtitleInfos.isEmpty {
            Button(action: action) {
                Image(systemName: "captions.bubble")
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Субтитры")
        }
    }
}

@MainActor
struct PlayerSpeedCard: View {
    @ObservedObject var playback: PlayerPlaybackSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 4) {
            Button {
                playback.setSpeed(100)
            } label: {
                Text(speedText(playback.speed))
                    .font(.title2.weight(.semibold).monospacedDigit())
                    .frame(minWidth: 68, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Сбросить скорость: \(speedText(playback.speed))")
            .accessibilityIdentifier("ux-speed-reset")
            HStack(spacing: 10) {
                PlayerFineSpeedStep(playback: playback, step: -5)
                PlayerFineSpeedSlider(playback: playback)
                PlayerFineSpeedStep(playback: playback, step: 5)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(idealWidth: 280, maxWidth: 360)
        .background(UXColor.surface)
        .foregroundStyle(UXColor.text)
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.caption.weight(.semibold))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Закрыть")
            .accessibilityIdentifier("ux-speed-close")
        }
    }
}

@MainActor
private struct PlayerFineSpeedStep: View {
    @ObservedObject var playback: PlayerPlaybackSession
    let step: Int

    var body: some View {
        Button {
            playback.setSpeed(PlayerUXRules.speed(playback.speed, adding: step))
        } label: {
            Image(systemName: step > 0 ? "plus" : "minus")
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 44, height: 44)
                .background(UXColor.background, in: Circle())
                .contentShape(Rectangle())
        }
        .accessibilityLabel(step > 0 ? "Ускорить на 0,05" : "Замедлить на 0,05")
        .accessibilityIdentifier(step > 0 ? "ux-speed-fine-plus" : "ux-speed-fine-minus")
        .disabled(PlayerUXRules.speed(playback.speed, adding: step) == playback.speed)
    }
}

@MainActor
private struct PlayerFineSpeedSlider: View {
    @ObservedObject var playback: PlayerPlaybackSession

    var body: some View {
        Slider(value: Binding(
            get: { Double(playback.speed) },
            set: { playback.setSpeed(Int($0.rounded())) }
        ), in: 50...200, step: 5)
        .tint(UXColor.accent)
        .accessibilityLabel("Точная скорость")
        .accessibilityValue(speedText(playback.speed))
    }
}

struct PlayerEpisodesPanel: View {
    private let seasons: [String?]
    private let bySeason: [String?: [PlayerEpisodeChoice]]
    var select: (PlayerEpisodeChoice) -> Void

    @State private var query = ""
    @State private var season: String?
    @State private var page: Int

    init(choices: [PlayerEpisodeChoice], select: @escaping (PlayerEpisodeChoice) -> Void) {
        self.select = select
        var seen = Set<String?>()
        seasons = choices.map(\.season).filter { seen.insert($0).inserted }
        let grouped = Dictionary(grouping: choices, by: \.season)
        bySeason = grouped
        let current = choices.first(where: \.isCurrent)
        let initialSeason = current.map(\.season) ?? choices.first?.season
        let index = grouped[initialSeason]?.firstIndex(where: \.isCurrent) ?? 0
        _season = State(initialValue: initialSeason)
        _page = State(initialValue: index / PlayerUXRules.episodePageSize)
    }

    var body: some View {
        let search = EpisodeSearchQuery(query)
        let visibleChoices = visibleChoices(matching: search)
        DetailSheet(title: "Эпизоды") {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").accessibilityHidden(true)
                TextField("Номер или название серии", text: $query,
                          prompt: Text("Номер или название серии").foregroundColor(UXColor.muted))
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                if !query.isEmpty {
                    Button("Очистить поиск", systemImage: "xmark.circle.fill") { query = "" }
                        .labelStyle(.iconOnly).frame(width: 44, height: 44)
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(UXColor.surface, in: .rect(cornerRadius: 10))
            if seasons.count > 1 || (queryIsEmpty && pages > 1) { filters }
            if visibleChoices.isEmpty {
                UXLibraryEmpty("Серия не найдена", subtitle: "Попробуйте другой номер или название.", symbol: "magnifyingglass")
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 128), spacing: 9)], spacing: 9) {
                    ForEach(visibleChoices) { choice in
                        DetailEpisodeTile(text: choice.label, label: choice.label, selected: choice.isCurrent,
                                          watched: false, offline: false) { select(choice) }
                    }
                }
            }
        } footer: {
            EmptyView()
        }
        .onChange(of: season) {
            query = ""
            page = (inSeason.firstIndex(where: \.isCurrent) ?? 0) / PlayerUXRules.episodePageSize
        }
        .sensoryFeedback(.selection, trigger: season)
    }

    private var filters: some View {
        HStack {
            if seasons.count > 1 {
                Picker("Сезон", selection: $season) {
                    ForEach(seasons, id: \.self) { key in
                        Text(seasonLabel(key)).tag(key)
                    }
                }
            }
            if pages > 1 && queryIsEmpty {
                Picker("Диапазон", selection: $page) {
                    ForEach(0..<pages, id: \.self) { index in
                        Text(rangeLabel(index)).tag(index)
                    }
                }
            }
        }
        .pickerStyle(.menu)
    }

    private var inSeason: [PlayerEpisodeChoice] { bySeason[season, default: []] }
    private var queryIsEmpty: Bool { query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var pages: Int { PlayerUXRules.episodePages(inSeason.count) }
    private func visibleChoices(matching search: EpisodeSearchQuery) -> [PlayerEpisodeChoice] {
        if !search.isEmpty {
            return inSeason.filter { search.matches(number: $0.number, name: $0.name, label: $0.label) }
        }
        let offset = min(page, pages - 1) * PlayerUXRules.episodePageSize
        return Array(inSeason.dropFirst(offset).prefix(PlayerUXRules.episodePageSize))
    }

    private func rangeLabel(_ index: Int) -> String {
        let size = PlayerUXRules.episodePageSize
        let first = index * size
        let last = min(inSeason.count - 1, first + size - 1)
        guard inSeason.indices.contains(first), inSeason.indices.contains(last) else { return "—" }
        return "\(inSeason[first].number ?? String(first + 1))–\(inSeason[last].number ?? String(last + 1))"
    }

    private func seasonLabel(_ key: String?) -> String {
        guard let key else { return "Без номера сезона" }
        return Int(key) != nil ? "Сезон \(key)" : key
    }
}
