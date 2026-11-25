import AVFoundation
import SwiftUI

/// Displays only renditions/tracks exposed by the active item. Changing a
/// maximum resolution keeps the HLS master and its audio/subtitle groups.
struct PlaybackOptions: View {
    let player: AVPlayer
    let url: URL
    let session: URLSession
    let previous: (() -> Void)?
    let next: (() -> Void)?

    @State private var audio: AVMediaSelectionGroup?
    @State private var subtitles: AVMediaSelectionGroup?
    @State private var resolutions: [StreamQuality.Resolution] = []
    @State private var cap: StreamQuality.Resolution?
    @State private var checking = false
    @State private var inspected = false
    @State private var failed = false
    @State private var selectionChanged = 0

    private var isHLS: Bool { url.scheme?.lowercased() == "https" && url.pathExtension.lowercased() == "m3u8" }

    var body: some View {
        Menu {
            if let previous { Button("Предыдущая серия", systemImage: "backward.end", action: previous) }
            if let next { Button("Следующая серия", systemImage: "forward.end", action: next) }
            if let audio, !audio.options.isEmpty { trackMenu("Аудиодорожка", group: audio) }
            if let subtitles, !subtitles.options.isEmpty { trackMenu("Субтитры", group: subtitles) }
            if isHLS {
                if !resolutions.isEmpty {
                    Menu("Предел качества") {
                        Button { setCap(nil) } label: {
                            optionLabel("Авто", selected: cap == nil)
                        }
                        ForEach(resolutions) { size in
                            Button { setCap(size) } label: {
                                optionLabel("До \(size.height)p · \(size.width)×\(size.height)", selected: size == cap)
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
            if previous == nil, next == nil, audio?.options.isEmpty != false, subtitles?.options.isEmpty != false, !isHLS {
                Button("Нет доступных настроек потока") {}.disabled(true)
            }
        } label: {
            Label("Дорожки и настройки", systemImage: "ellipsis.circle")
        }
        .task {
            guard let item = player.currentItem else { return }
            async let audioGroup = item.asset.loadMediaSelectionGroup(for: .audible)
            async let subtitleGroup = item.asset.loadMediaSelectionGroup(for: .legible)
            audio = try? await audioGroup
            subtitles = try? await subtitleGroup
        }
        .task(id: checking) {
            guard checking else { return }
            do {
                let variants = try await StreamQuality.advertisedResolutions(session: session, url: url)
                guard !Task.isCancelled else { return }
                resolutions = Array(variants.prefix(40))
                inspected = true
                failed = false
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
            }
            checking = false
        }
    }

    private func trackMenu(_ title: String, group: AVMediaSelectionGroup) -> some View {
        Menu(title) {
            Button("Автоматически") {
                player.currentItem?.selectMediaOptionAutomatically(in: group)
                selectionChanged += 1
            }
            if group.allowsEmptySelection {
                Button("Выключить") {
                    player.currentItem?.select(nil, in: group)
                    selectionChanged += 1
                }
            }
            ForEach(Array(group.options.enumerated()), id: \.offset) { entry in
                Button {
                    player.currentItem?.select(entry.element, in: group)
                    selectionChanged += 1
                } label: {
                    optionLabel(entry.element.displayName,
                                selected: player.currentItem?.currentMediaSelection.selectedMediaOption(in: group) == entry.element)
                }
            }
        }
        .id(selectionChanged)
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
