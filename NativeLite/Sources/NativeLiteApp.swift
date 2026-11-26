import SwiftUI
import UIKit
#if NATIVE_TORRENT
import UniformTypeIdentifiers
#endif

@main
struct NativeLiteApp: App {
    @UIApplicationDelegateAdaptor(OfflineDownloadAppDelegate.self) private var downloadDelegate
    var body: some Scene { WindowGroup { LibraryScreen() } }
}

@MainActor
private final class OfflineDownloadAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        _ = DownloadManager.shared
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == DownloadManager.backgroundIdentifier else { completionHandler(); return }
        DownloadManager.shared.acceptBackgroundEvents(completion: completionHandler)
    }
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
    @AppStorage("prelinger-enabled") private var prelingerEnabled = false
    @AppStorage("open-cinema-enabled") private var openCinemaEnabled = false
    @AppStorage("cdnvideohub-enabled") private var cdnVideoHubEnabled = true
    @AppStorage("collaps-enabled") private var collapsEnabled = true
    @AppStorage("hdrezka-enabled") private var hdRezkaEnabled = true
    @AppStorage("hdrezka-mirror-v1") private var hdRezkaMirror = "https://hdrzk.org"
    @AppStorage("filmix-enabled") private var filmixEnabled = true
    @AppStorage("anixart-kodik-enabled") private var anixartKodikEnabled = true
    @AppStorage("default-addons-seeded-v1") private var defaultAddonsSeeded = false

    @StateObject private var xray = XrayCoreService.shared
    @State private var selectedTab = 0
    @State private var catalogFilterQuery = ""
    @State private var searchQuery = ""
    @State private var category: CatalogCategory = .all

    @State private var feedURLs = AddonSettings.load("catalog-feeds-v1")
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
    @State private var videoHubBearer = AddonSettings.load("videohub-partner-v1").first ?? ""
    @State private var streamInput = ""
    @State private var tmdbInput = ""
    @State private var tmdbToken = AddonSettings.load("tmdb-read-v1").first ?? ""
    @State private var hdRezkaCookies = AddonSettings.load("hdrezka-cookies-v1").first ?? ""
    @State private var hdRezkaCookieOrigin = AddonSettings.load("hdrezka-cookies-v1").dropFirst().first
    @State private var hdRezkaUsername = ""
    @State private var hdRezkaPassword = ""
    @State private var hdRezkaCookieInput = ""
    @State private var hdRezkaLoggingIn = false
    @State private var filmixToken = AddonSettings.load("filmix-token-v1").first ?? ""
    @State private var filmixInput = ""

    @State private var homeItems: [LibraryItem] = []
    @State private var homeLoaded = false
    @State private var homeLoading = false
    @State private var homeMessages: [String] = []
    @State private var homeReload = UUID()

    @State private var searchResults: [LibraryItem] = []
    @State private var searchResultsQuery: String?
    @State private var searchLoading = false
    @State private var searchReload = UUID()

    @State private var playback: PlayerLaunchItem?
    @State private var streamLaunchTask: Task<Void, Never>?
    @State private var afterPlayback: (() -> Void)?
    @State private var error: String?
    #if NATIVE_TORRENT
    @State private var torrentRequest: TorrentRequest?
    @State private var queuedTorrentPlayback: PlayerLaunchItem?
    @State private var importingTorrent = false
    #endif

    private static let session = NetworkManager.sourceSession

    private var saved: [LibraryItem] { (try? JSONDecoder().decode([LibraryItem].self, from: savedData)) ?? [] }
    private var history: [WatchRecord] { (try? JSONDecoder().decode([WatchRecord].self, from: historyData)) ?? [] }
    private var addonEndpoints: [StremioEndpoint] { addons.compactMap { try? StremioEndpoint($0) } }

    private var homeRefreshID: RefreshID {
        RefreshID(query: "", feeds: feedURLs, addons: addons, shikimori: shikimoriEnabled,
                  anilibria: aniLibriaEnabled, cinemeta: cinemetaEnabled, tmdb: tmdbEnabled,
                  prelinger: prelingerEnabled, openCinema: openCinemaEnabled, reload: homeReload)
    }

    private var searchRefreshID: RefreshID {
        RefreshID(query: searchQuery.trimmingCharacters(in: .whitespacesAndNewlines), feeds: feedURLs,
                  addons: addons, shikimori: shikimoriEnabled, anilibria: aniLibriaEnabled,
                  cinemeta: cinemetaEnabled, tmdb: tmdbEnabled, prelinger: prelingerEnabled,
                  openCinema: openCinemaEnabled, reload: searchReload)
    }

    private var onlineConfig: OnlineResolver.Configuration {
        OnlineResolver.Configuration(
            cdnVideoHubEnabled: cdnVideoHubEnabled,
            collapsEnabled: collapsEnabled,
            hdRezkaEnabled: hdRezkaEnabled,
            hdRezkaMirror: hdRezkaMirror,
            hdRezkaCookies: hdRezkaCookieOrigin == selectedHDRezkaOrigin ? hdRezkaCookies : "",
            filmixEnabled: filmixEnabled,
            filmixToken: filmixToken,
            anixartKodikEnabled: anixartKodikEnabled,
            aniLibriaEnabled: aniLibriaEnabled,
            kodikToken: kodikToken
        )
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                LiteCatalogScreen(
                    items: homeItems,
                    itemsQuery: homeLoaded ? "" : nil,
                    loading: homeLoading,
                    messages: homeMessages,
                    query: $catalogFilterQuery,
                    category: $category,
                    artwork: artwork(for:),
                    onReload: { homeReload = UUID() },
                    onSearchSubmit: { submitted in
                        searchQuery = submitted
                        catalogFilterQuery = ""
                        selectedTab = 1
                    }
                ) { item in detail(item) }
            }
            .tabItem { Label("Каталог", systemImage: "film.stack") }
            .tag(0)

            NavigationStack {
                LiteSearchScreen(
                    query: $searchQuery,
                    results: searchResults,
                    resultsQuery: searchResultsQuery,
                    loading: searchLoading,
                    artwork: artwork(for:),
                    onSubmitSearch: { _ in searchReload = UUID() }
                ) { item in detail(item) }
            }
            .tabItem { Label("Поиск", systemImage: "magnifyingglass") }
            .tag(1)

            NavigationStack {
                LiteMyLibraryScreen(
                    saved: saved,
                    history: history,
                    artwork: artwork(for:),
                    removeSaved: removeSaved,
                    removeHistory: removeHistory,
                    clearHistory: { historyData = Data() },
                    playOffline: playOfflineDownload
                ) { item, episode in
                    detail(item, episode: episode)
                }
            }
            .tabItem { Label("Моё", systemImage: "play.square.stack") }
            .tag(2)

            NavigationStack {
                settingsRoot
            }
            .tabItem { Label("Настройки", systemImage: "gearshape") }
            .tag(3)
        }
        .preferredColorScheme(appearance.scheme)
        .onAppear(perform: migratePrivateCatalogSettings)
        .task { await xray.autoStartIfNeeded() }
        .onChange(of: xray.activeHTTPPort) { _, port in
            guard port != nil else { return }
            homeReload = UUID()
            if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                searchReload = UUID()
            }
        }
        .task(id: homeRefreshID) { await loadHomeCatalog() }
        .task(id: searchRefreshID) { await loadSearchCatalog() }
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
            TorrentPicker(url: request.url, preferredIndex: request.index, session: Self.session) { localURL, stop in
                queuedTorrentPlayback = PlayerLaunchItem(
                    url: localURL,
                    title: request.context?.item.title ?? "Торрент",
                    subtitle: request.context?.episodeLabel,
                    position: request.position,
                    context: request.context,
                    subtitles: request.subtitles,
                    stop: stop
                )
            }
        }
        #endif
        .fullScreenCover(item: $playback, onDismiss: {
            let action = afterPlayback
            afterPlayback = nil
            action?()
        }) { launch in
            YouTubePlayerView(item: launch, session: Self.session, switchEpisode: { action in
                afterPlayback = action
            }) { seconds, duration in
                guard let context = launch.context else { return }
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

    // MARK: - Settings matching original iLampa

    private var settingsRoot: some View {
        Form {
            Section("СМОТРЕТЬ") {
                NavigationLink {
                    sourcesSettingsView
                } label: {
                    settingsRow(icon: "square.stack.3d.down.right.fill", color: .blue,
                                title: "Источники", subtitle: "Онлайн-балансеры, торренты и медиасерверы")
                }

                NavigationLink {
                    playbackSettingsView
                } label: {
                    settingsRow(icon: "play.fill", color: .blue,
                                title: "Воспроизведение", subtitle: "Прямая ссылка и .torrent файлы")
                }

                NavigationLink {
                    QualitySettingsView()
                } label: {
                    settingsRow(icon: "sparkles.tv", color: .purple,
                                title: "Отображаемое качество", subtitle: "Фильтр разрешений и дедупликация")
                }

                NavigationLink {
                    NetworkSettingsView(session: Self.session)
                } label: {
                    settingsRow(icon: "network", color: .green,
                                title: "Сеть", subtitle: "Xray-подписка, Split Routing, DoH, диагностика")
                }
            }

            Section("ПРИЛОЖЕНИЕ") {
                NavigationLink {
                    catalogsSettingsView
                } label: {
                    settingsRow(icon: "film.stack", color: .secondary,
                                title: "Каталоги", subtitle: "TMDB, Shikimori, AniLibria, Cinemeta")
                }

                NavigationLink {
                    StorageSettingsView()
                } label: {
                    settingsRow(icon: "internaldrive", color: .teal,
                                title: "Хранилище", subtitle: "Загрузки, лимиты, очистка кеша")
                }

                Picker("Оформление", selection: $appearance) {
                    ForEach(LiteAppearance.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }

            Section("ПОДДЕРЖКА") {
                NavigationLink {
                    debugSettingsView
                } label: {
                    settingsRow(icon: "terminal", color: .orange,
                                title: "Debug", subtitle: "Журнал диагностики и технические параметры")
                }
            }
        }
        .navigationTitle("Настройки")
    }

    private func settingsRow(icon: String, color: Color, title: String, subtitle: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.body)
                .foregroundStyle(color)
                .frame(width: 28, height: 28)
                .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.bold()).foregroundStyle(.primary)
                Text(subtitle).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private var sourcesSettingsView: some View {
        Form {
            Section("Встроенные онлайн-источники") {
                Toggle("CDN VideoHub", isOn: $cdnVideoHubEnabled)
                Toggle("Collaps", isOn: $collapsEnabled)
                Toggle("Filmix", isOn: $filmixEnabled)
                if filmixEnabled {
                    if !filmixToken.isEmpty {
                        SavedSecretPreview(label: "Filmix PRO-токен", value: filmixToken)
                        Button("Удалить токен Filmix", role: .destructive) {
                            guard storeCredential("", account: "filmix-token-v1") else { return }
                            filmixToken = ""
                        }
                    } else {
                        SecretKeyField(placeholder: "Filmix PRO-токен (необязательно)", text: $filmixInput)
                        Button("Сохранить токен Filmix") {
                            guard let value = validToken(filmixInput) else { error = "Проверь токен Filmix."; return }
                            guard storeCredential(value, account: "filmix-token-v1") else { return }
                            filmixToken = value
                            filmixInput = ""
                        }
                        .disabled(filmixInput.isEmpty)
                    }
                }
                Toggle("AniLibria", isOn: $aniLibriaEnabled)
                Toggle("Kodik (Anixart)", isOn: $anixartKodikEnabled)
            }

            hdRezkaSettings

            Section("Kodik API (опционально)") {
                if !kodikToken.isEmpty {
                    SavedSecretPreview(label: "API-токен Kodik", value: kodikToken)
                    Button("Отключить токен Kodik", role: .destructive) { saveKodik("") }
                } else {
                    SecretKeyField(placeholder: "API-токен Kodik", text: $kodikInput)
                    Button("Сохранить токен") {
                        guard let value = validToken(kodikInput) else { error = "Проверь токен Kodik."; return }
                        saveKodik(value)
                    }
                    .disabled(kodikInput.isEmpty)
                }
            }

            Section("Торренты и субтитры (Stremio)") {
                ForEach(addons, id: \.self) { addr in Text(httpsURL(addr)?.host ?? "Источник") }
                    .onDelete { offsets in
                        var current = addons
                        current.remove(atOffsets: offsets)
                        updateAddons(current)
                    }
                ForEach(Self.builtInStremioPresets, id: \.url) { preset in
                    if !addons.contains(preset.url) {
                        Button("+ \(preset.title)") {
                            guard addons.count < 8 else { error = "Можно подключить до 8 источников."; return }
                            updateAddons(addons + [preset.url])
                        }
                    }
                }
                address("Ссылка на manifest.json", text: $addonInput)
                Button("Добавить по ссылке") {
                    do {
                        let address = try StremioEndpoint(addonInput).manifest.absoluteString
                        guard addons.count < 8 || addons.contains(address) else {
                            error = "Можно подключить до 8 источников."; return
                        }
                        if !addons.contains(address) { updateAddons(addons + [address]) }
                        addonInput = ""
                    } catch { self.error = "Нужна ссылка HTTPS или stremio://, оканчивающаяся на manifest.json." }
                }
            }

            personalSettings
        }
        .navigationTitle("Источники")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var hdRezkaSettings: some View {
        Section("HDRezka") {
            Toggle("Включить HDRezka", isOn: $hdRezkaEnabled)
            if hdRezkaEnabled {
                address("Зеркало (по умолчанию https://hdrzk.org)", text: $hdRezkaMirror)
                if hdRezkaCookies.isEmpty || hdRezkaCookieOrigin != selectedHDRezkaOrigin {
                    if !hdRezkaCookies.isEmpty {
                        Text("Сохранённая сессия относится к другому зеркалу. Для этого адреса войдите заново.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    TextField("Логин или email", text: $hdRezkaUsername)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecretKeyField(placeholder: "Пароль", text: $hdRezkaPassword)
                    Button(hdRezkaLoggingIn ? "Вход…" : "Войти в аккаунт HDRezka") {
                        Task { await loginHDRezka() }
                    }
                    .disabled(hdRezkaLoggingIn || hdRezkaUsername.isEmpty || hdRezkaPassword.isEmpty)

                    SecretKeyField(placeholder: "Cookie-сессия (dle_user_id=...; dle_password=...)", text: $hdRezkaCookieInput)
                    Button("Импортировать cookie") {
                        let raw = hdRezkaCookieInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !raw.isEmpty, raw.contains("=") else {
                            error = "Введите корректную строку cookie."
                            return
                        }
                        guard saveHDRezkaSession(raw, origin: selectedHDRezkaOrigin) else { return }
                        hdRezkaCookieInput = ""
                    }
                    .disabled(hdRezkaCookieInput.isEmpty)
                } else {
                    SavedSecretPreview(label: "Сессия HDRezka", value: hdRezkaCookies)
                    Button("Выйти из HDRezka", role: .destructive) {
                        _ = saveHDRezkaSession("", origin: nil)
                    }
                }
            }
        }
    }

    private var playbackSettingsView: some View {
        Form {
            Section("Прямое воспроизведение") {
                address("HTTPS-видео или magnet", text: $streamInput)
                Button("Открыть") {
                    play(MediaLink(title: "Видео", url: streamInput), nil, [])
                }
                .disabled(streamInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                #if NATIVE_TORRENT
                Button("Открыть .torrent из «Файлов»") { importingTorrent = true }
                #endif
            }
        }
        .navigationTitle("Воспроизведение")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var catalogsSettingsView: some View {
        Form {
            Section("Основные каталоги") {
                Toggle("TMDB", isOn: $tmdbEnabled)
                Toggle("Shikimori", isOn: $shikimoriEnabled)
                Toggle("AniLibria", isOn: $aniLibriaEnabled)
                Toggle("Cinemeta", isOn: $cinemetaEnabled)
                Toggle("Архивные фильмы (Prelinger)", isOn: $prelingerEnabled)
                Toggle("Демо Blender Open Movies", isOn: $openCinemaEnabled)
            }

            Section("Свой токен TMDB (необязательно)") {
                if !tmdbToken.isEmpty {
                    SavedSecretPreview(label: "TMDB Read Access Token", value: tmdbToken)
                    Button("Сбросить токен TMDB", role: .destructive) {
                        guard storeCredential("", account: "tmdb-read-v1") else { return }
                        tmdbToken = ""
                        homeReload = UUID()
                    }
                } else {
                    SecretKeyField(placeholder: "Read Access Token", text: $tmdbInput)
                    Button("Сохранить токен") {
                        guard let value = validToken(tmdbInput) else { error = "Проверь токен TMDB."; return }
                        guard storeCredential(value, account: "tmdb-read-v1") else { return }
                        tmdbToken = value
                        tmdbInput = ""
                        homeReload = UUID()
                    }
                    .disabled(tmdbInput.isEmpty)
                }
            }

            Section("Дополнительные JSON-каталоги") {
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
                        guard feedURLs.count < 8 else { error = "Можно подключить до 8 каталогов."; return }
                        guard updateFeeds(feedURLs + [url.absoluteString]) else { return }
                    }
                    feedInput = ""
                }
            }
        }
        .navigationTitle("Каталоги")
        .navigationBarTitleDisplayMode(.inline)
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
            SecretKeyField(placeholder: personalProvider == .plex ? "X-Plex-Token" : "API-токен", text: $personalToken)
            if personalProvider != .plex {
                TextField("ID пользователя (если нужен серверу)", text: $personalUser)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            Button(personalConnections.contains { $0.provider == personalProvider } ? "Заменить" : "Подключить") {
                savePersonal()
            }
            .disabled(personalAddress.isEmpty || personalToken.isEmpty)
        }
    }

    private var debugSettingsView: some View {
        DebugDiagnosticsView(
            hdRezkaMirror: hdRezkaMirror,
            hasRezkaCookie: !hdRezkaCookies.isEmpty,
            videoHubBearer: $videoHubBearer,
            videoHubInput: $videoHubInput,
            onSaveVideoHubBearer: { value in
                guard storeCredential(value, account: "videohub-partner-v1") else { return }
                videoHubBearer = value
                videoHubInput = ""
                homeReload = UUID()
            },
            onError: { msg in error = msg }
        )
    }

    private func address(_ placeholder: String, text: Binding<String>) -> some View {
        TextField(placeholder, text: text)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
    }

    // MARK: - Actions & Loaders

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
            guard saveHDRezkaSession(cookies, origin: HDRezkaSource.origin(of: source.mirror)) else { return }
            hdRezkaUsername = ""
            hdRezkaPassword = ""
        } catch {
            self.error = error.localizedDescription
        }
    }

    private var selectedHDRezkaOrigin: String? {
        HDRezkaSource.origin(of: HDRezkaSource(session: Self.session, mirrorString: hdRezkaMirror).mirror)
    }

    @discardableResult
    private func saveHDRezkaSession(_ cookie: String, origin: String?) -> Bool {
        let values: [String]
        if !cookie.isEmpty, let origin {
            values = [cookie, origin]
        } else if cookie.isEmpty {
            values = []
        } else {
            return false
        }
        guard AddonSettings.save(values, account: "hdrezka-cookies-v1") else {
            error = "Не удалось сохранить сессию HDRezka в связке ключей."
            return false
        }
        hdRezkaCookies = cookie
        hdRezkaCookieOrigin = values.dropFirst().first
        Task { await OnlineSessionCache.shared.clearHDRezka() }
        return true
    }

    private static let builtInStremioPresets: [(title: String, url: String)] = [
        ("Torrentio RU (RuTor / Rutracker / YTS)", "https://torrentio.strem.fun/providers=yts,eztv,rutor,rutracker,nyaasi|language=russian/manifest.json"),
        ("Comet (торрент-агрегатор)", "https://comet.feels.legal/eyJlbmFibGVUb3JyZW50Ijp0cnVlLCJtYXhSZXN1bHRzUGVyUmVzb2x1dGlvbiI6OCwibGFuZ3VhZ2VzIjp7InByZWZlcnJlZCI6WyJydSIsImVuIl19LCJkZWR1cGxpY2F0ZVN0cmVhbXMiOnRydWV9/manifest.json"),
        ("OpenSubtitles v3+ (RU/EN)", "https://opensubtitles.stremio.homes/en%7Cru/ai-translated=false%7Cfrom=all/manifest.json"),
        ("AniLibria Stremio", "https://anilibria-stremio.online/manifest.json")
    ]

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
            homeReload = UUID()
        } catch {
            self.error = "Проверь HTTPS-адрес, API-токен и ID пользователя."
        }
    }

    private func removePersonal(_ connection: PersonalConnection) {
        guard AddonSettings.save([], account: PersonalConnection.storeKey(connection.provider)) else {
            error = "Не удалось удалить доступ из связки ключей."; return
        }
        personalConnections = PersonalConnection.load()
        homeItems.removeAll { $0.personal?.connectionID == connection.id }
        homeReload = UUID()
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
        let pool = homeItems + searchResults
        let current = CatalogIdentity.enriched(item, from: pool)
        let metadataFallbacks = cinemetaEnabled && !addonEndpoints.contains(CinemetaCatalog.endpoint)
            ? [CinemetaCatalog.endpoint] : []
        let lastVariant = matchingHistory(for: current, episodeID: episode)?.variant
        return MediaDetailScreen(
            item: current,
            endpoints: addonEndpoints,
            fallbackMetadata: metadataFallbacks,
            session: Self.session,
            isSaved: saved.contains { CatalogIdentity.matches($0, current) },
            initialEpisode: episode,
            aniLibriaEnabled: aniLibriaEnabled,
            kodikToken: kodikToken,
            personalConnection: personalConnection(for: current),
            toggleSaved: {
                let retained = saved.filter { !CatalogIdentity.matches($0, current) }
                let next = retained.count == saved.count ? retained + [$0.metadataOnly] : retained
                if let data = try? JSONEncoder().encode(next) { savedData = data }
            },
            play: play,
            initialVariant: lastVariant,
            tmdbToken: tmdbToken,
            onlineConfig: onlineConfig,
            resolveCatalogLinks: catalogResolver(for: current)
        )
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
    private func loadHomeCatalog() async {
        let wanted = homeRefreshID
        homeLoading = true
        homeMessages = []
        let result = await fetchBatches(wanted: wanted, search: "")
        guard !Task.isCancelled, wanted == homeRefreshID else { return }
        homeItems = result.items
        homeMessages = result.messages
        homeLoaded = true
        homeLoading = false
    }

    @MainActor
    private func loadSearchCatalog() async {
        let wanted = searchRefreshID
        let q = wanted.query
        guard !q.isEmpty else {
            searchResults = []
            searchResultsQuery = nil
            searchLoading = false
            return
        }
        searchLoading = true
        do { try await Task.sleep(for: .milliseconds(350)) }
        catch { return }
        guard !Task.isCancelled, wanted == searchRefreshID else { return }
        let result = await fetchBatches(wanted: wanted, search: q)
        guard !Task.isCancelled, wanted == searchRefreshID else { return }
        searchResults = result.items
        searchResultsQuery = q
        searchLoading = false
    }

    private func fetchBatches(wanted: RefreshID, search: String) async -> (items: [LibraryItem], messages: [String]) {
        let tmdb = tmdbToken
        let kodik = kodikToken
        let videoHub = videoHubBearer
        let connections = personalConnections
        let base = wanted.openCinema ? OpenCinemaSource.catalog(query: search) : []
        let catalogSession = Self.session

        return await withTaskGroup(of: CatalogBatch.self) { group in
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
            if wanted.cinemeta {
                group.addTask { await Self.catalogBatch(name: "Cinemeta", rank: search.isEmpty ? 1 : 2) {
                    if search.isEmpty {
                        let shelves = try await CinemetaCatalog.homeShelves(session: catalogSession)
                        return CatalogIdentityShelf.interleaved(shelves)
                    }
                    return try await CinemetaCatalog.search(search, session: catalogSession)
                } }
            }
            if wanted.shikimori {
                group.addTask { await Self.catalogBatch(name: "Shikimori", rank: search.isEmpty ? 2 : 1) {
                    let source = ShikimoriCatalog(session: catalogSession)
                    if search.isEmpty {
                        let shelves = try await source.homeShelves()
                        return CatalogIdentityShelf.interleaved(shelves)
                    }
                    return try await source.load(query: search)
                } }
            }
            if wanted.anilibria {
                group.addTask { await Self.catalogBatch(name: "AniLibria", rank: 3) {
                    try await AniLibriaSource(session: catalogSession).load(query: search)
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
                group.addTask { await Self.catalogBatch(name: url.host ?? "Каталог", rank: 30 + index) {
                    let rows = try await MediaFeed(session: catalogSession).load(from: url)
                    return search.isEmpty ? rows : rows.filter { item in
                        item.title.localizedStandardContains(search) || item.originalTitle?.localizedStandardContains(search) == true
                    }
                } }
            }

            var batches: [CatalogBatch] = []
            for await batch in group {
                if Task.isCancelled { group.cancelAll(); return ([], []) }
                batches.append(batch)
            }
            batches.sort { $0.rank < $1.rank }
            if !search.isEmpty, let tmdbBatch = batches.first(where: { $0.rank == 0 }), !tmdbBatch.items.isEmpty,
               let cinemetaBatch = batches.first(where: { $0.rank == 2 }), !cinemetaBatch.items.isEmpty {
                let resolved = await CinemetaCatalog.resolveSearchAliases(cinemetaBatch.items,
                                                                          against: tmdbBatch.items,
                                                                          session: catalogSession)
                if let index = batches.firstIndex(where: { $0.rank == cinemetaBatch.rank }) {
                    batches[index] = CatalogBatch(rank: cinemetaBatch.rank, items: resolved, failure: cinemetaBatch.failure)
                }
            }
            let cards = Self.catalogCards(base: base, batches: batches, search: search)
            return (cards, batches.compactMap(\.failure))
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
            DebugDiagnosticsStore.log(name, "Catalog batch error: \(message)")
            return CatalogBatch(rank: rank, items: [], failure: "\(name): \(message)")
        }
    }

    private func playOfflineDownload(_ download: DownloadItem) {
        guard let fileURL = download.localPlaybackURL else {
            error = "Локальный файл загрузки не найден."
            return
        }
        streamLaunchTask?.cancel()
        streamLaunchTask = nil
        let libItem = download.toLibraryItem()
        let epID = download.episode.map { "offline-\(download.season ?? 1)-\($0)" }

        let group = DownloadManager.shared.groupedByTitle().first { $0.mediaID == download.mediaID }
        let completedPeers = (group?.items ?? [])
            .filter { $0.status == .completed && $0.localPlaybackURL != nil }
            .sorted { ($0.season ?? 0, $0.episode ?? 0, $0.createdAt) < ($1.season ?? 0, $1.episode ?? 0, $1.createdAt) }
        let currentIndex = completedPeers.firstIndex { $0.id == download.id }
        let prevPeer = currentIndex.flatMap { $0 > 0 ? completedPeers[$0 - 1] : nil }
        let nextPeer = currentIndex.flatMap { $0 + 1 < completedPeers.count ? completedPeers[$0 + 1] : nil }
        let choices = completedPeers.map { peer in
            PlayerEpisodeChoice(
                id: peer.id.uuidString,
                label: peer.episodeDisplayLabel ?? peer.title,
                isCurrent: peer.id == download.id,
                select: { playOfflineDownload(peer) }
            )
        }

        let context = WatchContext(
            item: libItem,
            episodeID: epID,
            episodeLabel: download.episodeDisplayLabel,
            previousEpisode: prevPeer.map { peer in { playOfflineDownload(peer) } },
            nextEpisode: nextPeer.map { peer in { playOfflineDownload(peer) } },
            episodeChoices: choices,
            declaredQuality: download.quality
        )
        let record = matchingHistory(for: libItem, episodeID: epID)
        let position = record.flatMap { $0.canResume ? $0.seconds : nil } ?? 0
        playback = PlayerLaunchItem(
            url: fileURL,
            title: download.title,
            subtitle: download.episodeDisplayLabel ?? download.metadataSummary,
            position: position,
            context: context,
            subtitles: download.subtitles,
            alternatives: [],
            currentVoice: download.voice,
            currentQuality: download.quality
        )
    }

    private func play(_ link: MediaLink, _ context: WatchContext?, _ alternatives: [MediaLink] = []) {
        guard link.opensExternally != true else {
            error = "Этот источник не предоставляет нативный поток."
            return
        }
        streamLaunchTask?.cancel()
        streamLaunchTask = nil
        let record = context.flatMap { matchingHistory(for: $0.item, episodeID: $0.episodeID) }
        let position = record.flatMap { $0.canResume ? $0.seconds : nil } ?? 0
        do {
            switch try PlaybackLocation(link.url) {
            case .stream(let url):
                // Voice identifies a dub, not the service delivering it.
                let sourceHint = link.title
                let launchHeaders = NetworkManager.playbackHeaders(for: url, hint: sourceHint)
                let mappedAlts: [PlaybackAlternative] = alternatives.enumerated().compactMap { idx, alt in
                    guard case .stream(let altURL)? = try? PlaybackLocation(alt.url) else { return nil }
                    return PlaybackAlternative(
                        id: "\(idx)-\(altURL.absoluteString)",
                        title: alt.title,
                        url: altURL,
                        voice: alt.voice,
                        quality: StreamQuality.declaredLabel(for: alt),
                        subtitles: alt.nativeSubtitles
                    )
                }
                func launch(_ url: URL, stop: (() -> Void)? = nil) {
                    playback = PlayerLaunchItem(
                        url: url, title: context?.item.title ?? link.title, subtitle: context?.episodeLabel,
                        position: position, context: context, subtitles: link.nativeSubtitles,
                        alternatives: mappedAlts, currentVoice: link.voice, currentQuality: StreamQuality.declaredLabel(for: link),
                        headers: launchHeaders, stop: stop
                    )
                }
                if StreamProxyServer.shouldProxy(url: url, sourceHint: sourceHint) {
                    let playbackSession = RoutedNetworkCore.shared.playbackSession(for: url, sourceHint: sourceHint)
                    streamLaunchTask = Task { @MainActor in
                        do {
                            let proxy = try await StreamProxyServer.start(streamURL: url, sourceHint: sourceHint, session: playbackSession)
                            guard !Task.isCancelled else { proxy.stop(); return }
                            launch(proxy.localMasterURL, stop: { proxy.stop() })
                        } catch {
                            guard !Task.isCancelled else { return }
                            DebugDiagnosticsStore.log("Плеер", "StreamProxy startup: \(error.localizedDescription)")
                            launch(url)
                        }
                        streamLaunchTask = nil
                    }
                } else {
                    launch(url)
                }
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
        homeReload = UUID()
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
        NetworkManager.shared.applyPrivacyContext()
        if !hdRezkaCookies.isEmpty, hdRezkaCookieOrigin == nil {
            // Older builds stored the session without its mirror. Bind it
            // once to the current setting instead of rewriting that setting.
            _ = saveHDRezkaSession(hdRezkaCookies, origin: selectedHDRezkaOrigin)
        }
        if !defaultAddonsSeeded {
            defaultAddonsSeeded = true
            if addons.isEmpty {
                var initial = [Self.builtInStremioPresets[2].url]
                #if NATIVE_TORRENT
                initial.insert(Self.builtInStremioPresets[0].url, at: 0)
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

private struct DebugDiagnosticsView: View {
    let hdRezkaMirror: String
    let hasRezkaCookie: Bool
    @Binding var videoHubBearer: String
    @Binding var videoHubInput: String
    let onSaveVideoHubBearer: (String) -> Void
    let onError: (String) -> Void

    @ObservedObject private var store = DebugDiagnosticsStore.shared
    @ObservedObject private var network = NetworkManager.shared
    @State private var selectedCategory = "Все"
    @State private var copiedNotice = false

    private var categories: [String] {
        let dynamic = Array(Set(store.entries.map(\.category))).sorted()
        return ["Все"] + dynamic
    }

    private var filteredEntries: [DebugDiagnosticsStore.Entry] {
        let list = selectedCategory == "Все"
            ? store.entries
            : store.entries.filter { $0.category == selectedCategory }
        return list.reversed()
    }

    var body: some View {
        Form {
            Section("Состояние источников и сети") {
                LabeledContent("HDRezka зеркало", value: hdRezkaMirror)
                LabeledContent("HDRezka сессия", value: hasRezkaCookie ? "Активна" : "Не настроена")
                LabeledContent("Активный DNS", value: network.activeDoHStatus)
                if !network.settings.sourcePreferredHosts.isEmpty {
                    ForEach(network.settings.sourcePreferredHosts.keys.sorted(), id: \.self) { src in
                        LabeledContent(src, value: network.settings.sourcePreferredHosts[src] ?? "")
                    }
                }
            }

            Section("CDN VideoHub Partner API (опционально)") {
                if !videoHubBearer.isEmpty {
                    SavedSecretPreview(label: "Partner Bearer", value: videoHubBearer)
                    Button("Отключить партнёрский токен", role: .destructive) {
                        onSaveVideoHubBearer("")
                    }
                } else {
                    SecretKeyField(placeholder: "Партнёрский токен", text: $videoHubInput)
                    Button("Сохранить") {
                        let trimmed = videoHubInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { onError("Введите токен."); return }
                        onSaveVideoHubBearer(trimmed)
                    }
                    .disabled(videoHubInput.isEmpty)
                }
            }

            Section {
                if categories.count > 2 {
                    Picker("Фильтр категории", selection: $selectedCategory) {
                        ForEach(categories, id: \.self) { Text($0).tag($0) }
                    }
                }
                if filteredEntries.isEmpty {
                    Text("Событий пока нет.").foregroundStyle(.secondary)
                } else {
                    ForEach(filteredEntries) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("[\(entry.category)] \(entry.timestamp.formatted(date: .omitted, time: .standard))")
                                .font(.caption2.bold())
                                .foregroundStyle(.secondary)
                            Text(entry.message)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                }
            } header: {
                HStack {
                    Text("Журнал диагностики (\(filteredEntries.count))")
                    Spacer()
                    if !store.entries.isEmpty {
                        Button(copiedNotice ? "Скопировано" : "Копировать") {
                            UIPasteboard.general.string = store.formattedExport()
                            copiedNotice = true
                        }
                        .font(.caption)
                        Button("Очистить") {
                            store.clear()
                            selectedCategory = "Все"
                        }
                        .font(.caption)
                    }
                }
            }
        }
        .navigationTitle("Debug")
        .navigationBarTitleDisplayMode(.inline)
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
