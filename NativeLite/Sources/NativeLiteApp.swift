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
        NetworkManager.shared.startAutoDNSLifecycle()
        _ = DownloadManager.shared
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == DownloadManager.backgroundIdentifier else { completionHandler(); return }
        DownloadManager.shared.acceptBackgroundEvents(completion: completionHandler)
    }

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        PlayerOrientationPolicy.supportedOrientations(for: window)
    }
}

private struct LibraryScreen: View {
    @AppStorage("library") private var savedData = Data()
    @AppStorage("watch-history-v1") private var historyData = Data()
    @AppStorage("feedURLs") private var legacyFeedData = Data()
    @AppStorage("lite-appearance-v1") private var appearance = LiteAppearance.system
    @AppStorage(UXAccent.key) private var accent = UXAccent.violet
    @AppStorage(UXSearchHistory.enabledKey) private var savesSearchHistory = true
    @AppStorage("ux-rotation-locked-v1") private var rotationLocked = true
    @AppStorage(NextEpisodeSettings.legacyAutoplayKey) private var autoplay = true
    @AppStorage(NextEpisodeSettings.modeKey) private var episodeMode = ""
    @AppStorage(NextEpisodeSettings.delayKey) private var episodeDelay = 10
    @AppStorage("player-hide-controls-v1") private var autoHidePlayerControls = true
    @AppStorage(PlayerSideButtonAction.key) private var sideButtonAction = PlayerSideButtonAction.episodes
    @AppStorage("catalog-show-adult-v1") private var showAdult = false
    @AppStorage("catalog-unrated-v1") private var unrated = CatalogAgePolicy.Unknown.include
    @AppStorage("catalog-provider-filters-v1") private var storedCatalogFilters = Data()
    @AppStorage("search-provider-filters-v1") private var storedSearchFilters = Data()
    @AppStorage(MediaSkipMode.key) private var mediaSkipMode = MediaSkipMode.manual
    @AppStorage(MediaSkipAccuracy.key) private var mediaSkipAccuracy = MediaSkipAccuracy.balanced
    @AppStorage(MediaSkipMode.endingKey) private var endingSkipMode = ""
    @AppStorage(MediaSkipMode.openingDelayKey) private var openingSkipDelay = MediaSkipMode.defaultDelay
    @AppStorage(MediaSkipMode.endingDelayKey) private var endingSkipDelay = MediaSkipMode.defaultDelay
    @AppStorage(MediaSkipMode.recapKey) private var recapSkipMode = MediaSkipMode.manual
    @AppStorage(MediaSkipMode.creditsKey) private var creditsSkipMode = MediaSkipMode.manual
    @AppStorage(MediaSkipMode.recapDelayKey) private var recapSkipDelay = MediaSkipMode.defaultDelay
    @AppStorage(MediaSkipMode.creditsDelayKey) private var creditsSkipDelay = MediaSkipMode.defaultDelay
    @AppStorage(ExternalSubtitleLanguage.key) private var subtitleLanguage = ExternalSubtitleLanguage.any
    @AppStorage(ExternalSubtitleLanguage.autoSearchKey) private var autoSearchExternalSubtitles = false
    #if NATIVE_TORRENT
    @AppStorage(TorrentPeerWait.key) private var torrentPeerWait = TorrentPeerWait.defaultSeconds
    @State private var customPeerWait = ""
    @State private var editingPeerWait = false
    #endif
    @AppStorage("shikimori-enabled") private var shikimoriEnabled = true
    @AppStorage("anilibria-enabled") private var aniLibriaEnabled = true
    @AppStorage("cinemeta-enabled") private var cinemetaEnabled = true
    @AppStorage("tmdb-enabled") private var tmdbEnabled = true
    @AppStorage("prelinger-enabled") private var prelingerEnabled = false
    @AppStorage("open-cinema-enabled") private var openCinemaEnabled = false
    @AppStorage("cdnvideohub-enabled") private var cdnVideoHubEnabled = true
    @AppStorage("collaps-enabled") private var collapsEnabled = true
    @AppStorage("veoveo-enabled") private var veoVeoEnabled = true
    @AppStorage("hdvb-enabled") private var hdvbEnabled = true
    @AppStorage("vibix-enabled") private var vibixEnabled = true
    @AppStorage("zetflixdb-optin-v1") private var zetflixDBEnabled = false
    @AppStorage("hdrezka-enabled") private var hdRezkaEnabled = true
    @AppStorage("hdrezka-mirror-v1") private var hdRezkaMirror = "https://hdrzk.org"
    @AppStorage("filmix-enabled") private var filmixEnabled = true
    @AppStorage("anixart-kodik-enabled") private var anixartKodikEnabled = true
    @AppStorage("animelib-enabled") private var animeLibEnabled = true
    @AppStorage("vidsrc-optin-v1") private var vidSrcEnabled = false
    @AppStorage("vidlink-optin-v1") private var vidLinkEnabled = false
    @AppStorage("videasy-optin-v1") private var videasyEnabled = false
    @AppStorage("jacred-enabled") private var jacRedEnabled = true
    @AppStorage("default-addons-seeded-v1") private var defaultAddonsSeeded = false

    @State private var xrayPort = XrayCoreService.shared.activeHTTPPort
    @State private var selectedTab = 0
    @State private var catalogPath: [MediaDetailRoute] = []
    @State private var searchPath: [MediaDetailRoute] = []
    @State private var libraryPath: [MyLibraryRoute] = []
    @State private var searchQuery = ""
    @State private var category: CatalogCategory = .all

    @State private var customFeeds = CustomCatalogConfiguration.load()
    @State private var catalogEditor: CatalogEditorRoute?
    @State private var addonInput = ""
    @State private var addons = AddonSettings.load()
    @State private var kodikToken = AddonSettings.load("kodik-token-v1").first ?? ""
    @State private var kodikInput = ""
    @State private var personalConnections = PersonalConnection.load()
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
    @State private var homeLoading = false
    @State private var homeMessages: [String] = []
    @State private var homeReload = UUID()

    @State private var searchResults: [LibraryItem] = []
    @State private var searchResultsQuery: String?
    @State private var recentSearches: [SearchSnapshot] = []
    @State private var searchFilters = CatalogFilters()
    @State private var browseSelections: [CatalogCategory: CatalogFilters] = [:]
    @State private var taxonomies: [CatalogScope: CatalogTaxonomy] = [:]
    @State private var filteredHome = FilteredHome()
    @State private var searchFailure: String?
    @State private var searchLoading = false
    @State private var searchReload = UUID()

    @State private var playback: PlayerLaunchItem?
    @State private var streamLaunchTask: Task<Void, Never>?
    @State private var afterPlayback: (() -> Void)?
    @State private var error: String?
    @State private var showingHistoryReset = false
    #if NATIVE_TORRENT
    @State private var torrentRequest: TorrentRequest?
    @State private var queuedTorrentPlayback: PlayerLaunchItem?
    @State private var importingTorrent = false
    #endif

    private static let session = NetworkManager.sourceSession

    @State private var saved: [LibraryItem] = []
    @State private var history: [WatchRecord] = []
    private var addonEndpoints: [StremioEndpoint] { addons.compactMap { try? StremioEndpoint($0) } }
    private var feedURLs: [String] { customFeeds.map(\.address) }

    private var homeRefreshID: RefreshID {
        RefreshID(query: "", feeds: feedURLs, addons: addons, shikimori: shikimoriEnabled,
                  anilibria: aniLibriaEnabled, cinemeta: cinemetaEnabled, tmdb: tmdbEnabled,
                   prelinger: prelingerEnabled, openCinema: openCinemaEnabled, reload: homeReload,
                   agePolicy: agePolicy)
    }

    private var searchRefreshID: RefreshID {
        RefreshID(query: searchQuery.trimmingCharacters(in: .whitespacesAndNewlines), feeds: feedURLs,
                  addons: addons, shikimori: shikimoriEnabled, anilibria: aniLibriaEnabled,
                  cinemeta: cinemetaEnabled, tmdb: tmdbEnabled, prelinger: prelingerEnabled,
                   openCinema: openCinemaEnabled, reload: searchReload, agePolicy: agePolicy)
    }

    private var agePolicy: CatalogAgePolicy { .init(showAdult: showAdult, unknown: unrated) }

    private var metadataScopes: [CatalogScope] {
        CatalogScope.allCases.filter { $0 == .anime ? shikimoriEnabled : (tmdbEnabled || !tmdbToken.isEmpty) }
    }

    private var browseScope: CatalogScope? {
        switch category {
        case .movies: .movie
        case .series: .tv
        case .anime: .anime
        default: nil
        }
    }

    private var browseRequest: FilterRequest? {
        guard category != .favorites, category != .archive else { return nil }
        let filters = catalogFilterBinding.wrappedValue
        return filterRequest(scope: browseScope ?? filters.format?.scope, filters: filters,
                             browsing: true)
    }

    private var searchKey: SearchKey {
        let refresh = searchRefreshID
        return .init(refresh: refresh, filter: filterRequest(scope: searchFilters.format?.scope, filters: searchFilters),
                     browse: refresh.query.isEmpty && !searchFilters.isEmpty)
    }

