#if NATIVE_TORRENT
import AVFoundation
import SwiftUI

struct TorrentPicker: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var engine: TorrentResourceLoader?
    @State private var files: [TorrentResourceLoader.File] = []
    @State private var selecting: Int32?
    @State private var problem: String?
    @State private var handedOff = false
    @State private var attempt = 0

    let url: URL
    let preferredIndex: Int?
    let session: URLSession
    let start: (URL, @escaping () -> Void) -> Void

    var body: some View {
        DetailSheet(title: "Файлы раздачи") {
            if let problem {
                UXLibraryEmpty("Не удалось открыть раздачу", subtitle: problem, symbol: "exclamationmark.triangle")
            } else if selecting != nil {
                ProgressView("Подготавливаем видео…")
            } else if files.isEmpty {
                let loading = url.isFileURL ? "Читаем файл раздачи…" : "Получаем список файлов раздачи…"
                ProgressView(loading)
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
                    attempt += 1
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            }
        }
        .sensoryFeedback(.selection, trigger: selecting)
        .task(id: attempt) {
            do {
                let loader = try await TorrentResourceLoader.open(url, session: session)
                guard !Task.isCancelled else { loader.close(); return }
                engine = loader
                let choices = try await loader.files()
                try Task.checkCancellation()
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
                engine?.close()
                engine = nil
                if !Task.isCancelled { problem = torrentMessage(error) }
            }
        }
        .task(id: selecting) {
            guard let id = selecting, let file = files.first(where: { $0.id == id }), let engine else { return }
            do {
                let selected = try await engine.selectFile(file)
                let server = TorrentHTTPServer(loader: engine, fileSize: selected.file.bytes, fileExtension: selected.ext)
                let localURL = try await server.start()
                try Task.checkCancellation()
                handedOff = true
                start(localURL) {
                    server.stop()
                    engine.close()
                }
                dismiss()
            } catch {
                engine.close()
                self.engine = nil
                if !Task.isCancelled { problem = torrentMessage(error) }
            }
        }
        .onDisappear { if !handedOff { engine?.close() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background, !handedOff {
                engine?.close()
                dismiss()
            }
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
