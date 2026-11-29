import SwiftUI

enum DetailHeroArtwork {
    static func backdrop(catalog: String?, tmdb: String?, poster: String?, hasPersonalArtwork: Bool) -> URL? {
        guard !hasPersonalArtwork else { return nil }
        let posterURL = poster.flatMap(httpsURL)
        return [catalog, tmdb].compactMap { $0.flatMap(httpsURL) }.first { $0 != posterURL }
    }

    static func isLandscape(_ size: CGSize) -> Bool {
        size.height > 0 && size.width > size.height
    }
}

@MainActor
struct MediaDetailScreen: View {
    let item: LibraryItem
    let endpoints: [StremioEndpoint]
    let fallbackMetadata: [StremioEndpoint]
    let session: URLSession
    let isSaved: Bool
    let initialEpisode: String?
    let aniLibriaEnabled: Bool
    let kodikToken: String
    let personalConnection: PersonalConnection?
    let toggleSaved: (LibraryItem) -> Void
    let play: (MediaLink, WatchContext?, [MediaLink]) -> Void
    var initialVariant: PlaybackVariantPreference? = nil
    var tmdbToken: String = ""
    var onlineConfig: OnlineResolver.Configuration = .init()
    var resolveCatalogLinks: (() async throws -> [MediaLink])? = nil
    var backTitle = "Каталог"
    var watchRecords: [WatchRecord] = []
    var isPlaybackPresented = false

    private typealias Episode = EpisodeNavigation.Episode
    private typealias Track = EpisodeNavigation.Track
    private typealias Season = EpisodeNavigation.Season
    private typealias Variant = DetailVariant
    private typealias VariantSource = DetailVariantSource

    @AppStorage(DisplayQualitySettings.storageKey) private var qualityFilterData = Data()
    @State private var offlineDownloads: [OfflineEpisode] = []
    @State private var metadata: StremioMetadata?
    @State private var tmdbCredits: (title: CatalogCredits.TMDBTitle, details: CatalogCredits.TMDBDetails)?
    @State private var shikimoriCredits: (title: CatalogCredits.ShikimoriTitle, characters: [CatalogCredit])?
    @State private var pendingTMDBCredits: CatalogCredits.TMDBTitle?
    @State private var pendingCharacters: CatalogCredits.ShikimoriTitle?
    @State private var loadedSummary: String?
    @State private var resolvedIMDbID: String?
    @State private var navigation = EpisodeNavigation()
    @State private var selection = EpisodeNavigation.Selection()
    @State private var episodeVariants: [Variant] = []
    @State private var initialMovieVariants: [Variant]?
    @State private var movieVariants: [Variant] = []
    @State private var detailsLoaded = false
    @State private var detailWarnings: [String] = []
    @State private var resolution: Resolution?
    @State private var sourcePresentation: DetailSourcePresentation?
    @State private var qualitySettings = DisplayQualitySettings.load()
    @State private var cachedResolutions: [Resolution] = []
    @State private var resolvingRequest: Lookup?
    @State private var resolutionTask: Task<Void, Never>?
    @State private var resolutionTaskID: UUID?
    @State private var taskedRequest: Lookup?
    @State private var detailTask: Task<Void, Never>?
    @State private var launchingPlayback = false
    @State private var continuation: Continuation?
    @State private var unavailableContinuation: Episode.ID?
    @State private var prefetchedEpisode: PrefetchedEpisode?
    @State private var chosenVariant: Variant?
    @State private var choseManually = false
    @State private var previousVariant: Variant?
    @State private var liveAlternatives = PlaybackAlternatives()
    @State private var descriptionExpanded = false
    @State private var showUnfiltered = false
    @State private var activeSheet: DetailOverlay?
    @State private var queuedAction: (() -> Void)?
    @State private var downloadNotice: String?
    @Environment(\.dynamicTypeSize) private var dynamicType

    private enum DetailOverlay: Identifiable {
        case source(DetailSourceGroup)
        case episodes
        case torrents
        case quality
        case download(DownloadVariantSelection)

        var id: String {
            switch self {
            case .source(let group): "source:\(group.key)"
            case .episodes: "episodes"
            case .torrents: "torrents"
            case .quality: "quality"
            case .download: "download"
            }
        }
    }

    private struct Continuation {
        let target: Episode.ID
        let transition: EpisodePlaybackTransition
    }

    private struct Lookup: Equatable {
        let loaded: Bool
        let episodeID: Episode.ID?
        let stremioID: String?
        let mappedAddons: Bool
        let personalID: String?
        let publicMedia: Bool
        let catalog: Bool
        let imdbID: String?
        let onlineConfig: OnlineResolver.Configuration
        var needsResolution: Bool {
            stremioID != nil || mappedAddons || personalID != nil || publicMedia || catalog
                || onlineConfig.cdnVideoHubEnabled || onlineConfig.collapsEnabled || onlineConfig.veoVeoEnabled
                || onlineConfig.hdvbEnabled || onlineConfig.vibixEnabled || onlineConfig.zetflixDBEnabled
                || onlineConfig.hdRezkaEnabled || onlineConfig.filmixEnabled
                || onlineConfig.anixartKodikEnabled || onlineConfig.aniLibriaEnabled || onlineConfig.animeLibEnabled
                || onlineConfig.vidSrcEnabled || onlineConfig.vidLinkEnabled || onlineConfig.videasyEnabled
                || onlineConfig.jacRedEnabled || !onlineConfig.kodikToken.isEmpty || imdbID != nil
        }
    }

    private struct Resolution {
        let request: Lookup
        let variants: [Variant]
        let combined: [Variant]
        let warnings: [String]
        let pending: Set<DetailSourceGroup>
        let completed: Bool
        let updatedAt = Date()
    }

    private struct ResolutionUpdate: Sendable {
        let source: VariantSource
        let phase: OnlineResolver.SourceUpdate.Phase
        var variants: [Variant] = []
        var warning: String? = nil
    }

    private actor ResolutionBatches {
        let output: AsyncStream<[ResolutionUpdate]>.Continuation
        private var updates: [ResolutionUpdate] = []
        private var scheduled: Task<Void, Never>?
        private var deliveredSource = false

        init(output: AsyncStream<[ResolutionUpdate]>.Continuation) {
            self.output = output
        }

        func append(_ update: ResolutionUpdate) {
            updates.append(update)
            if !deliveredSource && !update.variants.isEmpty {
                deliveredSource = true
                scheduled?.cancel()
                flush()
                return
            }
            guard scheduled == nil else { return }
            scheduled = Task {
                do { try await Task.sleep(for: .milliseconds(75)) } catch { return }
                flush()
            }
        }

        private func flush() {
            scheduled = nil
            if !updates.isEmpty { output.yield(updates) }
            updates.removeAll(keepingCapacity: true)
        }

        func finish(cancelled: Bool) {
            scheduled?.cancel()
            if !cancelled { flush() }
            output.finish()
        }
    }

    private struct PresentationInput: Equatable {
        let request: Lookup
        let variants: [Variant]
        let pending: Set<DetailSourceGroup>
        let settings: DisplayQualitySettings
        let unfiltered: Bool
    }

    private struct OfflineEpisode: Equatable {
        let id: String?
        let season: Int?
        let number: Int?
    }

    private var requiresEpisode: Bool {
        !navigation.tracks.isEmpty || item.kodik?.episodes.isEmpty == false || item.stremio?.type == "series"
            || (item.kind == .series && item.sources.isEmpty) || (item.kind == .special && (item.episodeCount ?? 0) > 1)
    }

    private var matchingPersonalConnection: PersonalConnection? {
        guard let personalConnection, let reference = item.personal,
              reference.provider == personalConnection.provider,
              reference.connectionID == personalConnection.id else { return nil }
        return personalConnection
    }

    private var lookup: Lookup { lookup(for: selection.episode) }
    private var currentWatchRecord: WatchRecord? {
        watchRecords.first { $0.episodeID == selection.episode?.historyID && CatalogIdentity.matches($0.item, item) }
    }
    private var latestVariant: PlaybackVariantPreference? {
        watchRecords.first { $0.variant != nil && CatalogIdentity.matches($0.item, item) }?.variant
    }

    private struct PrefetchedEpisode {
        let request: Lookup
        let source: PlaybackVariantPreference.Source
        let variants: [Variant]
        let fetchedAt = Date()
    }

    private var tmdbTitle: CatalogCredits.TMDBTitle? { .init(item: item) }
    private var shikimoriTitle: CatalogCredits.ShikimoriTitle? { .init(item: item) }
    private var tmdbDetails: CatalogCredits.TMDBDetails? {
        guard let tmdbCredits, tmdbCredits.title == tmdbTitle else { return nil }
        return tmdbCredits.details
    }

    private func lookup(for episodeID: Episode.ID?) -> Lookup {
        let stremioID: String? = item.stremio.flatMap { reference in
            guard !reference.allowedEndpoints(endpoints).isEmpty else { return nil }
            if !requiresEpisode { return reference.itemID }
            return reference.type == "series" ? episodeID?.value(in: .stremio) : nil
        }
        let personalID: String? = matchingPersonalConnection.flatMap { connection in
            if !requiresEpisode { return item.personal?.itemID }
            guard item.kind == .series else { return nil }
            return episodeID?.value(in: .personal(provider: connection.provider, connection: connection.id))
        }
        let imdbID = resolvedIMDbID ?? item.stremio.flatMap { reference in
            CatalogIdentity.imdbID(reference.itemID) ? reference.itemID : nil
        }
        let canMapEpisode = !requiresEpisode || episodeID.flatMap(navigation.episode)?.number.flatMap(Int.init) != nil
        let mappedAddons = !endpoints.isEmpty && canMapEpisode && (PlaybackDiscoveryTarget.isReleaseCard(item) ||
            imdbID != nil || item.catalogTMDBID != nil || Self.extractTMDBID(from: item.id) != nil)
        let knownMovie = item.kind == .movie && item.kodik == nil && item.aniLibriaIDs?.isEmpty != false
        return Lookup(loaded: detailsLoaded || (knownMovie && initialMovieVariants != nil),
                       episodeID: episodeID, stremioID: stremioID, mappedAddons: mappedAddons, personalID: personalID,
                      publicMedia: !requiresEpisode && PublicMediaSource.handles(item.id),
                      catalog: !requiresEpisode && item.sources.isEmpty && resolveCatalogLinks != nil,
                      imdbID: imdbID,
                      onlineConfig: onlineConfig)
    }

