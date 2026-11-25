import AVKit
import SwiftUI

@main
struct NativeLiteApp: App {
    var body: some Scene { WindowGroup { LibraryScreen() } }
}

private struct LibraryScreen: View {
    @AppStorage("library") private var savedData = Data()
    @AppStorage("feedURLs") private var feedData = Data()
    @State private var feedInput = ""
    @State private var streamInput = ""
    @State private var token = ""
    @State private var query = ""
    @State private var remote: [LibraryItem] = []
    @State private var messages: [String] = []
    @State private var loading = false
    @State private var reload = UUID()
    @State private var playback: Playback?
    @State private var error: String?

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        return URLSession(configuration: config)
    }()

    private var saved: [LibraryItem] { (try? JSONDecoder().decode([LibraryItem].self, from: savedData)) ?? [] }
    private var feeds: [String] { (try? JSONDecoder().decode([String].self, from: feedData)) ?? [] }
    private var refreshID: RefreshID { RefreshID(query: query, feeds: feeds, reload: reload) }

    var body: some View {
        TabView {
            NavigationStack {
                List {
                    if loading { ProgressView("Загрузка каталога…") }
                    ForEach(messages.indices, id: \.self) { Text(messages[$0]).font(.footnote) }
                    if !loading && remote.isEmpty && messages.isEmpty {
                        ContentUnavailableView("Каталог пуст", systemImage: "film",
                                               description: Text("Добавь JSON-каталог или ключ TMDB во вкладке «Источники»."))
                    }
                    ForEach(remote) { item in
                        NavigationLink { detail(item) } label: { row(item) }
                    }
                }
                .navigationTitle("Каталог")
                .searchable(text: $query, prompt: "Фильм или сериал")
                .refreshable { reload = UUID() }
            }
            .tabItem { Label("Каталог", systemImage: "film.stack") }

            NavigationStack {
                List(saved) { item in NavigationLink { detail(item) } label: { row(item) } }
                    .overlay {
                        if saved.isEmpty { ContentUnavailableView("Пока ничего не сохранено", systemImage: "bookmark") }
                    }
                    .navigationTitle("Медиатека")
            }
            .tabItem { Label("Медиатека", systemImage: "bookmark") }

            NavigationStack {
                Form {
                    Section("Каталоги") {
                        ForEach(feeds, id: \.self) { feed in
                            Text(httpsURL(feed)?.host ?? "Каталог")
                        }
                        .onDelete { offsets in
                            var current = feeds
                            current.remove(atOffsets: offsets)
                            feedData = (try? JSONEncoder().encode(current)) ?? Data()
                        }
                        address("HTTPS-адрес JSON-каталога", text: $feedInput)
                        Button("Добавить каталог") {
                            guard let url = httpsURL(feedInput) else { error = MediaLocationError.invalidURL.localizedDescription; return }
                            if !feeds.contains(url.absoluteString) && feeds.count < 8 {
                                feedData = (try? JSONEncoder().encode(feeds + [url.absoluteString])) ?? Data()
                            }
                            feedInput = ""
                        }
                    }
                    Section("TMDB") {
                        SecureField("Read Access Token (до перезапуска)", text: $token)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("Обновить каталог") { reload = UUID() }
                    }
                    Section("Прямое воспроизведение") {
                        address("HTTPS-видео или magnet", text: $streamInput)
                        Button("Открыть") { play(streamInput) }
                    }
                }
                .navigationTitle("Источники")
            }
            .tabItem { Label("Источники", systemImage: "link") }
        }
        .task(id: refreshID) { await loadCatalog() }
        .fullScreenCover(item: $playback) { playback in
            StreamPlayer(url: playback.url)
        }
        .alert("Не удалось открыть источник", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK") { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    private func address(_ placeholder: String, text: Binding<String>) -> some View {
        TextField(placeholder, text: text)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
    }

    private func row(_ item: LibraryItem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            poster(item, width: 54)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).font(.headline)
                Text(item.overview).lineLimit(2).foregroundStyle(.secondary)
            }
        }
    }

    private func detail(_ item: LibraryItem) -> some View {
        List {
            HStack(alignment: .top) {
                poster(item, width: 95)
                Text(item.overview.isEmpty ? "Описание отсутствует" : item.overview)
            }
            Button(saved.contains { $0.id == item.id } ? "Убрать из медиатеки" : "Сохранить в медиатеку") {
                let retained = saved.filter { $0.id != item.id }
                let next = retained.count == saved.count ? retained + [item] : retained
                savedData = (try? JSONEncoder().encode(next)) ?? Data()
            }
            Section("Смотреть") {
                if item.sources.isEmpty { Text("Для этой карточки нет источников.").foregroundStyle(.secondary) }
                ForEach(Array(item.sources.enumerated()), id: \.offset) { entry in
                    Button(entry.element.title) { play(entry.element.url) }
                }
            }
        }
        .navigationTitle(item.title)
    }

    private func poster(_ item: LibraryItem, width: CGFloat) -> some View {
        AsyncImage(url: item.poster.flatMap(httpsURL)) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            Image(systemName: "film").foregroundStyle(.secondary)
        }
        .frame(width: width, height: width * 1.5)
        .background(.quaternary)
        .clipShape(.rect(cornerRadius: 6))
    }

    @MainActor
    private func loadCatalog() async {
        let wanted = refreshID
        let search = wanted.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = token.trimmingCharacters(in: .whitespacesAndNewlines)
        loading = true
        var results: [LibraryItem] = []
        var failures: [String] = []
        do {
            try await Task.sleep(for: .milliseconds(300))
        } catch { return }
        if !key.isEmpty {
            do { results += try await TMDBCatalog(session: Self.session, token: key).load(query: search) }
            catch { failures.append("TMDB: \(displayError(error))") }
        }
        for feed in wanted.feeds {
            guard !Task.isCancelled else { return }
            guard let url = httpsURL(feed) else { continue }
            do {
                let rows = try await MediaFeed(session: Self.session).load(from: url)
                results += search.isEmpty ? rows : rows.filter { $0.title.localizedCaseInsensitiveContains(search) }
            } catch {
                failures.append("\(url.host ?? "Каталог"): \(displayError(error))")
            }
        }
        guard !Task.isCancelled, wanted == refreshID else { return }
        var seen = Set<String>()
        remote = results.filter { seen.insert($0.id).inserted }
        messages = failures
        loading = false
    }

    private func displayError(_ error: Error) -> String {
        (error as? MediaLocationError)?.localizedDescription ?? "Не удалось загрузить данные."
    }

    private func play(_ input: String) {
        do { playback = Playback(url: try PlaybackLocation(input).playableURL) }
        catch { self.error = error.localizedDescription }
    }

    private struct RefreshID: Equatable {
        let query: String
        let feeds: [String]
        let reload: UUID
    }
}

private struct Playback: Identifiable {
    let id = UUID()
    let url: URL
}

private struct StreamPlayer: View {
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    let url: URL

    var body: some View {
        NavigationStack {
            VideoPlayer(player: player)
                .background(.black)
                .toolbar { ToolbarItem(placement: .topBarLeading) { Button("Закрыть") { dismiss() } } }
        }
        .onAppear {
            player = AVPlayer(url: url)
            player?.play()
        }
        .onDisappear {
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
        }
    }
}
