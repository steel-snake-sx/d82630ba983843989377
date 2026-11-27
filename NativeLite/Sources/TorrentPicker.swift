#if NATIVE_TORRENT
import AVFoundation
import SwiftUI

struct TorrentPicker: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var engine: TorrentResourceLoader?
    @State private var files: [TorrentResourceLoader.File] = []
    @State private var selecting: Int32?
    @State private var connectedPeers: Int32 = 0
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
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(discoveryLabel)
                    if connectedPeers > 0 {
                        Text("Подключено пиров: \(connectedPeers)")
                            .font(.footnote).foregroundStyle(UXColor.muted)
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
                    connectedPeers = 0
                    attempt += 1
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            }
        }
        .sensoryFeedback(.selection, trigger: selecting)
        .task(id: attempt) {
            let generation = attempt
            var opened: TorrentResourceLoader?
            do {
                let loader = try await TorrentResourceLoader.open(url, session: session)
                opened = loader
                guard !Task.isCancelled, attempt == generation else { loader.close(); return }
                engine = loader
                let choices = try await loader.files { peers in
                    if attempt == generation, engine === loader, connectedPeers != peers {
                        connectedPeers = peers
                    }
                }
                try Task.checkCancellation()
                guard attempt == generation, engine === loader else { loader.close(); return }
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
                if !Task.isCancelled { problem = torrentMessage(error) }
            }
        }
        .task(id: selecting) {
            guard let id = selecting, let file = files.first(where: { $0.id == id }), let engine else { return }
            var openedServer: TorrentHTTPServer?
            do {
                let selected = try await engine.selectFile(file)
                try Task.checkCancellation()
                let server = TorrentHTTPServer(loader: engine, fileSize: selected.file.bytes, fileExtension: selected.ext)
                openedServer = server
                let localURL = try await server.start()
                try Task.checkCancellation()
                guard self.engine === engine, !handedOff else { server.stop(); engine.close(); return }
                handedOff = true
                start(localURL) {
                    server.stop()
                    engine.close()
                }
                dismiss()
            } catch {
                openedServer?.stop()
                engine.close()
                guard self.engine === engine else { return }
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

    private var discoveryLabel: String {
        if url.isFileURL { return "Читаем файл раздачи…" }
        return connectedPeers > 0 ? "Получаем список файлов…" : "Подключаемся к пирам…"
    }

    private func torrentMessage(_ error: Error) -> String {
        if let error = error as? TorrentResourceLoader.Failure { return error.localizedDescription }
        if let error = error as? TorrentMetainfo.Failure { return error.localizedDescription }
        if let error = error as? MediaLocationError { return error.localizedDescription }
        return "Не удалось открыть раздачу."
    }
}
#endif