    private func filterRequest(scope: CatalogScope?, filters: CatalogFilters, browsing: Bool = false) -> FilterRequest? {
        let scopes = scope.map { [$0].filter(metadataScopes.contains) } ?? metadataScopes
        let needsProvider = filters.format != nil || !filters.providerFacets.isEmpty || filters.ageRating != nil ||
            unrated != .include || (browsing && showAdult)
        guard !scopes.isEmpty, needsProvider else { return nil }
        let facets = filters.facetIDs.filter { scopes.contains($0.scope) }
        let rating = agePolicy.unknown == .only ? nil : filters.ageRating.flatMap { rating in
            rating.scope.map(scopes.contains) == true ? rating : nil
        }
        return .init(scopes: scopes, facets: facets, rating: rating, policy: agePolicy)
    }

    private var catalogFilterBinding: Binding<CatalogFilters> {
        let current = category
        return Binding(get: {
            var value = browseSelections[current] ?? .init()
            if unrated == .only { value.ageRating = nil }
            return value
        }, set: { value in
            browseSelections[current] = value.isEmpty ? nil : value
        })
    }

    private var onlineConfig: OnlineResolver.Configuration {
        OnlineResolver.Configuration(
            cdnVideoHubEnabled: cdnVideoHubEnabled,
            collapsEnabled: collapsEnabled,
            veoVeoEnabled: veoVeoEnabled,
            hdvbEnabled: hdvbEnabled,
            vibixEnabled: vibixEnabled,
            zetflixDBEnabled: zetflixDBEnabled,
            hdRezkaEnabled: hdRezkaEnabled,
            hdRezkaMirror: hdRezkaMirror,
            hdRezkaCookies: hdRezkaCookieOrigin == selectedHDRezkaOrigin ? hdRezkaCookies : "",
            filmixEnabled: filmixEnabled,
            filmixToken: filmixToken,
            anixartKodikEnabled: anixartKodikEnabled,
            aniLibriaEnabled: aniLibriaEnabled,
            animeLibEnabled: animeLibEnabled,
            vidSrcEnabled: vidSrcEnabled,
            vidLinkEnabled: vidLinkEnabled,
            videasyEnabled: videasyEnabled,
            kodikToken: kodikToken,
            jacRedEnabled: jacRedEnabled
        )
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationStack(path: $catalogPath) {
                LiteCatalogScreen(
                    items: browseRequest == nil ? homeItems : filteredHome.request == browseRequest ? filteredHome.items : [],
                    loading: browseRequest == nil ? homeLoading : filteredHome.request != browseRequest,
                    messages: browseRequest == nil ? homeMessages : filteredHome.messages,
                    category: $category,
                    saved: saved,
                    history: history,
                    artwork: artwork(for:),
                    onReload: { homeReload = UUID() },
                    onOpenSearch: { selectedTab = 1 },
                    catalogFilters: catalogFilterBinding,
                    remoteScopes: browseScope.map { [$0].filter(metadataScopes.contains) } ?? metadataScopes,
                    fixedScope: browseScope,
                    taxonomies: taxonomies,
                    agePolicy: agePolicy
                )
                .navigationDestination(for: MediaDetailRoute.self) { route in
                    detail(route.item, episode: route.episodeID, backTitle: "Каталог")
                }
            }
            .uxTabSurface()
            .tabItem { uxTabLabel("Каталог", "film") }
            .tag(0)

            NavigationStack(path: $searchPath) {
                LiteSearchScreen(
                    query: $searchQuery,
                    results: searchResults,
                    browseItems: homeItems,
                    resultsQuery: searchResultsQuery,
                    loading: searchLoading,
                    artwork: artwork(for:),
                    onSubmitSearch: { _ in
                        if !searchLoading && searchResults.isEmpty && searchResultsQuery == searchRefreshID.query {
                            searchReload = UUID()
                        }
                    },
                    onBrowseCategory: { selected in
                        category = selected
                        selectedTab = 0
                    },
                    filters: $searchFilters, remoteScopes: metadataScopes, taxonomies: taxonomies, failure: searchFailure,
                    agePolicy: agePolicy
                ) { item in detail(item, backTitle: "Поиск") }
            }
            .uxTabSurface()
            .tabItem { uxTabLabel("Поиск", "magnifyingglass") }
            .tag(1)

            NavigationStack(path: $libraryPath) {
                LiteMyLibraryScreen(
                    saved: saved,
                    history: history,
                    artwork: artwork(for:),
                    removeSaved: removeSaved,
                    removeHistory: removeHistory,
                    clearHistory: { historyData = Data() },
                    playOffline: { playOfflineDownload($0) },
                    onOpenSettings: { selectedTab = 3 }
                ) { item, episode in
                    detail(item, episode: episode, backTitle: "Моё")
                }
            }
            .uxTabSurface()
            .tabItem { uxTabLabel("Моё", "play.square.stack") }
            .tag(2)

            NavigationStack {
                settingsRoot
                    .navigationDestination(for: SettingsRoute.self, destination: settingsDestination)
            }
            .uxTabSurface()
            .tabItem { uxTabLabel("Настройки", "gearshape") }
            .tag(3)
        }
        .preferredColorScheme(appearance.scheme)
        .tint(accent.ink)
        .onChange(of: rotationLocked) { _, _ in
            for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                PlayerOrientationPolicy.refreshApp(in: scene)
            }
        }
        .onAppear(perform: migratePrivateCatalogSettings)
        .onChange(of: savedData, initial: true) { _, data in
            saved = (try? JSONDecoder().decode([LibraryItem].self, from: data)) ?? []
        }
        .onChange(of: historyData, initial: true) { _, data in
            history = (try? JSONDecoder().decode([WatchRecord].self, from: data)) ?? []
        }
        .onChange(of: storedSearchFilters, initial: true) { _, data in
            searchFilters = (try? JSONDecoder().decode(CatalogFilters.self, from: data)) ?? .init()
        }
        .onChange(of: storedCatalogFilters, initial: true) { _, data in
            browseSelections = (try? JSONDecoder().decode([CatalogCategory: CatalogFilters].self, from: data)) ?? [:]
        }
        .onChange(of: searchFilters) { _, value in
            if let data = try? JSONEncoder().encode(value) { storedSearchFilters = data }
        }
        .onChange(of: browseSelections) { _, value in
            if let data = try? JSONEncoder().encode(value) { storedCatalogFilters = data }
        }
        .onChange(of: unrated, initial: true) { _, value in
            if value == .only {
                searchFilters.ageRating = nil
            }
        }
        .task { await XrayCoreService.shared.autoStartIfNeeded() }
        .onReceive(XrayCoreService.shared.$activeHTTPPort) { port in
            guard xrayPort != port else { return }
            xrayPort = port
            guard port != nil else { return }
            homeReload = UUID()
            if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                searchReload = UUID()
            }
        }
        .onReceive(NetworkManager.shared.$settings) { newSettings in
            guard newSettings.cachedDoHProvider != nil else { return }
            if !homeMessages.isEmpty || (homeItems.isEmpty && !homeLoading) {
                homeReload = UUID()
            }
            if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && searchResults.isEmpty && !searchLoading {
                searchReload = UUID()
            }
        }
        .task(id: homeRefreshID) { await loadHomeCatalog() }
        .task(id: searchKey) { await loadSearchCatalog() }
        .task(id: BrowseKey(reload: homeReload, filter: browseRequest)) { await loadFilteredHome() }
        .task(id: homeRefreshID) { await loadTaxonomies() }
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
            TorrentPicker(url: request.url, preferredIndex: request.index, session: Self.session,
                          peerWaitSeconds: torrentPeerWait, initialTrace: request.trace) { localURL, trace, subtitleFile, stop in
                queuedTorrentPlayback = PlayerLaunchItem(
                    url: localURL,
                    title: request.context?.item.title ?? "Торрент",
                    subtitle: request.context?.episodeLabel,
                    position: request.position,
                    context: request.context,
                    subtitles: request.subtitles,
                    stop: stop,
                    startupTrace: trace,
                    subtitleFile: request.subtitleFile,
                    subtitleReleaseName: request.subtitleReleaseName,
                    torrentSubtitleFile: subtitleFile
                )
            }
        }
        #endif
        .fullScreenCover(isPresented: Binding(get: { playback != nil }, set: { shown in
            if !shown {
                streamLaunchTask?.cancel()
                streamLaunchTask = nil
                playback = nil
            }
        }), onDismiss: {
            let action = afterPlayback
            afterPlayback = nil
            action?()
        }) {
            ContinuousPlayerPresentation(item: $playback, session: Self.session, switchEpisode: { action in
                afterPlayback = action
            }, reportProgress: { context, seconds, duration, variant in
                recordProgress(context, seconds: seconds, duration: duration, variant: variant)
            })
        }
        .alert("Не удалось выполнить действие", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK") { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    // MARK: - Settings

    private enum SettingsRoute: Hashable {
        case preferences, playback, sources, catalogs, storage, appearance, network, privacy, diagnostics, about
    }

    private var settingsRoot: some View {
        UXSettingsPage("Настройки", subtitle: "Персонализируйте просмотр") {
            UXSettingsSection("Просмотр") {
                settingsRoute(.preferences, "Предпочтения просмотра", "Качество, порядок источников", "square.3.layers.3d", UXColor.accent)
                UXRule()
                settingsRoute(.playback, "Воспроизведение", "Автоплей, жесты, прямые ссылки", "play.fill", .blue)
                UXRule()
                settingsRoute(.sources, "Источники", "Онлайн, торренты и медиасерверы", "film", .orange)
                UXRule()
                settingsRoute(.catalogs, "Каталоги", "Метаданные и подборки", "square.3.layers.3d", UXColor.muted)
            }
            UXSettingsSection("Приложение") {
                settingsRoute(.storage, "Загрузки и хранилище", "Загрузки, лимиты, очистка кеша", "internaldrive", .teal)
                UXRule()
                settingsRoute(.appearance, "Оформление", "Тема и акцент", "sun.max", .orange)
                UXRule()
                settingsRoute(.network, "Сеть", "DNS и диагностика", "globe", .teal)
                UXRule()
                settingsRoute(.privacy, "Конфиденциальность", "История поиска и просмотра", "bookmark", UXColor.muted)
            }
            UXSettingsSection("Поддержка") {
                settingsRoute(.diagnostics, "Диагностика", "Расширенные сведения", "terminal", UXColor.muted)
                UXRule()
                settingsRoute(.about, "О приложении", versionLabel, "info.circle", UXColor.muted)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    private func settingsRoute(_ route: SettingsRoute, _ title: String, _ subtitle: String,
                               _ icon: String, _ color: Color) -> some View {
        NavigationLink(value: route) {
            UXRowLabel(title: title, subtitle: subtitle, icon: icon, iconColor: color, chevron: true)
        }.buttonStyle(.plain)
    }

    // Keep unopened settings out of the root view's layout and generic view tree.
    private func settingsDestination(_ route: SettingsRoute) -> AnyView {
        switch route {
        case .preferences: return AnyView(QualitySettingsView())
        case .playback: return AnyView(playbackSettingsView)
        case .sources: return AnyView(sourcesSettingsView)
        case .catalogs: return AnyView(catalogsSettingsView)
        case .storage:
            return AnyView(StorageSettingsView(onOpenDownloads: {
                if !libraryPath.contains(.downloads) { libraryPath.append(.downloads) }
                selectedTab = 2
            }))
        case .appearance: return AnyView(appearanceSettingsView)
        case .network: return AnyView(XrayNetworkSettingsView(session: Self.session))
        case .privacy: return AnyView(privacySettingsView)
        case .diagnostics: return AnyView(debugSettingsView)
        case .about:
            return AnyView(UXSettingsPage("О приложении", subtitle: versionLabel) {
                UXSettingsSection("iLampa") {
                    UXRowLabel(title: "Нативный плеер", subtitle: "KSPlayer · AVPlayer / FFmpeg", icon: "play.rectangle")
                }
            }.uxSubnavigation("О приложении", back: "Настройки"))
        }
    }

    private var versionLabel: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? ""
        let build = info["CFBundleVersion"] as? String ?? ""
        return "iLampa \(version) · \(build)"
    }

    private func settingsLink<Destination: View>(_ title: String, _ subtitle: String? = nil, _ icon: String,
                                                  _ color: Color = UXColor.accent,
                                                  @ViewBuilder _ destination: () -> Destination) -> some View {
        NavigationLink(destination: destination()) {
            UXRowLabel(title: title, subtitle: subtitle, icon: icon, iconColor: color, chevron: true)
        }.buttonStyle(.plain)
    }

    private var appearanceSettingsView: some View {
        UXSettingsPage("Оформление") {
            UXSettingsSection("Тема") {
                ForEach(LiteAppearance.allCases, id: \.self) { theme in
                    if theme != LiteAppearance.allCases.first { UXRule() }
                    Button { appearance = theme } label: {
                        HStack {
                            UXRowLabel(title: theme.title)
                            if theme == appearance {
                                Image(systemName: "checkmark").foregroundStyle(UXColor.accent).padding(.trailing, 13)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(appearance == theme ? .isSelected : [])
                }
            }
            UXSettingsSection("Ориентация") {
                Toggle(isOn: $rotationLocked) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Блокировка поворота").font(.subheadline.weight(.semibold))
                        Text("Каталог и другие экраны остаются вертикальными").font(.footnote).foregroundStyle(UXColor.muted)
                    }
                }
                .accessibilityIdentifier("ux-rotation-lock")
                .uxSettingInsets()
            }
            Text("Плеер разворачивается вручную независимо от этой настройки.")
                .font(.footnote).foregroundStyle(UXColor.muted)
            UXSettingsSection("Акцентный цвет") {
                HStack(spacing: 0) {
                    ForEach(UXAccent.allCases) { color in
                        Button {
                            accent = color
                        } label: {
                            Circle().fill(color.fill).frame(width: 38, height: 38)
                                .overlay {
                                    if color == accent { Image(systemName: "checkmark").foregroundStyle(.white) }
                                }
                                .frame(minWidth: 44, minHeight: 44)
                                .frame(maxWidth: .infinity)
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                            .accessibilityLabel(color.title)
                            .accessibilityAddTraits(color == accent ? .isSelected : [])
                    }
                }.padding(10)
            }
        }
        .uxSubnavigation("Оформление", back: "Настройки")
    }

    private var privacySettingsView: some View {
        UXSettingsPage("Конфиденциальность") {
            UXSettingsSection("История") {
                Toggle("Сохранять поисковые запросы", isOn: $savesSearchHistory).uxSettingInsets()
                UXRule()
                Button {
                    UXSearchHistory.clearQueries()
                } label: { UXRowLabel(title: "Очистить запросы") }.buttonStyle(.plain)
                UXRule()
                Button {
                    showingHistoryReset = true
                } label: { UXRowLabel(title: "Очистить историю просмотров") }.buttonStyle(.plain)
            }
        }
        .uxSubnavigation("Конфиденциальность", back: "Настройки")
        .confirmationDialog("Очистить историю просмотров?", isPresented: $showingHistoryReset, titleVisibility: .visible) {
            Button("Очистить", role: .destructive) { historyData = Data() }
        }
    }

    private var sourcesSettingsView: some View {
        UXSettingsPage("Источники") {
            UXSettingsSection("Онлайн-источники") {
                sourceSettingsLink("HDRezka", isOn: $hdRezkaEnabled, color: .red) { hdRezkaSettings }
                UXRule()
                sourceSettingsLink("CDN VideoHub", isOn: $cdnVideoHubEnabled, color: UXColor.accent) { videoHubSettings }
                UXRule()
                sourceSettingsLink("AniLibria", isOn: $aniLibriaEnabled, color: .pink) { EmptyView() }
                UXRule()
                sourceSettingsLink("AnimeLib", isOn: $animeLibEnabled, color: .purple) { EmptyView() }
                UXRule()
                sourceSettingsLink("Kodik", isOn: $anixartKodikEnabled, color: .green) { kodikSettings }
                UXRule()
                sourceSettingsLink("Collaps", isOn: $collapsEnabled, color: .blue) { EmptyView() }
                UXRule()
                sourceSettingsLink("VeoVeo", isOn: $veoVeoEnabled, color: .indigo) { EmptyView() }
                UXRule()
                sourceSettingsLink("HDVB", isOn: $hdvbEnabled, color: .cyan) { EmptyView() }
                UXRule()
                sourceSettingsLink("Vibix", isOn: $vibixEnabled, color: .mint) { EmptyView() }
                UXRule()
                sourceSettingsLink("ZetflixDB", isOn: $zetflixDBEnabled, color: .yellow) { EmptyView() }
                UXRule()
                sourceSettingsLink("VidSrc (ENG)", isOn: $vidSrcEnabled, color: .teal) { EmptyView() }
                UXRule()
                sourceSettingsLink("VidLink (ENG)", isOn: $vidLinkEnabled, color: .teal) { EmptyView() }
                UXRule()
                sourceSettingsLink("Videasy (ENG)", isOn: $videasyEnabled, color: .teal) { EmptyView() }
                UXRule()
                sourceSettingsLink("Filmix", isOn: $filmixEnabled, color: .orange) { filmixSettings }
            }
            UXSettingsSection("Торренты и субтитры") {
                #if NATIVE_TORRENT
                Menu {
                    ForEach(TorrentPeerWait.presets, id: \.self) { seconds in
                        Button("\(seconds) с") { torrentPeerWait = seconds }
                    }
                    Button("Другое значение…") {
                        customPeerWait = String(torrentPeerWait)
                        editingPeerWait = true
                    }
                } label: {
                    UXRowLabel(title: "Время ожидания пиров", subtitle: "\(torrentPeerWait) с", icon: "timer", chevron: true)
                }.accessibilityIdentifier("torrentPeerWait")
                UXRule()
                #endif
                settingsLink("Torrentio", "Stremio-дополнение", "arrow.down.to.line", .teal) {
                    presetSettings("Torrentio", presetIndex: 0)
                }
                UXRule()
                settingsLink("JacRed", "Альтернативный поиск", "arrow.down.to.line", .teal) {
                    UXSettingsPage("JacRed") {
                        UXSettingsSection("Основное") {
                            Toggle("Поиск раздач JacRed", isOn: $jacRedEnabled).uxSettingInsets().tint(UXColor.fill)
                        }
                    }.uxSubnavigation("JacRed", back: "Источники")
                }
                UXRule()
                settingsLink("OpenSubtitles", "Внешние субтитры", "captions.bubble", UXColor.muted) {
                    presetSettings("OpenSubtitles", presetIndex: 2)
                }
                UXRule()
                settingsLink("Дополнения Stremio", "Подключённые и добавление по ссылке", "puzzlepiece.extension", UXColor.accent) {
                    addonSettingsView
                }
            }
            UXSettingsSection("Личные медиатеки") {
                ForEach(PersonalProvider.allCases) { provider in
                    if provider != PersonalProvider.allCases.first { UXRule() }
                    let host = personalConnections.first { $0.provider == provider }?.base.host
                    settingsLink(provider.rawValue, host ?? "Настроить подключение", "server.rack", .teal) {
                        personalSettings(for: provider)
                    }
                }
            }
        }.uxSubnavigation("Источники", back: "Настройки")
        #if NATIVE_TORRENT
        .alert("Время ожидания пиров", isPresented: $editingPeerWait) {
            TextField("Секунды", text: $customPeerWait).keyboardType(.numberPad)
            Button("Отмена", role: .cancel) {}
            Button("Сохранить") {
                if let value = Int(customPeerWait), TorrentPeerWait.customRange.contains(value) { torrentPeerWait = value }
            }.disabled(Int(customPeerWait).map(TorrentPeerWait.customRange.contains) != true)
        } message: {
            Text("Введите от 1 до 600 секунд.")
        }
        #endif
    }

    private func uxTabLabel(_ text: String, _ symbol: String) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: symbol).environment(\.symbolVariants, .none)
        }
    }

    private func presetSettings(_ title: String, presetIndex: Int) -> some View {
        let preset = Self.builtInStremioPresets[presetIndex]
        let state = Binding(
            get: { addons.contains(preset.url) },
            set: { enabled in
                if enabled {
                    guard !addons.contains(preset.url) else { return }
                    guard addons.count < 8 else { error = "Можно подключить до 8 источников."; return }
                    updateAddons(addons + [preset.url])
                } else {
                    updateAddons(addons.filter { $0 != preset.url })
                }
            }
        )
        return UXSettingsPage(title) {
            UXSettingsSection("Встроенная конфигурация") {
                Toggle(preset.title, isOn: state).uxSettingInsets().tint(UXColor.fill)
            }
            UXSettingsSection("Управление") {
                settingsLink("Дополнения Stremio", "Управление адресами и ручной импорт", "puzzlepiece.extension") { addonSettingsView }
            }
        }.uxSubnavigation(title, back: "Источники")
    }

    private func sourceSettingsLink<Content: View>(_ source: String, isOn: Binding<Bool>, color: Color,
                                                   @ViewBuilder content: () -> Content) -> some View {
        let details = content()
        return settingsLink(source, isOn.wrappedValue ? "Включён" : "Отключён", "play.fill", color) {
            UXSettingsPage(source) {
                UXSettingsSection("Основное") {
                    Toggle("Источник включён", isOn: isOn).uxSettingInsets()
                    UXRule()
                    SourceQualityControls(source: source)
                }
                details
            }.uxSubnavigation(source, back: "Источники")
        }
    }

    private var addonSettingsView: some View {
        UXSettingsPage("Дополнения Stremio") {
            if !addons.isEmpty {
                UXSettingsSection("Подключённые") {
                    ForEach(addons, id: \.self) { addr in
                        if addr != addons.first { UXRule() }
                        HStack {
                            UXRowLabel(title: httpsURL(addr)?.host ?? "Источник")
                            Button(role: .destructive) {
                                updateAddons(addons.filter { $0 != addr })
                            } label: {
                                Image(systemName: "minus.circle").frame(width: 44, height: 44)
                            }.buttonStyle(.plain).foregroundStyle(.red)
                                .accessibilityLabel("Удалить дополнение")
                        }
                    }
                }
            }
            UXSettingsSection("Добавить дополнение") {
                ForEach(Self.builtInStremioPresets, id: \.url) { preset in
                    if !addons.contains(preset.url) {
                        Button {
                            guard addons.count < 8 else { error = "Можно подключить до 8 источников."; return }
                            updateAddons(addons + [preset.url])
                        } label: {
                            UXRowLabel(title: preset.title, icon: "plus")
                        }
                        .buttonStyle(.plain)
                        UXRule()
                    }
                }
                address("Ссылка на manifest.json", text: $addonInput).uxSettingInsets()
                UXRule()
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
                .uxSettingInsets()
                .disabled(addonInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.uxSubnavigation("Дополнения Stremio", back: "Источники")
    }

    private var hdRezkaSettings: some View {
        UXSettingsSection("Аккаунт") {
                address("Зеркало (по умолчанию https://hdrzk.org)", text: $hdRezkaMirror).uxSettingInsets()
                UXRule()
                if hdRezkaCookies.isEmpty || hdRezkaCookieOrigin != selectedHDRezkaOrigin {
                    if !hdRezkaCookies.isEmpty {
                        Text("Сохранённая сессия относится к другому зеркалу. Для этого адреса войдите заново.")
                            .font(.caption).foregroundStyle(.secondary)
                            .uxSettingInsets()
                    }
                    TextField("Логин или email", text: $hdRezkaUsername)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .uxSettingInsets()
                    UXRule()
                    SecretKeyField(placeholder: "Пароль", text: $hdRezkaPassword)
                        .uxSettingInsets()
                    Button(hdRezkaLoggingIn ? "Вход…" : "Войти в аккаунт HDRezka") {
                        Task { await loginHDRezka() }
                    }
                    .disabled(hdRezkaLoggingIn || hdRezkaUsername.isEmpty || hdRezkaPassword.isEmpty)
                    .uxSettingInsets()
                    UXRule()
                    SecretKeyField(placeholder: "Cookie-сессия (dle_user_id=...; dle_password=...)", text: $hdRezkaCookieInput)
                        .uxSettingInsets()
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
                    .uxSettingInsets()
                } else {
                    SavedSecretPreview(label: "Сессия HDRezka", value: hdRezkaCookies).uxSettingInsets()
                    Button("Выйти из HDRezka", role: .destructive) {
                        _ = saveHDRezkaSession("", origin: nil)
                    }
                    .uxSettingInsets()
                }
        }
    }

    private var kodikSettings: some View {
        credentialSettings("Kodik API (необязательно)", label: "API-токен Kodik", saved: kodikToken, input: $kodikInput,
                           save: { value in saveKodik(value); return kodikToken == value })
    }

    private var videoHubSettings: some View {
        credentialSettings("CDN VideoHub Partner API", label: "Партнёрский токен", saved: videoHubBearer, input: $videoHubInput) {
            guard storeCredential($0, account: "videohub-partner-v1") else { return false }
            videoHubBearer = $0
            homeReload = UUID()
            return true
        }
    }

    private var filmixSettings: some View {
        credentialSettings("Filmix PRO (необязательно)", label: "Filmix PRO-токен", saved: filmixToken, input: $filmixInput) {
            guard storeCredential($0, account: "filmix-token-v1") else { return false }
            filmixToken = $0
            return true
        }
    }

    private func credentialSettings(_ title: String, label: String, saved: String,
                                    input: Binding<String>, save: @escaping (String) -> Bool) -> some View {
        UXSettingsSection(title) {
            if !saved.isEmpty {
                SavedSecretPreview(label: label, value: saved).uxSettingInsets()
                UXRule()
                Button("Отключить токен", role: .destructive) { _ = save("") }.uxSettingInsets()
            } else {
                SecretKeyField(placeholder: label, text: input).uxSettingInsets()
                UXRule()
                Button("Сохранить токен") {
                    guard let value = validToken(input.wrappedValue) else { error = "Проверьте токен."; return }
                    if save(value) { input.wrappedValue = "" }
                }
                .disabled(input.wrappedValue.isEmpty)
                .uxSettingInsets()
            }
        }
    }

    private var playbackSettingsView: some View {
        UXSettingsPage("Воспроизведение") {
            UXSettingsSection("Плеер") {
                Toggle("Автоматически скрывать кнопки плеера", isOn: $autoHidePlayerControls).uxSettingInsets()
                UXRule()
                Picker("Действие боковых кнопок", selection: $sideButtonAction) {
                    ForEach(PlayerSideButtonAction.allCases, id: \.self) { action in Text(action.title).tag(action) }
                }
                .uxSettingInsets()
                .accessibilityIdentifier("ux-player-side-button-action")
                UXRule()
                UXRowLabel(title: "Перемотка двойным тапом", subtitle: "На 10 секунд назад или вперёд")
                UXRule()
                UXRowLabel(title: "Ориентация видео", subtitle: "По наклону при ручном развороте")
                UXRule()
                UXRowLabel(title: "Движок", subtitle: "Авто · AVPlayer / FFmpeg")
            }
            UXSettingsSection("Автоматизация") {
                MediaSkipAccuracyPicker(accuracy: $mediaSkipAccuracy).uxSettingInsets()
                UXRule()
                PlaybackAutomationPicker(title: "Опенинги и заставки", mode: $mediaSkipMode,
                                         delay: $openingSkipDelay, delays: MediaSkipMode.delays).uxSettingInsets()
                UXRule()
                PlaybackAutomationPicker(title: "Эндинги", mode: Binding(
                    get: { MediaSkipMode(rawValue: endingSkipMode) ?? mediaSkipMode },
                    set: { endingSkipMode = $0.rawValue }
                ), delay: $endingSkipDelay, delays: MediaSkipMode.delays).uxSettingInsets()
                UXRule()
                PlaybackAutomationPicker(title: "Повтор предыдущих событий", mode: $recapSkipMode,
                                         delay: $recapSkipDelay, delays: MediaSkipMode.delays).uxSettingInsets()
                UXRule()
                PlaybackAutomationPicker(title: "Титры", mode: $creditsSkipMode,
                                         delay: $creditsSkipDelay, delays: MediaSkipMode.delays).uxSettingInsets()
                UXRule()
                PlaybackAutomationPicker(title: "Следующая серия", mode: Binding(
                    get: { NextEpisodeSettings.mode(episodeMode, fallback: autoplay) },
                    set: { episodeMode = $0.rawValue }
                ), delay: $episodeDelay, delays: NextEpisodeSettings.delays).uxSettingInsets()
            }
            UXSettingsSection("Субтитры") {
                Picker("Предпочтительный язык внешних субтитров", selection: $subtitleLanguage) {
                    ForEach(ExternalSubtitleLanguage.allCases, id: \.self) { language in
                        Text(language.title).tag(language)
                    }
                }.uxSettingInsets()
                UXRule()
                Toggle("Искать внешние субтитры, если нет дорожек", isOn: $autoSearchExternalSubtitles)
                    .uxSettingInsets()
            }
            UXSettingsSection("Прямое воспроизведение") {
                address("HTTPS-видео или magnet", text: $streamInput).uxSettingInsets()
                UXRule()
                Button("Открыть") {
                    #if DEBUG && targetEnvironment(simulator)
                    if streamInput == "https://transport-fixture.invalid/video.mp4",
                       let encoded = ProcessInfo.processInfo.environment["NATIVELITE_UX_TRANSPORT_FIXTURE"],
                       let bytes = Data(base64Encoded: encoded) {
                        let clip = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
                        do {
                            try bytes.write(to: clip, options: .atomic)
                            playback = PlayerLaunchItem(url: clip, title: "Видео", subtitle: nil, position: 0,
                                                        context: nil, stop: { try? FileManager.default.removeItem(at: clip) })
                        } catch {
                            self.error = error.localizedDescription
                        }
                        return
                    }
                    #endif
                    play(MediaLink(title: "Видео", url: streamInput), nil, [])
                }.uxSettingInsets()
                .disabled(streamInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                #if NATIVE_TORRENT
                UXRule()
                Button("Открыть .torrent из «Файлов»") { importingTorrent = true }.uxSettingInsets()
                #endif
            }
        }
        .uxSubnavigation("Воспроизведение", back: "Настройки")
    }

    private var catalogsSettingsView: some View {
        UXSettingsPage("Каталоги") {
            UXSettingsSection("Поиск и контент") {
                Toggle("Показывать контент для взрослых", isOn: $showAdult).uxSettingInsets()
                UXRule()
                Picker("Без возрастной маркировки", selection: $unrated) {
                    ForEach(CatalogAgePolicy.Unknown.allCases, id: \.self) { option in
                        Text(option.title).tag(option)
                    }
                }.uxSettingInsets()
            }
            UXSettingsSection("Основные каталоги") {
                Toggle("TMDB", isOn: $tmdbEnabled).uxSettingInsets()
                UXRule()
                Toggle("Shikimori", isOn: $shikimoriEnabled).uxSettingInsets()
                UXRule()
                Toggle("AniLibria", isOn: $aniLibriaEnabled).uxSettingInsets()
                UXRule()
                Toggle("Cinemeta", isOn: $cinemetaEnabled).uxSettingInsets()
                UXRule()
                Toggle("Архивные фильмы (Prelinger)", isOn: $prelingerEnabled).uxSettingInsets()
                UXRule()
                Toggle("Blender Open Movies", isOn: $openCinemaEnabled).uxSettingInsets()
            }
            credentialSettings("TMDB", label: "API Key или Read Access Token", saved: tmdbToken, input: $tmdbInput) {
                guard storeCredential($0, account: "tmdb-read-v1") else { return false }
                tmdbToken = $0
                homeReload = UUID()
                searchReload = UUID()
                return true
            }
            UXSettingsSection("Дополнительные каталоги") {
                ForEach(customFeeds) { feed in
                    Button { catalogEditor = CatalogEditorRoute(feed: feed) } label: {
                        UXRowLabel(title: feed.name, subtitle: feed.url?.host, icon: "rectangle.stack", chevron: true)
                    }.buttonStyle(.plain)
                    UXRule()
                }
                Button { catalogEditor = CatalogEditorRoute(feed: nil) } label: {
                    UXRowLabel(title: "Добавить JSON-каталог", subtitle: "URL совместимого каталога", icon: "plus", chevron: true)
                }.buttonStyle(.plain)
            }
        }
        .uxSubnavigation("Каталоги", back: "Настройки")
        .sheet(item: $catalogEditor) { route in
            UXCatalogEditor(existing: route.feed, session: Self.session, save: { entry in
                var updated = customFeeds
                if updated.contains(where: { $0.address == entry.address && $0.address != route.feed?.address }) {
                    return "Каталог с таким адресом уже подключён."
                }
                if let index = updated.firstIndex(where: { $0.address == route.feed?.address }) {
                    updated[index] = entry
                } else {
                    guard updated.count < 8 else { return "Можно подключить до 8 каталогов." }
                    updated.append(entry)
                }
                return saveCustomFeeds(updated) ? nil : "Не удалось сохранить каталог в связке ключей."
            }, delete: route.feed.map { existing in
                { saveCustomFeeds(customFeeds.filter { $0.address != existing.address }) }
            })
        }
    }

    private struct CatalogEditorRoute: Identifiable {
        let id = UUID()
        let feed: CustomCatalogConfiguration?
    }

    private func personalSettings(for provider: PersonalProvider) -> some View {
        UXSettingsPage(provider.rawValue) {
            if let connection = personalConnections.first(where: { $0.provider == provider }) {
                UXSettingsSection("Подключение") {
                    UXRowLabel(title: connection.base.host ?? provider.rawValue, subtitle: "Настроено", icon: "server.rack")
                    UXRule()
                    Button("Отключить", role: .destructive) { removePersonal(connection) }.uxSettingInsets()
                }
            }
            UXSettingsSection("Подключить сервер") {
                address("HTTPS-адрес сервера", text: $personalAddress).uxSettingInsets()
                UXRule()
                SecretKeyField(placeholder: provider == .plex ? "X-Plex-Token" : "API-токен", text: $personalToken)
                    .uxSettingInsets()
                if provider != .plex {
                    UXRule()
                    TextField("ID пользователя (если нужен серверу)", text: $personalUser)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .uxSettingInsets()
                }
                UXRule()
                Button(personalConnections.contains { $0.provider == provider } ? "Заменить" : "Подключить") {
                    savePersonal(provider)
                }
                .disabled(personalAddress.isEmpty || personalToken.isEmpty).uxSettingInsets()
            }
        }
        .uxSubnavigation(provider.rawValue, back: "Источники")
        .onAppear {
            personalAddress = ""
            personalToken = ""
            personalUser = ""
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
        ("OpenSubtitles v3+ (RU/EN)", StremioEndpoint.openSubtitlesURL),
        ("AniLibria Stremio", "https://anilibria-stremio.online/manifest.json")
    ]

    private func savePersonal(_ provider: PersonalProvider) {
        do {
            var connection = try PersonalConnection(provider: provider, address: personalAddress,
                                                    token: personalToken, userID: personalUser)
            if let existing = personalConnections.first(where: {
                $0.provider == connection.provider && $0.base == connection.base && $0.userID == connection.userID
            }) {
                connection = try PersonalConnection(id: existing.id, provider: provider, address: personalAddress,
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

    private func detail(_ item: LibraryItem, episode: String? = nil, backTitle: String = "Каталог") -> some View {
        let pool = homeItems + searchResults
        let current = CatalogIdentity.enriched(item, from: pool)
        let metadataFallbacks = cinemetaEnabled && !addonEndpoints.contains(CinemetaCatalog.endpoint)
            ? [CinemetaCatalog.endpoint] : []
        let records = history.filter { CatalogIdentity.matches($0.item, current) }
        let lastVariant = (episode == nil ? records.first : matchingHistory(for: current, episodeID: episode))?.variant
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
            resolveCatalogLinks: catalogResolver(for: current),
            backTitle: backTitle,
            watchRecords: records,
            isPlaybackPresented: playback != nil
        )
    }

    private func catalogResolver(for item: LibraryItem) -> (() async throws -> [MediaLink])? {
        guard item.id.hasPrefix("feed:"),
              let entry = customFeeds.first(where: { $0.url.map { item.id.hasPrefix(MediaFeed.namespace(for: $0)) } == true }),
              let url = entry.url
        else { return nil }
        let id = item.id
        return {
            let entries = try await MediaFeed(session: Self.session).load(from: url, bearer: entry.token)
            return entries.first(where: { $0.id == id })?.sources ?? []
        }
    }

    @MainActor
    private func loadHomeCatalog() async {
        let wanted = homeRefreshID
        homeLoading = true
        homeMessages = []
        let cacheConfiguration = [wanted.tmdb || !tmdbToken.isEmpty, wanted.shikimori, wanted.anilibria,
                                  wanted.cinemeta, wanted.prelinger, wanted.openCinema].map { $0 ? "1" : "0" }.joined()
        if homeItems.isEmpty {
            let cached = await CatalogHomeCache.shared.load(configuration: cacheConfiguration)
            guard !Task.isCancelled, wanted == homeRefreshID else { return }
            homeItems = cached
        }
        let showProgress = homeItems.isEmpty
        let result = await fetchBatches(wanted: wanted, search: "") { items in
            guard showProgress, !Task.isCancelled, wanted == homeRefreshID, homeItems != items else { return }
            homeItems = items
        }
        guard !Task.isCancelled, wanted == homeRefreshID else { return }
        if !result.items.isEmpty || result.messages.isEmpty { homeItems = result.items }
        homeMessages = result.messages
        homeLoading = false
        await CatalogHomeCache.shared.save(result.publicHome, configuration: cacheConfiguration)
    }

    @MainActor
    private func loadSearchCatalog() async {
        let key = searchKey
        let wanted = key.refresh
        let q = wanted.query
        searchFailure = nil
        guard key.browse || !CatalogTitleSearch.tokens(q).isEmpty else {
            searchResults = []
            searchResultsQuery = q.isEmpty ? nil : q
            searchLoading = false
            return
        }
        searchLoading = true
        searchResultsQuery = nil
        if !q.isEmpty {
            do { try await Task.sleep(for: .milliseconds(250)) }
            catch { return }
        }
        guard !Task.isCancelled, key == searchKey else { return }
        if let cached = recentSearches.first(where: { $0.request == key && $0.expires > .now }) {
            searchResults = cached.items
            searchResultsQuery = q
            searchLoading = false
            return
        }
        let outcome: (items: [LibraryItem], messages: [String])
        if let filter = key.filter {
            outcome = await fetchFiltered(filter, query: q)
        } else {
            let result = await fetchBatches(wanted: wanted, search: q) { items in
                guard !Task.isCancelled, key == searchKey else { return }
                if searchResultsQuery != q || searchResults != items {
                    searchResults = items
                    searchResultsQuery = q
                }
            }
            outcome = (result.items, result.messages)
        }
        guard !Task.isCancelled, key == searchKey else { return }
        searchResults = outcome.items
        searchResultsQuery = q
        searchLoading = false
        if outcome.items.isEmpty, key.filter != nil { searchFailure = outcome.messages.first }
        if outcome.messages.isEmpty || !outcome.items.isEmpty {
            recentSearches.removeAll { $0.request == key || $0.expires <= .now }
            recentSearches.insert(.init(request: key, items: outcome.items, expires: .now.addingTimeInterval(120)), at: 0)
            if recentSearches.count > 8 { recentSearches.removeLast() }
        }
    }

    @MainActor
    private func loadTaxonomies() async {
        let scopes = metadataScopes
        let tmdb = TMDBCatalog(session: Self.session, token: tmdbToken)
        let shiki = ShikimoriCatalog(session: Self.session)
        let cache = CatalogTaxonomyCache.shared
        for scope in scopes {
            let cached = await cache.cached(scope)
            guard !Task.isCancelled, scopes == metadataScopes else { return }
            taxonomies[scope] = cached
        }
        await withTaskGroup(of: (CatalogScope, CatalogTaxonomy?).self) { group in
            for scope in scopes {
                group.addTask {
                    let value = try? await cache.refresh(scope) {
                        if scope == .anime { return try await shiki.fetchTaxonomy() }
                        return try await tmdb.fetchTaxonomy(scope)
                    }
                    return (scope, value)
                }
            }
            for await (scope, value) in group {
                guard !Task.isCancelled, scopes == metadataScopes else { return }
                if let value { taxonomies[scope] = value }
            }
        }
    }

    @MainActor
    private func loadFilteredHome() async {
        guard let filter = browseRequest else { filteredHome = .init(); return }
        let reload = homeReload
        filteredHome = .init()
        let result = await fetchFiltered(filter, query: "")
        guard !Task.isCancelled, filter == browseRequest, reload == homeReload else { return }
        filteredHome = .init(request: filter, items: result.items, messages: result.messages)
    }

    private func fetchFiltered(_ filter: FilterRequest, query: String) async -> (items: [LibraryItem], messages: [String]) {
        let tmdb = TMDBCatalog(session: Self.session, token: tmdbToken)
        let shiki = ShikimoriCatalog(session: Self.session)
        return await withTaskGroup(of: CatalogBatch.self) { group in
            for (index, scope) in filter.scopes.enumerated() {
                group.addTask { await Self.catalogBatch(name: scope.title, rank: index) {
                    let facets = filter.facets.filter { $0.scope == scope }
                    let rating = filter.rating?.scope == scope ? filter.rating : nil
                    let fetch: (String) async throws -> [LibraryItem] = { term in
                        if scope == .anime {
                            return try await shiki.filtered(query: term, facets: facets, rating: rating, policy: filter.policy)
                        }
                        return try await tmdb.filtered(query: term, scope: scope, facets: facets, rating: rating,
                                                       policy: filter.policy, expandNames: term == query)
                    }
                    let rows = try await CatalogTitleSearch.load(query: query, recovery: !query.isEmpty, fetch: fetch)
                    let ranked = query.isEmpty ? rows : CatalogTitleSearch.rank(rows, query: query)
                    let requiresRatings = rating != nil || filter.policy.unknown != .include
                    let classified = scope != .anime && requiresRatings
                        ? await tmdb.applyingRegionalRatings(Array(ranked.prefix(24)), scope: scope) : ranked
                    try Task.checkCancellation()
                    if requiresRatings, scope != .anime, !classified.isEmpty,
                       classified.allSatisfy({ $0.catalogClassification?.regionalRatingChecked != true }) {
                        throw MediaLocationError.invalidCatalog
                    }
                    return classified.filter { item in
                        filter.policy.matches(item) && facets.isSubset(of: item.catalogClassification?.facets ?? [])
                            && (rating.map { item.catalogClassification?.ageRatings.contains($0) == true } ?? true)
                    }
                } }
            }
            var batches: [CatalogBatch] = []
            for await batch in group { batches.append(batch) }
            batches.sort { $0.rank < $1.rank }
            let items = await Self.catalogCards(base: [], batches: batches, search: query)
            return (items, batches.compactMap(\.failure))
        }
    }

    private func fetchBatches(wanted: RefreshID, search: String,
                              onProgress: ([LibraryItem]) -> Void) async -> (items: [LibraryItem], messages: [String], publicHome: [LibraryItem]) {
        let tmdb = tmdbToken
        let kodik = kodikToken
        let videoHub = videoHubBearer
        let connections = personalConnections
        let feeds = customFeeds
        var base = wanted.openCinema ? OpenCinemaSource.catalog(query: search) : []
        if !search.isEmpty { base += homeItems.prefix(120) }
        let catalogSession = Self.session

        return await withTaskGroup(of: CatalogBatch.self) { group in
            if wanted.tmdb || !tmdb.isEmpty {
                group.addTask { await Self.catalogBatch(name: "TMDB", rank: 0) {
                    let catalog = TMDBCatalog(session: catalogSession, token: tmdb)
                    if search.isEmpty {
                        let shelves = try await catalog.homeShelves()
                        return CatalogIdentityShelf.interleaved(shelves)
                    }
                    return try await CatalogTitleSearch.load(query: search, recovery: true) { term in
                        try await catalog.load(query: term, includeAdult: wanted.agePolicy.showAdult, expandNames: term == search)
                    }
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
                    return try await source.load(query: search, includeAdult: wanted.agePolicy.showAdult)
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
            for (index, entry) in feeds.enumerated() {
                guard let url = entry.url else { continue }
                group.addTask { await Self.catalogBatch(name: entry.name, rank: 30 + index) {
                    let rows = try await MediaFeed(session: catalogSession).load(from: url, bearer: entry.token)
                    return rows
                } }
            }

            var batches: [CatalogBatch] = []
            var resolvingAliases = false
            var visible = await Self.catalogCards(base: base, batches: batches, search: search)
            if !visible.isEmpty { onProgress(visible) }
            for await batch in group {
                if Task.isCancelled { group.cancelAll(); return ([], [], []) }
                if batch.isAliasUpdate, let index = batches.firstIndex(where: { $0.rank == batch.rank }) {
                    batches[index] = batch
                } else {
                    batches.append(batch)
                }
                guard !batch.items.isEmpty else { continue }
                if !search.isEmpty && !resolvingAliases,
                   let tmdb = batches.first(where: { $0.rank == 0 }), !tmdb.items.isEmpty,
                   let cinemeta = batches.first(where: { $0.rank == 2 }), !cinemeta.items.isEmpty {
                    resolvingAliases = true
                    group.addTask {
                        let resolved = await CinemetaCatalog.resolveSearchAliases(cinemeta.items, against: tmdb.items,
                                                                                session: catalogSession)
                        return CatalogBatch(rank: cinemeta.rank, items: resolved, failure: cinemeta.failure, isAliasUpdate: true)
                    }
                }
                batches.sort { $0.rank < $1.rank }
                let rows = await Self.catalogCards(base: base, batches: batches, search: search)
                if !Task.isCancelled && rows != visible {
                    visible = rows
                    onProgress(rows)
                }
            }
            let publicRows = search.isEmpty
                ? await Self.catalogCards(base: base, batches: batches.filter { [0, 1, 2, 3, 6].contains($0.rank) }, search: "")
                : []
            return (visible, batches.sorted { $0.rank < $1.rank }.compactMap(\.failure), publicRows)
        }
    }

    nonisolated private static func catalogCards(base: [LibraryItem], batches: [CatalogBatch], search: String) async -> [LibraryItem] {
        guard search.isEmpty else {
            let rows = CatalogIdentity.alignAnimeSearchReleases(base + batches.flatMap(\.items))
            return CatalogTitleSearch.rank(CatalogIdentity.merged(rows), query: search)
        }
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
        var isAliasUpdate = false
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

    private func playOfflineDownload(_ download: DownloadItem, transition: EpisodePlaybackTransition? = nil) {
        let request = transition?.request
        guard request?.isCancelled != true else { return }
        guard let fileURL = download.localPlaybackURL else {
            reportPlaybackLaunchFailure("Локальный файл загрузки не найден.", request: request)
            return
        }
        streamLaunchTask?.cancel()
        let previous = UXOfflineHistory.record(for: download, in: history)
        let expected = previous?.duration ?? DownloadManager.shared.expectedOfflineDuration(for: download)
        if fileURL.pathExtension.lowercased() == "m3u8" ||
            !OfflineMediaIntegrity.durationMatches(download.verifiedDuration ?? 0, expected: expected) {
            streamLaunchTask = Task {
                do {
                    try await DownloadManager.shared.verifyLegacyPlayback(download, at: fileURL, expected: expected)
                    guard !Task.isCancelled, request?.isCancelled != true else { return }
                    launchOfflineDownload(download, at: fileURL, transition: transition)
                } catch {
                    guard !Task.isCancelled, !(error is CancellationError) else { return }
                    reportPlaybackLaunchFailure("Локальное видео не прошло проверку длительности или чтения последних кадров. Файл сохранён.",
                                                request: request)
                }
                if !Task.isCancelled { streamLaunchTask = nil }
            }
            return
        }
        streamLaunchTask = nil
        launchOfflineDownload(download, at: fileURL, transition: transition)
    }

    private func launchOfflineDownload(_ download: DownloadItem, at fileURL: URL, transition: EpisodePlaybackTransition?) {
        let libItem = download.toLibraryItem()
        let epID = UXOfflineHistory.episodeID(for: download, in: history)

        let group = DownloadManager.shared.groupedByTitle().first { $0.mediaID == download.mediaID }
        let completed = (group?.items ?? []).filter { $0.episode != nil && $0.localPlaybackURL != nil }
        func matchesRendition(_ candidate: DownloadItem) -> Bool {
            candidate.sourceName == download.sourceName && candidate.voice == download.voice && candidate.quality == download.quality
        }
        let byEpisode = Dictionary(grouping: completed) { candidate in
            "\(candidate.displaySeason ?? 1):\(candidate.episode ?? 0)"
        }
        let completedPeers = byEpisode.values.compactMap { candidates in
            candidates.first { $0.id == download.id } ?? candidates.first(where: matchesRendition) ?? candidates.first
        }.sorted { ($0.displaySeason ?? 0, $0.episode ?? 0) < ($1.displaySeason ?? 0, $1.episode ?? 0) }
        func adjacent(_ step: Int) -> DownloadItem? {
            guard let index = completedPeers.firstIndex(where: { $0.id == download.id }),
                  completedPeers.indices.contains(index + step) else { return nil }
            return completedPeers[index + step]
        }
        let prevPeer = adjacent(-1)
        let nextPeer = adjacent(1)
        let choices = completedPeers.map { peer in
            PlayerEpisodeChoice(
                id: peer.id.uuidString,
                label: peer.episodeDisplayLabel ?? peer.title,
                isCurrent: peer.id == download.id,
                select: { playOfflineDownload(peer) },
                season: peer.displaySeason.map { "Сезон \($0)" },
                number: peer.episode.map(String.init),
                name: peer.episodeTitle,
                selectWithVariant: { playOfflineDownload(peer, transition: $0) }
            )
        }

        let context = WatchContext(
            item: libItem,
            episodeID: epID,
            episodeLabel: download.episodeDisplayLabel,
            episodeChoices: choices,
            variant: UXOfflineHistory.record(for: download, in: history)?.variant,
            declaredQuality: download.quality,
            previousEpisodeWithVariant: prevPeer.map { peer in { playOfflineDownload(peer, transition: $0) } },
            nextEpisodeWithVariant: nextPeer.map { peer in { playOfflineDownload(peer, transition: $0) } },
            startingSpeed: transition?.speed,
            startingSubtitles: transition?.subtitles,
            startingAudio: transition?.audio,
            fillsVideo: transition?.fillsVideo ?? false
        )
        let record = UXOfflineHistory.record(for: download, in: history)
        let position = record.flatMap { $0.canResume ? $0.seconds : nil } ?? 0
        transition?.request?.finish()
        playback = PlayerLaunchItem(
            url: fileURL,
            title: download.title,
            subtitle: download.episodeDisplayLabel ?? download.metadataSummary,
            position: position,
            context: context,
            subtitles: download.localPlaybackSubtitles,
            alternatives: [],
            currentVoice: download.voice,
            currentQuality: download.quality,
            currentSource: download.sourceName
        )
    }

    private func play(_ link: MediaLink, _ context: WatchContext?, _ alternatives: [MediaLink] = []) {
        let episodeRequest = context?.episodeRequest
        guard episodeRequest?.isCancelled != true else { return }
        guard link.opensExternally != true else {
            reportPlaybackLaunchFailure("Этот источник не предоставляет нативный поток.", request: episodeRequest)
            return
        }
        streamLaunchTask?.cancel()
        streamLaunchTask = nil
        let record = context.flatMap { matchingHistory(for: $0.item, episodeID: $0.episodeID) }
        let position = record.flatMap { $0.canResume ? $0.seconds : nil } ?? 0
        let trace = episodeRequest?.trace ?? PlaybackStartupTrace()
        trace.mark(episodeRequest == nil ? .selected : .sourceResolved)
        do {
            switch try PlaybackLocation(link.url) {
            case .stream(let url):
                trace.mark(.routeStarted)
                // Voice identifies a dub, not the service delivering it.
                let sourceHint = context?.playerVariantMetadata[link]?.source ?? link.sourceName ?? link.title
                let launchHeaders = NetworkManager.playbackHeaders(for: url, hint: sourceHint)
                let mappedAlts: [PlaybackAlternative] = alternatives.enumerated().compactMap { idx, alt in
                    guard case .stream(let altURL)? = try? PlaybackLocation(alt.url) else { return nil }
                    let metadata = context?.playerVariantMetadata[alt]
                    let source = metadata?.source ?? alt.sourceName ?? alt.title
                    return PlaybackAlternative(
                        id: "variant-\(idx)",
                        title: alt.title,
                        url: altURL,
                        voice: alt.voice,
                        quality: StreamQuality.declaredLabel(for: alt),
                        subtitles: alt.nativeSubtitles,
                        source: source,
                        preference: metadata?.preference,
                        headers: NetworkManager.playbackHeaders(for: altURL, hint: source),
                          container: alt.playbackContainer, skipMetadata: alt.skipMetadata, subtitleFile: alt.subtitleFile,
                          subtitleReleaseName: alt.subtitleReleaseName
                    )
                }
                func launch(_ playbackURL: URL, stop: (() -> Void)? = nil) {
                    guard episodeRequest?.isCancelled != true else { trace.mark(.cancelled); stop?(); return }
                    trace.mark(.routeReady)
                    episodeRequest?.finish()
                    var playerContext = context
                    playerContext?.episodeRequest = nil
                    playback = PlayerLaunchItem(
                        url: playbackURL, title: context?.item.title ?? link.title, subtitle: context?.episodeLabel,
                        position: position, context: playerContext, subtitles: link.nativeSubtitles,
                        alternatives: mappedAlts, currentVoice: link.voice, currentQuality: StreamQuality.declaredLabel(for: link),
                        headers: launchHeaders, stop: stop, originalURL: url,
                        currentSource: sourceHint, container: link.playbackContainer, skipMetadata: link.skipMetadata,
                         startupTrace: trace, subtitleFile: link.subtitleFile, subtitleReleaseName: link.subtitleReleaseName
                    )
                }
                if StreamProxyServer.shouldProxy(url: url, sourceHint: sourceHint) {
                    streamLaunchTask = Task { @MainActor in
                        do {
                            let proxy = try await StreamProxyServer.start(streamURL: url, sourceHint: sourceHint,
                                                                         container: link.playbackContainer, trace: trace)
                            guard !Task.isCancelled else { trace.mark(.cancelled); proxy.stop(); return }
                            launch(proxy.localMasterURL, stop: { proxy.stop() })
                        } catch {
                            guard !Task.isCancelled else { trace.mark(.cancelled); return }
                            trace.mark(.routeFailed, count: (error as NSError).code)
                            DebugDiagnosticsStore.log("Плеер", "StreamProxy startup code=\((error as NSError).code)")
                            reportPlaybackLaunchFailure("Не удалось открыть поток по выбранному маршруту.", request: episodeRequest)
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
                                                subtitles: link.nativeSubtitles, trace: trace,
                                                 subtitleFile: link.torrentFileIndex == nil ? nil : link.subtitleFile,
                                                 subtitleReleaseName: link.torrentFileIndex == nil ? nil : link.subtitleReleaseName)
                #else
                _ = url
                throw MediaLocationError.torrentNeedsEngine
                #endif
            }
        }
        catch {
            trace.mark(.routeFailed, count: (error as NSError).code)
            reportPlaybackLaunchFailure(error.localizedDescription, request: episodeRequest)
        }
    }

    private func reportPlaybackLaunchFailure(_ message: String, request: PlayerEpisodeRequest?) {
        if let request {
            guard !request.isCancelled else { return }
            request.onFailure?(message)
            request.cancel()
        } else {
            error = message
        }
    }
    private func matchingHistory(for item: LibraryItem, episodeID: String?) -> WatchRecord? {
        let records = history
        return records.first { $0.target == WatchTarget(itemID: item.id, episodeID: episodeID) }
            ?? records.first { $0.episodeID == episodeID && CatalogIdentity.matches($0.item, item) }
    }

    private func recordProgress(_ context: WatchContext?, seconds: Double, duration: Double,
                                variant: PlaybackVariantPreference?) {
        guard var context else { return }
        context.variant = variant
        let previous = history.filter { record in
            record.target == context.target || record.episodeID != context.episodeID
                || !CatalogIdentity.matches(record.item, context.item)
        }
        let next = WatchRecord.record(in: previous, context: context, seconds: seconds, duration: duration)
        if let data = try? JSONEncoder().encode(next) {
            history = next
            historyData = data
        }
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
    private func saveCustomFeeds(_ values: [CustomCatalogConfiguration]) -> Bool {
        guard CustomCatalogConfiguration.save(values) else { return false }
        customFeeds = values
        homeReload = UUID()
        searchReload = UUID()
        return true
    }

    private func migratePrivateCatalogSettings() {
        UXSearchHistory.migrate()
        if endingSkipMode.isEmpty { endingSkipMode = mediaSkipMode.rawValue }
        NetworkManager.shared.startAutoDNSLifecycle()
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
            let values = combined.prefix(8).compactMap { address in
                customFeeds.first { $0.address == address } ?? CustomCatalogConfiguration.legacy(address)
            }
            if saveCustomFeeds(values) { legacyFeedData = Data() }
        }
        let oldSaved = (try? JSONDecoder().decode([LibraryItem].self, from: savedData)) ?? []
        let migrated = oldSaved.map(MediaFeed.migratedBookmark)
        if migrated != oldSaved, let data = try? JSONEncoder().encode(migrated) { savedData = data }
        let oldHistory = (try? JSONDecoder().decode([WatchRecord].self, from: historyData)) ?? []
        if oldHistory.contains(where: { $0.item.id.hasPrefix("https:") }) {
            let migratedHistory = oldHistory.map { record in
                WatchRecord(item: MediaFeed.migratedBookmark(record.item), episodeID: record.episodeID,
                            episodeLabel: record.episodeLabel, seconds: record.seconds,
                            duration: record.duration, updatedAt: record.updatedAt, variant: record.variant)
            }
            if let data = try? JSONEncoder().encode(migratedHistory) { historyData = data }
        }
    }

    private struct SearchSnapshot {
        let request: SearchKey
        let items: [LibraryItem]
        let expires: Date
    }

    private struct FilterRequest: Equatable, Sendable {
        let scopes: [CatalogScope]
        let facets: Set<CatalogFacet.ID>
        let rating: CatalogClassification.AgeRating?
        let policy: CatalogAgePolicy
    }

    private struct SearchKey: Equatable {
        let refresh: RefreshID
        let filter: FilterRequest?
        let browse: Bool
    }

    private struct BrowseKey: Equatable {
        let reload: UUID
        let filter: FilterRequest?
    }

    private struct FilteredHome {
        var request: FilterRequest?
        var items: [LibraryItem] = []
        var messages: [String] = []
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
        let agePolicy: CatalogAgePolicy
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
    @State private var showsEntries = false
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
        UXSettingsPage("Диагностика") {
            UXSettingsSection("Состояние источников и сети") {
                LabeledContent("HDRezka зеркало", value: httpsURL(hdRezkaMirror)?.host ?? "Не настроено").uxSettingInsets()
                UXRule()
                LabeledContent("HDRezka сессия", value: hasRezkaCookie ? "Сохранена" : "Не настроена").uxSettingInsets()
                UXRule()
                LabeledContent("Активный DNS", value: network.activeDoHStatus).uxSettingInsets()
                if !network.settings.sourcePreferredHosts.isEmpty {
                    ForEach(network.settings.sourcePreferredHosts.keys.sorted(), id: \.self) { src in
                        UXRule()
                        LabeledContent(src, value: network.settings.sourcePreferredHosts[src] ?? "").uxSettingInsets()
                    }
                }
            }

            UXSettingsSection("Партнёрский доступ CDN VideoHub") {
                if !videoHubBearer.isEmpty {
                    SavedSecretPreview(label: "Партнёрский токен", value: videoHubBearer).uxSettingInsets()
                    UXRule()
                    Button("Отключить партнёрский токен", role: .destructive) {
                        onSaveVideoHubBearer("")
                    }.uxSettingInsets()
                } else {
                    SecretKeyField(placeholder: "Партнёрский токен", text: $videoHubInput).uxSettingInsets()
                    UXRule()
                    Button("Сохранить") {
                        let trimmed = videoHubInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { onError("Введите токен."); return }
                        onSaveVideoHubBearer(trimmed)
                    }
                    .disabled(videoHubInput.isEmpty)
                    .uxSettingInsets()
                }
            }

            UXSettingsSection("Журнал диагностики") {
                if store.entries.isEmpty {
                    Text("Событий пока нет.").foregroundStyle(UXColor.muted).uxSettingInsets()
                } else {
                    DisclosureGroup("Событий: \(store.entries.count)", isExpanded: $showsEntries) {
                        if categories.count > 2 {
                            Picker("Категория", selection: $selectedCategory) {
                                ForEach(categories, id: \.self) { Text($0).tag($0) }
                            }
                            .padding(.vertical, 5)
                        }
                        if filteredEntries.isEmpty {
                            Text("В этой категории нет событий.").foregroundStyle(UXColor.muted)
                        } else {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                ForEach(filteredEntries) { entry in
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("\(entry.category) · \(entry.timestamp.formatted(date: .omitted, time: .standard))")
                                            .font(.caption2.bold())
                                            .foregroundStyle(UXColor.muted)
                                        Text(entry.message).font(.caption.monospaced()).textSelection(.enabled)
                                    }
                                }
                            }
                        }
                    }
                    .uxSettingInsets()
                    UXRule()
                    Button(copiedNotice ? "Журнал скопирован" : "Копировать журнал", systemImage: "document.on.document") {
                        UIPasteboard.general.string = store.formattedExport()
                        copiedNotice = true
                    }.uxSettingInsets()
                    UXRule()
                    Button("Очистить журнал", role: .destructive) {
                        store.clear()
                        selectedCategory = "Все"
                        copiedNotice = false
                        showsEntries = false
                    }.uxSettingInsets()
                }
            }
        }
        .uxSubnavigation("Диагностика", back: "Настройки")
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
    var trace = PlaybackStartupTrace()
    var subtitleFile: StremioSubtitleFile? = nil
    var subtitleReleaseName: String? = nil
}
#endif
