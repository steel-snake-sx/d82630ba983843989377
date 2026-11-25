import SwiftUI

struct MediaDetailScreen: View {
    let item: LibraryItem
    let endpoints: [StremioEndpoint]
    let session: URLSession
    let isSaved: Bool
    let toggleSaved: (LibraryItem) -> Void
    let play: (String) -> Void

    @State private var metadata: StremioMetadata?
    @State private var episodeID: String?
    @State private var resolved: [MediaLink] = []
    @State private var unavailable: [String] = []
    @State private var busy = false

    private var episodes: [StremioVideo] {
        var seen = Set<String>()
        return (metadata?.videos ?? []).filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
    }

    var body: some View {
        List {
            HStack(alignment: .top) {
                AsyncImage(url: (metadata?.poster ?? item.poster).flatMap(httpsURL)) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Image(systemName: "film").foregroundStyle(.secondary)
                }
                .frame(width: 90, height: 135)
                .clipped()
                Text(metadata?.description ?? (item.overview.isEmpty ? "Описание отсутствует" : item.overview))
            }
            Button(isSaved ? "Убрать из медиатеки" : "Сохранить в медиатеку") {
                var copy = item
                copy.poster = (metadata?.poster ?? item.poster).flatMap { httpsURL($0)?.absoluteString }
                copy.overview = metadata?.description ?? item.overview
                copy.trailer = metadata?.trailerURL ?? item.trailer
                toggleSaved(copy)
            }
            if let trailer = (metadata?.trailerURL ?? item.trailer).flatMap(httpsURL) {
                if ["m3u8", "mp4", "mov"].contains(trailer.pathExtension.lowercased()) {
                    Button("Смотреть трейлер") { play(trailer.absoluteString) }
                } else {
                    Link("Открыть трейлер ↗", destination: trailer)
                }
            }
            if !episodes.isEmpty {
                Picker("Серия", selection: $episodeID) {
                    Text("Выбери серию").tag(nil as String?)
                    ForEach(episodes, id: \.id) { episode in
                        let identity = [episode.season.map { "С\($0)" }, episode.episode.map { "Э\($0)" }]
                            .compactMap { $0 }.joined()
                        Text([identity, episode.title ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                            .tag(Optional(episode.id))
                    }
                }
            }
            Section("Смотреть") {
                if busy { ProgressView("Поиск вариантов просмотра…") }
                if item.sources.isEmpty && resolved.isEmpty && !busy {
                    Text(item.stremio?.type == "series" && episodeID == nil && !episodes.isEmpty
                         ? "Выбери серию, чтобы увидеть источники." : "Нет доступных вариантов просмотра.")
                        .foregroundStyle(.secondary)
                }
                ForEach(Array((item.sources + resolved).enumerated()), id: \.offset) { entry in
                    StreamRow(link: entry.element, session: session, play: play)
                        .id(entry.element)
                }
                ForEach(Array(unavailable.enumerated()), id: \.offset) { entry in
                    Text(entry.element).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(item.title)
        .task(id: episodeID) { await refresh(episode: episodeID) }
    }

    @MainActor private func refresh(episode: String?) async {
        guard let reference = item.stremio else { return }
        busy = true
        resolved = []
        unavailable = []
        var results: [MediaLink] = []
        var problems: [String] = []
        var details = metadata
        for endpoint in endpoints {
            guard !Task.isCancelled else { return }
            let source = StremioSource(session: session, endpoint: endpoint)
            do {
                let manifest = try await source.manifest()
                if details == nil && manifest.provides("meta", item: reference) {
                    do { details = try await source.metadata(reference) }
                    catch { problems.append("\(endpoint.manifest.host ?? "Stremio"): карточка недоступна.") }
                }
                if manifest.provides("stream", item: reference) {
                    results += try await source.streams(reference, videoID: episode)
                }
            } catch {
                problems.append("\(endpoint.manifest.host ?? "Stremio"): источник недоступен.")
            }
        }
        guard !Task.isCancelled, episode == episodeID else { return }
        metadata = details
        var seen = Set<MediaLink>()
        resolved = results.filter { seen.insert($0).inserted }
        unavailable = problems
        busy = false
    }
}

private struct StreamRow: View {
    let link: MediaLink
    let session: URLSession
    let play: (String) -> Void
    @State private var maximum: Int?
    @State private var checked = false
    @State private var checking = false
    @State private var probeFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if link.opensExternally == true, let url = httpsURL(link.url) {
                Link("\(link.title) · открыть плеер ↗", destination: url)
            } else if case .torrent? = try? PlaybackLocation(link.url) {
                Text(link.title).foregroundStyle(.secondary)
                Text("Торрент-движок ещё не подключён.").font(.caption)
            } else {
                Button(link.title) { play(link.url) }
            }
            if let voice = link.voice { Text(voice).font(.caption) }
            Text(qualityDescription).font(.caption).foregroundStyle(.secondary)
            if link.opensExternally != true, let url = httpsURL(link.url),
               url.pathExtension.lowercased() == "m3u8", !checked {
                Button(checking ? "Читаю плейлист…" : "Узнать максимум качества") {
                    checking = true
                }
                .buttonStyle(.borderless)
                .disabled(checking)
                .task(id: checking) {
                    guard checking else { return }
                    do {
                        let measured = try await StreamQuality.advertisedMaximum(session: session, url: url)
                        guard !Task.isCancelled else { return }
                        maximum = measured
                        checked = true
                        probeFailed = false
                    } catch {
                        guard !Task.isCancelled else { return }
                        probeFailed = true
                    }
                    checking = false
                }
            }
            if probeFailed { Text("Не удалось прочитать HLS-плейлист.").font(.caption).foregroundStyle(.secondary) }
        }
    }

    private var qualityDescription: String {
        if let maximum { return "До \(maximum)p по HLS" }
        if let label = link.quality ?? StreamQuality.declared(in: link.title) {
            return checked ? "Заявлено: \(label) · HLS не указал максимум" : "Заявлено: \(label)"
        }
        return checked ? "Плейлист не указал максимум" : "Качество не указано"
    }
}
