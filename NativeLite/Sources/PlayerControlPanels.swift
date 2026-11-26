import KSPlayer
import SwiftUI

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
        text.font(.subheadline.weight(.semibold))
            .multilineTextAlignment(.center)
            .foregroundStyle(.white)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 4))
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
    var done: () -> Void

    var body: some View {
        Section("Субтитры") {
            Button {
                playback.selectSubtitle()
                done()
            } label: {
                playerSelectionRow("Выкл", selected: playback.externalSubtitle == nil && model.selectedSubtitleInfo == nil)
            }
            ForEach(playback.variant.subtitles, id: \.self) { subtitle in
                Button {
                    playback.selectSubtitle(external: subtitle)
                    done()
                } label: {
                    playerSelectionRow(subtitle.label, selected: playback.externalSubtitle == subtitle)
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
        }
    }
}

@MainActor
struct PlayerSpeedPanel: View {
    @ObservedObject var playback: PlayerPlaybackSession
    @Binding var preferred: PlayerSpeedMode
    @State private var mode: PlayerSpeedMode

    init(playback: PlayerPlaybackSession, preferred: Binding<PlayerSpeedMode>) {
        self.playback = playback
        _preferred = preferred
        _mode = State(initialValue: preferred.wrappedValue)
    }

    var body: some View {
        Section {
            Picker("Режим регулировки", selection: $mode) {
                Text("Быстрый").tag(PlayerSpeedMode.quick)
                Text("Точный").tag(PlayerSpeedMode.fine)
            }
            .pickerStyle(.segmented)
            .onChange(of: mode) { _, value in preferred = value }
        }
        if mode == .quick {
            Section("Скорость воспроизведения") {
                ForEach(PlayerUXRules.quickSpeeds, id: \.self) { value in
                    Button {
                        playback.setSpeed(value)
                    } label: {
                        playerSelectionRow(speedText(value), selected: playback.speed == value)
                    }
                }
            }
        } else {
            Section("Шаг 0,05×") {
                HStack(spacing: 12) {
                    PlayerFineSpeedStep(playback: playback, step: -5)
                    Spacer()
                    Text(speedText(playback.speed))
                        .font(.title2.weight(.semibold).monospacedDigit())
                        .accessibilityLabel("Текущая скорость: \(speedText(playback.speed))")
                    Spacer()
                    PlayerFineSpeedStep(playback: playback, step: 5)
                }
                .buttonStyle(.borderless)
                PlayerFineSpeedSlider(playback: playback)
            }
        }
    }
}

@MainActor
struct PlayerSpeedCard: View {
    @ObservedObject var playback: PlayerPlaybackSession
    @Binding var preferred: PlayerSpeedMode
    let landscape: Bool
    var done: () -> Void
    @State private var mode = PlayerSpeedMode.fine

    var body: some View {
        ZStack(alignment: landscape ? .center : .bottom) {
            Color.black.opacity(0.54).ignoresSafeArea()
                .onTapGesture(perform: done)
                .accessibilityHidden(true)
            ViewThatFits(in: .vertical) {
                cardContent.fixedSize(horizontal: false, vertical: true)
                ScrollView { cardContent }
            }
            .padding(16)
            .frame(maxWidth: 450)
            .background(UXColor.surface, in: RoundedRectangle(cornerRadius: 20))
            .padding(landscape ? 12 : 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var cardContent: some View {
        VStack(spacing: 11) {
            HStack(spacing: 4) {
                Text("Скорость воспроизведения")
                    .font(.title3.weight(.bold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                Button(action: done) {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Закрыть")
            }
            Picker("Режим регулировки", selection: $mode) {
                Text("Быстро · 0,25×").tag(PlayerSpeedMode.quick)
                Text("Точно · 0,05×").tag(PlayerSpeedMode.fine)
            }
            .pickerStyle(.segmented)
            .onChange(of: mode) { _, value in preferred = value }
            Text(speedText(playback.speed))
                .font(.largeTitle.weight(.bold).monospacedDigit())
                .accessibilityLabel("Текущая скорость: \(speedText(playback.speed))")
            if mode == .fine {
                HStack(alignment: .top, spacing: 8) {
                    PlayerFineSpeedStep(playback: playback, step: -5)
                    VStack(spacing: 0) {
                        PlayerFineSpeedSlider(playback: playback)
                        HStack {
                            Text("0,5×")
                            Spacer()
                            Text("1×")
                            Spacer()
                            Text("2×")
                        }
                        .font(.caption2).foregroundStyle(UXColor.muted)
                        .accessibilityHidden(true)
                    }
                    PlayerFineSpeedStep(playback: playback, step: 5)
                }
                .buttonStyle(.plain)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 58), spacing: 5)], spacing: 5) {
                    ForEach(PlayerUXRules.quickSpeeds, id: \.self) { value in
                        Button {
                            playback.setSpeed(value)
                        } label: {
                            Text(speedText(value)).font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                                .background(playback.speed == value ? UXColor.fill.opacity(0.35) : UXColor.background,
                                            in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(playback.speed == value ? .isSelected : [])
                    }
                }
            }
            Text("Скорость применяется сразу. Таймкод сохраняется.")
                .font(.caption).foregroundStyle(UXColor.muted).frame(maxWidth: .infinity, alignment: .leading)
            Button(action: done) {
                Text("Готово").fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 35)
            }
            .buttonStyle(.borderedProminent)
            .tint(UXColor.fill)
        }
        .foregroundStyle(UXColor.text)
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
    let choices: [PlayerEpisodeChoice]
    var select: (PlayerEpisodeChoice) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var season: String?
    @State private var page: Int

    init(choices: [PlayerEpisodeChoice], select: @escaping (PlayerEpisodeChoice) -> Void) {
        self.choices = choices
        self.select = select
        let current = choices.first(where: \.isCurrent)
        let initialSeason = current.map(\.season) ?? choices.first?.season
        let index = choices.filter { $0.season == initialSeason }.firstIndex(where: \.isCurrent) ?? 0
        _season = State(initialValue: initialSeason)
        _page = State(initialValue: index / PlayerUXRules.episodePageSize)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if seasons.count > 1 || (queryIsEmpty && pages > 1) { filters }
                    if visibleChoices.isEmpty {
                        ContentUnavailableView.search(text: query)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 128), spacing: 9)], spacing: 9) {
                            ForEach(visibleChoices) { choice in
                                Button { select(choice) } label: {
                                    HStack(spacing: 5) {
                                        Text(choice.label).lineLimit(3)
                                        if choice.isCurrent {
                                            Image(systemName: "checkmark").accessibilityHidden(true)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 3)
                                    .background(choice.isCurrent ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.06),
                                                in: RoundedRectangle(cornerRadius: 10))
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(choice.isCurrent ? .isSelected : [])
                            }
                        }
                    }
                }
                .padding()
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Номер или название")
            .navigationTitle("Серии")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Готово") { dismiss() } } }
            .onChange(of: season) {
                query = ""
                page = (inSeason.firstIndex(where: \.isCurrent) ?? 0) / PlayerUXRules.episodePageSize
            }
        }
        .presentationDetents([.large])
        .presentationCornerRadius(24)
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

    private var seasons: [String?] {
        var seen = Set<String?>()
        return choices.map(\.season).filter { seen.insert($0).inserted }
    }

    private var inSeason: [PlayerEpisodeChoice] { choices.filter { $0.season == season } }
    private var queryIsEmpty: Bool { query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var pages: Int { PlayerUXRules.episodePages(inSeason.count) }
    private var visibleChoices: [PlayerEpisodeChoice] {
        if !queryIsEmpty {
            return inSeason.filter { PlayerUXRules.episodeMatches(query, number: $0.number, name: $0.name, label: $0.label) }
        }
        let offset = min(page, pages - 1) * PlayerUXRules.episodePageSize
        return Array(inSeason.dropFirst(offset).prefix(PlayerUXRules.episodePageSize))
    }

    private func rangeLabel(_ index: Int) -> String {
        let size = PlayerUXRules.episodePageSize
        let first = index * size
        let last = min(inSeason.count - 1, first + size - 1)
        return "\(inSeason[first].number ?? String(first + 1))–\(inSeason[last].number ?? String(last + 1))"
    }

    private func seasonLabel(_ key: String?) -> String {
        guard let key else { return "Без номера сезона" }
        return Int(key) != nil ? "Сезон \(key)" : key
    }
}

struct PlayerSourcesPanel: View {
    let variants: [PlaybackAlternative]
    let current: PlaybackAlternative
    let startWithCurrentSource: Bool
    var select: (PlaybackAlternative) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            PlayerSourceRows(variants: variants, current: current, startWithCurrentSource: startWithCurrentSource, select: select)
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Готово") { dismiss() } } }
        }
        .presentationDetents([.large])
        .presentationCornerRadius(24)
    }
}

