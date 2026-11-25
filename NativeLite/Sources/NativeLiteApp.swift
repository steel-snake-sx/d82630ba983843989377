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
    @State private var addonInput = ""
    @State private var addons = AddonSettings.load()
    @State private var kodikToken = AddonSettings.load("kodik-token-v1").first ?? ""
    @State private var kodikInput = ""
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
    private var refreshID: RefreshID { RefreshID(query: query, feeds: feeds, addons: addons, reload: reload) }
    private var addonEndpoints: [StremioEndpoint] { addons.compactMap { try? StremioEndpoint($0) } }

    var body: some View {
        TabView {
            NavigationStack {
                List {
                    if loading { ProgressView("Загрузка каталога…") }
                    ForEach(messages.indices, id: \.self) { Text(messages[$0]).font(.footnote) }
                    if !loading && remote.isEmpty && messages.isEmpty {
                        ContentUnavailableView("Каталог пуст", systemImage: "film",
                                               description: Text("Добавь Stremio, JSON-каталог или ключ TMDB во вкладке «Источники». Для Kodik введи название в поиск."))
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
                    Section("Источники Stremio") {
                        ForEach(addons, id: \.self) { address in Text(httpsURL(address)?.host ?? "Stremio") }
                            .onDelete { offsets in
                                var current = addons
                                current.remove(atOffsets: offsets)
                                updateAddons(current)
                            }
                        address("Ссылка на manifest.json", text: $addonInput)
                        Button("Добавить источник") {
                            do {
                                let address = try StremioEndpoint(addonInput).manifest.absoluteString
                                guard addons.count < 8 || addons.contains(address) else {
                                    error = "Можно подключить до 8 источников Stremio."; return
                                }
                                if !addons.contains(address) { updateAddons(addons + [address]) }
                                addonInput = ""
                            } catch { self.error = "Нужна ссылка HTTPS или stremio://, оканчивающаяся на manifest.json." }
                        }
                    }
                    Section("Kodik") {
                        SecureField("Свой API-токен Kodik", text: $kodikInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("Подключить токен") {
                            let value = kodikInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !value.isEmpty else { return }
                            saveKodik(value)
                        }
                        if !kodikToken.isEmpty {
                            Text("Токен сохранён. Доступ проверяется при поиске.").foregroundStyle(.secondary)
                            Button("Отключить Kodik", role: .destructive) { saveKodik("") }
                        }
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
        MediaDetailScreen(item: item, endpoints: addonEndpoints, session: Self.session,
                          isSaved: saved.contains { $0.id == item.id }, toggleSaved: {
                let retained = saved.filter { $0.id != item.id }
                // Persist metadata, not resolved addon playback URLs/tickets.
                let next = retained.count == saved.count ? retained + [$0] : retained
                savedData = (try? JSONEncoder().encode(next)) ?? Data()
        }, play: play)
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
        if !search.isEmpty && !kodikToken.isEmpty && !Task.isCancelled {
            do { results += try await KodikSource(session: Self.session, token: kodikToken).search(search) }
            catch { failures.append("Kodik: \(displayError(error))") }
        }
        for address in wanted.addons {
            guard !Task.isCancelled else { return }
            guard let endpoint = try? StremioEndpoint(address) else { continue }
            let addon = StremioSource(session: Self.session, endpoint: endpoint)
            do {
                let manifest = try await addon.manifest()
                for catalog in (manifest.catalogs ?? []).filter({ $0.supports(query: search) }).prefix(4) {
                    guard !Task.isCancelled else { return }
                    do { results += try await addon.catalog(catalog, query: search) }
                    catch { failures.append("\(endpoint.manifest.host ?? "Stremio") · \(catalog.type): \(displayError(error))") }
                }
            } catch {
                failures.append("\(endpoint.manifest.host ?? "Stremio"): \(displayError(error))")
            }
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

    private func updateAddons(_ values: [String]) {
        guard AddonSettings.save(values) else { error = "Не удалось сохранить источник в связке ключей."; return }
        addons = values
    }

    private func saveKodik(_ value: String) {
        guard AddonSettings.save(value.isEmpty ? [] : [value], account: "kodik-token-v1") else {
            error = "Не удалось сохранить токен в связке ключей."; return
        }
        kodikToken = value
        kodikInput = ""
        reload = UUID()
    }

    private struct RefreshID: Equatable {
        let query: String
        let feeds: [String]
        let addons: [String]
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
    @State private var presentationHeight: Int?
    @State private var didFail = false
    let url: URL

    var body: some View {
        NavigationStack {
            VideoPlayer(player: player)
                .background(.black)
                .overlay {
                    if didFail { ContentUnavailableView("Поток не открылся", systemImage: "exclamationmark.triangle",
                                                        description: Text("Попробуй другой источник.")) }
                }
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { Button("Закрыть") { dismiss() } }
                    ToolbarItem(placement: .principal) {
                        if let presentationHeight { Text("Текущее: \(presentationHeight)p") }
                    }
                }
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
        .task {
            while !Task.isCancelled {
                let height = player?.currentItem?.presentationSize.height ?? 0
                presentationHeight = height.isFinite && (1...8640).contains(height) ? Int(height.rounded()) : nil
                didFail = player?.currentItem?.status == .failed
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
            }
        }
    }
}
