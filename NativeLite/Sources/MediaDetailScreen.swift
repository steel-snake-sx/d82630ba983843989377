import SwiftUI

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

    private typealias Episode = EpisodeNavigation.Episode
    private typealias Track = EpisodeNavigation.Track
    private typealias Season = EpisodeNavigation.Season

    @AppStorage(DisplayQualitySettings.storageKey) private var qualityFilterData = Data()
    @State private var metadata: StremioMetadata?
    @State private var resolvedIMDbID: String?
    @State private var navigation = EpisodeNavigation()
    @State private var selection = EpisodeNavigation.Selection()
    @State private var movieVariants: [Variant] = []
    @State private var detailsLoaded = false
    @State private var detailWarnings: [String] = []
    @State private var resolution: Resolution?
    @State private var resolvingRequest: Lookup?
    @State private var filters = Filters()
    @State private var continuation: Continuation?
    @State private var unavailableContinuation: Episode.ID?
    @State private var showingHistoryChoice = true
    @State private var downloadTarget: DownloadVariantSelection?
    @State private var downloadNotice: String?

    private enum VariantSource: Hashable {
        case catalog
        case track(Track)
        case addon(manifestDigest: String, name: String)
        case publicMedia
        case online(name: String)

        var label: String {
            switch self {
            case .catalog: return "Каталог"
            case .track(let track): return track.label
            case .addon(_, let name): return name
            case .publicMedia: return PublicMediaSource.name
            case .online(let name): return name
            }
        }

        var identity: PlaybackVariantPreference.Source {
            switch self {
            case .catalog: return .catalog
            case .track(let track): return .track(track)
            case .addon(let digest, _): return .addon(manifestDigest: digest)
            case .publicMedia: return .publicMedia
            case .online(let name): return .online(name: name)
            }
        }
    }

    private struct Variant: Hashable, Identifiable {
        let source: VariantSource
        let link: MediaLink
        var id: Self { self }
        var voice: String? { PlaybackVariantPreference.nonempty(link.voice) }
        var quality: String? { StreamQuality.declaredLabel(for: link) }
        var preference: PlaybackVariantPreference? {
            .init(source: source.identity, link: link, continuityID: link.continuityID)
        }
    }

    private struct Continuation {
        let target: Episode.ID
        let preference: PlaybackVariantPreference?
    }

    private struct Filters {
        var source: VariantSource?
        var voice: String?
        var quality: String?
    }

    private struct Lookup: Equatable {
        let loaded: Bool
        let episodeID: Episode.ID?
        let stremioID: String?
        let personalID: String?
        let publicMedia: Bool
        let catalog: Bool
        let imdbID: String?
        let onlineConfig: OnlineResolver.Configuration
        var needsResolution: Bool {
            stremioID != nil || personalID != nil || publicMedia || catalog
                || onlineConfig.cdnVideoHubEnabled || onlineConfig.collapsEnabled
                || onlineConfig.hdRezkaEnabled || onlineConfig.filmixEnabled
                || onlineConfig.anixartKodikEnabled || onlineConfig.aniLibriaEnabled
                || !onlineConfig.kodikToken.isEmpty || imdbID != nil
        }
    }

    private struct Resolution {
        let request: Lookup
        let variants: [Variant]
        let warnings: [String]
    }

    private var requiresEpisode: Bool {
        !navigation.tracks.isEmpty || item.kodik?.episodes.isEmpty == false || item.stremio?.type == "series"
            || (item.kind == .series && (item.personal != nil || OpenCinemaSource.handles(item.id)))
    }

    private var matchingPersonalConnection: PersonalConnection? {
        guard let personalConnection, let reference = item.personal,
              reference.provider == personalConnection.provider,
              reference.connectionID == personalConnection.id else { return nil }
        return personalConnection
    }

    private var lookup: Lookup {
        let stremioID: String? = item.stremio.flatMap { reference in
            guard !reference.allowedEndpoints(endpoints).isEmpty else { return nil }
            if !requiresEpisode { return reference.itemID }
            return reference.type == "series" ? selection.episode?.value(in: .stremio) : nil
        }
        let personalID: String? = matchingPersonalConnection.flatMap { connection in
            if !requiresEpisode { return item.personal?.itemID }
            guard item.kind == .series else { return nil }
            return selection.episode?.value(in: .personal(provider: connection.provider, connection: connection.id))
        }
        return Lookup(loaded: detailsLoaded, episodeID: selection.episode, stremioID: stremioID, personalID: personalID,
                      publicMedia: !requiresEpisode && PublicMediaSource.handles(item.id),
                      catalog: !requiresEpisode && item.sources.isEmpty && resolveCatalogLinks != nil,
                      imdbID: resolvedIMDbID,
                      onlineConfig: onlineConfig)
    }

    var body: some View {
        let request = lookup
        ScrollViewReader { scroll in
            List {
                header
                episodeSelector
                streams(for: request)
                catalogArtwork
                let summary = MetadataTextCleaner.clean(metadata?.description ?? item.overview)
                if !summary.isEmpty {
                    Section("Описание") {
                        Text(summary).font(.subheadline).lineSpacing(4)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .onChange(of: unavailableContinuation) { _, target in
                if target != nil {
                    withAnimation { scroll.scrollTo("episode-continuation-options", anchor: .top) }
                }
            }
        }
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadDetails() }
        .task(id: request) { await refresh(request) }
        .sheet(item: $downloadTarget) { target in
            BatchDownloadSheet(
                item: item,
                posterURL: metadata?.poster ?? item.poster,
                selection: target,
                imdbID: resolvedIMDbID,
                onlineConfig: onlineConfig,
                session: session,
                onCompleteNotice: { message in
                    downloadNotice = message
                }
            )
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
        if !navigation.tracks.isEmpty {
            Section("Сезоны и эпизоды") {
                if navigation.tracks.count > 1 {
                    Picker("Источник серий", selection: Binding(get: { selection.track }, set: {
                        select(navigation.selection(for: $0))
                    })) {
                        Text("Выбери источник").tag(nil as Track?)
                        ForEach(navigation.tracks, id: \.self) { track in
                            Text(track.label).tag(Optional(track))
                        }
                    }
                }
                if let track = selection.track {
                    let seasons = navigation.seasons(for: track)
                    if seasons.count > 1 {
                        Picker("Сезон", selection: Binding(get: { selection.season }, set: {
                            select(.init(track: track, season: $0))
                        })) {
                            Text("Выбери сезон").tag(nil as Season.ID?)
                            ForEach(seasons) { season in
                                Text(season.label).tag(Optional(season.id))
                            }
                        }
                    } else if let key = seasons.first?.id.key {
                        LabeledContent("Сезон", value: key)
                    }
                    if let season = seasons.first(where: { $0.id == selection.season }) {
                        Picker("Серия", selection: Binding(get: { selection.episode }, set: selectEpisode)) {
                            Text("Выбери серию").tag(nil as Episode.ID?)
                            ForEach(season.choices) { choice in
                                Text(choice.label).tag(Optional(choice.id))
                            }
                        }
                        .pickerStyle(.navigationLink)
                    }
                }
                if let id = selection.episode {
                    let neighbors = navigation.neighbors(of: id)
                    HStack {
                        Button { selectEpisode(neighbors.previous) } label: {
                            Label("Предыдущая", systemImage: "chevron.backward")
                        }
                        .accessibilityLabel("Предыдущая серия")
                        .disabled(neighbors.previous == nil)
                        Spacer()
                        Button { selectEpisode(neighbors.next) } label: {
                            Label("Следующая", systemImage: "chevron.forward")
                        }
                        .accessibilityLabel("Следующая серия")
                        .disabled(neighbors.next == nil)
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    private func select(_ target: EpisodeNavigation.Selection) {
        guard selection != target else { return }
        filters = Filters()
        resolution = nil
        resolvingRequest = nil
        continuation = nil
        unavailableContinuation = nil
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

    private var header: some View {
        let poster = matchingPersonalConnection.flatMap { connection in
            item.personal.map { reference in
                PersonalArtwork(source: PersonalLibrarySource(session: session, connection: connection), itemID: reference.itemID)
            }
        }
        return HStack(alignment: .top, spacing: 16) {
            LitePoster(address: metadata?.poster ?? item.poster, artwork: poster).frame(width: 96)
            VStack(alignment: .leading, spacing: 8) {
                Text(item.title).font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                if let original = PlaybackVariantPreference.nonempty(item.originalTitle),
                   original.compare(item.title, options: [.caseInsensitive, .diacriticInsensitive]) != .orderedSame {
                    Text(original).font(.subheadline).foregroundStyle(.secondary)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { metadataBadges }
                    VStack(alignment: .leading, spacing: 4) { metadataBadges }
                }
                let genres = unique((item.genres ?? []).compactMap(PlaybackVariantPreference.nonempty))
                if !genres.isEmpty {
                    Text(genres.prefix(8).joined(separator: " · ")).font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button {
                    var copy = item
                    copy.poster = (metadata?.poster ?? item.poster).flatMap { httpsURL($0)?.absoluteString }
                    copy.overview = MetadataTextCleaner.clean(metadata?.description ?? item.overview)
                    copy.trailer = metadata?.trailerURL ?? item.trailer
                    toggleSaved(copy)
                } label: {
                    Label(isSaved ? "В моём списке" : "В мой список", systemImage: isSaved ? "bookmark.fill" : "bookmark")
                }
                .buttonStyle(.borderless)
                if let trailer = (metadata?.trailerURL ?? item.trailer).flatMap(httpsURL) {
                    if ["m3u8", "mp4", "mov"].contains(trailer.pathExtension.lowercased()) {
                        Button("Смотреть трейлер") {
                            play(MediaLink(title: "Трейлер", url: trailer.absoluteString), nil, [])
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

    @ViewBuilder private var metadataBadges: some View {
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
    }

    @ViewBuilder private var catalogArtwork: some View {
        // Keep artwork below playback choices, as in the donor detail card.
        if let backdrop = item.backdrop.flatMap(httpsURL),
           backdrop != (metadata?.poster ?? item.poster).flatMap(httpsURL) {
            AsyncImage(url: backdrop) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().aspectRatio(contentMode: .fit).frame(maxWidth: .infinity)
                        .clipShape(.rect(cornerRadius: 12))
                case .failure:
                    Image(systemName: "photo").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 90)
                default:
                    Color.clear.frame(height: 90)
                }
            }
            .accessibilityHidden(true)
        }
    }

    private func streams(for request: Lookup) -> some View {
        let episode = request.episodeID.flatMap(navigation.episode)
        let current = resolution?.request == request ? resolution : nil
        let activeResolving = resolvingRequest == request
        let local: [Variant] = requiresEpisode
            ? episode.map { entry in entry.links.map { Variant(source: .track(entry.id.track), link: $0) } } ?? []
            : catalogVariants + movieVariants
        var seen = Set<Variant>()
        let allVariants = (local + (current?.variants ?? [])).filter { seen.insert($0).inserted }
        let busy = !request.loaded || (request.needsResolution && current == nil)
        let stillLoadingMore = request.loaded && request.needsResolution && activeResolving && !allVariants.isEmpty
        let qualitySettings = (try? JSONDecoder().decode(DisplayQualitySettings.self, from: qualityFilterData))
            ?? DisplayQualitySettings.load()
        let variants = DisplayQualityFilter.apply(
            allVariants,
            settings: qualitySettings,
            source: { $0.source.label },
            voice: { $0.voice },
            quality: { $0.quality },
            url: { $0.link.url }
        )
        let sources = unique(variants.map(\.source))
        let duplicateLabels = Dictionary(grouping: sources, by: \.label)
        let sourceLabels = Dictionary(uniqueKeysWithValues: sources.enumerated().map { index, source in
            (source, (duplicateLabels[source.label]?.count ?? 0) > 1 ? "\(source.label) (\(index + 1))" : source.label)
        })
        let visible = variants.filter {
            (filters.source == nil || $0.source == filters.source)
                && (filters.voice == nil || $0.voice == filters.voice)
                && (filters.quality == nil || $0.quality == filters.quality)
        }
        let savedChoice = showingHistoryChoice && initialEpisode == request.episodeID?.historyID
            && (!requiresEpisode || episode != nil) ? initialVariant : nil
        return Section("Смотреть") {
            if busy {
                ProgressView("Поиск вариантов просмотра…")
            } else if stillLoadingMore {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Поиск других источников…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let unavailableContinuation, unavailableContinuation == request.episodeID {
                Text("Та же версия серии недоступна или не определилась однозначно. Выбери вариант вручную.")
                    .foregroundStyle(.secondary)
                    .id("episode-continuation-options")
            }
            if !busy, let savedChoice {
                if let match = savedChoice.uniqueMatch(in: allVariants, identifiedBy: { $0.preference }) {
                    Button {
                        playSelected(match, for: episode, among: allVariants)
                    } label: {
                        Label("Открыть сохранённый вариант", systemImage: "play.circle")
                    }
                } else if !activeResolving {
                    Text("Сохранённый вариант недоступен или не определился однозначно.")
                        .foregroundStyle(.secondary)
                }
            }
            if allVariants.isEmpty && !busy && !activeResolving {
                Text(!navigation.tracks.isEmpty && episode == nil
                     ? "Выбери серию, чтобы увидеть источники." : "Нет доступных вариантов просмотра.")
                     .foregroundStyle(.secondary)
            } else if variants.isEmpty && !allVariants.isEmpty && !busy {
                Text("Все найденные варианты (\(allVariants.count)) скрыты фильтром «Отображаемое качество».")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Показать все качества для этого списка") {
                    var copy = DisplayQualitySettings.load()
                    copy.showAll = true
                    if let encoded = try? JSONEncoder().encode(copy) {
                        qualityFilterData = encoded
                    }
                    copy.save()
                }
            }
            variantFilters(for: variants, sources: sources, sourceLabels: sourceLabels)
            if !variants.isEmpty && visible.isEmpty {
                Text("Нет вариантов для выбранных фильтров.").foregroundStyle(.secondary)
                Button("Сбросить фильтры") { filters = Filters() }
            }
            ForEach(visible) { variant in
                let label = sourceLabels[variant.source] ?? variant.source.label
                let isDownloadable = isStreamDownloadable(variant.link)
                StreamRow(
                    link: variant.link,
                    sourceLabel: label,
                    session: session,
                    onDownload: isDownloadable ? {
                        prepareDownload(variant: variant, sourceLabel: label, episode: episode)
                    } : nil
                ) { _ in
                    playSelected(variant, for: episode, among: allVariants)
                }
            }
            ForEach(Array((detailWarnings + (current?.warnings ?? [])).enumerated()), id: \.offset) { entry in
                Text(entry.element).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func isStreamDownloadable(_ link: MediaLink) -> Bool {
        guard link.opensExternally != true else { return false }
        guard case .stream? = try? PlaybackLocation(link.url) else { return false }
        return true
    }

    private func prepareDownload(variant: Variant, sourceLabel: String, episode: Episode?) {
        let seasonEpisodes: [Episode] = {
            guard let track = selection.track else { return [] }
            let seasons = navigation.seasons(for: track)
            if let s = seasons.first(where: { $0.id == selection.season }) {
                return s.episodes
            }
            return seasons.first?.episodes ?? []
        }()
        let voiceLabel = variant.voice ?? variant.link.title
        let qualityLabel = variant.quality ?? "Авто"
        let epNum = episode.flatMap { $0.number.flatMap(Int.init) }
        let sNum = episode.flatMap { $0.season.flatMap(Int.init) } ?? selection.season?.number
        downloadTarget = DownloadVariantSelection(
            sourceName: sourceLabel,
            voice: voiceLabel,
            quality: qualityLabel,
            link: variant.link,
            seasonNumber: sNum,
            currentEpisodeNumber: epNum,
            episodeTitle: episode?.title,
            seasonEpisodes: seasonEpisodes
        )
    }

    private var catalogVariants: [Variant] {
        let studio = OpenCinemaSource.streams(for: item.id, episodeID: nil)
        if OpenCinemaSource.handles(item.id) {
            return (item.sources + studio).map { Variant(source: .track(.openCinema), link: $0) }
        }
        guard let kodik = item.kodik else { return item.sources.map { Variant(source: .catalog, link: $0) } }
        return item.sources.map { Variant(source: .track(.kodik(releaseID: kodik.providerID)), link: external($0)) }
    }

    @ViewBuilder private func variantFilters(for variants: [Variant], sources: [VariantSource],
                                            sourceLabels: [VariantSource: String]) -> some View {
        let voices = unique(variants.compactMap(\.voice))
        let qualities = unique(variants.compactMap(\.quality))
        if sources.count > 1 {
            Picker("Источник видео", selection: $filters.source) {
                Text("Все").tag(nil as VariantSource?)
                ForEach(sources, id: \.self) { source in
                    Text(sourceLabels[source] ?? source.label).tag(Optional(source))
                }
            }
        }
        if Set(variants.map(\.voice)).count > 1 {
            Picker("Озвучка", selection: $filters.voice) {
                Text("Все").tag(nil as String?)
                ForEach(voices, id: \.self) { Text($0).tag(Optional($0)) }
            }
        }
        if Set(variants.map(\.quality)).count > 1 {
            Picker("Качество", selection: $filters.quality) {
                Text("Все").tag(nil as String?)
                ForEach(qualities, id: \.self) { Text($0).tag(Optional($0)) }
            }
        }
    }

    private func unique<T: Hashable>(_ values: [T]) -> [T] {
        var seen = Set<T>()
        return values.filter { seen.insert($0).inserted }
    }

    private func external(_ link: MediaLink) -> MediaLink {
        var link = link
        link.opensExternally = true
        return link
    }

    private func playbackContext(for episode: Episode?, variant: Variant,
                                 preference: PlaybackVariantPreference?) -> WatchContext {
        guard let episode else {
            return WatchContext(item: item, episodeID: nil, episodeLabel: nil,
                                variant: preference, declaredQuality: variant.quality)
        }
        let neighbors = navigation.neighbors(of: episode.id)
        let choices: [PlayerEpisodeChoice] = {
            guard let track = selection.track,
                  let season = navigation.seasons(for: track).first(where: { $0.id == selection.season })
                    ?? navigation.seasons(for: track).first else {
                return []
            }
            return season.episodes.compactMap { ep in
                guard let action = step(to: ep.id, from: episode.id, preference: preference) else { return nil }
                return PlayerEpisodeChoice(
                    id: ep.id.historyID,
                    label: ep.label,
                    isCurrent: ep.id == episode.id,
                    select: action
                )
            }
        }()
        return WatchContext(item: item, episodeID: episode.id.historyID, episodeLabel: episode.historyLabel,
                            previousEpisode: step(to: neighbors.previous, from: episode.id, preference: preference),
                            nextEpisode: step(to: neighbors.next, from: episode.id, preference: preference),
                            episodeChoices: choices,
                            variant: preference, declaredQuality: variant.quality)
    }

    private func playSelected(_ variant: Variant, for episode: Episode?, among variants: [Variant]) {
        guard episode?.id == selection.episode else { return }
        // Local links may be selected while other links are being resolved.
        // An explicit selection cancels any pending automatic step.
        continuation = nil
        unavailableContinuation = nil
        showingHistoryChoice = false
        // If the current stream itself shares this identity with another
        // option, a unique match in the next episode cannot disambiguate it.
        let preference = variant.preference.flatMap { candidate in
            candidate.uniqueMatch(in: variants, identifiedBy: { $0.preference }) == variant ? candidate : nil
        }
        let playableAlternatives = variants.map(\.link).filter { $0.opensExternally != true }
        play(variant.link, playbackContext(for: episode, variant: variant, preference: preference), playableAlternatives)
    }

    private func step(to target: Episode.ID?, from current: Episode.ID,
                      preference: PlaybackVariantPreference?) -> (() -> Void)? {
        guard let target else { return nil }
        return {
            guard selection.episode == current else { return }
            selectEpisode(target)
            guard selection.episode == target else { return }
            continuation = Continuation(target: target, preference: preference)
            let request = lookup
            if !request.needsResolution { continuePlayback(for: request, resolved: []) }
        }
    }

    private func continuePlayback(for request: Lookup, resolved: [Variant]) {
        guard request == lookup, let pending = continuation, request.episodeID == pending.target,
              let episode = navigation.episode(pending.target) else { return }
        continuation = nil
        let local = episode.links.map { Variant(source: .track(episode.id.track), link: $0) }
        let variants = local + resolved
        guard let match = pending.preference?.uniqueMatch(in: variants, identifiedBy: { $0.preference }) else {
            unavailableContinuation = pending.target
            return
        }
        playSelected(match, for: episode, among: variants)
    }

    @MainActor private func loadDetails() async {
        guard !detailsLoaded else { return }
        var warnings: [String] = []
        if let reference = item.stremio {
            let imdb = reference.itemID.range(of: #"^tt[0-9]+$"#, options: .regularExpression) != nil
            for endpoint in reference.allowedEndpoints(endpoints) + (imdb && reference.isGlobal ? fallbackMetadata : []) {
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
                        standalone += updated.sources.map { Variant(source: .track(track), link: external($0)) }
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
                        title: row.title, links: [external(row.link)])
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
                for s in seasons {
                    for ep in 1...min(s.episodeCount, 200) {
                        episodes.append(Episode(id: .init(track: .catalog(label: "Серии"), value: "\(s.season):\(ep)"),
                                                season: String(s.season), number: String(ep), title: nil))
                    }
                }
            }
        }
        if item.kind == .series || item.anime == true, episodes.isEmpty,
           item.kind != .movie {
            let count = min(max(item.episodeCount ?? 12, 1), 300)
            for ep in 1...count {
                episodes.append(Episode(id: .init(track: .catalog(label: "Серии"), value: "1:\(ep)"),
                                        season: "1", number: String(ep), title: nil))
            }
        }
        guard !Task.isCancelled else { return }
        resolvedIMDbID = imdbCandidate
        let lineup = EpisodeNavigation(episodes)
        navigation = lineup
        select(lineup.initialSelection(historyID: initialEpisode))
        movieVariants = standalone
        detailWarnings = warnings
        detailsLoaded = true
    }

    private static func extractTMDBID(from itemID: String) -> Int? {
        let parts = itemID.split(separator: ":")
        guard parts.count == 3, parts[0] == "tmdb", let id = Int(parts[2]) else { return nil }
        return id
    }

    @MainActor private func refresh(_ request: Lookup) async {
        guard request.loaded, request.needsResolution, request == lookup, !Task.isCancelled else { return }
        resolvingRequest = request
        var results: [Variant] = []
        var problems: [String] = []

        let stremioTarget: (ref: StremioReference, videoID: String?)? = {
            if let reference = item.stremio, let stremioID = request.stremioID {
                return (StremioReference(type: reference.type, itemID: stremioID, scope: reference.scope),
                        request.episodeID == nil ? nil : stremioID)
            }
            if let imdb = request.imdbID {
                let type = item.kind == .series ? "series" : "movie"
                let ep = request.episodeID.flatMap(navigation.episode)
                let videoID: String? = ep.flatMap {
                    guard let e = $0.number.flatMap(Int.init) else { return nil }
                    let local = $0.season.flatMap(Int.init) ?? 1
                    let s = TitleMatching.effectiveSeason(for: item, selectedSeason: local) ?? local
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
        let episodeNum = selectedEpisode.flatMap { $0.number.flatMap(Int.init) }
        let runOnline = !requiresEpisode || episodeNum != nil

        let updates = AsyncStream<([Variant], String?)> { continuation in
            let worker = Task {
                await withTaskGroup(of: Void.self) { group in
                    if request.catalog, let resolveCatalogLinks {
                        group.addTask {
                            do {
                                let links = try await resolveCatalogLinks()
                                continuation.yield((links.map { Variant(source: .catalog, link: $0) }, nil))
                            } catch {
                                continuation.yield(([], "Каталог: не удалось обновить ссылки."))
                            }
                        }
                    }

                    if let personalItemID = request.personalID, let personalConnection = matchingPersonalConnection {
                        group.addTask {
                            do {
                                let source = PersonalLibrarySource(session: session, connection: personalConnection)
                                let links = try await source.streams(for: personalItemID, episode: request.episodeID != nil)
                                let track = Track.personal(provider: personalConnection.provider, connection: personalConnection.id)
                                continuation.yield((
                                    links.map { Variant(source: .track(track), link: $0) },
                                    links.isEmpty ? "Нет версии для прямого воспроизведения на iOS." : nil
                                ))
                            } catch {
                                continuation.yield(([], "\(personalConnection.provider.rawValue): не удалось получить видео."))
                            }
                        }
                    }

                    if let target = stremioTarget {
                        let streamReference = StremioReference(type: target.ref.type, itemID: target.videoID ?? target.ref.itemID)
                        for endpoint in target.ref.allowedEndpoints(endpoints) {
                            group.addTask {
                                guard !Task.isCancelled else { return }
                                let source = StremioSource(session: session, endpoint: endpoint)
                                do {
                                    let manifest = try await source.manifest()
                                    if manifest.provides("stream", item: streamReference) {
                                        let links = try await source.streams(target.ref, videoID: target.videoID)
                                        let name = manifest.name.trimmingCharacters(in: .whitespacesAndNewlines)
                                        let label = name.isEmpty ? endpoint.manifest.host ?? "Stremio" : String(name.prefix(120))
                                        continuation.yield((
                                            links.map { Variant(source: .addon(manifestDigest: endpoint.identity, name: label), link: $0) },
                                            nil
                                        ))
                                    }
                                } catch {
                                    continuation.yield(([], "\(endpoint.manifest.host ?? "Stremio"): источник недоступен."))
                                }
                            }
                        }
                    }

                    if request.publicMedia {
                        group.addTask {
                            guard !Task.isCancelled else { return }
                            do {
                                let links = try await PublicMediaSource(session: session).streams(for: item.id)
                                continuation.yield((links.map { Variant(source: .publicMedia, link: $0) }, nil))
                            } catch {
                                continuation.yield(([], "\(PublicMediaSource.name): видео недоступно."))
                            }
                        }
                    }

                    if runOnline {
                        let resolver = OnlineResolver(session: session, config: request.onlineConfig)
                        let currentItem = item
                        let imdbID = request.imdbID
                        group.addTask {
                            for await entry in resolver.streamResolve(for: currentItem, imdbID: imdbID, season: seasonNum, episode: episodeNum) {
                                if Task.isCancelled { break }
                                let variants = entry.links.map { Variant(source: .online(name: entry.sourceName), link: $0) }
                                continuation.yield((variants, entry.warning))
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

        for await (batch, warning) in updates {
            guard !Task.isCancelled, request == lookup else { return }
            guard !batch.isEmpty || warning != nil else { continue }
            results += batch
            if let warning, !problems.contains(warning) { problems.append(warning) }
            resolution = Resolution(request: request, variants: results, warnings: problems)
            if let pending = continuation,
               pending.target == request.episodeID,
               pending.preference?.uniqueMatch(in: results, identifiedBy: { $0.preference }) != nil {
                continuePlayback(for: request, resolved: results)
            }
        }

        guard !Task.isCancelled, request == lookup else { return }
        if resolvingRequest == request {
            resolvingRequest = nil
        }
        resolution = Resolution(request: request, variants: results, warnings: problems)
        continuePlayback(for: request, resolved: results)
    }
}

private struct StreamRow: View {
    let link: MediaLink
    let sourceLabel: String
    let session: URLSession
    var onDownload: (() -> Void)? = nil
    let play: (MediaLink) -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if link.opensExternally == true {
                    if let url = httpsURL(link.url) {
                        Link("\(link.title) ↗", destination: url)
                    } else {
                        Text("Ссылка недоступна").foregroundStyle(.secondary)
                    }
                } else if case .torrent? = try? PlaybackLocation(link.url) {
                    #if NATIVE_TORRENT
                    Button { play(link) } label: {
                        Label(displayTitle, systemImage: "arrow.down.circle")
                    }
                    .accessibilityLabel(playbackLabel)
                    #else
                    Text(displayTitle).foregroundStyle(.secondary)
                    #endif
                } else {
                    Button { play(link) } label: {
                        Label(displayTitle, systemImage: "play.fill")
                    }
                    .accessibilityLabel(playbackLabel)
                }
                HStack(spacing: 8) {
                    Text(sourceLabel)
                    if let quality = StreamQuality.declaredLabel(for: link) {
                        Text("• \(quality)")
                    }
                    if !link.nativeSubtitles.isEmpty {
                        Label("\(link.nativeSubtitles.count)", systemImage: "captions.bubble")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if let onDownload {
                Button {
                    onDownload()
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .font(.title3)
                        .foregroundStyle(.blue)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Скачать \(displayTitle)")
            }
        }
    }

    private var displayTitle: String {
        if let voice = link.voice?.trimmingCharacters(in: .whitespacesAndNewlines), !voice.isEmpty {
            return voice
        }
        return link.title
    }

    private var playbackLabel: String {
        [displayTitle, sourceLabel, StreamQuality.declaredLabel(for: link)]
            .compactMap { $0 }.joined(separator: " · ")
    }
}
