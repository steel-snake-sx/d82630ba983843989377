import AVFoundation
import Combine
import SwiftUI

/// Displays only renditions/tracks exposed by the active item. Changing a
/// maximum resolution keeps the HLS master and its audio/subtitle groups.
struct PlaybackOptions: View {
    let player: AVPlayer
    let url: URL
    let session: URLSession
    let previous: (() -> Void)?
    let next: (() -> Void)?
    var declaredQuality: String? = nil
    var externalSubtitles: [ExternalSubtitle] = []
    var externalSelection: Binding<ExternalSubtitle?> = .constant(nil)
    var externalSubtitleFailed = false

    @State private var audio: AVMediaSelectionGroup?
    @State private var subtitles: AVMediaSelectionGroup?
    @State private var selectionItem: AVPlayerItem?
    @State private var mediaSelection: AVMediaSelection?
    @State private var loadingTracks = true
    @State private var resolutions: [StreamQuality.Resolution] = []
    @State private var cap: StreamQuality.Resolution?
    @State private var checking = false
    @State private var inspected = false
    @State private var failed = false
    private var isHLS: Bool { StreamQuality.canInspectHLS(at: url) }

    var body: some View {
        let item = player.currentItem
        let groupsAreCurrent = item != nil && selectionItem === item
        let audio = groupsAreCurrent ? self.audio : nil
        let subtitles = groupsAreCurrent ? self.subtitles : nil
        Menu {
            if let previous { Button("Предыдущая серия", systemImage: "backward.end", action: previous) }
            if let next { Button("Следующая серия", systemImage: "forward.end", action: next) }
            if let item {
                if let audio, audio.options.contains(where: \.isPlayable) {
                    trackMenu("Аудиодорожка", group: audio, item: item)
                }
                if let subtitles, subtitles.options.contains(where: \.isPlayable) {
                    trackMenu("Встроенные субтитры", group: subtitles, item: item, isSubtitle: true)
                }
                if loadingTracks {
                    Button("Читаю дорожки…") {}.disabled(true)
                }
            }
            if !externalSubtitles.isEmpty {
                Menu("Внешние субтитры") {
                    Button { externalSelection.wrappedValue = nil } label: {
                        optionLabel("Выключить", selected: externalSelection.wrappedValue == nil)
                    }
                    ForEach(externalSubtitles, id: \.self) { track in
                        Button {
                            if let subtitles, subtitles.allowsEmptySelection, let item {
                                item.select(nil, in: subtitles)
                                mediaSelection = item.currentMediaSelection
                            }
                            externalSelection.wrappedValue = track
                        } label: {
                            optionLabel(track.label, selected: externalSelection.wrappedValue == track)
                        }
                    }
                    if externalSubtitleFailed {
                        Button("Файл субтитров недоступен или имеет неподдерживаемый формат") {}.disabled(true)
                    }
                }
            }
            if let declaredQuality {
                Button("Заявлено источником: \(declaredQuality)") {}.disabled(true)
            }
            if isHLS {
                if let maximum = resolutions.last {
                    Button("Максимум в плейлисте HLS: \(maximum.dimensions)") {}.disabled(true)
                }
                if !resolutions.isEmpty {
                    Menu("Предел качества") {
                        Button { setCap(nil) } label: {
                            optionLabel("Авто", selected: cap == nil)
                        }
                        ForEach(resolutions) { size in
                            Button { setCap(size) } label: {
                                optionLabel("До \(size.dimensions)", selected: size == self.cap)
                            }
                        }
                    }
                } else if checking {
                    Button("Читаю варианты HLS…") {}.disabled(true)
                } else if inspected {
                    Button("HLS: авто, варианты не указаны") {}.disabled(true)
                } else {
                    Button(failed ? "Повторить чтение качества HLS" : "Проверить варианты HLS") { checking = true }
                }
            }
            if previous == nil, next == nil, !loadingTracks,
               audio?.options.contains(where: \.isPlayable) != true,
               subtitles?.options.contains(where: \.isPlayable) != true, externalSubtitles.isEmpty, !isHLS {
                Button("Нет доступных настроек потока") {}.disabled(true)
            }
        } label: {
            Label("Дорожки и настройки", systemImage: "ellipsis.circle")
        }
        .task(id: item.map(ObjectIdentifier.init)) {
            selectionItem = nil
            mediaSelection = nil
            loadingTracks = true
            guard let item else {
                loadingTracks = false
                return
            }
            async let audioGroup = item.asset.loadMediaSelectionGroup(for: .audible)
            async let subtitleGroup = item.asset.loadMediaSelectionGroup(for: .legible)
            let availableAudio = try? await audioGroup
            let availableSubtitles = try? await subtitleGroup
            guard !Task.isCancelled, player.currentItem === item else { return }
            self.audio = availableAudio
            self.subtitles = availableSubtitles
            selectionItem = item
            mediaSelection = item.currentMediaSelection
            loadingTracks = false
        }
        .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.mediaSelectionDidChangeNotification)
            .receive(on: RunLoop.main)) { notification in
                guard let changedItem = notification.object as? AVPlayerItem,
                      changedItem === selectionItem, changedItem === player.currentItem else { return }
                mediaSelection = changedItem.currentMediaSelection
        }
        .task(id: checking) {
            guard checking else { return }
            do {
                let variants = try await StreamQuality.advertisedResolutions(session: session, url: url)
                guard !Task.isCancelled else { return }
                // Preserve the actual reported maximum even if a playlist
                // declares too many variants to display in a menu.
                resolutions = Array(variants.suffix(40))
                inspected = true
                failed = false
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
            }
            checking = false
        }
    }

    private func trackMenu(_ title: String, group: AVMediaSelectionGroup, item: AVPlayerItem,
                           isSubtitle: Bool = false) -> some View {
        let options = group.options.filter(\.isPlayable)
        let current = mediaSelection?.selectedMediaOption(in: group)
        let automatic = player.appliesMediaSelectionCriteriaAutomatically
            && mediaSelection?.mediaSelectionCriteriaCanBeAppliedAutomatically(to: group) == true
        let names = Dictionary(grouping: options, by: \.displayName)
        return Menu(title) {
            if player.appliesMediaSelectionCriteriaAutomatically {
                Button {
                    guard player.currentItem === item else { return }
                    if isSubtitle { externalSelection.wrappedValue = nil }
                    item.selectMediaOptionAutomatically(in: group)
                    mediaSelection = item.currentMediaSelection
                } label: {
                    optionLabel("Автоматически", selected: automatic)
                }
            }
            if group.allowsEmptySelection {
                Button {
                    guard player.currentItem === item else { return }
                    if isSubtitle { externalSelection.wrappedValue = nil }
                    item.select(nil, in: group)
                    mediaSelection = item.currentMediaSelection
                } label: {
                    optionLabel("Выключить", selected: !automatic && current == nil)
                }
            }
            ForEach(Array(options.enumerated()), id: \.offset) { entry in
                Button {
                    guard player.currentItem === item else { return }
                    if isSubtitle { externalSelection.wrappedValue = nil }
                    item.select(entry.element, in: group)
                    mediaSelection = item.currentMediaSelection
                } label: {
                    let name = entry.element.displayName
                    let label = (names[name]?.count ?? 0) > 1 ? "\(name) (\(entry.offset + 1))" : name
                    optionLabel(automatic && current == entry.element ? "\(label) · сейчас" : label,
                                selected: !automatic && current == entry.element)
                }
            }
        }
    }

    @ViewBuilder private func optionLabel(_ title: String, selected: Bool) -> some View {
        if selected { Label(title, systemImage: "checkmark") } else { Text(title) }
    }

    private func setCap(_ size: StreamQuality.Resolution?) {
        cap = size
        player.currentItem?.preferredMaximumResolution = size.map {
            CGSize(width: CGFloat($0.width), height: CGFloat($0.height))
        } ?? .zero
    }
}