struct PlayerSourceRows: View {
    let variants: [PlaybackAlternative]
    let current: PlaybackAlternative
    let startWithCurrentSource: Bool
    var select: (PlaybackAlternative) -> Void

    private struct SourceGroup: Identifiable {
        let name: String
        let variants: [PlaybackAlternative]
        var id: String { name }
    }

    private var groups: [SourceGroup] {
        let groups = Dictionary(grouping: variants, by: \.sourceName)
        var seen = Set<String>()
        return variants.map(\.sourceName).filter { seen.insert($0).inserted }.map { SourceGroup(name: $0, variants: groups[$0] ?? []) }
    }

    var body: some View {
        if startWithCurrentSource, let group = groups.first(where: { $0.name == current.sourceName }) {
            PlayerSourceVariants(name: group.name, variants: group.variants, current: current, select: select)
        } else {
            List(groups) { group in
                NavigationLink {
                    PlayerSourceVariants(name: group.name, variants: group.variants, current: current, select: select)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        playerSelectionRow(group.name, selected: group.name == current.sourceName)
                        let voices = Set(group.variants.map(\.voiceName)).count
                        let qualities = Array(Set(group.variants.compactMap(\.quality))).sorted().joined(separator: " · ")
                        Text([voices > 1 ? "Озвучек: \(voices)" : "", qualities].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Источники")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

private struct PlayerSourceVariants: View {
    let name: String
    let variants: [PlaybackAlternative]
    let current: PlaybackAlternative
    var select: (PlaybackAlternative) -> Void
    @State private var voice: String
    @State private var selectedID: PlaybackAlternative.ID?

    init(name: String, variants: [PlaybackAlternative], current: PlaybackAlternative, select: @escaping (PlaybackAlternative) -> Void) {
        self.name = name
        self.variants = variants
        self.current = current
        self.select = select
        let voice = variants.first { $0.voiceName == current.voiceName }?.voiceName ?? variants.first?.voiceName ?? ""
        let byVoice = variants.filter { $0.voiceName == voice }
        _voice = State(initialValue: voice)
        _selectedID = State(initialValue: byVoice.first { $0.sameVariant(as: current) }?.id
                            ?? byVoice.first { $0.quality == current.quality }?.id ?? byVoice.first?.id)
    }

    var body: some View {
        List {
            Section("Озвучка и качество") {
                ForEach(voices, id: \.self) { name in
                    Button {
                        let oldQuality = selected?.quality
                        voice = name
                        selectedID = qualities.first { $0.quality == oldQuality }?.id ?? qualities.first?.id
                    } label: {
                        playerSelectionRow(name, selected: voice == name)
                    }
                    if voice == name {
                        ForEach(qualities) { option in
                            Button {
                                selectedID = option.id
                            } label: {
                                playerSelectionRow(qualityTitle(option), selected: selectedID == option.id)
                                    .padding(.leading, 14)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            Button {
                if let selected { select(selected) }
            } label: {
                Text("Переключить").fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 40)
            }
            .buttonStyle(.borderedProminent)
            .disabled(selected == nil || selected?.sameVariant(as: current) == true)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.regularMaterial)
        }
    }

    private var voices: [String] {
        var seen = Set<String>()
        return variants.map(\.voiceName).filter { seen.insert($0).inserted }
    }

    private var qualities: [PlaybackAlternative] { variants.filter { $0.voiceName == voice } }
    private var selected: PlaybackAlternative? { qualities.first { $0.id == selectedID } }

    private func qualityTitle(_ item: PlaybackAlternative) -> String {
        let base = item.quality ?? "Качество не указано"
        let matching = qualities.filter { $0.quality == item.quality }
        guard matching.count > 1, let index = matching.firstIndex(of: item) else { return base }
        return "\(base) · \(index + 1)"
    }
}