    var body: some View {
        let request = lookup
        let presentation = PresentationInput(request: request, variants: allVariants, pending: currentResolution?.pending ?? [],
                                             settings: qualitySettings, unfiltered: showUnfiltered)
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 0) {
                    header
                    LazyVStack(alignment: .leading, spacing: 28) {
                        actions
                        episodeSelector
                        synopsis
                        streams
                        if let cast = tmdbDetails?.cast, !cast.isEmpty {
                            CatalogCreditsSection(title: "В ролях", credits: cast)
                        } else if let pendingTMDBCredits, pendingTMDBCredits == tmdbTitle {
                            CatalogCreditsSection(title: "В ролях", credits: [], loading: true)
                        }
                        if let shikimoriCredits, shikimoriCredits.title == shikimoriTitle,
                           !shikimoriCredits.characters.isEmpty {
                            CatalogCreditsSection(title: "Персонажи", credits: shikimoriCredits.characters)
                        } else if let pendingCharacters, pendingCharacters == shikimoriTitle {
                            CatalogCreditsSection(title: "Персонажи", credits: [], loading: true)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 24)
                }
            }
            .defaultScrollAnchor(.top, for: .sizeChanges)
            .onChange(of: unavailableContinuation) { _, target in
                if target != nil { scroll.scrollTo("episode-continuation-options", anchor: .top) }
            }
        }
        .background(UXColor.background)
        .foregroundStyle(UXColor.text)
        .tint(UXColor.accent)
        .uxSubnavigation(item.kind == .series || requiresEpisode ? "Сериал" : item.kind == .special ? "Спецвыпуск" : "Фильм", back: backTitle)
        .onAppear {
            if !isPlaybackPresented { launchingPlayback = false }
            if !detailsLoaded, detailTask == nil {
                detailTask = Task {
                    await loadDetails()
                    if !Task.isCancelled { detailTask = nil }
                }
            }
            startResolution(request)
        }
        .onDisappear {
            guard !isPlaybackPresented, !launchingPlayback else { return }
            cancelResolution()
            detailTask?.cancel()
            detailTask = nil
        }
        .onChange(of: request, initial: true) { _, request in startResolution(request) }
        .onChange(of: isPlaybackPresented) { _, presented in
            if !presented { launchingPlayback = false }
        }
        .onReceive(DownloadManager.shared.$items) { downloads in
            let completed = downloads.compactMap { download -> OfflineEpisode? in
                guard download.mediaID == item.id, download.localPlaybackURL != nil, download.episode != nil else { return nil }
                return OfflineEpisode(id: download.historyEpisodeID, season: download.displaySeason, number: download.episode)
            }
            if offlineDownloads != completed { offlineDownloads = completed }
        }
        .onChange(of: automaticCandidate, initial: true) { _, candidate in
            if !choseManually, chosenVariant == nil, let candidate { chosenVariant = candidate }
        }
        .task(id: presentation) {
            let prepared = await DetailSourcePresentation.prepare(presentation.variants, pending: presentation.pending,
                                                                  settings: presentation.settings, unfiltered: presentation.unfiltered)
            guard !Task.isCancelled, presentation.request == lookup else { return }
            if sourcePresentation != prepared { sourcePresentation = prepared }
        }
        .task(id: tmdbTitle, priority: .utility) {
            guard let title = tmdbTitle, tmdbCredits?.title != title else { return }
            pendingTMDBCredits = title
            defer { if pendingTMDBCredits == title { pendingTMDBCredits = nil } }
            guard let details = try? await CatalogCredits(session: session).tmdbDetails(for: title, token: tmdbToken),
                  !Task.isCancelled else { return }
            tmdbCredits = (title, details)
        }
        .task(id: shikimoriTitle, priority: .utility) {
            guard let title = shikimoriTitle, shikimoriCredits?.title != title else { return }
            pendingCharacters = title
            defer { if pendingCharacters == title { pendingCharacters = nil } }
            guard let characters = try? await CatalogCredits(session: session).shikimoriCharacters(for: title),
                  !Task.isCancelled else { return }
            shikimoriCredits = (title, characters)
        }
        .onChange(of: allVariants) { _, variants in
            if isPlaybackPresented || launchingPlayback { updateLiveAlternatives(variants) }
        }
        .onChange(of: qualityFilterData) { _, _ in
            qualitySettings = DisplayQualitySettings.load()
            showUnfiltered = false
            if !choseManually { chosenVariant = nil }
        }
        .sheet(item: $activeSheet, onDismiss: {
            let action = queuedAction
            queuedAction = nil
            action?()
        }) { sheet in
            switch sheet {
            case .source(let group):
                sourceSheet(group)
            case .episodes:
                episodesSheet
                    .presentationDetents([.medium, .large])
            case .torrents:
                torrentSheet
            case .quality:
                NavigationStack {
                    QualitySettingsView(backTitle: item.kind == .series || requiresEpisode ? "Сериал" : "Фильм")
                }
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(24)
            case .download(let target):
                BatchDownloadSheet(
                    item: item,
                    posterURL: metadata?.poster ?? item.poster,
                    selection: target,
                    variants: allVariants,
                    watchRecords: watchRecords,
                    session: session,
                    resolveEpisode: { episode, source in await variants(for: episode, source: source) },
                    onCompleteNotice: { message in queuedAction = { downloadNotice = message } }
                )
                .id(target.id)
            }
        }
        .alert("Загрузки", isPresented: Binding(
            get: { downloadNotice != nil },
            set: { if !$0 { downloadNotice = nil } }
        )) {
            Button("OK") { downloadNotice = nil }
        } message: {
            Text(downloadNotice ?? "")
        }
    }

    @ViewBuilder private var episodeSelector: some View {
        if let season = selectedSeason {
            let offline = offlineEpisodes(in: season)
            let watched = watchedEpisodeIDs
            let nearby = season.nearby(selection.episode)
            let columns = dynamicType.isAccessibilitySize
                ? [GridItem(.adaptive(minimum: 85), spacing: 7)]
                : Array(repeating: GridItem(.flexible(), spacing: 7), count: max(1, nearby.count))
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    UXSectionTitle("Эпизоды")
                    Spacer(minLength: 8)
                    seasonMenu
                }
                LazyVGrid(columns: columns, spacing: 7) {
                    ForEach(nearby) { episode in
                        DetailEpisodeTile(text: episode.number ?? episode.title ?? "—", label: episode.label,
                                          selected: episode.id == selection.episode,
                                          watched: watched.contains(episode.id.historyID), offline: offline.contains(episode.id)) {
                            selectEpisode(episode.id)
                        }
                    }
                }
                HStack {
                     Text([season.label, selectedEpisode?.number.map { "Серия \($0)" }]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(UXColor.muted)
                    Spacer(minLength: 4)
                    Button { activeSheet = .episodes } label: {
                        Label("Все серии (\(season.episodes.count))", systemImage: "chevron.forward")
                            .font(.caption.weight(.semibold))
                            .multilineTextAlignment(.trailing)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(UXColor.accent)
                    .accessibilityIdentifier("ux-detail-episodes")
                }
            }
            .sensoryFeedback(.selection, trigger: selection.episode)
        } else if requiresEpisode && !detailsLoaded {
            UXSkeleton(label: "Загрузка эпизодов") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        UXSectionTitle("Эпизоды")
                        Spacer()
                        UXSkeletonBlock(radius: 10).frame(width: 80, height: 44)
                    }
                    HStack(spacing: 7) {
                        ForEach(0..<5, id: \.self) { _ in
                            UXSkeletonBlock(radius: 10).frame(height: 44)
                        }
                    }
                    HStack {
                        UXSkeletonBlock().frame(width: 70, height: 12)
                        Spacer()
                        UXSkeletonBlock().frame(width: 94, height: 12)
                    }
                    .frame(minHeight: 44)
                }
            }
        }
    }

    private var selectedEpisode: Episode? { selection.episode.flatMap(navigation.episode) }
    private var selectedSeason: Season? {
        selection.track.flatMap { navigation.seasons(for: $0).first { $0.id == selection.season } }
    }

    private var seasonMenu: some View {
        Menu {
            if let track = selection.track {
                ForEach(navigation.seasons(for: track)) { season in
                    Button {
                        select(navigation.firstEpisode(for: track, season: season.id))
                    } label: {
                        if season.id == selection.season { Label(season.label, systemImage: "checkmark") }
                        else { Text(season.label) }
                    }
                }
            }
            if navigation.tracks.count > 1 {
                Section("Списки эпизодов") {
                    ForEach(navigation.tracks, id: \.self) { track in
                        Button {
                            select(navigation.firstEpisode(for: track))
                        } label: {
                            if track == selection.track { Label(track.label, systemImage: "checkmark") }
                            else { Text(track.label) }
                        }
                    }
                }
            }
        } label: {
            Label(selectedSeason?.label ?? "Сезон", systemImage: "chevron.down")
                .font(.subheadline)
                .multilineTextAlignment(.trailing)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .foregroundStyle(UXColor.text)
                .background(UXColor.surface, in: .rect(cornerRadius: 10))
        }
        .accessibilityLabel("Сезоны и списки эпизодов")
        .accessibilityValue(selectedSeason?.label ?? "")
        .sensoryFeedback(.selection, trigger: selection.season)
    }

    private var episodesSheet: some View {
        DetailSheet(title: "Сезоны и эпизоды") {
            HStack(alignment: .center) {
                Text(item.title).font(.subheadline).foregroundStyle(UXColor.muted)
                Spacer(minLength: 8)
                seasonMenu
            }
            if let season = selectedSeason {
                let watched = watchedEpisodeIDs
                DetailEpisodeBrowser(episodes: season.episodes, currentID: selection.episode,
                                      selectedIDs: Set([selection.episode].compactMap { $0 }),
                                      watched: Set(season.episodes.lazy.filter { watched.contains($0.id.historyID) }.map(\.id)),
                                     offline: offlineEpisodes(in: season)) { id in
                    selectEpisode(id)
                    activeSheet = nil
                }
                .id(season.id)
            }
        } footer: { EmptyView() }
    }

    private var watchedEpisodeIDs: Set<String> {
        Set(watchRecords.lazy.filter { $0.fraction >= 0.95 && CatalogIdentity.matches($0.item, item) }.compactMap(\.episodeID))
    }

    private func offlineEpisodes(in season: Season) -> Set<Episode.ID> {
        guard !offlineDownloads.isEmpty else { return [] }
        let exact = Set(offlineDownloads.compactMap(\.id))
        let legacy = Set(offlineDownloads.filter { $0.id == nil && $0.season == season.id.number }.compactMap(\.number))
        let matchLegacy = navigation.tracks.count == 1 && !legacy.isEmpty
        let counts = matchLegacy ? Dictionary(grouping: season.episodes.compactMap { $0.number.flatMap(Int.init) }, by: { $0 }) : [:]
        return Set(season.episodes.filter { episode in
            if exact.contains(episode.id.historyID) { return true }
            guard matchLegacy, let number = episode.number.flatMap(Int.init), counts[number]?.count == 1 else { return false }
            return legacy.contains(number)
        }.map(\.id))
    }

    private func select(_ target: EpisodeNavigation.Selection) {
        guard selection != target else { return }
        previousVariant = chosenVariant ?? previousVariant
        chosenVariant = nil
        choseManually = false
        liveAlternatives = PlaybackAlternatives()
        resolution = nil
        sourcePresentation = nil
        cancelResolution()
        continuation = nil
        unavailableContinuation = nil
        episodeVariants = target.episode.flatMap(navigation.episode).map(Self.variantsForEpisode) ?? []
        selection = target
    }

    private func selectEpisode(_ id: Episode.ID?) {
        if let id {
            guard let target = navigation.selection(for: id) else { return }
            select(target)
        } else {
            select(.init(track: selection.track, season: selection.season))
        }
    }

    nonisolated static func preferredRussianTitle(itemTitle: String, tmdbTitle: String?) -> String {
        if CatalogIdentity.containsCyrillic(itemTitle) { return itemTitle }
        if let tmdbTitle, CatalogIdentity.containsCyrillic(tmdbTitle) { return tmdbTitle }
        return itemTitle
    }

    nonisolated static func preferredRussianText(_ candidates: [String?]) -> String? {
        let cleaned = candidates.compactMap { raw -> String? in
            guard let raw else { return nil }
            let clean = MetadataTextCleaner.clean(raw)
            return clean.isEmpty ? nil : clean
        }
        return cleaned.first(where: { CatalogIdentity.containsCyrillic($0) }) ?? cleaned.first
    }

    private var localizedTitle: String {
        Self.preferredRussianTitle(itemTitle: item.title, tmdbTitle: tmdbDetails?.title)
    }

    private var header: some View {
        let personalArtwork = matchingPersonalConnection.flatMap { connection in
            item.personal.map { reference in
                PersonalArtwork(source: PersonalLibrarySource(session: session, connection: connection), itemID: reference.itemID)
            }
        }
        let poster = item.poster ?? metadata?.poster
        let backdrop = DetailHeroArtwork.backdrop(catalog: item.backdrop, tmdb: tmdbDetails?.backdrop,
                                                 poster: poster, hasPersonalArtwork: personalArtwork != nil)
        let displayedTitle = localizedTitle
        let original = PlaybackVariantPreference.nonempty(item.originalTitle).flatMap {
            $0.compare(displayedTitle, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame ? nil : $0
        }
        let identity = [original, item.year.map(String.init) ?? metadata?.releaseInfo?.value].compactMap { $0 }.joined(separator: " · ")
        return DetailHero(title: displayedTitle, identity: identity, rating: item.rating ?? metadata?.imdbRating?.value.flatMap(Double.init),
                          episodeCount: selectedSeason?.episodes.count ?? item.episodeCount,
                          genres: unique((item.genres ?? []).compactMap(PlaybackVariantPreference.nonempty)),
                          poster: poster, backdrop: backdrop, personal: personalArtwork)
            .equatable()
    }

    private struct DetailHero: View, Equatable {
        let title: String
        let identity: String
        let rating: Double?
        let episodeCount: Int?
        let genres: [String]
        let poster: String?
        let backdrop: URL?
        let personal: PersonalArtwork?
        @Environment(\.dynamicTypeSize) private var dynamicType
        @ScaledMetric(relativeTo: .title2) private var titleSize = 25.0

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.title == rhs.title && lhs.identity == rhs.identity && lhs.rating == rhs.rating
                && lhs.episodeCount == rhs.episodeCount && lhs.genres == rhs.genres && lhs.poster == rhs.poster
                && lhs.backdrop == rhs.backdrop && lhs.personal?.identity == rhs.personal?.identity
        }

        var body: some View {
            Group {
                if dynamicType.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) {
                        LitePoster(address: poster, artwork: personal).frame(width: 86)
                        heroText
                    }
                } else {
                    HStack(alignment: .bottom, spacing: 13) {
                        LitePoster(address: poster, artwork: personal).frame(width: 86)
                        heroText
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, dynamicType.isAccessibilitySize ? 24 : 60)
            .padding(.bottom, 14)
            .background(alignment: .top) {
                DetailHeroBackdrop(url: backdrop).accessibilityHidden(true)
            }
        }

        private var heroText: some View {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: titleSize, weight: .bold))
                    .foregroundStyle(UXColor.text)
                    .accessibilityAddTraits(.isHeader)
                    .fixedSize(horizontal: false, vertical: true)
                if !identity.isEmpty { Text(identity).lineLimit(dynamicType.isAccessibilitySize ? nil : 1) }
                HStack(spacing: 5) {
                    if let rating, rating.isFinite, (0.01...10).contains(rating) {
                        Label(rating.formatted(.number.precision(.fractionLength(1))), systemImage: "star.fill")
                            .foregroundStyle(Color(uiColor: .systemOrange))
                    }
                    if let episodeCount, episodeCount > 1 { Text("Серий: \(episodeCount)") }
                }
                if !genres.isEmpty { Text(genres.prefix(8).joined(separator: " · ")) }
            }
            .font(.caption)
            .foregroundStyle(UXColor.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private struct DetailHeroBackdrop: View {
        let url: URL?
        @State private var routePort = XrayCoreService.shared.activeHTTPPort
        @State private var artwork: (url: URL, image: UIImage)?

        private struct LoadKey: Equatable {
            let url: URL?
            let routePort: UInt16?
        }

        var body: some View {
            let key = LoadKey(url: url, routePort: routePort)
            GeometryReader { geometry in
                ZStack {
                    LinearGradient(colors: [UXColor.surface, UXColor.background], startPoint: .top, endPoint: .bottom)
                    if let artwork, artwork.url == url {
                        Image(uiImage: artwork.image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .clipped()
                            .overlay {
                                LinearGradient(stops: [.init(color: .clear, location: 0.20),
                                                       .init(color: UXColor.background, location: 1)],
                                               startPoint: .top, endPoint: .bottom)
                            }
                    }
                }
            }
            .frame(height: 190)
            .onReceive(XrayCoreService.shared.$activeHTTPPort) { if routePort != $0 { routePort = $0 } }
            .task(id: key, priority: .utility) {
                guard let url = key.url,
                      let image = await CatalogArtworkLoader.shared.image(at: url, pixels: 1_280, routePort: key.routePort),
                      !Task.isCancelled, image.size.width >= 540, DetailHeroArtwork.isLandscape(image.size) else { return }
                artwork = (url, image)
            }
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 2) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 7) {
                    mainAction
                    secondaryActions
                }
                VStack(alignment: .leading, spacing: 7) {
                    mainAction
                    HStack(spacing: 7) { secondaryActions }
                }
            }
            if let chosen = actionableVariant {
                HStack(alignment: .center, spacing: 8) {
                    Text(chosen.summary)
                        .foregroundStyle(UXColor.muted)
                        .lineLimit(dynamicType.isAccessibilitySize ? nil : 1)
                    Button("Изменить") { activeSheet = .source(chosen.group) }
                        .buttonStyle(.plain)
                        .foregroundStyle(UXColor.accent)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .font(.caption)
            } else if isResolving || !detailsLoaded {
                UXSkeleton(label: "Подбор варианта просмотра") {
                    HStack(spacing: 8) {
                        UXSkeletonBlock().frame(width: 116, height: 12)
                        UXSkeletonBlock().frame(width: 48, height: 12)
                    }
                    .frame(height: 44, alignment: .leading)
                }
            } else {
                Color.clear.frame(height: 44).accessibilityHidden(true)
            }
        }
    }

    private var mainAction: some View {
        let variant = actionableVariant
        let label = variant?.link.opensExternally == true ? "Открыть ссылку"
            : currentWatchRecord?.canResume == true ? "Продолжить"
            : selectedEpisode?.number.map { "Смотреть серию \($0)" } ?? "Смотреть"
        return DetailPrimaryButton(title: label, symbol: variant?.link.opensExternally == true ? "arrow.up.right" : "play.fill") {
            if let variant { playSelected(variant, for: selectedEpisode, among: allVariants) }
        }
        .disabled(variant == nil)
        .accessibilityIdentifier("ux-detail-play")
    }

    @ViewBuilder private var secondaryActions: some View {
        DetailSquareButton(title: isSaved ? "Убрать из избранного" : "В избранное",
                           symbol: isSaved ? "bookmark.fill" : "bookmark", active: isSaved) {
            var copy = item
            copy.poster = (metadata?.poster ?? item.poster).flatMap { httpsURL($0)?.absoluteString }
            copy.overview = Self.preferredRussianText([tmdbDetails?.overview, loadedSummary, item.overview, metadata?.description]) ?? ""
            copy.trailer = metadata?.trailerURL ?? item.trailer
            toggleSaved(copy)
        }
        DetailSquareButton(title: "Скачать", symbol: "arrow.down.to.line") {
            prepareDownload(variant: actionableVariant)
        }
        .disabled(!allVariants.contains { DetailVariant.isDownloadable($0) })
        .accessibilityIdentifier("ux-detail-download")
        ShareLink(item: shareText) {
            Image(systemName: "square.and.arrow.up")
                .font(.body.weight(.medium))
                .foregroundStyle(UXColor.text)
                .frame(width: 46, height: 48)
                .background(UXColor.surface, in: .rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Поделиться")
    }

    private var shareText: String {
        let year = item.year.map { String($0) }
        let imdb = resolvedIMDbID ?? item.stremio?.itemID
        let address = imdb.flatMap { $0.range(of: #"^tt\d+$"#, options: .regularExpression) == nil ? nil : "https://www.imdb.com/title/\($0)/" }
        let label = [item.title, year].compactMap { $0 }.joined(separator: " · ")
        return [label, address].compactMap { $0 }.joined(separator: "\n")
    }

    @ViewBuilder private var synopsis: some View {
        let summary = Self.preferredRussianText([tmdbDetails?.overview, loadedSummary, item.overview]) ?? ""
        let trailer = (metadata?.trailerURL ?? item.trailer).flatMap(httpsURL)
        if !summary.isEmpty || trailer != nil {
            VStack(alignment: .leading, spacing: 7) {
                UXSectionTitle(item.kind == .series || requiresEpisode ? "О сериале" : "О фильме")
                if !summary.isEmpty {
                    Button { descriptionExpanded.toggle() } label: {
                        Text(summary).font(.body).lineSpacing(3)
                            .lineLimit(descriptionExpanded ? nil : 3)
                            .fixedSize(horizontal: false, vertical: true)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(descriptionExpanded ? "Свернуть описание" : "Развернуть описание")
                }
                HStack(spacing: 16) {
                    if !summary.isEmpty {
                        Button(descriptionExpanded ? "Свернуть" : "Подробнее") { descriptionExpanded.toggle() }
                            .frame(minHeight: 44)
                    }
                    if let trailer {
                        if ["m3u8", "mp4", "mov"].contains(trailer.pathExtension.lowercased()) {
                            Button("Трейлер", systemImage: "film") {
                                play(MediaLink(title: "Трейлер", url: trailer.absoluteString), nil, [])
                            }
                            .frame(minHeight: 44)
                        } else {
                            Link(destination: trailer) { Label("Трейлер", systemImage: "film").frame(minHeight: 44) }
                        }
                    }
                }
                .buttonStyle(.plain)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(UXColor.accent)
            }
        } else if !detailsLoaded, item.stremio != nil {
            UXSkeleton(label: "Загрузка описания") {
                VStack(alignment: .leading, spacing: 7) {
                    UXSectionTitle(item.kind == .series || requiresEpisode ? "О сериале" : "О фильме")
                    Text("Описание произведения и его сюжета. Подробности о фильме или сериале появятся после загрузки карточки.")
                        .font(.body).lineSpacing(3).lineLimit(3).redacted(reason: .placeholder)
                    Text("Подробнее").font(.subheadline.weight(.medium)).redacted(reason: .placeholder)
                        .frame(minHeight: 44)
                }
            }
        }
    }

    private var currentResolution: Resolution? { resolution?.request == lookup ? resolution : nil }
    private var allVariants: [Variant] {
        currentResolution?.combined ?? (requiresEpisode ? episodeVariants : movieVariants)
    }
    private func localVariants(for request: Lookup) -> [Variant] {
        if requiresEpisode {
            if request.episodeID == selection.episode { return episodeVariants }
            guard let episode = request.episodeID.flatMap(navigation.episode) else { return [] }
            return Self.variantsForEpisode(episode)
        }
        return movieVariants
    }

    nonisolated private static func variantsForEpisode(_ episode: Episode) -> [Variant] {
        var seen = Set<MediaLink>()
        return episode.links.filter { seen.insert($0).inserted }.map {
            Variant(source: .track(episode.id.track), link: $0)
        }
    }
    private var filteredVariants: [Variant] {
        sourcePresentation?.visible ?? []
    }
    private var isResolving: Bool {
        !lookup.loaded || resolvingRequest == lookup || (lookup.needsResolution && currentResolution?.completed != true)
    }
    private var actionableVariant: Variant? {
        chosenVariant ?? automaticCandidate ?? bestVariant(in: filteredVariants.filter(\.isDirect))
    }
    private var automaticCandidate: Variant? {
        let available = filteredVariants.filter(\.isDirect)
        let saved = currentWatchRecord?.variant ?? (initialEpisode == selection.episode?.historyID ? initialVariant : nil)
        let remembered = saved ?? previousVariant?.preference ?? latestVariant
        if let match = remembered?.uniqueMatch(in: available, identifiedBy: { $0.preference }) { return match }
        if remembered != nil, isResolving { return nil }
        if let previous = previousVariant {
            let matchingVoice = available.filter { $0.group == previous.group && $0.voiceKey == previous.voiceKey }
            if let match = bestVariant(in: matchingVoice, matching: { $0.qualityKey == previous.qualityKey }) ??
                bestVariant(in: matchingVoice) {
                return match
            }
        }
        return bestVariant(in: available)
    }

    private func bestVariant(in variants: [Variant], matching: (Variant) -> Bool = { _ in true }) -> Variant? {
        let candidates = variants.filter(matching)
        let preferred = qualitySettings
        return candidates.min { a, b in
            if a.isDirect != b.isDirect { return a.isDirect }
            let qa = preferred.qualityRank(a.quality, source: a.source.label)
            let qb = preferred.qualityRank(b.quality, source: b.source.label)
            let sa = preferred.sourceRank(a.source.label), sb = preferred.sourceRank(b.source.label)
            if preferred.sourceSort == .source, sa != sb { return sa < sb }
            if qa != qb { return qa < qb }
            if sa != sb { return sa < sb }
            return a.group.label.localizedStandardCompare(b.group.label) == .orderedAscending
        }
    }

    private var streams: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                UXSectionTitle("Варианты просмотра")
                Spacer(minLength: 8)
                Button("Фильтр", systemImage: "slider.horizontal.3") { activeSheet = .quality }
                    .buttonStyle(.plain)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(UXColor.accent)
                    .frame(minHeight: 44)
            }
            if let unavailableContinuation, unavailableContinuation == selection.episode {
                Text("Та же версия серии недоступна или не определилась однозначно. Выбери вариант вручную.")
                    .font(.footnote).foregroundStyle(UXColor.muted)
                    .id("episode-continuation-options")
            }
            if allVariants.isEmpty && !isResolving && detailsLoaded {
                Text(requiresEpisode && selectedEpisode == nil
                     ? "Источники не предоставили список серий." : "Нет доступных вариантов просмотра.")
                     .font(.subheadline).foregroundStyle(UXColor.muted)
            }
            if let presentation = sourcePresentation {
                sourceGroups(presentation)
            }
            if sourcePresentation?.hasVisibleGroups == false && sourcePresentation?.hasFilteredGroups == true {
                Text("Найденные онлайн-версии скрыты фильтром качества.").font(.caption).foregroundStyle(UXColor.muted)
                Button("Показать все качества") { showUnfiltered = true }
                    .font(.subheadline.weight(.medium)).frame(minHeight: 44)
            } else if showUnfiltered {
                Button("Применить фильтр качества") { showUnfiltered = false }
                    .font(.subheadline.weight(.medium)).frame(minHeight: 44)
            }
            if (isResolving || !detailsLoaded) && (sourcePresentation?.hasVisibleGroups != true
                && sourcePresentation?.hasFilteredGroups != true && sourcePresentation?.waiting.isEmpty != false) {
                UXSkeleton(label: "Поиск вариантов просмотра") {
                    UXGroup {
                        ForEach(0..<3, id: \.self) { index in
                            if index > 0 { UXRule() }
                            HStack(spacing: 11) {
                                UXSkeletonBlock(radius: 10).frame(width: 34, height: 34)
                                VStack(alignment: .leading, spacing: 6) {
                                    UXSkeletonBlock().frame(width: 108, height: 12)
                                    UXSkeletonBlock().frame(width: 74, height: 9)
                                }
                                Spacer()
                                UXSkeletonBlock().frame(width: 8, height: 12)
                            }
                            .padding(.horizontal, 12).padding(.vertical, 9)
                            .frame(minHeight: 54)
                        }
                    }
                }
            }
            ForEach(unique(detailWarnings + (currentResolution?.warnings ?? [])), id: \.self) { warning in
                Text(warning).font(.footnote).foregroundStyle(UXColor.muted)
            }
        }
    }

    @ViewBuilder private func sourceGroups(_ presentation: DetailSourcePresentation) -> some View {
        let hasTorrents = presentation.torrentCount > 0 || presentation.waitingForTorrents
        if qualitySettings.sourceSort == .quality {
            if !presentation.preferred.isEmpty {
                UXGroup { sourceRows(presentation.preferred) }
            }
            if hasTorrents {
                UXGroup { torrentRow(presentation.torrentCount, loading: presentation.waitingForTorrents) }
            }
            if !presentation.alternate.isEmpty {
                if !presentation.preferred.isEmpty || presentation.torrentCount > 0 {
                    Text("Другие варианты".uppercased())
                        .font(.caption2.weight(.semibold)).tracking(0.8)
                        .foregroundStyle(UXColor.muted)
                        .padding(.top, 5)
                }
                UXGroup { sourceRows(presentation.alternate) }
            }
        } else if presentation.hasVisibleGroups || presentation.hasFilteredGroups || hasTorrents {
            UXGroup {
                sourceRows(presentation.beforeTorrents)
                torrentRow(presentation.torrentCount, loading: presentation.waitingForTorrents)
                sourceRows(presentation.afterTorrents)
            }
        }
        if !presentation.waiting.isEmpty {
            UXGroup { sourceRows(presentation.waiting) }
        }
    }

    private func prepareDownload(variant: Variant?) {
        let downloadables = allVariants.filter { DetailVariant.isDownloadable($0) }
        let initial = variant.flatMap { DetailVariant.isDownloadable($0) ? $0 : nil }
            ?? bestVariant(in: downloadables.filter(\.isDirect))
            ?? downloadables.first
        guard let initial else { return }
        let target = DownloadVariantSelection(initial: initial, currentEpisode: selectedEpisode,
                                              seasonEpisodes: selectedSeason?.episodes ?? [],
                                               seasonLabel: selectedSeason?.label)
        if activeSheet == nil {
            activeSheet = .download(target)
        } else {
            closeSheet { activeSheet = .download(target) }
        }
    }

    private func closeSheet(then action: @escaping () -> Void) {
        queuedAction = action
        activeSheet = nil
    }

    private func sourceRows(_ rows: [DetailSourcePresentation.Row]) -> some View {
        ForEach(rows) { row in
            if row.id != rows.first?.id { UXRule() }
            DetailSourceRow(title: row.group.label, subtitle: row.subtitle,
                             symbol: "play.fill", badge: row.badge, busy: row.busy) {
                activeSheet = .source(row.group)
            }
            .disabled(!row.available)
        }
    }

    @ViewBuilder private func torrentRow(_ count: Int, loading: Bool) -> some View {
        if count > 0 || loading {
            DetailSourceRow(title: "Торренты",
                            subtitle: count == 0 ? "Поиск раздач…" : "Раздач: \(count)",
                            symbol: "arrow.down.to.line", badge: nil, busy: loading) { activeSheet = .torrents }
                .disabled(count == 0)
        }
    }

    private func sourceSheet(_ group: DetailSourceGroup) -> some View {
        let candidates = allVariants.filter { !$0.isTorrent && $0.group == group }
        let selected = actionableVariant.flatMap { $0.group == group ? $0 : nil }
        let initial = selected ?? bestVariant(in: filteredVariants.filter { $0.group == group }) ?? bestVariant(in: candidates)
        return DetailSourceSheet(title: group.label,
                                 subtitle: [item.title, selectedEpisode?.label].compactMap { $0 }.joined(separator: " · "),
                                 candidates: DetailVariant.uniqueDisplayedStreams([initial].compactMap { $0 } + candidates),
                                 initial: initial,
                                 best: { bestVariant(in: $0) },
                                 onPlay: { variant in
                                     let episode = selectedEpisode
                                     chosenVariant = variant
                                     choseManually = true
                                     closeSheet { playSelected(variant, for: episode, among: allVariants) }
                                 },
                                 playTitle: { $0.link.opensExternally == true ? "Открыть ссылку" : "Смотреть · \($0.qualityLabel)" },
                                 playSymbol: { $0.link.opensExternally == true ? "arrow.up.right" : "play.fill" },
                                 onSelect: { variant in
                                     chosenVariant = variant
                                     choseManually = true
                                     continuation = nil
                                     unavailableContinuation = nil
                                     activeSheet = nil
                                 },
                                 onDownload: { prepareDownload(variant: $0) })
    }

    private var torrentSheet: some View {
        DetailTorrentSheet(
            variants: allVariants.filter(\.isTorrent),
            play: { variant in
                closeSheet { playSelected(variant, for: selectedEpisode, among: allVariants) }
            },
            onDownload: TorrentRuntime.isSupported ? { variant in
                prepareDownload(variant: variant)
            } : nil
        )
    }

    nonisolated private static func catalogVariants(for item: LibraryItem) async -> [Variant] {
        let studio = OpenCinemaSource.streams(for: item.id, episodeID: nil)
        var seen = Set<MediaLink>()
        if OpenCinemaSource.handles(item.id) {
            return (item.sources + studio).filter { seen.insert($0).inserted }.map {
                Variant(source: .track(.openCinema), link: $0)
            }
        }
        guard let kodik = item.kodik else { return item.sources.map { Variant(source: .catalog, link: $0) } }
        return item.sources.map { Variant(source: .track(.kodik(releaseID: kodik.providerID)), link: external($0)) }
    }

    private func unique<T: Hashable>(_ values: [T]) -> [T] {
        var seen = Set<T>()
        return values.filter { seen.insert($0).inserted }
    }

    nonisolated private static func external(_ link: MediaLink) -> MediaLink {
        var link = link
        link.opensExternally = true
        return link
    }

    private func playbackContext(for episode: Episode?, variant: Variant,
                                  preference: PlaybackVariantPreference?,
                                  variants: [Variant], transition: EpisodePlaybackTransition?) -> WatchContext {
        let metadata = playbackMetadata(in: variants)
        let subtitleVideo = subtitleReference(for: episode)
        let metadataLookup = playbackMetadataLookup(for: episode)
        guard let episode else {
            return WatchContext(item: item, episodeID: nil, episodeLabel: nil,
                                variant: preference, declaredQuality: variant.quality,
                                playerVariantMetadata: metadata,
                                liveAlternatives: liveAlternatives,
                                subtitleVideo: subtitleVideo, subtitleEndpoints: endpoints, metadataLookup: metadataLookup)
        }
        let neighbors = navigation.neighbors(of: episode.id)
        let choices: [PlayerEpisodeChoice] = {
            navigation.seasons(for: episode.id.track).flatMap { season -> [PlayerEpisodeChoice] in
                season.episodes.compactMap { ep in
                    guard let action = step(to: ep.id, from: episode.id) else { return nil }
                    return PlayerEpisodeChoice(
                        id: ep.id.historyID,
                        label: ep.label,
                        isCurrent: ep.id == episode.id,
                         select: { action(EpisodePlaybackTransition(preference: preference)) },
                         season: season.label,
                        number: ep.number,
                        name: ep.title,
                        selectWithVariant: action
                    )
                }
            }
        }()
        let previous = step(to: neighbors.previous, from: episode.id)
        let next = step(to: neighbors.next, from: episode.id)
        let prefetch: ((PlaybackVariantPreference) async -> Void)? = neighbors.next.map { target in
            { preference in await prefetchEpisode(target, after: episode.id, preference: preference) }
        }
        return WatchContext(item: item, episodeID: episode.id.historyID, episodeLabel: episode.historyLabel,
                             episodeChoices: choices,
                            variant: preference, declaredQuality: variant.quality,
                            playerVariantMetadata: metadata, previousEpisodeWithVariant: previous,
                              nextEpisodeWithVariant: next, liveAlternatives: liveAlternatives,
                              startingSpeed: transition?.speed, episodeRequest: transition?.request,
                              startingSubtitles: transition?.subtitles, startingAudio: transition?.audio,
                              fillsVideo: transition?.fillsVideo ?? false,
                                prefetchNext: prefetch, subtitleVideo: subtitleVideo, subtitleEndpoints: endpoints,
                                metadataLookup: metadataLookup)
    }

    private func playbackMetadataLookup(for episode: Episode?) -> PlaybackMetadataLookup? {
        let releaseScoped = PlaybackDiscoveryTarget.isReleaseCard(item)
        var local: PlaybackDiscoveryTarget.Episode?
        var displayed: PlaybackDiscoveryTarget.Episode?
        var tmdbOrder = false
        if let episode {
            guard let number = episode.number.flatMap(Int.init), number > 0 else { return nil }
            switch episode.id.track {
            case .catalog:
                tmdbOrder = !releaseScoped
                guard releaseScoped || item.catalogTMDBID != nil || Self.extractTMDBID(from: item.id) != nil else { return nil }
            case .aniLibria(let release):
                guard releaseScoped, item.aniLibriaIDs == [release] else { return nil }
            case .kodik(let release):
                guard releaseScoped, item.kodik?.providerID == release else { return nil }
            default:
                return nil
            }
            if let season = episode.season.flatMap(Int.init), season > 0 {
                displayed = .init(season: season, number: number)
            }
            if let season = episode.providerSeason.flatMap(Int.init) ?? displayed?.season, season > 0 {
                local = .init(season: season, number: number)
            }
            guard local != nil, displayed != nil else { return nil }
        } else if requiresEpisode || item.kind != .movie {
            return nil
        }
        return .init(item: item, imdbID: lookup(for: episode?.id).imdbID, local: local, displayed: displayed,
                     tmdbOrder: tmdbOrder, tmdbToken: tmdbToken)
    }

    private func subtitleReference(for episode: Episode?) -> StremioReference? {
        let request = lookup(for: episode?.id)
        if let reference = item.stremio,
           let id = requiresEpisode ? episode?.id.value(in: .stremio) : reference.itemID {
            let pattern = reference.type == "series" ? #"\A(?:tt[0-9]+:[0-9]+:[0-9]+|kitsu:[0-9]+:[0-9]+)\z"#
                : #"\A(?:tt[0-9]+|kitsu:[0-9]+)\z"#
            if id.range(of: pattern, options: .regularExpression) != nil,
               id == reference.itemID || id.hasPrefix(reference.itemID + ":") {
                return .init(type: reference.type, itemID: id)
            }
        }
        guard let imdb = request.imdbID, CatalogIdentity.imdbID(imdb) else { return nil }
        if !requiresEpisode { return .init(type: "movie", itemID: imdb) }
        guard !PlaybackDiscoveryTarget.isReleaseCard(item), item.anime != true,
              let episode, case .catalog = episode.id.track, let season = episode.season.flatMap(Int.init), season > 0,
              let number = episode.number.flatMap(Int.init), number > 0 else { return nil }
        return .init(type: "series", itemID: "\(imdb):\(season):\(number)")
    }

    private func prefetchEpisode(_ id: Episode.ID, after current: Episode.ID, preference: PlaybackVariantPreference) async {
        guard selection.episode == current, let episode = navigation.episode(id) else { return }
        let request = lookup(for: id)
        if localVariants(for: request).contains(where: { $0.preference == preference }) { return }
        if let cached = prefetchedEpisode, cached.request == request, cached.source == preference.source,
           Date().timeIntervalSince(cached.fetchedAt) < 45 { return }
        let matches = await variants(for: episode, source: preference.source)
        guard !Task.isCancelled, selection.episode == current, request == lookup(for: id),
              matches.contains(where: \.isDirect) else { return }
        prefetchedEpisode = PrefetchedEpisode(request: request, source: preference.source, variants: matches)
    }

    private func playableAlternatives(in variants: [Variant]) -> [MediaLink] {
        unique(variants.filter(\.isDirect).map(\.playbackLink))
    }

    private func playbackMetadata(in variants: [Variant]) -> [MediaLink: PlayerVariantMetadata] {
        let direct = unique(variants.filter(\.isDirect))
        let identified = direct.compactMap { variant in variant.preference.map { (preference: $0, variant: variant) } }
        let byPreference = Dictionary(grouping: identified, by: \.preference)
        let preferences = Dictionary(uniqueKeysWithValues: byPreference.values.compactMap { entries in
            entries.count == 1 ? entries.first.map { ($0.variant, $0.preference) } : nil
        })
        var result: [MediaLink: PlayerVariantMetadata] = [:]
        for entry in direct {
            let link = entry.playbackLink
            if result[link] == nil {
                result[link] = .init(source: link.sourceName ?? entry.group.label, preference: preferences[entry])
            }
        }
        return result
    }

    private func updateLiveAlternatives(_ variants: [Variant]) {
        liveAlternatives.update(playableAlternatives(in: variants), metadata: playbackMetadata(in: variants))
    }

    private func playSelected(_ variant: Variant, for episode: Episode?, among variants: [Variant],
                              transition: EpisodePlaybackTransition? = nil) {
        guard episode?.id == selection.episode, transition?.request?.isCancelled != true else { return }
        // Local links may be selected while other links are being resolved.
        // An explicit selection cancels any pending automatic step.
        continuation = nil
        unavailableContinuation = nil
        if !variant.isTorrent { chosenVariant = variant }
        // If the current stream itself shares this identity with another
        // option, a unique match in the next episode cannot disambiguate it.
        let preference = variant.preference.flatMap { candidate in
            candidate.uniqueMatch(in: variants, identifiedBy: { $0.preference }) == variant ? candidate : nil
        }
        let alternatives = playableAlternatives(in: variants)
        updateLiveAlternatives(variants)
        if variant.isDirect { launchingPlayback = true }
        play(variant.playbackLink, playbackContext(for: episode, variant: variant, preference: preference,
                                                    variants: variants, transition: transition), alternatives)
    }

    private func step(to target: Episode.ID?, from current: Episode.ID) -> ((EpisodePlaybackTransition) -> Void)? {
        guard let target else { return nil }
        return { transition in
            guard target != current, transition.request?.isCancelled != true else { return }
            if let request = transition.request {
                request.onCancel = { [weak request] in
                    if let request, continuation?.transition.request === request { continuation = nil }
                    if selection.episode != current {
                        selectEpisode(current)
                        startResolution(lookup)
                    }
                }
            }
            beginContinuation(to: target, transition: transition)
        }
    }

    private func beginContinuation(to target: Episode.ID, transition: EpisodePlaybackTransition) {
        selectEpisode(target)
        guard selection.episode == target else { return }
        continuation = Continuation(target: target, transition: transition)
        transition.request?.trace.mark(.sourceLookup)
        let request = lookup
        let warmed = prefetchedEpisode.flatMap { entry in
            entry.request == request && entry.source == transition.preference?.source &&
                Date().timeIntervalSince(entry.fetchedAt) < 45 ? entry : nil
        }
        prefetchedEpisode = nil
        continuePlayback(for: request, resolved: warmed?.variants ?? [], exactOnly: true)
        if request.needsResolution { startResolution(request, warmed: warmed) }
        else { continuePlayback(for: request, resolved: []) }
    }

    private func continuePlayback(for request: Lookup, resolved: [Variant], exactOnly: Bool = false) {
        guard request == lookup, let pending = continuation, request.episodeID == pending.target,
              pending.transition.request?.isCancelled != true,
              let episode = navigation.episode(pending.target) else { return }
        let variants = unique(episodeVariants + resolved)
        let available = variants.filter(\.isDirect)
        let exact = pending.transition.preference?.uniqueMatch(in: available, identifiedBy: { $0.preference })
        let equivalent = pending.transition.voice == nil ? [] : available.filter(pending.transition.permits)
        let preferred = exact ?? (equivalent.count == 1 ? equivalent.first : nil)
        if exactOnly {
            if let preferred { playSelected(preferred, for: episode, among: variants, transition: pending.transition) }
            return
        }
        continuation = nil
        let visible = DisplayQualityFilter.filterBySettings(available, settings: qualitySettings, source: { $0.source.label },
                                                            voice: \.voice, quality: \.quality, sourceIdentity: { $0.group.key })
        let fallback = pending.transition.voice.flatMap { _ in
            bestVariant(in: visible, matching: pending.transition.matchesVoiceAndSource)
        }
        if let match = preferred ?? fallback {
            playSelected(match, for: episode, among: variants, transition: pending.transition)
        } else if let episodeRequest = pending.transition.request, !available.isEmpty {
            let offered = visible.isEmpty ? available : visible
            episodeRequest.onUnavailable?(offered) { choice in
                guard offered.contains(choice) else { return }
                playSelected(choice, for: episode, among: variants, transition: pending.transition)
            }
        } else {
            if let episodeRequest = pending.transition.request {
                episodeRequest.trace.mark(.routeFailed)
                episodeRequest.onFailure?("Для этой серии нет доступного потока.")
                episodeRequest.cancel()
            } else {
                unavailableContinuation = pending.target
            }
        }
    }

    private struct MetadataCacheKey: Hashable {
        let endpoint: String
        let type: String
        let id: String
    }

    @MainActor private static var metadataCache: [MetadataCacheKey: (value: StremioMetadata, fetchedAt: Date)] = [:]

    @MainActor private func loadDetails() async {
        guard !detailsLoaded else { return }
        loadedSummary = MetadataTextCleaner.clean(item.overview)
        if initialMovieVariants == nil {
            let initial = await Self.catalogVariants(for: item)
            guard !Task.isCancelled else { return }
            initialMovieVariants = initial
            movieVariants = initial
        }
        var warnings: [String] = []
        if let reference = item.stremio {
            let imdb = reference.itemID.range(of: #"^tt[0-9]+$"#, options: .regularExpression) != nil
            for endpoint in reference.allowedEndpoints(endpoints) + (imdb && reference.isGlobal ? fallbackMetadata : []) {
                guard !Task.isCancelled else { return }
                let key = MetadataCacheKey(endpoint: endpoint.identity, type: reference.type, id: reference.itemID)
                if let entry = Self.metadataCache[key], Date().timeIntervalSince(entry.fetchedAt) < 600 {
                    metadata = entry.value
                    break
                }
                let source = StremioSource(session: session, endpoint: endpoint)
                do {
                    guard try await source.manifest().provides("meta", item: reference) else { continue }
                    let fetched = try await source.metadata(reference)
                    guard !Task.isCancelled else { return }
                    if Self.metadataCache.count >= 48,
                       let oldest = Self.metadataCache.min(by: { $0.value.fetchedAt < $1.value.fetchedAt })?.key {
                        Self.metadataCache.removeValue(forKey: oldest)
                    }
                    Self.metadataCache[key] = (fetched, Date())
                    metadata = fetched
                    break
                } catch {
                    warnings.append("\(endpoint.manifest.host ?? "Stremio"): карточка недоступна.")
                }
            }
        }
        if let description = metadata?.description, !description.isEmpty {
            loadedSummary = Self.preferredRussianText([tmdbDetails?.overview, loadedSummary, item.overview, description])
        }
        let stremioVideos = item.stremio?.type == "series" ? metadata?.videos ?? [] : []
        var episodes = stremioVideos.prefix(1500).map { video in
            Episode(id: .init(track: .stremio, value: video.id),
                    season: video.season.map { String($0) }, number: video.episode.map { String($0) },
                    title: video.title)
        }
        episodes += OpenCinemaSource.episodes(for: item.id).map { episode in
            Episode(id: .init(track: .openCinema, value: episode.id), season: String(episode.season),
                    number: String(episode.number), title: episode.title,
                    links: OpenCinemaSource.streams(for: item.id, episodeID: episode.id))
        }
        var standalone: [Variant] = []
        var kodik = item.kodik
        if let reference = kodik, reference.episodes.isEmpty, item.sources.isEmpty {
            let token = kodikToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if token.isEmpty {
                warnings.append("Чтобы загрузить сохранённую карточку Kodik, добавь токен во вкладке «Источники».")
            } else {
                do {
                    let source = KodikSource(session: session, token: token)
                    if let updated = try await source.item(id: reference.providerID), updated.id == item.id,
                       let exact = updated.kodik, exact.providerID == reference.providerID {
                        kodik = exact
                        let track = Track.kodik(releaseID: exact.providerID)
                         standalone += updated.sources.map { Variant(source: .track(track), link: Self.external($0)) }
                    } else {
                        warnings.append("Kodik: сохранённая карточка недоступна.")
                    }
                } catch {
                    warnings.append("Kodik: не удалось загрузить сохранённую карточку.")
                }
            }
        }
        if let kodik {
            let track = Track.kodik(releaseID: kodik.providerID)
            episodes += kodik.episodes.map { row in
                Episode(id: .init(track: track, value: row.id), season: row.season, number: row.episode,
                         title: row.title, links: [Self.external(row.link)])
            }
        }
        for release in (aniLibriaEnabled ? item.aniLibriaIDs ?? [] : []).prefix(3) {
            guard !Task.isCancelled else { return }
            let track = Track.aniLibria(release: release)
            do {
                let lineup = try await AniLibriaSource(session: session).episodeList(for: release)
                let entries = lineup.episodes
                if item.kind == .movie, entries.count == 1, let movie = entries.first {
                    standalone += movie.links.map { Variant(source: .track(track), link: $0) }
                } else {
                    episodes += entries.map { entry in
                        let ordinal = String(entry.ordinal)
                        let number = ordinal.hasSuffix(".0") ? String(ordinal.dropLast(2)) : ordinal
                        return Episode(id: .init(track: track, value: entry.id),
                                       season: String(lineup.season ?? 1), number: number,
                                       title: entry.name, links: entry.links)
                    }
                }
            } catch {
                warnings.append("AniLibria: список серий недоступен.")
            }
        }
        if let reference = item.personal {
            if let personalConnection = matchingPersonalConnection {
                if item.kind == .series {
                    do {
                        let source = PersonalLibrarySource(session: session, connection: personalConnection)
                        let rows = try await source.episodes(for: reference.itemID)
                        let track = Track.personal(provider: reference.provider, connection: reference.connectionID)
                        episodes += rows.map { row in
                            Episode(id: .init(track: track, value: row.id),
                                    season: row.season.map { String($0) }, number: row.number.map { String($0) },
                                    title: row.title)
                        }
                    } catch {
                        warnings.append("\(reference.provider.rawValue): список серий недоступен.")
                    }
                }
            } else {
                warnings.append("Подключи эту медиатеку \(reference.provider.rawValue) во вкладке «Источники».")
            }
        }
        var imdbCandidate: String? = {
            if let stremioID = item.stremio?.itemID,
               stremioID.range(of: #"^tt\d+$"#, options: .regularExpression) != nil {
                return stremioID
            }
            return nil
        }()
        if let tmdbID = item.catalogTMDBID ?? Self.extractTMDBID(from: item.id) {
            let tmdb = TMDBCatalog(session: session, token: tmdbToken)
            let needIMDb = (imdbCandidate == nil)
            let hasGlobalEpisodes = episodes.contains { $0.id.track == .stremio }
            let needSeasons = (item.kind == .series && !hasGlobalEpisodes && item.personal == nil)
            async let fetchedIMDb: String? = needIMDb ? tmdb.externalIMDbID(tmdbID: tmdbID, isSeries: item.kind == .series) : nil
            async let fetchedSeasons: [(season: Int, episodeCount: Int)] = needSeasons ? tmdb.tvSeasons(tmdbID: tmdbID) : []
            if needIMDb { imdbCandidate = await fetchedIMDb }
            if needSeasons {
                let seasons = await fetchedSeasons
                for s in seasons where s.episodeCount > 0 {
                    for ep in 1...min(s.episodeCount, 5_000) {
                        episodes.append(Episode(id: .init(track: .catalog(label: "Серии"), value: "\(s.season):\(ep)"),
                                                season: String(s.season), number: String(ep), title: nil))
                    }
                }
            }
        }
        if (item.kind == .series || item.anime == true), episodes.isEmpty,
           item.kind != .movie, let advertised = item.episodeCount, advertised > 0 {
            let count = min(advertised, 5_000)
            for ep in 1...count {
                episodes.append(Episode(id: .init(track: .catalog(label: "Серии"), value: "1:\(ep)"),
                                        season: "1", number: String(ep), title: nil))
            }
        }
        let lineup = await Self.prepareLineup(episodes, item: item)
        guard !Task.isCancelled else { return }
        resolvedIMDbID = imdbCandidate
        navigation = lineup
        let last = initialEpisode ?? watchRecords.first { $0.canResume && CatalogIdentity.matches($0.item, item) }?.episodeID
        let restored = lineup.initialSelection(historyID: last)
        select(restored.episode != nil ? restored : lineup.firstEpisode(for: lineup.tracks.first))
        movieVariants = unique((initialMovieVariants ?? []) + standalone)
        detailWarnings = warnings
        detailsLoaded = true
        startResolution(lookup)
    }

    nonisolated private static func prepareLineup(_ episodes: [Episode], item: LibraryItem) async -> EpisodeNavigation {
        EpisodeNavigation(episodes, item: item)
    }

    private static func extractTMDBID(from itemID: String) -> Int? {
        let parts = itemID.split(separator: ":")
        guard parts.count == 3, parts[0] == "tmdb", let id = Int(parts[2]) else { return nil }
        return id
    }

    private func startResolution(_ request: Lookup, warmed: PrefetchedEpisode? = nil) {
        guard taskedRequest != request else { return }
        cancelResolution()
        guard request.loaded, request.needsResolution else { return }
        let id = UUID()
        resolutionTaskID = id
        taskedRequest = request
        resolutionTask = Task { await refresh(request, id: id, warmed: warmed) }
    }

    private func cancelResolution() {
        resolutionTask?.cancel()
        resolutionTask = nil
        resolutionTaskID = nil
        taskedRequest = nil
        resolvingRequest = nil
    }

    private func refresh(_ request: Lookup, id: UUID, warmed: PrefetchedEpisode?) async {
        guard request == lookup, resolutionTaskID == id, !Task.isCancelled else { return }
        let trace = PlaybackStartupTrace()
        trace.mark(.sourceSearchStarted)
        if let cached = cachedResolutions.first(where: {
            $0.request == request && Date().timeIntervalSince($0.updatedAt) < 120
        }) {
            resolution = cached
            if !cached.combined.isEmpty { trace.mark(.sourceSearchFirst, count: cached.combined.count) }
            trace.mark(.sourceSearchFinished, count: cached.combined.count)
            continuePlayback(for: request, resolved: cached.variants)
            return
        }
        resolvingRequest = request
        let previous = resolution.flatMap { prior in
            prior.request.episodeID == request.episodeID && prior.request.onlineConfig == request.onlineConfig &&
                prior.request.imdbID == nil && request.imdbID != nil ? prior : nil
        }
        var results = unique((warmed?.variants ?? []) + (previous?.variants ?? []))
        var entries = unique(localVariants(for: request) + results)
        var seenResults = Set(results)
        var seenEntries: [DetailSourceGroup: Set<MediaLink>] = [:]
        entries = entries.filter { seenEntries[$0.group, default: []].insert($0.link).inserted }
        var observedSource = !entries.isEmpty
        if observedSource { trace.mark(.sourceSearchFirst, count: entries.count) }
        var problems: [String] = previous?.warnings ?? []
        var pendingSources = Set<DetailSourceGroup>()
        defer {
            if resolutionTaskID == id { resolvingRequest = nil }
        }

        let updates = resolutionUpdates(for: request, excludingSource: warmed?.source)
        let (batches, output) = AsyncStream<[ResolutionUpdate]>.makeStream()
        let batcher = ResolutionBatches(output: output)
        let producer = Task {
            for await update in updates {
                if Task.isCancelled { break }
                await batcher.append(update)
            }
            await batcher.finish(cancelled: Task.isCancelled)
        }
        defer { producer.cancel() }

        for await batch in batches {
            guard !Task.isCancelled, request == lookup, resolutionTaskID == id else { return }
            let previousPending = pendingSources
            let previousCount = entries.count
            let previousWarnings = problems.count
            for update in batch {
                switch update.phase {
                case .started: pendingSources.insert(update.source.group)
                case .finished: pendingSources.remove(update.source.group)
                case .result: break
                }
                for variant in update.variants {
                    if seenResults.insert(variant).inserted { results.append(variant) }
                    if seenEntries[variant.group, default: []].insert(variant.link).inserted { entries.append(variant) }
                }
                if let warning = update.warning, !problems.contains(warning) { problems.append(warning) }
            }
            if entries.count != previousCount || problems.count != previousWarnings || previousPending != pendingSources {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    resolution = Resolution(request: request, variants: results, combined: entries,
                                            warnings: problems, pending: pendingSources, completed: false)
                }
            }
            if !observedSource && !entries.isEmpty {
                observedSource = true
                trace.mark(.sourceSearchFirst, count: entries.count)
            }
            if let pending = continuation,
               pending.target == request.episodeID,
               let preference = pending.transition.preference,
               let match = preference.uniqueMatch(in: entries, identifiedBy: { $0.preference }),
               !pendingSources.contains(match.group) {
                continuePlayback(for: request, resolved: results)
            }
        }

        guard !Task.isCancelled, request == lookup, resolutionTaskID == id else { return }
        trace.mark(.sourceSearchFinished, count: entries.count)
        resolvingRequest = nil
        let completed = Resolution(request: request, variants: results, combined: entries,
                                   warnings: problems, pending: [], completed: true)
        resolution = completed
        if !results.isEmpty, problems.isEmpty {
            cachedResolutions = Array(([completed] + cachedResolutions.filter { $0.request != request }).prefix(6))
        }
        continuePlayback(for: request, resolved: results)
    }

    private func variants(for episode: Episode, source: PlaybackVariantPreference.Source) async -> [Variant] {
        let request = lookup(for: episode.id)
        var variants = localVariants(for: request).filter { $0.source.identity == source }
        for await update in resolutionUpdates(for: request, onlySource: source) {
            if Task.isCancelled { return [] }
            variants += update.variants
        }
        return unique(variants)
    }

    private func resolutionUpdates(for request: Lookup, onlySource: PlaybackVariantPreference.Source? = nil,
                                   excludingSource: PlaybackVariantPreference.Source? = nil) -> AsyncStream<ResolutionUpdate> {
        let episodeRequired = requiresEpisode
        let stremioTarget: (ref: StremioReference, videoID: String?)? = {
            if let reference = item.stremio, let stremioID = request.stremioID {
                return (reference,
                         request.episodeID == nil ? nil : stremioID)
            }
            if let imdb = request.imdbID, !PlaybackDiscoveryTarget.isReleaseCard(item),
               !(request.episodeID.map { if case .catalog = $0.track { true } else { false } } == true) {
                let type = requiresEpisode ? "series" : "movie"
                let ep = request.episodeID.flatMap(navigation.episode)
                let videoID: String? = ep.flatMap {
                    guard let e = $0.number.flatMap(Int.init) else { return nil }
                    let s = $0.season.flatMap(Int.init) ?? 1
                    return "\(imdb):\(s):\(e)"
                }
                if type == "movie" || videoID != nil {
                    return (StremioReference(type: type, itemID: imdb), videoID)
                }
            }
            return nil
        }()

        let selectedEpisode = request.episodeID.flatMap(navigation.episode)
        let seasonNum = selectedEpisode.flatMap { $0.season.flatMap(Int.init) ?? 1 }
        let providerSeason = selectedEpisode?.providerSeason.flatMap(Int.init) ?? seasonNum
        let episodeNum = selectedEpisode.flatMap { $0.number.flatMap(Int.init) }
        let tmdbOrder: Bool = {
            guard let track = selectedEpisode?.id.track, case .catalog = track else { return false }
            return !PlaybackDiscoveryTarget.isReleaseCard(item) && (item.catalogTMDBID != nil || Self.extractTMDBID(from: item.id) != nil)
        }()
        let onlineSource: String? = if case .online(let name) = onlySource { name } else { nil }
        let excludedOnline: String? = if case .online(let name) = excludingSource { name } else { nil }
        let runOnline = (onlySource == nil || onlineSource != nil) && (!requiresEpisode || episodeNum != nil)
        let torrentOnly = !runOnline && onlySource == nil && request.onlineConfig.jacRedEnabled
        let runID = UUID()
        let canMapAddons = request.mappedAddons &&
            (onlySource == nil || { if case .addon = onlySource { return true }; return false }())

        return AsyncStream { continuation in
            let worker = Task {
                let local = episodeNum.map { PlaybackDiscoveryTarget.Episode(season: providerSeason ?? 1, number: $0) }
                let global = episodeNum.map { PlaybackDiscoveryTarget.Episode(season: seasonNum ?? 1, number: $0) }
                let discovery = (runOnline || torrentOnly || canMapAddons) ? PlaybackDiscoveryWork(
                    item: item, imdbID: request.imdbID, local: local, displayed: global, tmdbOrder: tmdbOrder,
                    session: session, tmdbToken: tmdbToken, runID: runID
                ) : nil
                defer { discovery?.cancel() }
                await withTaskGroup(of: Void.self) { group in
                    if request.catalog, let resolveCatalogLinks, excludingSource != .catalog,
                       onlySource == nil || onlySource == .catalog {
                        continuation.yield(.init(source: .catalog, phase: .started))
                        group.addTask {
                            defer { continuation.yield(.init(source: .catalog, phase: .finished)) }
                            do {
                                let links = try await resolveCatalogLinks()
                                continuation.yield(.init(source: .catalog, phase: .result,
                                                         variants: links.map { Variant(source: .catalog, link: $0) }))
                            } catch {
                                continuation.yield(.init(source: .catalog, phase: .result, warning: "Каталог: не удалось обновить ссылки."))
                            }
                        }
                    }

                    if let personalItemID = request.personalID, let personalConnection = matchingPersonalConnection {
                        let track = Track.personal(provider: personalConnection.provider, connection: personalConnection.id)
                        let provider = VariantSource.track(track)
                        if excludingSource != provider.identity, onlySource == nil || onlySource == provider.identity {
                            continuation.yield(.init(source: provider, phase: .started))
                            group.addTask {
                                defer { continuation.yield(.init(source: provider, phase: .finished)) }
                                do {
                                    let source = PersonalLibrarySource(session: session, connection: personalConnection)
                                    let links = try await source.streams(for: personalItemID, episode: request.episodeID != nil)
                                    continuation.yield(.init(source: provider, phase: .result,
                                                             variants: links.map { Variant(source: provider, link: $0) },
                                                             warning: links.isEmpty ? "Нет версии для прямого воспроизведения на iOS." : nil))
                                } catch {
                                    continuation.yield(.init(source: provider, phase: .result,
                                                             warning: "\(provider.label): не удалось получить видео."))
                                }
                            }
                        }
                    }

                    if stremioTarget != nil || canMapAddons {
                        let directEndpoints = stremioTarget?.ref.allowedEndpoints(endpoints) ?? []
                        let allowed = canMapAddons ? endpoints : directEndpoints
                        for endpoint in allowed {
                            let host = endpoint.manifest.host ?? "Stremio"
                            let provider = VariantSource.addon(manifestDigest: endpoint.identity, name: host)
                            guard excludingSource != provider.identity, onlySource == nil || onlySource == provider.identity else { continue }
                            continuation.yield(.init(source: provider, phase: .started))
                            group.addTask {
                                let trace = SourceDiscoveryLog(id: runID, provider: host, item: item,
                                                               season: seasonNum, episode: episodeNum)
                                defer {
                                    let outcome = trace.finish()
                                     continuation.yield(.init(source: provider, phase: .finished,
                                                              warning: trace.warning(for: outcome)))
                                }
                                guard !Task.isCancelled else { return }
                                 let source = StremioSource(session: session, endpoint: endpoint)
                                 do {
                                     trace.attempt("manifest", host)
                                     let manifest = try await source.manifest()
                                     guard manifest.hasStreams else { trace.notApplicable(); return }
                                     let direct = directEndpoints.contains(endpoint) ? stremioTarget : nil
                                     let type = episodeRequired ? "series" : "movie"
                                     let supportsKitsu = manifest.providesExplicitPrefix("kitsu", type: type)
                                     var attemptedIDs = Set<String>()
                                     var returned = Set<MediaLink>()
                                     func tryTargets(_ targets: [(ref: StremioReference, videoID: String?)]) async {
                                         for target in targets {
                                            let streamID = target.videoID ?? target.ref.itemID
                                            let reference = StremioReference(type: target.ref.type, itemID: streamID)
                                             guard attemptedIDs.insert(streamID).inserted, !Task.isCancelled else { continue }
                                             guard manifest.provides("stream", item: reference) else {
                                                 trace.filter(1, reason: "manifest-type-or-id-prefix")
                                                 continue
                                             }
                                             trace.attempt("video", streamID)
                                             let links: [MediaLink]
                                             do {
                                                 links = try await SourceDiscoveryLog.$current.withValue(trace) {
                                                     try await source.streams(target.ref, videoID: target.videoID)
                                                 }
                                             }
                                             catch { trace.failure(error); continue }
                                             let fresh = links.filter { returned.insert($0).inserted }
                                             trace.filter(links.count - fresh.count, reason: "duplicate-rendition")
                                             trace.addLinks(fresh.count)
                                             if !fresh.isEmpty {
                                                let name = manifest.name.trimmingCharacters(in: .whitespacesAndNewlines)
                                                let label = name.isEmpty ? host : String(name.prefix(120))
                                                 let actual = VariantSource.addon(manifestDigest: endpoint.identity, name: label)
                                                 continuation.yield(.init(source: actual, phase: .result,
                                                                          variants: fresh.map { Variant(source: actual, link: $0) }))
                                             }
                                         }
                                     }
                                     if let direct { await tryTargets([direct]) }
                                     if canMapAddons, (direct?.ref.isGlobal != true || supportsKitsu),
                                        let plan = await discovery?.plan.value {
                                         let mapped = plan.subtitleVideos.compactMap { reference -> (StremioReference, String?)? in
                                             guard reference.type == type else { return nil }
                                             let isKitsu = reference.itemID.hasPrefix("kitsu:")
                                             guard !isKitsu || supportsKitsu else { return nil }
                                             return (reference, episodeRequired ? reference.itemID : nil)
                                         }
                                         await tryTargets(mapped)
                                     }
                                     if attemptedIDs.isEmpty { trace.missingIdentity() }
                                } catch {
                                    trace.failure(error)
                                }
                            }
                        }
                    }

                    if request.publicMedia, excludingSource != .publicMedia, onlySource == nil || onlySource == .publicMedia {
                        continuation.yield(.init(source: .publicMedia, phase: .started))
                        group.addTask {
                            defer { continuation.yield(.init(source: .publicMedia, phase: .finished)) }
                            guard !Task.isCancelled else { return }
                            do {
                                let links = try await PublicMediaSource(session: session).streams(for: item.id)
                                continuation.yield(.init(source: .publicMedia, phase: .result,
                                                         variants: links.map { Variant(source: .publicMedia, link: $0) }))
                            } catch {
                                continuation.yield(.init(source: .publicMedia, phase: .result, warning: "\(PublicMediaSource.name): видео недоступно."))
                            }
                        }
                    }

                    if runOnline || torrentOnly {
                        var config = request.onlineConfig
                        config.tmdbToken = tmdbToken
                        let resolver = OnlineResolver(session: session, config: config)
                        let currentItem = item
                        let imdbID = request.imdbID
                        group.addTask {
                            for await entry in resolver.streamResolve(for: currentItem, imdbID: imdbID, season: providerSeason,
                                                                      episode: episodeNum,
                                                                      onlySource: torrentOnly ? "JacRed (Торренты)" : onlineSource,
                                                                       displayedSeason: seasonNum, excludingSource: excludedOnline,
                                                                       tmdbOrder: tmdbOrder, discovery: discovery, runID: runID) {
                                if Task.isCancelled { break }
                                let source = VariantSource.online(name: entry.sourceName)
                                continuation.yield(.init(source: source, phase: entry.phase,
                                                         variants: entry.links.map { Variant(source: source, link: $0) },
                                                         warning: entry.warning))
                            }
                        }
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                worker.cancel()
            }
        }
    }
}
