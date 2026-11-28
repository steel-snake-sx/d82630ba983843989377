#if NATIVE_TORRENT
import AVFoundation
import SwiftUI

struct TorrentPicker: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var engine: TorrentResourceLoader?
    @State private var files: [TorrentResourceLoader.File] = []
    @State private var selecting: Int32?
    @State private var status: TorrentResourceLoader.StartupStatus?
    @State private var problem: String?
    @State private var handedOff = false
    @State private var attempt = 0
    @State private var trace: PlaybackStartupTrace?

    let url: URL
    let preferredIndex: Int?
    let session: URLSession
    let peerWaitSeconds: Int
    let initialTrace: PlaybackStartupTrace
    let start: (URL, PlaybackStartupTrace, @escaping () async throws -> StremioSubtitleFile, @escaping () -> Void) -> Void

    var body: some View {
        DetailSheet(title: "Файлы раздачи") {
            if let problem {
                UXLibraryEmpty("Не удалось открыть раздачу", subtitle: problem, symbol: "exclamationmark.triangle")
            } else if selecting != nil || files.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(discoveryLabel)
                    if let status {
                        Text("Осталось: \(status.seconds) с · Найдено: \(status.known) · Подключено: \(status.connected)")
                            .font(.footnote).foregroundStyle(UXColor.muted)
                        if status.phase == .video, status.bytes > 0 {
                            Text("Получено: \(status.bytes.formatted(.byteCount(style: .file)))")
                                .font(.footnote).foregroundStyle(UXColor.muted)
                        }
                    }
                }
            }
            if !files.isEmpty {
                UXGroup {
                    LazyVStack(spacing: 0) {
                        ForEach(files) { file in
                            if file.id != files.first?.id { UXRule() }
                            Button {
                                selecting = file.id
                            } label: {
                                UXRowLabel(title: file.name, subtitle: file.bytes.formatted(.byteCount(style: .file)),
                                           icon: "film", chevron: true)
                            }
                            .buttonStyle(.plain)
                            .disabled(selecting != nil || problem != nil)
                        }
                    }
                }
            }
        } footer: {
            if problem != nil {
                DetailPrimaryButton(title: "Повторить", symbol: "arrow.clockwise") {
                    problem = nil
                    selecting = nil
                    files = []
                    status = nil
                    attempt += 1
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                Button("Выбрать другой источник") { dismiss() }
                    .padding(.bottom, 8)
            }
        }
        .sensoryFeedback(.selection, trigger: selecting)
        .task(id: attempt) {
            let generation = attempt
            let currentTrace = generation == 0 ? initialTrace : PlaybackStartupTrace()
            if generation != 0 { currentTrace.mark(.selected) }
            trace = currentTrace
            var opened: TorrentResourceLoader?
            do {
                let loader = try await TorrentResourceLoader.open(url, session: session, trace: currentTrace)
                opened = loader
                guard !Task.isCancelled, attempt == generation else { loader.close(); return }
                engine = loader
                let choices = try await loader.files(peerWaitSeconds: peerWaitSeconds) { progress in
                    if attempt == generation, engine === loader {
                        status = progress
                    }
                }
                try Task.checkCancellation()
                guard attempt == generation, engine === loader else { loader.close(); return }
                status = nil
                // A Stremio fileIdx is a real file index, including files the
                // player cannot open. Never silently play another episode.
                if let preferredIndex {
                    guard let choice = choices.first(where: { Int($0.id) == preferredIndex }) else {
                        throw TorrentResourceLoader.Failure.unsupported
                    }
                    files = [choice]
                    selecting = choice.id
                } else {
                    guard !choices.isEmpty else { throw TorrentResourceLoader.Failure.unsupported }
                    files = choices
                    if choices.count == 1 { selecting = choices[0].id }
                }
            } catch {
                opened?.close()
                guard attempt == generation else { return }
                if let opened, engine === opened { engine = nil }
                if !Task.isCancelled {
                    currentTrace.mark(.routeFailed)
                    problem = torrentMessage(error)
                }
            }
        }
        .task(id: selecting) {
            guard let id = selecting, let file = files.first(where: { $0.id == id }), let engine, let trace else { return }
            var openedServer: TorrentHTTPServer?
            do {
                let selected = try await engine.selectFile(file)
                try Task.checkCancellation()
                let server = TorrentHTTPServer(loader: engine, fileSize: selected.file.bytes, fileExtension: selected.ext,
                                               trace: trace)
                openedServer = server
                async let address = server.start()
                try await engine.waitForVideo(file: selected.file, seconds: peerWaitSeconds) { progress in
                    if self.engine === engine { status = progress }
                }
                let localURL = try await address
                try Task.checkCancellation()
                guard self.engine === engine, !handedOff else { server.stop(); engine.close(); return }
                handedOff = true
                start(localURL, trace, { try await engine.subtitleFile(for: selected.file) }) {
                    server.stop()
                    engine.close()
                }
                dismiss()
            } catch {
                openedServer?.stop()
                engine.close()
                guard self.engine === engine else { return }
                self.engine = nil
                if !Task.isCancelled {
                    trace.mark(.routeFailed)
                    problem = torrentMessage(error)
                }
            }
        }
        .onDisappear {
            if !handedOff {
                if problem == nil { trace?.mark(.cancelled) }
                engine?.close()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background, !handedOff {
                engine?.close()
                dismiss()
            }
        }
    }

    private var discoveryLabel: String {
        switch status?.phase {
        case .discovery: return "Ищем пиры и подключаемся…"
        case .metadata: return "Получаем список файлов…"
        case .video: return "Получаем первые данные видео…"
        case nil:
            if selecting != nil { return "Подготавливаем видео…" }
            return url.isFileURL ? "Читаем файл раздачи…" : "Открываем раздачу…"
        }
    }

    private func torrentMessage(_ error: Error) -> String {
        if let error = error as? TorrentResourceLoader.Failure { return error.localizedDescription }
        if let error = error as? TorrentMetainfo.Failure { return error.localizedDescription }
        if let error = error as? MediaLocationError { return error.localizedDescription }
        return "Не удалось открыть раздачу."
    }
}
#endif
