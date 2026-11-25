import SwiftUI

struct MediaDetailScreen: View {
    let item: LibraryItem
    let endpoints: [StremioEndpoint]
    let fallbackMetadata: [StremioEndpoint]
    let session: URLSession
    let isSaved: Bool
    let initialEpisode: String?
    let aniLibriaEnabled: Bool
    let toggleSaved: (LibraryItem) -> Void
    let play: (MediaLink, WatchContext?) -> Void

    @State private var metadata: StremioMetadata?
    @State private var episodeID: String?
    @State private var localEpisodes: [Episode] = []
    @State private var movieLinks: [MediaLink] = []
    @State private var detailsLoaded = false
    @State private var detailWarnings: [String] = []
    @State private var resolved: [MediaLink] = []
    @State private var resolvedFor: Lookup?
    @State private var unavailable: [String] = []
    @State private var busy = false

    private struct Episode: Identifiable {
        let id: String
        let label: String
        var stremioID: String?
        var links: [MediaLink] = []
    }

    private struct Lookup: Equatable {
        let loaded: Bool
        let episodeID: String?
    }

    private var episodes: [Episode] {
        var seen = Set<String>()
        let videos = item.stremio?.type == "series" ? metadata?.videos ?? [] : []
        return videos.prefix(1500).compactMap { video -> Episode? in
            guard !video.id.isEmpty, seen.insert(video.id).inserted else { return nil }
            let number = [video.season.map { "С\($0)" }, video.episode.map { "Э\($0)" }].compactMap { $0 }.joined()
            let label = [number, video.title ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
            return Episode(id: "stremio:\(video.id)", label: label.isEmpty ? "Серия" : label, stremioID: video.id)
        } + localEpisodes
    }

    private var selected: Episode? { episodes.first { $0.id == episodeID } }
    private var lookup: Lookup { Lookup(loaded: detailsLoaded, episodeID: episodeID) }

    var body: some View {
        let request = lookup
        List {
            header
            if !episodes.isEmpty {
                Section("Сезоны и эпизоды") {
                    Picker("Серия", selection: $episodeID) {
                        Text("Выбери серию").tag(nil as String?)
                        ForEach(episodes) { episode in
                            Text(episode.label).tag(Optional(episode.id))
                        }
                    }
                }
            }
            streams
            let summary = metadata?.description ?? item.overview
            if !summary.isEmpty {
                Section("Описание") {
                    Text(summary).font(.subheadline).lineSpacing(4)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadDetails() }
        .task(id: request) { await refresh(request) }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            LitePoster(address: metadata?.poster ?? item.poster).frame(width: 96)
            VStack(alignment: .leading, spacing: 8) {
                Text(item.title).font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                if let year = item.year {
                    Text(year, format: .number.grouping(.never)).foregroundStyle(.secondary)
                }
                if let rating = item.rating, rating.isFinite, (0.01...10).contains(rating) {
                    Label(rating.formatted(.number.precision(.fractionLength(1))), systemImage: "star.fill")
                        .foregroundStyle(.secondary)
                }
                if let count = item.episodeCount, count > 1 {
                    Label("Серий: \(count)", systemImage: "list.number").foregroundStyle(.secondary)
                }
                Button {
                    var copy = item
                    copy.poster = (metadata?.poster ?? item.poster).flatMap { httpsURL($0)?.absoluteString }
                    copy.overview = metadata?.description ?? item.overview
                    copy.trailer = metadata?.trailerURL ?? item.trailer
                    toggleSaved(copy)
                } label: {
                    Label(isSaved ? "В моём списке" : "В мой список", systemImage: isSaved ? "bookmark.fill" : "bookmark")
                }
                .buttonStyle(.borderless)
                if let trailer = (metadata?.trailerURL ?? item.trailer).flatMap(httpsURL) {
                    if ["m3u8", "mp4", "mov"].contains(trailer.pathExtension.lowercased()) {
                        Button("Смотреть трейлер") {
                            play(MediaLink(title: "Трейлер", url: trailer.absoluteString), nil)
                        }
                        .buttonStyle(.borderless)
                    } else {
                        Link("Открыть трейлер ↗", destination: trailer)
                    }
                }
            }
            .font(.subheadline)
        }
    }

    private var streams: some View {
        let episode = selected
        let needsEpisode = !episodes.isEmpty || item.stremio?.type == "series"
        let currentStreams = resolvedFor == lookup ? resolved : []
        let links = needsEpisode ? (episode?.links ?? []) + currentStreams : item.sources + movieLinks + currentStreams
        return Section("Смотреть") {
            if busy || !detailsLoaded { ProgressView("Поиск вариантов просмотра…") }
            if links.isEmpty && !busy && detailsLoaded {
                Text(!episodes.isEmpty && episode == nil
                     ? "Выбери серию, чтобы увидеть источники." : "Нет доступных вариантов просмотра.")
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(links.enumerated()), id: \.offset) { entry in
                StreamRow(link: entry.element, session: session) { link in
                    play(link, WatchContext(item: item, episodeID: episode?.id, episodeLabel: episode?.label))
                }
                .id(entry.element)
            }
            ForEach(Array((detailWarnings + unavailable).enumerated()), id: \.offset) { entry in
                Text(entry.element).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @MainActor private func loadDetails() async {
        guard !detailsLoaded else { return }
        var warnings: [String] = []
        if let reference = item.stremio {
            let imdb = reference.itemID.range(of: #"^tt[0-9]+$"#, options: .regularExpression) != nil
            for endpoint in endpoints + (imdb ? fallbackMetadata : []) {
                guard !Task.isCancelled else { return }
                let source = StremioSource(session: session, endpoint: endpoint)
                do {
                    guard try await source.manifest().provides("meta", item: reference) else { continue }
                    metadata = try await source.metadata(reference)
                    break
                } catch {
                    warnings.append("\(endpoint.manifest.host ?? "Stremio"): карточка недоступна.")
                }
            }
        }
        var local: [Episode] = []
        var standalone: [MediaLink] = []
        for release in (aniLibriaEnabled ? item.aniLibriaIDs ?? [] : []).prefix(3) {
            guard !Task.isCancelled else { return }
            do {
                let entries = try await AniLibriaSource(session: session).episodes(for: release)
                if item.kind == .movie, entries.count == 1, let movie = entries.first {
                    standalone += movie.links
                } else {
                    local += entries.map {
                        Episode(id: "anilibria:\(release):\($0.id)", label: "\($0.label) · AniLibria", links: $0.links)
                    }
                }
            } catch {
                warnings.append("AniLibria: список серий недоступен.")
            }
        }
        guard !Task.isCancelled else { return }
        localEpisodes = local
        movieLinks = standalone
        detailWarnings = warnings
        if let initialEpisode, episodes.contains(where: { $0.id == initialEpisode }) {
            episodeID = initialEpisode
        }
        detailsLoaded = true
    }

    @MainActor private func refresh(_ request: Lookup) async {
        guard request.loaded, request == lookup, !Task.isCancelled else { return }
        resolved = []
        resolvedFor = nil
        unavailable = []
        busy = false
        let videoID = selected?.stremioID
        guard let reference = item.stremio, reference.type != "series" || videoID != nil else { return }
        busy = true
        var results: [MediaLink] = []
        var problems: [String] = []
        for endpoint in endpoints {
            guard !Task.isCancelled else { return }
            let source = StremioSource(session: session, endpoint: endpoint)
            do {
                let manifest = try await source.manifest()
                if manifest.provides("stream", item: reference) {
                    results += try await source.streams(reference, videoID: videoID)
                }
            } catch {
                problems.append("\(endpoint.manifest.host ?? "Stremio"): источник недоступен.")
            }
        }
        guard !Task.isCancelled, request == lookup else { return }
        var seen = Set<MediaLink>()
        resolved = results.filter { seen.insert($0).inserted }
        resolvedFor = request
        unavailable = problems
        busy = false
    }
}

private struct StreamRow: View {
    let link: MediaLink
    let session: URLSession
    let play: (MediaLink) -> Void
    @State private var maximum: Int?
    @State private var checked = false
    @State private var checking = false
    @State private var probeFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if link.opensExternally == true, let url = httpsURL(link.url) {
                Link("\(link.title) · открыть плеер ↗", destination: url)
            } else if case .torrent? = try? PlaybackLocation(link.url) {
                #if NATIVE_TORRENT
                Button { play(link) } label: { Label(link.title, systemImage: "arrow.down.circle") }
                #else
                Text(link.title).foregroundStyle(.secondary)
                Text("Торрент-движок ещё не подключён.").font(.caption)
                #endif
            } else {
                Button(link.title) { play(link) }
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
