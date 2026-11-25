import AVKit
import SwiftUI

@main
struct NativeLiteApp: App {
    var body: some Scene { WindowGroup { LibraryScreen() } }
}

private struct LibraryScreen: View {
    @AppStorage("library") private var savedData = Data()
    @AppStorage("watch-history-v1") private var historyData = Data()
    @AppStorage("feedURLs") private var feedData = Data()
    @AppStorage("shikimori-enabled") private var shikimoriEnabled = true
    @AppStorage("anilibria-enabled") private var aniLibriaEnabled = true
    @AppStorage("cinemeta-enabled") private var cinemetaEnabled = true
    @AppStorage("prelinger-enabled") private var prelingerEnabled = true
    @State private var feedInput = ""
    @State private var addonInput = ""
    @State private var addons = AddonSettings.load()
    @State private var kodikToken = AddonSettings.load("kodik-token-v1").first ?? ""
    @State private var kodikInput = ""
    @State private var personalConnections = PersonalConnection.load()
    @State private var personalProvider: PersonalProvider = .jellyfin
    @State private var personalAddress = ""
    @State private var personalToken = ""
    @State private var personalUser = ""
    @State private var videoHubInput = ""
    @State private var videoHubBearer = ""
    @State private var streamInput = ""
    @State private var token = ""
    @State private var query = ""
    @State private var category: CatalogCategory = .all
    @State private var remote: [LibraryItem] = []
    @State private var messages: [String] = []
    @State private var loading = false
    @State private var reload = UUID()
    @State private var playback: Playback?
    @State private var afterPlayback: (() -> Void)?
    @State private var error: String?
    #if NATIVE_TORRENT
    @State private var torrentRequest: TorrentRequest?
    @State private var queuedTorrentPlayback: Playback?
    #endif

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        return URLSession(configuration: config)
    }()

    private var saved: [LibraryItem] { (try? JSONDecoder().decode([LibraryItem].self, from: savedData)) ?? [] }
    private var history: [WatchRecord] { (try? JSONDecoder().decode([WatchRecord].self, from: historyData)) ?? [] }
    private var feeds: [String] { (try? JSONDecoder().decode([String].self, from: feedData)) ?? [] }
    private var refreshID: RefreshID {
        RefreshID(query: query, feeds: feeds, addons: addons, shikimori: shikimoriEnabled,
                  anilibria: aniLibriaEnabled, cinemeta: cinemetaEnabled, prelinger: prelingerEnabled, reload: reload)
    }
    private var addonEndpoints: [StremioEndpoint] { addons.compactMap { try? StremioEndpoint($0) } }

    var body: some View {
        TabView {
            NavigationStack {
                VStack(spacing: 0) {
                    CategoryChips(category: $category)
                    ScrollView {
                        if loading { ProgressView("Загрузка каталога…").padding() }
                        if !messages.isEmpty {
                            DisclosureGroup("Не все источники ответили") {
                                ForEach(messages.indices, id: \.self) { Text(messages[$0]).font(.footnote) }
                            }
                            .padding(.horizontal, 16)
                        }
                        let visible = remote.filter(category.includes)
                        if !loading && visible.isEmpty {
                            ContentUnavailableView(query.isEmpty ? "Каталог пуст" : "Ничего не найдено", systemImage: "film",
                                                   description: Text("Попробуй другую категорию или подключи источники."))
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 100, maximum: 174), spacing: 12)], spacing: 16) {
                            ForEach(visible) { item in
                                NavigationLink { detail(item) } label: { PosterTile(item: item, artwork: artwork(for: item)) }
                                    .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    }
                    .refreshable { reload = UUID() }
                }
                .navigationTitle("Каталог")
                .searchable(text: $query, prompt: "Фильм, сериал или аниме")
            }
            .tabItem { Label("Каталог", systemImage: "film.stack") }

            NavigationStack {
                List {
                    let inProgress = history.filter(\.canResume)
                    if !inProgress.isEmpty {
                        Section("Продолжить просмотр") {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 12) {
                                    ForEach(inProgress.prefix(20)) { record in
                                        NavigationLink {
                                            detail(record.item, episode: record.episodeID)
                                        } label: {
                                            ContinueTile(record: record)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                    Section("Избранное и закладки") {
                        if saved.isEmpty {
                            Text("Добавь карточку в мой список.").foregroundStyle(.secondary)
                        }
                        ForEach(saved) { item in
                            NavigationLink { detail(item) } label: { row(item) }
                        }
                        .onDelete { offsets in
                            var remaining = saved
                            remaining.remove(atOffsets: offsets)
                            savedData = (try? JSONEncoder().encode(remaining)) ?? Data()
                        }
                    }
                    if !history.isEmpty {
                        Section("История просмотров") {
                            ForEach(history) { record in
                                NavigationLink {
                                    detail(record.item, episode: record.episodeID)
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(record.item.title)
                                        Text(record.episodeLabel ?? "Фильм").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .onDelete { offsets in
                                var remaining = history
                                remaining.remove(atOffsets: offsets)
                                historyData = (try? JSONEncoder().encode(remaining)) ?? Data()
                            }
                        }
                    }
                }
                .navigationTitle("Моё")
            }
            .tabItem { Label("Моё", systemImage: "play.square.stack") }

            NavigationStack {
                Form {
                    Section("Каталоги") {
                        Toggle("Shikimori · каталог аниме", isOn: $shikimoriEnabled)
                        Toggle("AniLibria · каталог и видео", isOn: $aniLibriaEnabled)
                        Toggle("Cinemeta · фильмы и сериалы", isOn: $cinemetaEnabled)
                        Toggle("Prelinger · архивные фильмы", isOn: $prelingerEnabled)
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
                    personalSettings
                    videoHubSettings
                    Section("Прямое воспроизведение") {
                        address("HTTPS-видео или magnet", text: $streamInput)
                        Button("Открыть") { play(MediaLink(title: "Видео", url: streamInput), nil) }
                    }
                }
                .navigationTitle("Источники")
            }
            .tabItem { Label("Источники", systemImage: "link") }
        }
        .task(id: refreshID) { await loadCatalog() }
        #if NATIVE_TORRENT
        .sheet(item: $torrentRequest, onDismiss: {
            playback = queuedTorrentPlayback
            queuedTorrentPlayback = nil
        }) { request in
            TorrentPicker(url: request.url, preferredIndex: request.index, session: Self.session) { asset, loader in
                queuedTorrentPlayback = Playback(url: asset.url, position: request.position,
                                                 context: request.context, asset: asset, stop: loader.close)
            }
        }
        #endif
        .fullScreenCover(item: $playback, onDismiss: {
            let action = afterPlayback
            afterPlayback = nil
            action?()
        }) { playback in
            StreamPlayer(playback: playback, session: Self.session, switchEpisode: { action in
                afterPlayback = action
            }) { seconds, duration in
                guard let context = playback.context else { return }
                let next = WatchRecord.record(in: history, item: context.item, episodeID: context.episodeID,
                                              episodeLabel: context.episodeLabel, seconds: seconds, duration: duration)
                historyData = (try? JSONEncoder().encode(next)) ?? Data()
            }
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

    private var personalSettings: some View {
        Section("Личные медиатеки") {
            ForEach(personalConnections, id: \.id) { connection in
                HStack {
                    VStack(alignment: .leading) {
                        Text(connection.provider.rawValue)
                        Text(connection.base.host ?? "").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Отключить", role: .destructive) { removePersonal(connection) }
                        .buttonStyle(.borderless)
                }
            }
            Picker("Сервер", selection: $personalProvider) {
                ForEach(PersonalProvider.allCases) { provider in
                    Text(provider.rawValue).tag(provider)
                }
            }
            address("HTTPS-адрес сервера", text: $personalAddress)
            SecureField(personalProvider == .plex ? "X-Plex-Token" : "API-токен", text: $personalToken)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if personalProvider != .plex {
                TextField("ID пользователя (если нужен серверу)", text: $personalUser)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            Button(personalConnections.contains { $0.provider == personalProvider } ? "Заменить" : "Подключить") {
                savePersonal()
            }
            .disabled(personalAddress.isEmpty || personalToken.isEmpty)
            Text("Используй свой HTTPS-сервер с доверенным сертификатом. В этой версии — прямое видео без транскодирования.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var videoHubSettings: some View {
        Section("CDN VideoHub · каталог для партнёров") {
            SecureField("Партнёрский токен (до перезапуска)", text: $videoHubInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Подключить каталог") {
                do {
                    _ = try VideoHubCatalog(partnerBearer: videoHubInput)
                    videoHubBearer = videoHubInput
                    videoHubInput = ""
                    reload = UUID()
                } catch {
                    self.error = error.localizedDescription
                }
            }
            .disabled(videoHubInput.isEmpty)
            if !videoHubBearer.isEmpty {
                Button("Отключить CDN VideoHub", role: .destructive) {
                    videoHubBearer = ""
                    remote.removeAll { $0.id.hasPrefix("cdnvideohub:") }
                    reload = UUID()
                }
            }
            Text("Только карточки, без видео. Используй токен лишь если CDN VideoHub разрешил доступ для этого приложения.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func savePersonal() {
        do {
            var connection = try PersonalConnection(provider: personalProvider, address: personalAddress,
                                                    token: personalToken, userID: personalUser)
            if let existing = personalConnections.first(where: {
                $0.provider == connection.provider && $0.base == connection.base && $0.userID == connection.userID
            }) {
                connection = try PersonalConnection(id: existing.id, provider: personalProvider, address: personalAddress,
                                                    token: personalToken, userID: personalUser)
            }
            guard connection.save() else { error = "Не удалось сохранить доступ в связке ключей."; return }
            personalConnections = PersonalConnection.load()
            personalAddress = ""
            personalToken = ""
            personalUser = ""
            reload = UUID()
        } catch {
            self.error = "Проверь HTTPS-адрес, API-токен и ID пользователя."
        }
    }

    private func removePersonal(_ connection: PersonalConnection) {
        guard AddonSettings.save([], account: PersonalConnection.storeKey(connection.provider)) else {
            error = "Не удалось удалить доступ из связки ключей."; return
        }
        personalConnections = PersonalConnection.load()
        remote.removeAll { $0.personal?.connectionID == connection.id }
        reload = UUID()
    }

    private func row(_ item: LibraryItem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            LitePoster(address: item.poster, artwork: artwork(for: item)).frame(width: 48)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).font(.headline)
                Text(item.overview).lineLimit(2).foregroundStyle(.secondary)
            }
        }
    }

    private func personalConnection(for item: LibraryItem) -> PersonalConnection? {
        guard let reference = item.personal else { return nil }
        return personalConnections.first { $0.id == reference.connectionID && $0.provider == reference.provider }
    }

    private func artwork(for item: LibraryItem) -> PersonalArtwork? {
        guard let reference = item.personal, let connection = personalConnection(for: item) else { return nil }
        return PersonalArtwork(source: PersonalLibrarySource(session: Self.session, connection: connection),
                               itemID: reference.itemID)
    }

    private func detail(_ item: LibraryItem, episode: String? = nil) -> some View {
        let current = LibraryItem.merged([item] + remote.filter { $0.id == item.id }).first ?? item
        let metadataFallbacks = cinemetaEnabled && !addonEndpoints.contains(CinemetaCatalog.endpoint)
            ? [CinemetaCatalog.endpoint] : []
        return MediaDetailScreen(item: current, endpoints: addonEndpoints, fallbackMetadata: metadataFallbacks,
                                 session: Self.session,
                                 isSaved: saved.contains { $0.id == item.id }, initialEpisode: episode,
                                 aniLibriaEnabled: aniLibriaEnabled, kodikToken: kodikToken,
                                 personalConnection: personalConnection(for: current), toggleSaved: {
                let retained = saved.filter { $0.id != item.id }
                // Persist metadata, not resolved addon playback URLs/tickets.
                 let bookmark = $0.personal == nil && $0.kodik == nil ? $0 : $0.metadataOnly
                 let next = retained.count == saved.count ? retained + [bookmark] : retained
                savedData = (try? JSONEncoder().encode(next)) ?? Data()
        }, play: play)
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
            if !search.isEmpty { try await Task.sleep(for: .milliseconds(850)) }
        } catch { return }
        let catalogSession = Self.session
        let builtIns = await withTaskGroup(of: CatalogBatch.self, returning: [CatalogBatch].self) { group in
            if wanted.cinemeta {
                group.addTask { await Self.catalogBatch(name: "Cinemeta", rank: search.isEmpty ? 0 : 2) {
                    try await CinemetaCatalog.load(search, session: catalogSession)
                } }
            }
            if wanted.shikimori {
                group.addTask { await Self.catalogBatch(name: "Shikimori", rank: search.isEmpty ? 1 : 0) {
                    try await ShikimoriCatalog(session: catalogSession).load(query: search)
                } }
            }
            if wanted.anilibria {
                group.addTask { await Self.catalogBatch(name: "AniLibria", rank: search.isEmpty ? 2 : 1) {
                    try await AniLibriaSource(session: catalogSession).load(query: search)
                } }
            }
            var batches: [CatalogBatch] = []
            for await batch in group {
                guard !Task.isCancelled, wanted == refreshID else { group.cancelAll(); break }
                batches.append(batch)
                batches.sort { $0.rank < $1.rank }
                remote = LibraryItem.merged(batches.flatMap(\.items))
            }
            return batches
        }
        guard !Task.isCancelled, wanted == refreshID else { return }
        results = builtIns.flatMap(\.items)
        failures = builtIns.compactMap(\.failure)
        remote = LibraryItem.merged(results)
        if !key.isEmpty {
            do { results += try await TMDBCatalog(session: Self.session, token: key).load(query: search) }
            catch { failures.append("TMDB: \(displayError(error))") }
        }
        if !search.isEmpty && !kodikToken.isEmpty && !Task.isCancelled {
            do { results += try await KodikSource(session: Self.session, token: kodikToken).search(search) }
            catch { failures.append("Kodik: \(displayError(error))") }
        }
        if !videoHubBearer.isEmpty && !Task.isCancelled {
            do {
                let videoHub = try VideoHubCatalog(partnerBearer: videoHubBearer)
                if search.isEmpty {
                    let page = try await videoHub.browse()
                    results += page.items
                } else {
                    results += try await videoHub.search(search)
                }
            } catch {
                failures.append("CDN VideoHub: \(displayError(error))")
            }
        }
        if wanted.prelinger && !Task.isCancelled {
            do { results += try await PublicMediaSource(session: Self.session).catalog(query: search) }
            catch { failures.append("Prelinger: \(displayError(error))") }
        }
        for connection in personalConnections {
            guard !Task.isCancelled else { return }
            do { results += try await PersonalLibrarySource(session: Self.session, connection: connection).catalog(query: search) }
            catch { failures.append("\(connection.provider.rawValue): \(displayError(error))") }
        }
        guard !Task.isCancelled, wanted == refreshID else { return }
        remote = LibraryItem.merged(results)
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
        remote = LibraryItem.merged(results)
        messages = failures
        loading = false
    }

    private func displayError(_ error: Error) -> String {
        (error as? MediaLocationError)?.localizedDescription ?? "Не удалось загрузить данные."
    }

    private struct CatalogBatch: Sendable {
        let rank: Int
        let items: [LibraryItem]
        let failure: String?
    }

    nonisolated private static func catalogBatch(name: String, rank: Int,
                                                 fetch: () async throws -> [LibraryItem]) async -> CatalogBatch {
        do { return CatalogBatch(rank: rank, items: try await fetch(), failure: nil) }
        catch {
            let message = (error as? MediaLocationError)?.localizedDescription ?? "Не удалось загрузить данные."
            return CatalogBatch(rank: rank, items: [], failure: "\(name): \(message)")
        }
    }

    private func play(_ link: MediaLink, _ context: WatchContext?) {
        let record = context.flatMap { target in history.first { $0.target == target.target && $0.canResume } }
        do {
            switch try PlaybackLocation(link.url) {
            case .stream(let url):
                playback = Playback(url: url, position: record?.seconds ?? 0, context: context)
            case .torrent(let url):
                #if NATIVE_TORRENT
                torrentRequest = TorrentRequest(url: url, index: link.torrentFileIndex,
                                                position: record?.seconds ?? 0, context: context)
                #else
                _ = url
                throw MediaLocationError.torrentNeedsEngine
                #endif
            }
        }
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
        let shikimori: Bool
        let anilibria: Bool
        let cinemeta: Bool
        let prelinger: Bool
        let reload: UUID
    }
}

private struct Playback: Identifiable {
    let id = UUID()
    let url: URL
    let position: Double
    let context: WatchContext?
    var asset: AVURLAsset? = nil
    var stop: (() -> Void)? = nil
}

#if NATIVE_TORRENT
private struct TorrentRequest: Identifiable {
    let id = UUID()
    let url: URL
    let index: Int?
    let position: Double
    let context: WatchContext?
}
#endif

private struct StreamPlayer: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var player: AVPlayer?
    @State private var presentationHeight: Int?
    @State private var didFail = false
    @State private var initialSeekDone = false
    @State private var lastSaved = Date.distantPast
    let playback: Playback
    let session: URLSession
    let switchEpisode: (@escaping () -> Void) -> Void
    let reportProgress: (Double, Double) -> Void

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
                    if let player {
                        ToolbarItem(placement: .topBarTrailing) {
                            PlaybackOptions(player: player, url: playback.url, session: session,
                                            previous: navigationAction(playback.context?.previousEpisode),
                                            next: navigationAction(playback.context?.nextEpisode))
                        }
                    }
                }
        }
        .onAppear {
            if let asset = playback.asset {
                player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
            } else {
                player = AVPlayer(url: playback.url)
            }
            player?.play()
        }
        .onDisappear {
            captureProgress()
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
            playback.stop?()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { captureProgress() }
            if phase == .background, let stop = playback.stop {
                stop()
                dismiss()
            }
        }
        .task {
            while !Task.isCancelled {
                let height = player?.currentItem?.presentationSize.height ?? 0
                presentationHeight = height.isFinite && (1...8640).contains(height) ? Int(height.rounded()) : nil
                didFail = player?.currentItem?.status == .failed
                if let player, let item = player.currentItem, item.status == .readyToPlay, !initialSeekDone {
                    let duration = item.duration.seconds
                    if playback.position > 0, duration.isFinite, playback.position < duration * 0.95 {
                        await player.seek(to: CMTime(seconds: playback.position, preferredTimescale: 600))
                    }
                    guard !Task.isCancelled else { return }
                    initialSeekDone = true
                }
                if Date().timeIntervalSince(lastSaved) >= 5 {
                    captureProgress()
                    lastSaved = .now
                }
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
            }
        }
    }

    private func captureProgress() {
        guard initialSeekDone, let player, let item = player.currentItem, item.status == .readyToPlay else { return }
        let seconds = player.currentTime().seconds
        let duration = item.duration.seconds
        guard seconds.isFinite, duration.isFinite, duration >= 15, seconds >= 3 else { return }
        reportProgress(seconds, duration)
    }

    private func navigationAction(_ action: (() -> Void)?) -> (() -> Void)? {
        guard let action else { return nil }
        return {
            captureProgress()
            switchEpisode(action)
            dismiss()
        }
    }
}
