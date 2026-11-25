import AVKit
import CoreVideo
import QuartzCore
import SwiftUI
#if NATIVE_TORRENT
import UniformTypeIdentifiers
#endif

@main
struct NativeLiteApp: App {
    var body: some Scene { WindowGroup { LibraryScreen() } }
}

private struct LibraryScreen: View {
    @AppStorage("library") private var savedData = Data()
    @AppStorage("watch-history-v1") private var historyData = Data()
    @AppStorage("feedURLs") private var legacyFeedData = Data()
    @AppStorage("lite-appearance-v1") private var appearance = LiteAppearance.system
    @AppStorage("shikimori-enabled") private var shikimoriEnabled = true
    @AppStorage("anilibria-enabled") private var aniLibriaEnabled = true
    @AppStorage("cinemeta-enabled") private var cinemetaEnabled = true
    @AppStorage("tmdb-enabled") private var tmdbEnabled = true
    @AppStorage("prelinger-enabled") private var prelingerEnabled = true
    @AppStorage("open-cinema-enabled") private var openCinemaEnabled = false
    @AppStorage("cdnvideohub-enabled") private var cdnVideoHubEnabled = true
    @AppStorage("collaps-enabled") private var collapsEnabled = true
    @AppStorage("hdrezka-enabled") private var hdRezkaEnabled = true
    @AppStorage("hdrezka-mirror-v1") private var hdRezkaMirror = "https://rezka.ag"
    @AppStorage("filmix-enabled") private var filmixEnabled = true
    @AppStorage("anixart-kodik-enabled") private var anixartKodikEnabled = true
    @AppStorage("default-addons-seeded-v1") private var defaultAddonsSeeded = false
    @State private var feedURLs = AddonSettings.load("catalog-feeds-v1")
    @State private var feedInput = ""
    @State private var addonInput = ""
    @State private var addons = AddonSettings.load()
    @State private var kodikToken = AddonSettings.load("kodik-token-v1").first ?? ""
    @State private var kodikInput = ""
    @State private var hdRezkaCookies = AddonSettings.load("hdrezka-cookies-v1").first ?? ""
    @State private var hdRezkaUsername = ""
    @State private var hdRezkaPassword = ""
    @State private var hdRezkaCookieInput = ""
    @State private var hdRezkaLoggingIn = false
    @State private var filmixToken = AddonSettings.load("filmix-token-v1").first ?? ""
    @State private var filmixInput = ""
    @State private var personalConnections = PersonalConnection.load()
    @State private var personalProvider: PersonalProvider = .jellyfin
    @State private var personalAddress = ""
    @State private var personalToken = ""
    @State private var personalUser = ""
    @State private var videoHubInput = ""
    @State private var videoHubBearer = AddonSettings.load("videohub-partner-v1").first ?? ""
    @State private var streamInput = ""
    @State private var tmdbInput = ""
    @State private var tmdbToken = AddonSettings.load("tmdb-read-v1").first ?? ""
    @State private var query = ""
    @State private var category: CatalogCategory = .all
    @State private var remote: [LibraryItem] = []
    @State private var itemsQuery: String?
    @State private var messages: [String] = []
    @State private var loading = false
    @State private var reload = UUID()
    @State private var playback: Playback?
    @State private var afterPlayback: (() -> Void)?
    @State private var error: String?
    #if NATIVE_TORRENT
    @State private var torrentRequest: TorrentRequest?
    @State private var queuedTorrentPlayback: Playback?
    @State private var importingTorrent = false
    #endif

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        return URLSession(configuration: config)
    }()

    private var saved: [LibraryItem] { (try? JSONDecoder().decode([LibraryItem].self, from: savedData)) ?? [] }
    private var history: [WatchRecord] { (try? JSONDecoder().decode([WatchRecord].self, from: historyData)) ?? [] }
    private var refreshID: RefreshID {
        RefreshID(query: query.trimmingCharacters(in: .whitespacesAndNewlines), feeds: feedURLs,
                  addons: addons, shikimori: shikimoriEnabled, anilibria: aniLibriaEnabled,
                  cinemeta: cinemetaEnabled, tmdb: tmdbEnabled, prelinger: prelingerEnabled,
                  openCinema: openCinemaEnabled, reload: reload)
    }
    private var onlineConfig: OnlineResolver.Configuration {
        OnlineResolver.Configuration(
            cdnVideoHubEnabled: cdnVideoHubEnabled,
            collapsEnabled: collapsEnabled,
            hdRezkaEnabled: hdRezkaEnabled,
            hdRezkaMirror: hdRezkaMirror,
            hdRezkaCookies: hdRezkaCookies,
            filmixEnabled: filmixEnabled,
            filmixToken: filmixToken,
            anixartKodikEnabled: anixartKodikEnabled,
            aniLibriaEnabled: aniLibriaEnabled
        )
    }
    private var addonEndpoints: [StremioEndpoint] { addons.compactMap { try? StremioEndpoint($0) } }

    var body: some View {
        TabView {
            NavigationStack {
                LiteCatalogScreen(items: remote, itemsQuery: itemsQuery, loading: loading, messages: messages,
                                  query: $query, category: $category, artwork: artwork(for:),
                                  onReload: { reload = UUID() }) { item in detail(item) }
            }
            .tabItem { Label("Каталог", systemImage: "film.stack") }

            NavigationStack {
                LiteMyLibraryScreen(saved: saved, history: history, artwork: artwork(for:),
                                    removeSaved: removeSaved, removeHistory: removeHistory) { item, episode in
                    detail(item, episode: episode)
                }
            }
            .tabItem { Label("Моё", systemImage: "play.square.stack") }

            NavigationStack {
                Form {
                    Section("Оформление") {
                        Picker("Тема", selection: $appearance) {
                            ForEach(LiteAppearance.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                    }
                    Section("Каталоги") {
                        Toggle("TMDB · фильмы, сериалы и аниме", isOn: $tmdbEnabled)
                        Toggle("Shikimori · каталог аниме", isOn: $shikimoriEnabled)
                        Toggle("AniLibria · каталог и видео", isOn: $aniLibriaEnabled)
                        Toggle("Cinemeta · фильмы и сериалы", isOn: $cinemetaEnabled)
                        Toggle("Prelinger · архивные фильмы", isOn: $prelingerEnabled)
                        Toggle("Blender Open Movies · демо", isOn: $openCinemaEnabled)
                        ForEach(feedURLs, id: \.self) { feed in
                            Text(httpsURL(feed)?.host ?? "Каталог")
                        }
                        .onDelete { offsets in
                            var current = feedURLs
                            current.remove(atOffsets: offsets)
                            updateFeeds(current)
                        }
                        address("HTTPS-адрес JSON-каталога", text: $feedInput)
                        Button("Добавить каталог") {
                            guard let url = httpsURL(feedInput) else { error = MediaLocationError.invalidURL.localizedDescription; return }
                            if !feedURLs.contains(url.absoluteString) {
                                guard feedURLs.count < 8 else { error = "Можно подключить до 8 JSON-каталогов."; return }
                                guard updateFeeds(feedURLs + [url.absoluteString]) else { return }
                            }
                            feedInput = ""
                        }
                    }
                    Section("TMDB") {
                        SecureField("Свой Read Access Token", text: $tmdbInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("Сохранить токен") {
                            guard let value = validToken(tmdbInput) else { error = "Проверь токен TMDB."; return }
                            guard storeCredential(value, account: "tmdb-read-v1") else { return }
                            tmdbToken = value
                            tmdbInput = ""
                            reload = UUID()
                        }
                        .disabled(tmdbInput.isEmpty)
                        if !tmdbToken.isEmpty {
                            Button("Отключить TMDB", role: .destructive) {
                                guard storeCredential("", account: "tmdb-read-v1") else { return }
                                tmdbToken = ""
                                reload = UUID()
                            }
                        }
                        Text("TMDB дополняет встроенные каталоги. Для доступа нужен собственный токен.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Section("Онлайн-источники") {
                        Toggle("CDN VideoHub · прямой плеер", isOn: $cdnVideoHubEnabled)
                        Toggle("Collaps · HLS и субтитры", isOn: $collapsEnabled)
                        Toggle("Filmix · фильмы и сериалы", isOn: $filmixEnabled)
                        if filmixEnabled {
                            SecureField("Filmix PRO-токен (необязательно)", text: $filmixInput)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Button("Сохранить токен Filmix") {
                                guard let value = validToken(filmixInput) else { error = "Проверь токен Filmix."; return }
                                guard storeCredential(value, account: "filmix-token-v1") else { return }
                                filmixToken = value
                                filmixInput = ""
                            }
                            .disabled(filmixInput.isEmpty)
                            if !filmixToken.isEmpty {
                                Button("Сбросить токен Filmix", role: .destructive) {
                                    guard storeCredential("", account: "filmix-token-v1") else { return }
                                    filmixToken = ""
                                }
                            }
                        }
                        Toggle("Kodik через Anixart (аниме без токена)", isOn: $anixartKodikEnabled)
                    }
                    hdRezkaSettings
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
                        ForEach(Self.builtInStremioPresets, id: \.url) { preset in
                            if !addons.contains(preset.url) {
                                Button("+ \(preset.title)") {
                                    guard addons.count < 8 else { error = "Можно подключить до 8 источников Stremio."; return }
                                    updateAddons(addons + [preset.url])
                                }
                            }
                        }
                    }
                    Section("Kodik") {
                        SecureField("Свой API-токен Kodik", text: $kodikInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("Подключить токен") {
                            guard let value = validToken(kodikInput) else { error = "Проверь токен Kodik."; return }
                            saveKodik(value)
                        }
                        .disabled(kodikInput.isEmpty)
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
                            .disabled(streamInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        #if NATIVE_TORRENT
                        Button("Открыть .torrent из «Файлов»") { importingTorrent = true }
                        #endif
                    }
                }
                .navigationTitle("Настройки")
            }
            .tabItem { Label("Настройки", systemImage: "gearshape") }
        }
        .preferredColorScheme(appearance.scheme)
        .onAppear(perform: migratePrivateCatalogSettings)
        .task(id: refreshID) { await loadCatalog() }
        #if NATIVE_TORRENT
        .fileImporter(isPresented: $importingTorrent, allowedContentTypes: [UTType(filenameExtension: "torrent") ?? .data]) { result in
            do {
                let url = try result.get()
                guard url.isFileURL, url.pathExtension.lowercased() == "torrent" else {
                    error = "Выбери файл с расширением .torrent."
                    return
                }
                torrentRequest = TorrentRequest(url: url, index: nil, position: 0, context: nil)
            } catch {
                self.error = "Не удалось открыть выбранный файл."
            }
        }
        .sheet(item: $torrentRequest, onDismiss: {
            playback = queuedTorrentPlayback
            queuedTorrentPlayback = nil
        }) { request in
            TorrentPicker(url: request.url, preferredIndex: request.index, session: Self.session) { asset, loader in
                queuedTorrentPlayback = Playback(url: asset.url, position: request.position,
                                                 context: request.context, subtitles: request.subtitles,
                                                 asset: asset, stop: loader.close)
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
                let previous = history.filter { record in
                    record.target == context.target || record.episodeID != context.episodeID
                        || !CatalogIdentity.matches(record.item, context.item)
                }
                let next = WatchRecord.record(in: previous, context: context, seconds: seconds, duration: duration)
                if let data = try? JSONEncoder().encode(next) { historyData = data }
            }
        }
        .alert("Не удалось выполнить действие", isPresented: Binding(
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

    private var hdRezkaSettings: some View {
        Section("HDRezka") {
            Toggle("Включить HDRezka", isOn: $hdRezkaEnabled)
            if hdRezkaEnabled {
                address("Зеркало (по умолчанию https://rezka.ag)", text: $hdRezkaMirror)
                if hdRezkaCookies.isEmpty {
                    TextField("Логин или email", text: $hdRezkaUsername)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Пароль", text: $hdRezkaPassword)
                    Button(hdRezkaLoggingIn ? "Вход…" : "Войти в аккаунт HDRezka") {
                        Task { await loginHDRezka() }
                    }
                    .disabled(hdRezkaLoggingIn || hdRezkaUsername.isEmpty || hdRezkaPassword.isEmpty)

                    SecureField("Или вставьте cookie (dle_user_id=...; dle_password=...)", text: $hdRezkaCookieInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Импортировать cookie-сессию") {
                        let raw = hdRezkaCookieInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !raw.isEmpty, raw.contains("=") else {
                            error = "Введите корректную строку cookie (например, dle_user_id=...; dle_password=...)."
                            return
                        }
                        guard storeCredential(raw, account: "hdrezka-cookies-v1") else { return }
                        hdRezkaCookies = raw
                        hdRezkaCookieInput = ""
                    }
                    .disabled(hdRezkaCookieInput.isEmpty)
                } else {
                    Text("Сессия HDRezka сохранена (используется для Premium/VIP и доступа к зеркалу).")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Выйти из HDRezka", role: .destructive) {
                        guard storeCredential("", account: "hdrezka-cookies-v1") else { return }
                        hdRezkaCookies = ""
                    }
                }
            }
        }
    }

    @MainActor
    private func loginHDRezka() async {
        hdRezkaLoggingIn = true
        defer { hdRezkaLoggingIn = false }
        let source = HDRezkaSource(session: Self.session, mirrorString: hdRezkaMirror)
        do {
            let cookies = try await HDRezkaSource.login(mirror: source.mirror,
                                                        username: hdRezkaUsername,
                                                        password: hdRezkaPassword,
                                                        session: Self.session)
            guard storeCredential(cookies, account: "hdrezka-cookies-v1") else { return }
            hdRezkaCookies = cookies
            hdRezkaUsername = ""
            hdRezkaPassword = ""
        } catch {
            self.error = error.localizedDescription
        }
    }

    private static let builtInStremioPresets: [(title: String, url: String)] = [
        ("Torrentio RU (RuTor / Rutracker / YTS)", "https://torrentio.strem.fun/providers=yts,eztv,rutor,rutracker,nyaasi|language=russian/manifest.json"),
        ("Comet (мульти-источник торрентов)", "https://comet.feels.legal/eyJlbmFibGVUb3JyZW50Ijp0cnVlLCJtYXhSZXN1bHRzUGVyUmVzb2x1dGlvbiI6OCwibGFuZ3VhZ2VzIjp7InByZWZlcnJlZCI6WyJydSIsImVuIl19LCJkZWR1cGxpY2F0ZVN0cmVhbXMiOnRydWV9/manifest.json"),
        ("OpenSubtitles v3+ (RU/EN субтитры)", "https://opensubtitles.stremio.homes/en%7Cru/ai-translated=false%7Cfrom=all/manifest.json"),
        ("AniLibria Stremio", "https://anilibria-stremio.online/manifest.json")
    ]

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
            SecureField("Свой партнёрский токен", text: $videoHubInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Подключить каталог") {
                do {
                    guard let value = validToken(videoHubInput) else { error = "Проверь партнёрский токен."; return }
                    _ = try VideoHubCatalog(partnerBearer: value)
                    guard storeCredential(value, account: "videohub-partner-v1") else { return }
                    videoHubBearer = value
                    videoHubInput = ""
                    reload = UUID()
                } catch {
                    self.error = error.localizedDescription
                }
            }
            .disabled(videoHubInput.isEmpty)
            if !videoHubBearer.isEmpty {
                Button("Отключить CDN VideoHub", role: .destructive) {
                    guard storeCredential("", account: "videohub-partner-v1") else { return }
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

    private func removeSaved(_ offsets: IndexSet) {
        var remaining = saved
        remaining.remove(atOffsets: offsets)
        if let data = try? JSONEncoder().encode(remaining) { savedData = data }
    }

    private func removeHistory(_ offsets: IndexSet) {
        var remaining = history
        remaining.remove(atOffsets: offsets)
        if let data = try? JSONEncoder().encode(remaining) { historyData = data }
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
        let current = CatalogIdentity.enriched(item, from: remote)
        let metadataFallbacks = cinemetaEnabled && !addonEndpoints.contains(CinemetaCatalog.endpoint)
            ? [CinemetaCatalog.endpoint] : []
        let lastVariant = matchingHistory(for: current, episodeID: episode)?.variant
        return MediaDetailScreen(item: current, endpoints: addonEndpoints, fallbackMetadata: metadataFallbacks,
                                 session: Self.session,
                                 isSaved: saved.contains { CatalogIdentity.matches($0, current) }, initialEpisode: episode,
                                 aniLibriaEnabled: aniLibriaEnabled, kodikToken: kodikToken,
                                 personalConnection: personalConnection(for: current), toggleSaved: {
                 let retained = saved.filter { !CatalogIdentity.matches($0, current) }
                 let next = retained.count == saved.count ? retained + [$0.metadataOnly] : retained
                 if let data = try? JSONEncoder().encode(next) { savedData = data }
        }, play: play, initialVariant: lastVariant, tmdbToken: tmdbToken, onlineConfig: onlineConfig,
           resolveCatalogLinks: catalogResolver(for: current))
    }

    private func catalogResolver(for item: LibraryItem) -> (() async throws -> [MediaLink])? {
        guard item.id.hasPrefix("feed:"),
              let url = feedURLs.compactMap(httpsURL).first(where: { item.id.hasPrefix(MediaFeed.namespace(for: $0)) })
        else { return nil }
        let id = item.id
        return {
            let entries = try await MediaFeed(session: Self.session).load(from: url)
            return entries.first(where: { $0.id == id })?.sources ?? []
        }
    }

    @MainActor
    private func loadCatalog() async {
        let wanted = refreshID
        let search = wanted.query
        let tmdb = tmdbToken
        let kodik = kodikToken
        let videoHub = videoHubBearer
        let connections = personalConnections
        let base = wanted.openCinema ? OpenCinemaSource.catalog(query: search) : []
        loading = true
        messages = []
        if itemsQuery != search {
            remote = base
            itemsQuery = search
        }
        do {
            if !search.isEmpty { try await Task.sleep(for: .milliseconds(400)) }
        } catch { return }
        let catalogSession = Self.session
        await withTaskGroup(of: CatalogBatch.self) { group in
            if wanted.cinemeta {
                group.addTask { await Self.catalogBatch(name: "Cinemeta", rank: search.isEmpty ? 0 : 2) {
                    if search.isEmpty {
                        let shelves = try await CinemetaCatalog.homeShelves(session: catalogSession)
                        return CatalogIdentityShelf.interleaved(shelves)
                    }
                    return try await CinemetaCatalog.search(search, session: catalogSession)
                } }
            }
            if wanted.shikimori {
                group.addTask { await Self.catalogBatch(name: "Shikimori", rank: search.isEmpty ? 1 : 0) {
                    let source = ShikimoriCatalog(session: catalogSession)
                    if search.isEmpty {
                        let shelves = try await source.homeShelves()
                        return CatalogIdentityShelf.interleaved(shelves)
                    }
                    return try await source.load(query: search)
                } }
            }
            if wanted.anilibria {
                group.addTask { await Self.catalogBatch(name: "AniLibria", rank: search.isEmpty ? 2 : 1) {
                    try await AniLibriaSource(session: catalogSession).load(query: search)
                } }
            }
            if wanted.tmdb || !tmdb.isEmpty {
                group.addTask { await Self.catalogBatch(name: "TMDB", rank: 0) {
                    let catalog = TMDBCatalog(session: catalogSession, token: tmdb)
                    if search.isEmpty {
                        let shelves = try await catalog.homeShelves()
                        return CatalogIdentityShelf.interleaved(shelves)
                    }
                    return try await catalog.load(query: search)
                } }
            }
            if !search.isEmpty && !kodik.isEmpty {
                group.addTask { await Self.catalogBatch(name: "Kodik", rank: 4) {
                    try await KodikSource(session: catalogSession, token: kodik).search(search)
                } }
            }
            if !videoHub.isEmpty {
                group.addTask { await Self.catalogBatch(name: "CDN VideoHub", rank: 5) {
                    let catalog = try VideoHubCatalog(partnerBearer: videoHub)
                    if search.isEmpty { return try await catalog.browse().items }
                    return try await catalog.search(search)
                } }
            }
            if wanted.prelinger {
                group.addTask { await Self.catalogBatch(name: "Prelinger", rank: 6) {
                    try await PublicMediaSource(session: catalogSession).catalog(query: search)
                } }
            }
            for (index, connection) in connections.enumerated() {
                group.addTask { await Self.catalogBatch(name: connection.provider.rawValue, rank: 10 + index) {
                    try await PersonalLibrarySource(session: catalogSession, connection: connection).catalog(query: search)
                } }
            }
            for (index, address) in wanted.addons.enumerated() {
                guard let endpoint = try? StremioEndpoint(address) else { continue }
                group.addTask {
                    await Self.addonCatalog(endpoint: endpoint, search: search, session: catalogSession, rank: 20 + index)
                }
            }
            for (index, address) in wanted.feeds.enumerated() {
                guard let url = httpsURL(address) else { continue }
                group.addTask { await Self.catalogBatch(name: url.host ?? "JSON-каталог", rank: 30 + index) {
                    let rows = try await MediaFeed(session: catalogSession).load(from: url)
                    return search.isEmpty ? rows : rows.filter { item in
                        item.title.localizedStandardContains(search) || item.originalTitle?.localizedStandardContains(search) == true
                    }
                } }
            }

            var batches: [CatalogBatch] = []
            for await batch in group {
                guard !Task.isCancelled, wanted == refreshID else { group.cancelAll(); return }
                batches.append(batch)
                batches.sort { $0.rank < $1.rank }
                remote = Self.catalogCards(base: base, batches: batches, search: search)
                messages = batches.compactMap(\.failure)
            }
            guard !Task.isCancelled, wanted == refreshID else { return }
            remote = Self.catalogCards(base: base, batches: batches, search: search)
            if !search.isEmpty, let tmdbBatch = batches.first(where: { $0.rank == 3 }), !tmdbBatch.items.isEmpty,
               let cinemetaBatch = batches.first(where: { $0.rank == 2 }), !cinemetaBatch.items.isEmpty {
                let resolved = await CinemetaCatalog.resolveSearchAliases(cinemetaBatch.items,
                                                                          against: tmdbBatch.items,
                                                                          session: catalogSession)
                guard !Task.isCancelled, wanted == refreshID else { return }
                if let index = batches.firstIndex(where: { $0.rank == cinemetaBatch.rank }) {
                    batches[index] = CatalogBatch(rank: cinemetaBatch.rank, items: resolved, failure: cinemetaBatch.failure)
                    remote = Self.catalogCards(base: base, batches: batches, search: search)
                }
            }
            messages = batches.compactMap(\.failure)
            loading = false
        }
    }

    nonisolated private static func catalogCards(base: [LibraryItem], batches: [CatalogBatch], search: String) -> [LibraryItem] {
        guard search.isEmpty else { return CatalogIdentity.merged(base + batches.flatMap(\.items)) }
        let catalogs = batches.map { CatalogIdentityShelf(id: String($0.rank), title: "", items: $0.items) }
        return CatalogIdentity.merged(base + CatalogIdentityShelf.interleaved(catalogs))
    }

    nonisolated private static func addonCatalog(endpoint: StremioEndpoint, search: String, session: URLSession,
                                                  rank: Int) async -> CatalogBatch {
        let addon = StremioSource(session: session, endpoint: endpoint)
        let name = endpoint.manifest.host ?? "Stremio"
        return await catalogBatch(name: name, rank: rank) {
            let manifest = try await addon.manifest()
            var rows: [LibraryItem] = []
            var diagnostic: Error?
            let catalogs = (manifest.catalogs ?? []).filter { $0.supports(query: search) }.prefix(4)
            for catalog in catalogs {
                try Task.checkCancellation()
                do { rows += try await addon.catalog(catalog, query: search) }
                catch { diagnostic = error }
            }
            if rows.isEmpty, let diagnostic { throw diagnostic }
            return rows
        }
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
        guard link.opensExternally != true else {
            error = "Этот источник не предоставляет нативный поток."
            return
        }
        let record = context.flatMap { matchingHistory(for: $0.item, episodeID: $0.episodeID) }
        let position = record.flatMap { $0.canResume ? $0.seconds : nil } ?? 0
        do {
            switch try PlaybackLocation(link.url) {
            case .stream(let url):
                playback = Playback(url: url, position: position, context: context,
                                    subtitles: link.nativeSubtitles)
            case .torrent(let url):
                #if NATIVE_TORRENT
                torrentRequest = TorrentRequest(url: url, index: link.torrentFileIndex,
                                                position: position, context: context,
                                                subtitles: link.nativeSubtitles)
                #else
                _ = url
                throw MediaLocationError.torrentNeedsEngine
                #endif
            }
        }
        catch { self.error = error.localizedDescription }
    }

    private func matchingHistory(for item: LibraryItem, episodeID: String?) -> WatchRecord? {
        let records = history
        return records.first { $0.target == WatchTarget(itemID: item.id, episodeID: episodeID) }
            ?? records.first { $0.episodeID == episodeID && CatalogIdentity.matches($0.item, item) }
    }

    private func updateAddons(_ values: [String]) {
        guard AddonSettings.save(values) else { error = "Не удалось сохранить источник в связке ключей."; return }
        addons = values
    }

    private func saveKodik(_ value: String) {
        guard storeCredential(value, account: "kodik-token-v1") else { return }
        kodikToken = value
        kodikInput = ""
        reload = UUID()
    }

    private func validToken(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty && value.utf8.count <= 4096 && value.utf8.allSatisfy { (33...126).contains($0) }
            ? value : nil
    }

    private func storeCredential(_ value: String, account: String) -> Bool {
        guard AddonSettings.save(value.isEmpty ? [] : [value], account: account) else {
            error = "Не удалось изменить запись в связке ключей."
            return false
        }
        return true
    }

    @discardableResult
    private func updateFeeds(_ values: [String]) -> Bool {
        guard AddonSettings.save(values, account: "catalog-feeds-v1") else {
            error = "Не удалось сохранить каталоги в связке ключей."
            return false
        }
        feedURLs = values
        return true
    }

    private func migratePrivateCatalogSettings() {
        if !defaultAddonsSeeded {
            defaultAddonsSeeded = true
            if addons.isEmpty {
                var initial = [Self.builtInStremioPresets[2].url] // OpenSubtitles v3+
                #if NATIVE_TORRENT
                initial.insert(Self.builtInStremioPresets[0].url, at: 0) // Torrentio RU
                #endif
                if AddonSettings.save(initial) { addons = initial }
            }
        }
        if !legacyFeedData.isEmpty {
            let old = (try? JSONDecoder().decode([String].self, from: legacyFeedData)) ?? []
            var seen = Set<String>()
            let combined = (feedURLs + old).filter { httpsURL($0) != nil && seen.insert($0).inserted }
            if updateFeeds(Array(combined.prefix(8))) { legacyFeedData = Data() }
        }
        let oldSaved = saved
        let migrated = oldSaved.map(MediaFeed.migratedBookmark)
        if migrated != oldSaved, let data = try? JSONEncoder().encode(migrated) { savedData = data }
        let oldHistory = history
        if oldHistory.contains(where: { $0.item.id.hasPrefix("https:") }) {
            let migratedHistory = oldHistory.map { record in
                WatchRecord(item: MediaFeed.migratedBookmark(record.item), episodeID: record.episodeID,
                            episodeLabel: record.episodeLabel, seconds: record.seconds,
                            duration: record.duration, updatedAt: record.updatedAt, variant: record.variant)
            }
            if let data = try? JSONEncoder().encode(migratedHistory) { historyData = data }
        }
    }

    private struct RefreshID: Equatable {
        let query: String
        let feeds: [String]
        let addons: [String]
        let shikimori: Bool
        let anilibria: Bool
        let cinemeta: Bool
        let tmdb: Bool
        let prelinger: Bool
        let openCinema: Bool
        let reload: UUID
    }
}

private enum LiteAppearance: String, CaseIterable {
    case system, light, dark

    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var title: String {
        switch self {
        case .system: "Системная"
        case .light: "Светлая"
        case .dark: "Тёмная"
        }
    }
}

private struct Playback: Identifiable {
    let id = UUID()
    let url: URL
    let position: Double
    let context: WatchContext?
    var subtitles: [ExternalSubtitle] = []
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
    var subtitles: [ExternalSubtitle] = []
}
#endif

private struct StreamPlayer: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var player: AVPlayer?
    @State private var videoOutput: AVPlayerItemVideoOutput?
    @State private var frameHeight: Int?
    @State private var didFail = false
    @State private var initialSeekDone = false
    @State private var resumeWaitStarted: Date?
    @State private var lastSaved = Date.distantPast
    @State private var selectedSubtitle: ExternalSubtitle?
    @State private var subtitleText: String?
    @State private var subtitleFailed = false
    let playback: Playback
    let session: URLSession
    let switchEpisode: (@escaping () -> Void) -> Void
    let reportProgress: (Double, Double) -> Void

    var body: some View {
        NavigationStack {
            VideoPlayer(player: player)
                .background(.black)
                .overlay(alignment: .bottom) {
                    if let subtitleText, !didFail {
                        Text(verbatim: subtitleText)
                            .font(.body.weight(.semibold))
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.black.opacity(0.80), in: RoundedRectangle(cornerRadius: 6))
                            .padding(.horizontal, 16)
                            .padding(.bottom, 74)
                            .allowsHitTesting(false)
                    }
                }
                .overlay {
                    if didFail {
                        ContentUnavailableView("Поток не открылся", systemImage: "exclamationmark.triangle",
                                               description: Text("Попробуй другой источник."))
                            .foregroundStyle(.white)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { Button("Закрыть") { dismiss() } }
                    ToolbarItem(placement: .principal) {
                        if let frameHeight { Text("Текущее: \(frameHeight)p") }
                    }
                    if let player {
                        ToolbarItem(placement: .topBarTrailing) {
                            PlaybackOptions(player: player, url: playback.url, session: session,
                                            previous: navigationAction(playback.context?.previousEpisode),
                                            next: navigationAction(playback.context?.nextEpisode),
                                            declaredQuality: playback.context?.declaredQuality,
                                            externalSubtitles: playback.subtitles,
                                            externalSelection: $selectedSubtitle,
                                            externalSubtitleFailed: subtitleFailed)
                        }
                    }
                }
        }
        .onAppear {
            guard player == nil else { return }
            let item = AVPlayerItem(asset: playback.asset ?? AVURLAsset(url: playback.url))
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
            item.add(output)
            videoOutput = output
            let current = AVPlayer(playerItem: item)
            player = current
            if playback.position > 0 { resumeWaitStarted = .now } else { current.play() }
        }
        .onDisappear {
            captureProgress()
            player?.pause()
            if let videoOutput { player?.currentItem?.remove(videoOutput) }
            videoOutput = nil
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
        .task(id: selectedSubtitle) {
            subtitleText = nil
            subtitleFailed = false
            guard let selected = selectedSubtitle, let url = httpsURL(selected.url) else { return }
            do {
                let data = try await boundedHTTPSData(session: session, url: url, limit: 1024 * 1024)
                let timeline = try ExternalSubtitleTimeline(data: data)
                try Task.checkCancellation()
                while !Task.isCancelled, selectedSubtitle == selected {
                    let sample = player.map { timeline.text(at: $0.currentTime().seconds) } ?? nil
                    if subtitleText != sample { subtitleText = sample }
                    try await Task.sleep(for: .milliseconds(180))
                }
            } catch {
                if !Task.isCancelled, selectedSubtitle == selected { subtitleFailed = true }
            }
        }
        .task {
            while !Task.isCancelled {
                if let videoOutput, (player?.rate ?? 0) > 0 {
                    let time = videoOutput.itemTime(forHostTime: CACurrentMediaTime())
                    if time.isValid, videoOutput.hasNewPixelBuffer(forItemTime: time),
                       let pixel = videoOutput.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
                        let height = CVPixelBufferGetHeight(pixel)
                        frameHeight = (1...8640).contains(height) ? height : nil
                    }
                }
                if player?.currentItem?.status == .failed {
                    didFail = true
                    frameHeight = nil
                    playback.stop?()
                    return
                }
                if let player, let item = player.currentItem, item.status == .readyToPlay, !initialSeekDone {
                    let duration = item.duration.seconds
                    if playback.position > 0 {
                        let target = CMTime(seconds: playback.position, preferredTimescale: 600)
                        let inKnownDuration = duration.isFinite && playback.position < duration * 0.95
                        let inSeekableRange = !duration.isFinite && item.seekableTimeRanges
                            .contains { CMTimeRangeContainsTime($0.timeRangeValue, time: target) }
                        if inKnownDuration || inSeekableRange {
                            await player.seek(to: target)
                            guard !Task.isCancelled else { return }
                            initialSeekDone = true
                            player.play()
                        } else if duration.isFinite || Date().timeIntervalSince(resumeWaitStarted ?? .now) >= 8 {
                            initialSeekDone = true
                            player.play()
                        }
                    } else {
                        initialSeekDone = true
                    }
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
