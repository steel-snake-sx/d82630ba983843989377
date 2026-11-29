import Foundation

/// Shared Russian/English/Romaji token-overlap title matcher and season extractor.
enum TitleMatching {
    private static let noiseTokens: Set<String> = [
        "тв", "tv", "ova", "ona", "oad", "special", "movie", "film", "фильм",
        "сезон", "season", "часть", "part", "спешл", "рекап"
    ]

    static func tokens(in text: String) -> [String] {
        var cleaned = text.lowercased().replacingOccurrences(of: "ё", with: "е")
        cleaned = cleaned.replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)"#, with: " ", options: .regularExpression)
        return cleaned
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 && !noiseTokens.contains($0) && !$0.allSatisfy(\.isNumber) }
    }

    static func extractedSeason(from text: String) -> Int? {
        let lower = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let numericPatterns = [
            #"[\[(](?:тв|tv)[-\s]*(\d+)[\])]"#,
            #"[\[(](\d+)(?:st|nd|rd|th)?\s*(?:сезон|season)[\])]"#,
            #"[\[(](?:season|сезон)[-\s]*(\d+)[\])]"#,
            #"\b(\d+)(?:st|nd|rd|th)?\s*(?:сезон|season)\b"#,
            #"\b(?:season|сезон)[-\s]*(\d+)\b"#,
            #"(?:^|\s)(?:тв|tv)[-\s]*(\d+)\b"#,
            #"\s(\d+)$"#
        ]
        for pattern in numericPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let m = regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
               let r = Range(m.range(at: 1), in: lower),
               let n = Int(lower[r]), (1...30).contains(n) {
                return n
            }
        }
        if let regex = try? NSRegularExpression(pattern: #"(?:^|\s)(ii|iii|iv|v)$"#),
           let m = regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
           let r = Range(m.range(at: 1), in: lower) {
            switch lower[r] {
            case "ii": return 2
            case "iii": return 3
            case "iv": return 4
            case "v": return 5
            default: break
            }
        }
        return nil
    }

    static func inferredTitleSeason(for item: LibraryItem) -> Int? {
        extractedSeason(from: item.title) ?? item.originalTitle.flatMap(extractedSeason)
    }

    static func withoutSeasonSuffix(_ title: String) -> String {
        title.replacingOccurrences(
            of: #"(?i)\s+(?:[\[(](?:тв|tv)[-\s]*\d+[\])]|[\[(]\d+(?:st|nd|rd|th)?\s*(?:сезон|season)[\])]|[\[(](?:season|сезон)[-\s]*\d+[\])]|\d+(?:st|nd|rd|th)?\s+(?:сезон|season)|(?:season|сезон|тв|tv)[-\s]*\d+|\d+|ii|iii|iv|v)$"#,
            with: "", options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Resolves standalone sequel cards (e.g. Shikimori "Фрирен 2" with UI season=1)
    /// into their true chronological season number (`2`) for multi-season sources.
    static func effectiveSeason(for item: LibraryItem, selectedSeason: Int?) -> Int? {
        guard let selectedSeason else { return nil }
        guard item.kind != .movie, PlaybackDiscoveryTarget.isReleaseCard(item) || item.kodik != nil else { return selectedSeason }
        if selectedSeason == 1, let inferred = inferredTitleSeason(for: item), inferred >= 2 {
            return inferred
        }
        return selectedSeason
    }

    /// Build 76 saved the local season number for standalone anime releases.
    /// Preserve the saved episode key and only correct labels we can identify.
    static func legacyDisplayedSeason(for item: LibraryItem, episodeID: String?, stored: Int?) -> Int? {
        guard stored == 1 else { return stored }
        let standaloneAnime = item.id.hasPrefix("mal:anime:") || item.id.hasPrefix("shiki:") || item.id.hasPrefix("anilibria:")
        let localLineup = episodeID?.hasPrefix("anilibria:") == true ||
            (standaloneAnime && (episodeID == nil || episodeID?.hasPrefix("catalog:1:") == true))
        guard localLineup else { return stored }
        return effectiveSeason(for: item, selectedSeason: stored)
    }

    static func similarityScore(candidate: String, queries: [String]) -> Double {
        let cTokens = Set(tokens(in: candidate))
        guard !cTokens.isEmpty else { return 0 }
        var best: Double = 0
        for q in queries {
            let qTokens = Set(tokens(in: q))
            guard !qTokens.isEmpty else { continue }
            let intersection = cTokens.intersection(qTokens).count
            guard intersection > 0 else { continue }
            let coverageQ = Double(intersection) / Double(qTokens.count)
            let coverageC = Double(intersection) / Double(cTokens.count)
            let f1 = (2.0 * coverageQ * coverageC) / (coverageQ + coverageC)
            let bonus = intersection == qTokens.count ? 0.25 : 0.0
            best = max(best, f1 + bonus)
        }
        return best
    }
}

/// Session-scoped cache for resolved balancer matches, playlists, and temporary
/// host failure cooldowns so switching episodes avoids repeated search & timeout stalls.
actor OnlineSessionCache {
    static let shared = OnlineSessionCache()

    struct CachedEntry<Value: Sendable>: Sendable {
        let value: Value
        let storedAt: Date
    }

    struct HDRezkaCachedMatch: Sendable {
        let mirror: String
        let match: HDRezkaSource.SearchResult
        let details: HDRezkaSource.PageDetails
        let matchSeason: Int?
    }

    private let cacheTTL: TimeInterval = 300
    private let failureCooldown: TimeInterval = 45

    private var failedHosts: [String: Date] = [:]
    private var cdnPlaylists: [String: CachedEntry<CDNVideoHubPlayerSource.Playlist>] = [:]
    private var collapsResults: [String: CachedEntry<CollapsSource.Result>] = [:]
    private var veoVeoEpisodes: [String: CachedEntry<[VeoVeoSource.EpisodeItem]>] = [:]
    private var hdvbLinks: [String: CachedEntry<[MediaLink]>] = [:]
    private var vibixLinks: [String: CachedEntry<[MediaLink]>] = [:]
    private var zetflixDBLinks: [String: CachedEntry<[MediaLink]>] = [:]
    private var hdRezkaMatches: [String: CachedEntry<HDRezkaCachedMatch>] = [:]
    private var aniLibriaEpisodes: [String: CachedEntry<[AniLibriaSource.Episode]>] = [:]
    private var animeLibEpisodes: [String: CachedEntry<[AnimeLibSource.EpisodeEntry]>] = [:]
    private var vidSrcLinks: [String: CachedEntry<[MediaLink]>] = [:]
    private var vidLinkLinks: [String: CachedEntry<[MediaLink]>] = [:]
    private var videasyLinks: [String: CachedEntry<[MediaLink]>] = [:]
    private var anixartReleases: [String: CachedEntry<Int>] = [:]
    private var filmixPosts: [String: CachedEntry<FilmixSource.PostResponse>] = [:]
    private var jacRedResults: [String: CachedEntry<[MediaLink]>] = [:]
    private var playbackTMDB: [String: CachedEntry<TMDBCatalog.PlaybackDetails>] = [:]
    private var playbackAnime: [String: CachedEntry<ShikimoriCatalog.PlaybackWork>] = [:]
    private var playbackIDs: [String: CachedEntry<Int?>] = [:]

    func shouldSkip(host: String) -> Bool {
        let key = host.lowercased()
        guard let until = failedHosts[key] else { return false }
        if Date() < until { return true }
        failedHosts.removeValue(forKey: key)
        return false
    }

    func recordFailure(host: String, error: Error) {
        let kind = NetworkFailureKind.classify(error)
        switch kind {
        case .dnsBlocked, .tlsTimeout, .connectionReset, .timeout:
            failedHosts[host.lowercased()] = Date().addingTimeInterval(failureCooldown)
        default:
            break
        }
    }

    func recordSuccess(host: String) {
        failedHosts.removeValue(forKey: host.lowercased())
    }

    func clearRouteFailures() {
        failedHosts.removeAll()
    }

    func clearHDRezka() {
        hdRezkaMatches.removeAll()
    }

    func clearAll() {
        failedHosts.removeAll()
        cdnPlaylists.removeAll()
        collapsResults.removeAll()
        hdRezkaMatches.removeAll()
        aniLibriaEpisodes.removeAll()
        anixartReleases.removeAll()
        filmixPosts.removeAll()
        jacRedResults.removeAll()
        playbackTMDB.removeAll()
        playbackAnime.removeAll()
        playbackIDs.removeAll()
    }

    private func fresh<V>(_ map: inout [String: CachedEntry<V>], key: String) -> V? {
        guard let entry = map[key] else { return nil }
        if Date().timeIntervalSince(entry.storedAt) > cacheTTL {
            map.removeValue(forKey: key)
            return nil
        }
        return entry.value
    }

    private func store<V>(_ map: inout [String: CachedEntry<V>], key: String, value: V) {
        if map.count > 60 { map.removeAll() }
        map[key] = CachedEntry(value: value, storedAt: Date())
    }

    func getCDNPlaylist(imdbID: String) -> CDNVideoHubPlayerSource.Playlist? { fresh(&cdnPlaylists, key: imdbID) }
    func setCDNPlaylist(_ value: CDNVideoHubPlayerSource.Playlist, imdbID: String) { store(&cdnPlaylists, key: imdbID, value: value) }

    func getCollaps(imdbID: String) -> CollapsSource.Result? { fresh(&collapsResults, key: imdbID) }
    func setCollaps(_ value: CollapsSource.Result, imdbID: String) { store(&collapsResults, key: imdbID, value: value) }

    func getVeoVeo(key: String) -> [VeoVeoSource.EpisodeItem]? { fresh(&veoVeoEpisodes, key: key) }
    func setVeoVeo(_ value: [VeoVeoSource.EpisodeItem], key: String) { store(&veoVeoEpisodes, key: key, value: value) }

    func getHDVB(key: String) -> [MediaLink]? { fresh(&hdvbLinks, key: key) }
    func setHDVB(_ value: [MediaLink], key: String) { store(&hdvbLinks, key: key, value: value) }

    func getVibix(key: String) -> [MediaLink]? { fresh(&vibixLinks, key: key) }
    func setVibix(_ value: [MediaLink], key: String) { store(&vibixLinks, key: key, value: value) }

    func getZetflixDB(key: String) -> [MediaLink]? { fresh(&zetflixDBLinks, key: key) }
    func setZetflixDB(_ value: [MediaLink], key: String) { store(&zetflixDBLinks, key: key, value: value) }

    func getVidLink(key: String) -> [MediaLink]? { fresh(&vidLinkLinks, key: key) }
    func setVidLink(_ value: [MediaLink], key: String) { store(&vidLinkLinks, key: key, value: value) }

    func getVideasy(key: String) -> [MediaLink]? { fresh(&videasyLinks, key: key) }
    func setVideasy(_ value: [MediaLink], key: String) { store(&videasyLinks, key: key, value: value) }

    func getHDRezka(key: String) -> HDRezkaCachedMatch? { fresh(&hdRezkaMatches, key: key) }
    func setHDRezka(_ value: HDRezkaCachedMatch, key: String) { store(&hdRezkaMatches, key: key, value: value) }

    func getAniLibria(key: String) -> [AniLibriaSource.Episode]? { fresh(&aniLibriaEpisodes, key: key) }
    func setAniLibria(_ value: [AniLibriaSource.Episode], key: String) { store(&aniLibriaEpisodes, key: key, value: value) }

    func getAnimeLib(key: String) -> [AnimeLibSource.EpisodeEntry]? { fresh(&animeLibEpisodes, key: key) }
    func setAnimeLib(_ value: [AnimeLibSource.EpisodeEntry], key: String) { store(&animeLibEpisodes, key: key, value: value) }

    func getVidSrc(key: String) -> [MediaLink]? { fresh(&vidSrcLinks, key: key) }
    func setVidSrc(_ value: [MediaLink], key: String) { store(&vidSrcLinks, key: key, value: value) }

    func getAnixart(key: String) -> Int? { fresh(&anixartReleases, key: key) }
    func setAnixart(_ value: Int, key: String) { store(&anixartReleases, key: key, value: value) }

    func getFilmix(key: String) -> FilmixSource.PostResponse? { fresh(&filmixPosts, key: key) }
    func setFilmix(_ value: FilmixSource.PostResponse, key: String) { store(&filmixPosts, key: key, value: value) }

    func getJacRed(key: String) -> [MediaLink]? { fresh(&jacRedResults, key: key) }
    func setJacRed(_ value: [MediaLink], key: String) { store(&jacRedResults, key: key, value: value) }

    func getPlaybackTMDB(key: String) -> TMDBCatalog.PlaybackDetails? { fresh(&playbackTMDB, key: key) }
    func setPlaybackTMDB(_ value: TMDBCatalog.PlaybackDetails, key: String) { store(&playbackTMDB, key: key, value: value) }
    func getPlaybackAnime(id: Int) -> ShikimoriCatalog.PlaybackWork? { fresh(&playbackAnime, key: String(id)) }
    func setPlaybackAnime(_ value: ShikimoriCatalog.PlaybackWork, id: Int) { store(&playbackAnime, key: String(id), value: value) }
    func getPlaybackID(key: String) -> CachedEntry<Int?>? {
        let entry = playbackIDs[key]
        guard let entry, Date().timeIntervalSince(entry.storedAt) < cacheTTL else { return nil }
        return entry
    }
    func setPlaybackID(_ value: Int?, key: String) { store(&playbackIDs, key: key, value: value) }
}

/// Unified native stream & episode resolver across CDNVideoHub, Collaps,
/// HDRezka, Filmix, AniLibria, Anixart/Kodik, and JacRed.
struct OnlineResolver {
    struct Configuration: Equatable, Sendable {
        var cdnVideoHubEnabled: Bool = true
        var collapsEnabled: Bool = true
        var veoVeoEnabled: Bool = true
        var hdvbEnabled: Bool = true
        var vibixEnabled: Bool = true
        var zetflixDBEnabled: Bool = false
        var hdRezkaEnabled: Bool = true
        var hdRezkaMirror: String = ""
        var hdRezkaCookies: String = ""
        var filmixEnabled: Bool = true
        var filmixToken: String = ""
        var anixartKodikEnabled: Bool = true
        var aniLibriaEnabled: Bool = true
        var animeLibEnabled: Bool = true
        var vidSrcEnabled: Bool = false
        var vidLinkEnabled: Bool = false
        var videasyEnabled: Bool = false
        var kodikToken: String = ""
        var jacRedEnabled: Bool = true
        var tmdbToken: String = ""
    }

    struct ResolvedResult: Sendable {
        var variants: [(sourceName: String, link: MediaLink)] = []
        var warnings: [String] = []
    }

    struct DiscoveredSeasons: Sendable {
        var episodes: [EpisodeNavigation.Episode] = []
        var warnings: [String] = []
    }

    let session: URLSession
    let config: Configuration

    static func isAnimeLike(_ item: LibraryItem) -> Bool {
        if item.anime == true || item.kodik != nil || item.aniLibriaIDs != nil { return true }
        if item.id.hasPrefix("mal:") || item.id.hasPrefix("shiki:") || item.id.hasPrefix("anilibria:") || item.id.hasPrefix("kodik:") {
            return true
        }
        let animeGenres: Set<String> = ["аниме", "anime", "анимация", "animation", "мультфильм"]
        if let genres = item.genres {
            for g in genres {
                if animeGenres.contains(g.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
                    return true
                }
            }
        }
        return false
    }

    struct SourceUpdate: Sendable {
        enum Phase: Sendable { case started, result, finished }
        let sourceName: String
        var links: [MediaLink] = []
        var warning: String? = nil
        let phase: Phase
    }

    private typealias ProviderResult = (String, [MediaLink], String?)
    private typealias DeliverLinks = @Sendable ([MediaLink]) -> Void

    /// Streams providers independently, including incremental voice results
    /// and silent completion. Batch callers can request only one provider.
    func streamResolve(
        for item: LibraryItem,
        imdbID: String?,
        season: Int?,
        episode: Int?,
        onlySource: String? = nil,
        displayedSeason: Int? = nil,
        excludingSource: String? = nil,
        tmdbOrder: Bool = false,
        discovery: PlaybackDiscoveryWork? = nil,
        runID: UUID = UUID()
    ) -> AsyncStream<SourceUpdate> {
        let isAnime = Self.isAnimeLike(item)
        let hasLiveActionOnlyGenres = item.kind == .movie && !isAnime && item.genres?.isEmpty == false
        let canIdentifyAnime = !hasLiveActionOnlyGenres && (isAnime || imdbID != nil || item.catalogTMDBID != nil || item.id.hasPrefix("tmdb:"))
        let effectiveSeason = displayedSeason ?? TitleMatching.effectiveSeason(for: item, selectedSeason: season)
        let local = episode.map { PlaybackDiscoveryTarget.Episode(season: season ?? 1, number: $0) }
        let displayed = episode.map { PlaybackDiscoveryTarget.Episode(season: effectiveSeason ?? 1, number: $0) }

        return AsyncStream { continuation in
            let worker = Task {
                let work = discovery ?? PlaybackDiscoveryWork(item: item, imdbID: imdbID, local: local, displayed: displayed,
                                                               tmdbOrder: tmdbOrder, session: session, tmdbToken: config.tmdbToken,
                                                               runID: runID)
                let metadata = work.plan
                defer { if discovery == nil { work.cancel() } }
                await withTaskGroup(of: (String, ProviderResult, SourceDiscoveryLog.Outcome).self) { group in
                    var inFlight: [String: Int] = [:]
                    var jobs: [(name: String, work: @Sendable () async -> (String, ProviderResult, SourceDiscoveryLog.Outcome))] = []
                    var providerStates: [String: [SourceDiscoveryLog.Outcome]] = [:]
                    func add(_ name: String, strategy: String? = nil,
                             _ work: @escaping @Sendable (@escaping DeliverLinks) async -> ProviderResult) {
                        guard name != excludingSource, onlySource == nil || onlySource == name else { return }
                        jobs.append((name, {
                            let trace = SourceDiscoveryLog(id: runID, provider: strategy ?? name, item: item,
                                                           season: effectiveSeason, episode: episode)
                            let result = await SourceDiscoveryLog.$current.withValue(trace) {
                                await work { links in
                                    guard !Task.isCancelled, !links.isEmpty else { return }
                                    trace.addLinks(links.count)
                                    continuation.yield(.init(sourceName: name, links: links, phase: .result))
                                }
                            }
                            trace.addLinks(result.1.count)
                            return (name, result, trace.finish())
                        }))
                    }

                    let directIMDb = !PlaybackDiscoveryTarget.isReleaseCard(item) && !tmdbOrder
                        ? imdbID.flatMap { CatalogIdentity.imdbID($0) ? $0 : nil } : nil
                    if config.cdnVideoHubEnabled {
                        add("CDN VideoHub") { emit in
                            if let directIMDb {
                                return await resolveCDNVideoHub(imdbID: directIMDb, season: displayed?.season, episode: episode, onLinks: emit)
                            }
                            let plan = await metadata.value
                            guard let imdbID = plan.imdbID else {
                                SourceDiscoveryLog.current?.missingIdentity()
                                return ("CDN VideoHub", [], nil)
                            }
                            return await resolveCDNVideoHub(imdbID: imdbID, season: plan.target.global?.season,
                                                            episode: plan.target.global?.number, onLinks: emit)
                        }
                    }

                    if config.collapsEnabled {
                        add("Collaps") { _ in
                            if let directIMDb {
                                return await resolveCollaps(imdbID: directIMDb, season: displayed?.season, episode: episode)
                            }
                            let plan = await metadata.value
                            guard let imdbID = plan.imdbID else {
                                SourceDiscoveryLog.current?.missingIdentity()
                                return ("Collaps", [], nil)
                            }
                            return await resolveCollaps(imdbID: imdbID, season: plan.target.global?.season,
                                                         episode: plan.target.global?.number)
                        }
                    }

                    if config.veoVeoEnabled {
                        add("VeoVeo") { _ in
                            if let directIMDb {
                                return await resolveVeoVeo(imdbID: directIMDb, kinopoiskID: nil,
                                                           season: displayed?.season, episode: episode)
                            }
                            let plan = await metadata.value
                            guard plan.imdbID != nil || item.catalogTMDBID != nil else {
                                SourceDiscoveryLog.current?.missingIdentity()
                                return ("VeoVeo", [], nil)
                            }
                            return await resolveVeoVeo(imdbID: plan.imdbID, kinopoiskID: nil,
                                                       season: plan.target.global?.season,
                                                       episode: plan.target.global?.number)
                        }
                    }

                    if config.hdvbEnabled {
                        add("HDVB") { _ in
                            let plan = await metadata.value
                            let imdb = directIMDb ?? plan.imdbID
                            guard let imdb else {
                                SourceDiscoveryLog.current?.missingIdentity()
                                return ("HDVB", [], nil)
                            }
                            let s = plan.target.global?.season ?? displayed?.season
                            let e = plan.target.global?.number ?? episode
                            let cacheKey = "\(imdb)|\(s ?? -1)|\(e ?? -1)"
                            if let cached = await OnlineSessionCache.shared.getHDVB(key: cacheKey) {
                                return ("HDVB", cached, nil)
                            }
                            let links = await HDVBSource(session: session).resolve(imdbID: imdb, season: s, episode: e)
                            SourceDiscoveryLog.current?.results(links.count)
                            if !links.isEmpty { await OnlineSessionCache.shared.setHDVB(links, key: cacheKey) }
                            return ("HDVB", links, nil)
                        }
                    }

                    if config.vibixEnabled {
                        add("Vibix") { _ in
                            let plan = await metadata.value
                            let imdb = directIMDb ?? plan.imdbID
                            guard let imdb else {
                                SourceDiscoveryLog.current?.missingIdentity()
                                return ("Vibix", [], nil)
                            }
                            let kp = await VeoVeoCatalogIndex.shared.kinopoiskID(imdbID: imdb)
                            let cacheKey = kp ?? imdb
                            if let cached = await OnlineSessionCache.shared.getVibix(key: cacheKey) {
                                return ("Vibix", cached, nil)
                            }
                            let links = await VibixSource.resolve(imdbID: imdb, kinopoiskID: kp)
                            SourceDiscoveryLog.current?.results(links.count)
                            if !links.isEmpty { await OnlineSessionCache.shared.setVibix(links, key: cacheKey) }
                            return ("Vibix", links, nil)
                        }
                    }

                    if config.zetflixDBEnabled {
                        add("ZetflixDB") { _ in
                            let plan = await metadata.value
                            let imdb = directIMDb ?? plan.imdbID
                            guard let imdb else {
                                SourceDiscoveryLog.current?.missingIdentity()
                                return ("ZetflixDB", [], nil)
                            }
                            if let cached = await OnlineSessionCache.shared.getZetflixDB(key: imdb) {
                                return ("ZetflixDB", cached, nil)
                            }
                            let links = await ZetflixDBSource(session: session).resolve(imdbID: imdb)
                            SourceDiscoveryLog.current?.results(links.count)
                            if !links.isEmpty { await OnlineSessionCache.shared.setZetflixDB(links, key: imdb) }
                            return ("ZetflixDB", links, nil)
                        }
                    }

                    if config.hdRezkaEnabled {
                        add("HDRezka") { emit in
                            let plan = await metadata.value
                            return await resolveHDRezkaWithFallback(target: plan.target, release: plan.release, onLinks: emit)
                        }
                    }

                    if config.filmixEnabled {
                        add("Filmix") { _ in
                            let plan = await metadata.value
                            return await resolveFilmix(target: plan.target, release: plan.release)
                        }
                    }

                    if config.aniLibriaEnabled, canIdentifyAnime || item.kind == .series {
                        add("AniLibria") { _ in
                            if let release = await work.release.value { return await resolveAniLibria(target: release) }
                            let plan = await metadata.value
                            let target = plan.release ?? plan.target
                            guard target.releaseScoped || target.item.anime == true || target.item.kind == .series else {
                                SourceDiscoveryLog.current?.notApplicable()
                                return ("AniLibria", [], nil)
                            }
                            return await resolveAniLibria(target: target)
                        }
                    }

                    if config.anixartKodikEnabled, canIdentifyAnime {
                        add("Kodik", strategy: "Kodik / Anixart") { emit in
                            let target: PlaybackDiscoveryTarget
                            if let release = await work.release.value { target = release }
                            else {
                                let plan = await metadata.value
                                target = plan.release ?? plan.target
                            }
                            guard target.releaseScoped || target.item.anime == true else {
                                SourceDiscoveryLog.current?.notApplicable()
                                return ("Kodik", [], nil)
                            }
                            return await resolveAnixartKodik(target: target, onLinks: emit,
                                onRegionDenial: { continuation.yield(.init(sourceName: "Kodik", warning: KodikStreamResolver.regionWarning, phase: .result)) }
                            )
                        }
                    }

                    if config.animeLibEnabled, canIdentifyAnime {
                        add("AnimeLib", strategy: "AnimeLib / API") { emit in
                            let target: PlaybackDiscoveryTarget
                            if let release = await work.release.value { target = release }
                            else {
                                let plan = await metadata.value
                                target = plan.release ?? plan.target
                            }
                            guard target.releaseScoped || target.item.anime == true else {
                                SourceDiscoveryLog.current?.notApplicable()
                                return ("AnimeLib", [], nil)
                            }
                            return await resolveAnimeLib(target: target, onLinks: emit,
                                onRegionDenial: { continuation.yield(.init(sourceName: "AnimeLib", warning: KodikStreamResolver.regionWarning, phase: .result)) }
                            )
                        }
                    }

                    let token = config.kodikToken.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !token.isEmpty {
                        add("Kodik", strategy: "Kodik / API") { emit in
                            let plan = await metadata.value
                            return await resolveKodikAPI(token: token, plan: plan, onLinks: emit,
                                onRegionDenial: { continuation.yield(.init(sourceName: "Kodik", warning: KodikStreamResolver.regionWarning, phase: .result)) }
                            )
                        }
                    }

                    if config.jacRedEnabled {
                        add("JacRed (Торренты)") { _ in
                            let plan = await metadata.value
                            let cacheKey = "\(item.id)|\(effectiveSeason ?? -1)|\(episode ?? -1)"
                            if let cached = await OnlineSessionCache.shared.getJacRed(key: cacheKey) {
                                return ("JacRed (Торренты)", cached, nil)
                            }
                            let source = JacRedSource(session: session)
                            for scope in Self.scopes(plan.target, plan.release) {
                                let links = await source.search(target: scope)
                                if !links.isEmpty {
                                    await OnlineSessionCache.shared.setJacRed(links, key: cacheKey)
                                    return ("JacRed (Торренты)", links, nil)
                                }
                            }
                            return ("JacRed (Торренты)", [], nil)
                        }
                    }

                    if config.vidSrcEnabled {
                        add("VidSrc") { _ in
                            let idParts = item.id.split(separator: ":").map(String.init)
                            let directTMDB = item.catalogTMDBID ?? (idParts.count == 3 && idParts[0] == "tmdb" ? Int(idParts[2]) : nil)
                            let plan = await metadata.value
                            let tmdbID = directTMDB ?? plan.target.item.catalogTMDBID
                            guard let tmdbID, tmdbID > 0 else {
                                SourceDiscoveryLog.current?.missingIdentity()
                                return ("VidSrc", [], nil)
                            }
                            let s = plan.target.global?.season ?? displayed?.season
                            let e = plan.target.global?.number ?? episode
                            let cacheKey = "\(tmdbID)|\(s ?? -1)|\(e ?? -1)"
                            if let cached = await OnlineSessionCache.shared.getVidSrc(key: cacheKey) {
                                return ("VidSrc", cached, nil)
                            }
                            SourceDiscoveryLog.current?.attempt("tmdb", String(tmdbID))
                            let links = await VidSrcSource.resolve(tmdbID: tmdbID, season: s, episode: e)
                            SourceDiscoveryLog.current?.results(links.count)
                            if !links.isEmpty {
                                await OnlineSessionCache.shared.setVidSrc(links, key: cacheKey)
                            }
                            return ("VidSrc", links, nil)
                        }
                    }

                    if config.vidLinkEnabled {
                        add("VidLink") { _ in
                            let idParts = item.id.split(separator: ":").map(String.init)
                            let directTMDB = item.catalogTMDBID ?? (idParts.count == 3 && idParts[0] == "tmdb" ? Int(idParts[2]) : nil)
                            let plan = await metadata.value
                            let tmdbID = directTMDB ?? plan.target.item.catalogTMDBID
                            guard let tmdbID, tmdbID > 0 else {
                                SourceDiscoveryLog.current?.missingIdentity()
                                return ("VidLink", [], nil)
                            }
                            let s = plan.target.global?.season ?? displayed?.season
                            let e = plan.target.global?.number ?? episode
                            let cacheKey = "\(tmdbID)|\(s ?? -1)|\(e ?? -1)"
                            if let cached = await OnlineSessionCache.shared.getVidLink(key: cacheKey) {
                                return ("VidLink", cached, nil)
                            }
                            let links = await VidLinkSource.resolve(tmdbID: tmdbID, season: s, episode: e)
                            SourceDiscoveryLog.current?.results(links.count)
                            if !links.isEmpty { await OnlineSessionCache.shared.setVidLink(links, key: cacheKey) }
                            return ("VidLink", links, nil)
                        }
                    }

                    if config.videasyEnabled {
                        add("Videasy") { _ in
                            let idParts = item.id.split(separator: ":").map(String.init)
                            let directTMDB = item.catalogTMDBID ?? (idParts.count == 3 && idParts[0] == "tmdb" ? Int(idParts[2]) : nil)
                            let plan = await metadata.value
                            let tmdbID = directTMDB ?? plan.target.item.catalogTMDBID
                            guard let tmdbID, tmdbID > 0 else {
                                SourceDiscoveryLog.current?.missingIdentity()
                                return ("Videasy", [], nil)
                            }
                            let s = plan.target.global?.season ?? displayed?.season
                            let e = plan.target.global?.number ?? episode
                            let cacheKey = "\(tmdbID)|\(s ?? -1)|\(e ?? -1)"
                            if let cached = await OnlineSessionCache.shared.getVideasy(key: cacheKey) {
                                return ("Videasy", cached, nil)
                            }
                            let links = await VideasySource.resolve(tmdbID: tmdbID, season: s, episode: e)
                            SourceDiscoveryLog.current?.results(links.count)
                            if !links.isEmpty { await OnlineSessionCache.shared.setVideasy(links, key: cacheKey) }
                            return ("Videasy", links, nil)
                        }
                    }

                    if let kodik = item.kodik {
                        let targetLinks = Self.kodikLinks(in: kodik, fallbackSources: item.sources, selected: local)
                        for embed in targetLinks.prefix(4) {
                            if let url = httpsURL(embed.url) {
                                add("Kodik", strategy: "Kodik / карточка") { _ in
                                    SourceDiscoveryLog.current?.attempt("kodik", kodik.providerID)
                                    let resolved = await KodikStreamResolver.resolve(embedURL: url, voice: embed.voice, session: session) {
                                        continuation.yield(.init(sourceName: "Kodik", warning: KodikStreamResolver.regionWarning, phase: .result))
                                    }
                                    return ("Kodik", resolved, nil)
                                }
                            }
                        }
                    }

                    for (name, _) in jobs {
                        if inFlight[name] == nil {
                            continuation.yield(.init(sourceName: name, phase: .started))
                        }
                        inFlight[name, default: 0] += 1
                    }
                    var queue = jobs.makeIterator()
                    for _ in 0..<8 {
                        if let (_, work) = queue.next() { group.addTask(operation: work) }
                    }
                    for await (name, result, outcome) in group {
                        if Task.isCancelled { break }
                        if let (_, work) = queue.next() { group.addTask(operation: work) }
                        providerStates[name, default: []].append(outcome)
                        if !result.1.isEmpty || result.2 != nil {
                            continuation.yield(.init(sourceName: result.0, links: result.1, warning: result.2, phase: .result))
                        }
                        inFlight[name, default: 1] -= 1
                        if inFlight[name] == 0 {
                            let states = providerStates[name] ?? []
                            let order: [SourceDiscoveryLog.Outcome] = [.timeout, .dns, .network, .unavailable, .http,
                                .parsing, .apiError, .wrongEpisode, .wrongSeason, .rejected, .filtered, .noPlayableLinks]
                            let warning = states.contains(.found) ? nil :
                                order.first(where: states.contains)?.warning.map { "\(name): \($0)" }
                            continuation.yield(.init(sourceName: name, warning: warning, phase: .finished))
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

    /// Resolves movie streams or a specific episode's streams across all enabled native sources.
    func resolveStreams(for item: LibraryItem, imdbID: String?, season: Int?, episode: Int?) async -> ResolvedResult {
        var out = ResolvedResult()
        for await update in streamResolve(for: item, imdbID: imdbID, season: season, episode: episode) {
            for link in update.links {
                out.variants.append((update.sourceName, link))
            }
            if let warning = update.warning { out.warnings.append(warning) }
        }
        DebugDiagnosticsStore.log(
            "Резолвер",
            "item=\(item.id) s=\(season ?? 0) e=\(episode ?? 0) imdb=\(imdbID ?? "nil") -> \(out.variants.count) вариантов"
        )
        return out
    }

    // MARK: - Per-Source Resolvers

    private func resolveCDNVideoHub(imdbID: String, season: Int?, episode: Int?, onLinks: @escaping DeliverLinks) async -> ProviderResult {
        let source = CDNVideoHubPlayerSource(session: session)
        let playlist: CDNVideoHubPlayerSource.Playlist
        if let cached = await OnlineSessionCache.shared.getCDNPlaylist(imdbID: imdbID) {
            playlist = cached
        } else {
            do {
                guard let fetched = try await source.playlist(imdbID: imdbID) else { return ("CDN VideoHub", [], nil) }
                playlist = fetched
                await OnlineSessionCache.shared.setCDNPlaylist(playlist, imdbID: imdbID)
            } catch {
                SourceDiscoveryLog.current?.failure(error)
                return ("CDN VideoHub", [], nil)
            }
        }
        SourceDiscoveryLog.current?.results(playlist.items.count)
        if let isSerial = playlist.isSerial, isSerial != (episode != nil) {
            SourceDiscoveryLog.current?.reject(.kind)
            return ("CDN VideoHub", [], nil)
        }
        let matching: [CDNVideoHubPlayerSource.PlaylistItem]
        if let season, let episode {
            matching = playlist.items.filter { $0.season == season && $0.episode == episode }
        } else {
            matching = playlist.items.filter { $0.season == nil }
        }
        if matching.isEmpty, !playlist.items.isEmpty {
            let hasSeason = playlist.items.contains { $0.season == season }
            SourceDiscoveryLog.current?.reject(hasSeason ? .episode : .season)
        }
        _ = await source.resolveStreams(for: matching, onLinks: onLinks)
        return ("CDN VideoHub", [], nil)
    }

    private func resolveCollaps(imdbID: String, season: Int?, episode: Int?) async -> (String, [MediaLink], String?) {
        let source = CollapsSource(session: session)
        let res: CollapsSource.Result
        if let cached = await OnlineSessionCache.shared.getCollaps(imdbID: imdbID) {
            res = cached
        } else {
            guard let fetched = await source.fetch(imdbID: imdbID) else { return ("Collaps", [], nil) }
            await OnlineSessionCache.shared.setCollaps(fetched, imdbID: imdbID)
            res = fetched
        }
        SourceDiscoveryLog.current?.results(res.episodes.count + (res.movieHLS == nil ? 0 : 1))
        if let season, let episode {
            let links = res.episodes
                .filter { $0.season == season && $0.episode == episode }
                .map { ep -> MediaLink in
                    let voice = ep.audioNames.prefix(3).joined(separator: ", ")
                    return MediaLink(
                        title: "Collaps · HLS",
                        url: ep.hlsURL,
                        voice: voice.isEmpty ? "Collaps" : voice,
                        quality: "HLS",
                        externalSubtitles: ep.subtitles.isEmpty ? nil : ep.subtitles
                    )
                }
            if links.isEmpty, !res.episodes.isEmpty {
                SourceDiscoveryLog.current?.reject(res.episodes.contains { $0.season == season } ? .episode : .season)
            }
            return ("Collaps", links, nil)
        } else if let hls = res.movieHLS {
            let voice = res.movieAudioNames.prefix(3).joined(separator: ", ")
            let link = MediaLink(
                title: "Collaps · HLS",
                url: hls,
                voice: voice.isEmpty ? "Collaps" : voice,
                quality: "HLS",
                externalSubtitles: res.movieSubtitles.isEmpty ? nil : res.movieSubtitles
            )
            return ("Collaps", [link], nil)
        }
        return ("Collaps", [], nil)
    }

    private func resolveVeoVeo(imdbID: String?, kinopoiskID: String?, season: Int?, episode: Int?) async -> (String, [MediaLink], String?) {
        let key = kinopoiskID ?? imdbID ?? ""
        guard !key.isEmpty else { return ("VeoVeo", [], nil) }
        let source = VeoVeoSource(session: session)
        let episodes: [VeoVeoSource.EpisodeItem]
        if let cached = await OnlineSessionCache.shared.getVeoVeo(key: key) {
            episodes = cached
        } else {
            do {
                SourceDiscoveryLog.current?.attempt("lookup", key)
                guard let movieID = try await source.resolveMovieID(imdbID: imdbID, kinopoiskID: kinopoiskID) else {
                    return ("VeoVeo", [], nil)
                }
                let fetched = try await source.fetchEpisodes(movieID: movieID)
                guard !fetched.isEmpty else { return ("VeoVeo", [], nil) }
                await OnlineSessionCache.shared.setVeoVeo(fetched, key: key)
                episodes = fetched
            } catch {
                SourceDiscoveryLog.current?.failure(error)
                return ("VeoVeo", [], nil)
            }
        }
        SourceDiscoveryLog.current?.results(episodes.count)
        let links = await source.links(from: episodes, season: season, episode: episode)
        return ("VeoVeo", links, nil)
    }

    private func resolveFilmix(target: PlaybackDiscoveryTarget, release: PlaybackDiscoveryTarget?) async -> ProviderResult {
        let source = FilmixSource(session: session, userToken: config.filmixToken)
        var queries = Set<String>()
        var loaded: [Int: FilmixSource.PostResponse] = [:]
        var posts = 0
        for scope in Self.scopes(target, release) {
            let selected = scope.releaseScoped ? scope.local : scope.global
            if scope.item.kind == .series, selected == nil { continue }
            let cacheKey = "\(scope.item.id)|\(scope.malID ?? 0)|\(selected?.season ?? -1)|\(scope.releaseScoped)"
            if let post = await OnlineSessionCache.shared.getFilmix(key: cacheKey) {
                let links = FilmixSource.links(from: post, season: selected?.season, episode: selected?.number)
                if !links.isEmpty { return ("Filmix", links, nil) }
                loaded[post.id] = post
            }
            for query in scope.queries(limit: 4) {
                guard !Task.isCancelled else { return ("Filmix", [], nil) }
                let trace = SourceDiscoveryLog.current
                // The same query can yield valid franchise and release pages.
                // Budget it once per scope and carry only parsed posts forward.
                guard queries.insert("\(scope.releaseScoped)|\(query)").inserted else { continue }
                do {
                    trace?.attempt("title", query)
                    let results = try await source.search(query)
                    trace?.results(results.count)
                    for entry in results.prefix(12) {
                        let names = [entry.title, entry.original_title].compactMap { $0 }
                        if let reason = scope.rejection(names: names, year: entry.year, kind: nil) {
                            trace?.reject(reason, candidate: String(entry.id))
                            continue
                        }
                        let post: FilmixSource.PostResponse
                        if let cached = loaded[entry.id] { post = cached }
                        else {
                            guard posts < 5 else { break }
                            posts += 1
                            trace?.attempt("filmix", String(entry.id))
                            guard let fetched = try await source.post(id: entry.id), fetched.id == entry.id else { continue }
                            loaded[entry.id] = fetched
                            post = fetched
                        }
                        let links = FilmixSource.links(from: post, season: selected?.season, episode: selected?.number)
                        if !links.isEmpty {
                            await OnlineSessionCache.shared.setFilmix(post, key: cacheKey)
                            return ("Filmix", links, nil)
                        }
                        let hasSeason = selected.map { post.player_links?.playlist?[String($0.season)] != nil } ?? false
                        trace?.reject(hasSeason ? .episode : .season, candidate: String(entry.id))
                    }
                } catch {
                    trace?.failure(error)
                    if Task.isCancelled || (error as? URLError)?.code == .cannotConnectToHost { break }
                }
            }
        }
        return ("Filmix", [], nil)
    }

    private static func scopes(_ target: PlaybackDiscoveryTarget, _ release: PlaybackDiscoveryTarget?) -> [PlaybackDiscoveryTarget] {
        guard let release, !target.releaseScoped else { return [target] }
        return [release, target]
    }

    private func resolveAniLibria(target: PlaybackDiscoveryTarget) async -> ProviderResult {
        let al = AniLibriaSource(session: session)
        let item = target.item
        let trace = SourceDiscoveryLog.current
        let selected = target.releaseScoped ? target.local : target.global
        let cacheKey = "\(item.id)|\(target.malID ?? 0)|\(selected?.season ?? -1)"
        func links(in episodes: [AniLibriaSource.Episode]) -> [MediaLink] {
            if let selected { return episodes.first { $0.ordinal == Double(selected.number) }?.links ?? [] }
            return item.kind != .series && episodes.count == 1 ? episodes[0].links : []
        }
        if let cached = await OnlineSessionCache.shared.getAniLibria(key: cacheKey), !links(in: cached).isEmpty {
            return ("AniLibria", links(in: cached), nil)
        }
        guard item.kind != .series || selected != nil else { return ("AniLibria", [], nil) }
        var seen = Set<Int>()
        func check(_ id: Int) async -> [MediaLink] {
            guard seen.insert(id).inserted, seen.count <= 5 else { return [] }
            trace?.attempt("anilibria", String(id))
            do {
                let episodes = try await al.episodes(for: id)
                let found = links(in: episodes)
                if found.isEmpty { trace?.reject(.episode, candidate: String(id)) }
                else { await OnlineSessionCache.shared.setAniLibria(episodes, key: cacheKey) }
                return found
            } catch { trace?.failure(error); return [] }
        }
        if target.releaseScoped || selected == nil, let direct = item.aniLibriaIDs, direct.count == 1, let id = direct.first {
            let found = await check(id)
            if !found.isEmpty { return ("AniLibria", found, nil) }
        }
        for query in target.queries(limit: 4) {
            do {
                let rows = try await al.fetchReleaseMatches(query: query)
                var matches: [AniLibriaSource.SearchRelease] = []
                for row in rows {
                    if let reason = AniLibriaSource.rejection(row, for: target) {
                        trace?.reject(reason, candidate: String(row.id))
                        continue
                    }
                    matches.append(row)
                }
                let confirmed = matches.filter { target.malID != nil && target.malID == $0.mal?.id }
                if confirmed.isEmpty, Set(matches.map(\.id)).count > 1 { trace?.reject(.ambiguous); continue }
                for row in (confirmed.isEmpty ? matches : confirmed).prefix(2) {
                    let found = await check(row.id)
                    if !found.isEmpty { return ("AniLibria", found, nil) }
                }
            } catch {
                trace?.failure(error)
                if Task.isCancelled || (error as? URLError)?.code == .cannotConnectToHost { break }
            }
        }
        return ("AniLibria", [], nil)
    }

    private func resolveAnixartKodik(target: PlaybackDiscoveryTarget,
                                     onLinks: @escaping @Sendable ([MediaLink]) -> Void,
                                     onRegionDenial: @escaping @Sendable () -> Void) async -> (String, [MediaLink], String?) {
        let anixart = AnixartSource(session: session)
        let trace = SourceDiscoveryLog.current
        let episode = (target.releaseScoped ? target.local : target.global)?.number ?? 1
        let cacheKey = "\(target.item.id)|\(target.malID ?? 0)|\(target.global?.season ?? -1)"
        var seen = Set<Int>()
        if let cached = await OnlineSessionCache.shared.getAnixart(key: cacheKey) {
            seen.insert(cached)
            let links = await anixart.resolveStreams(releaseID: cached, episode: episode, onLinks: onLinks, onRegionDenial: onRegionDenial)
            if !links.isEmpty { return ("Kodik", [], nil) }
        }
        for query in target.queries(limit: 4) {
            do {
                let rows = try await anixart.searchReleases(query)
                let matches = rows.filter { row in
                    let names = [row.title_ru, row.title_original].compactMap { $0 }
                    let id = String(row.id)
                    if !target.releaseScoped, let season = target.global?.season,
                       (PlaybackDiscoveryTarget.explicitSeason(names) ?? 1) != season {
                        trace?.reject(.season, candidate: id)
                        return false
                    }
                    let kind: MediaKind? = (row.episodes_total ?? 0) > 1 ? .series : nil
                    let reason = target.rejection(names: names, year: row.year.flatMap(Int.init), kind: kind,
                                                  expectedEpisodeCount: target.releaseScoped ? target.item.episodeCount : nil,
                                                  candidateEpisodeCount: row.episodes_total)
                    if let reason { trace?.reject(reason, candidate: id); return false }
                    return true
                }
                if Set(matches.map(\.id)).count > 1 { trace?.reject(.ambiguous); continue }
                guard let release = matches.first, seen.insert(release.id).inserted, seen.count <= 3 else { continue }
                trace?.attempt("anixart", String(release.id))
                let links = await anixart.resolveStreams(releaseID: release.id, episode: episode, onLinks: onLinks, onRegionDenial: onRegionDenial)
                if !links.isEmpty {
                    await OnlineSessionCache.shared.setAnixart(release.id, key: cacheKey)
                    return ("Kodik", [], nil)
                }
            } catch {
                trace?.failure(error)
                break
            }
        }
        return ("Kodik", [], nil)
    }

    private func resolveAnimeLib(target: PlaybackDiscoveryTarget, onLinks: DeliverLinks,
                                 onRegionDenial: @escaping @Sendable () -> Void) async -> (String, [MediaLink], String?) {
        let source = AnimeLibSource(session: session)
        let trace = SourceDiscoveryLog.current
        let selected = target.releaseScoped ? target.local : target.global
        let targetSeason = selected?.season ?? 1
        let targetEpisode = selected?.number ?? 1
        let cacheKey = "\(target.item.id)|\(target.malID ?? 0)|\(target.releaseScoped)"

        let episodes: [AnimeLibSource.EpisodeEntry]
        if let cached = await OnlineSessionCache.shared.getAnimeLib(key: cacheKey) {
            episodes = cached
        } else {
            var matchedEntry: AnimeLibSource.SearchEntry?
            for query in target.queries(limit: 4) {
                guard !Task.isCancelled else { return ("AnimeLib", [], nil) }
                trace?.attempt("title", query)
                do {
                    let entries = try await source.search(query: query)
                    trace?.results(entries.count)
                    if let expectedMal = target.malID,
                       let shikiMatch = entries.first(where: { $0.shikimoriID == expectedMal }) {
                        matchedEntry = shikiMatch
                        break
                    }
                    let scored = entries.compactMap { entry -> (Double, AnimeLibSource.SearchEntry)? in
                        let names = entry.allNames
                        guard target.rejection(names: names, year: entry.year, kind: nil) == nil else { return nil }
                        let score = names.map { TitleMatching.similarityScore(candidate: $0, queries: target.queries(limit: 4)) }.max() ?? 0
                        return score > 0.35 ? (score, entry) : nil
                    }.sorted { $0.0 > $1.0 }
                    if let best = scored.first?.1 {
                        matchedEntry = best
                        break
                    }
                } catch {
                    trace?.failure(error)
                    continue
                }
            }
            guard let entry = matchedEntry, let slugURL = entry.slug_url, !slugURL.isEmpty else {
                return ("AnimeLib", [], nil)
            }
            do {
                trace?.attempt("animelib", slugURL)
                let fetched = try await source.episodes(slugURL: slugURL)
                guard !fetched.isEmpty else { return ("AnimeLib", [], nil) }
                await OnlineSessionCache.shared.setAnimeLib(fetched, key: cacheKey)
                episodes = fetched
            } catch {
                trace?.failure(error)
                return ("AnimeLib", [], nil)
            }
        }

        let matchedEpisode: AnimeLibSource.EpisodeEntry?
        if target.item.kind == .movie, target.local == nil, target.global == nil {
            matchedEpisode = episodes.first
        } else {
            matchedEpisode = episodes.first(where: { $0.seasonNumber == targetSeason && $0.episodeNumber == targetEpisode })
                ?? (target.releaseScoped ? episodes.first(where: { $0.episodeNumber == targetEpisode }) : nil)
        }
        guard let ep = matchedEpisode else {
            trace?.reject(.episode, candidate: String(targetEpisode))
            return ("AnimeLib", [], nil)
        }

        do {
            let players = try await source.players(episodeID: ep.id)
            guard !players.isEmpty else { return ("AnimeLib", [], nil) }
            let resolved = await source.resolveStreams(for: players, includeKodikFallback: false, onLinks: onLinks, onRegionDenial: onRegionDenial)
            if resolved.isEmpty {
                trace?.notApplicable()
            }
        } catch {
            trace?.failure(error)
        }
        return ("AnimeLib", [], nil)
    }

    private func resolveKodikAPI(token: String, plan: PlaybackDiscoveryPlan, onLinks: DeliverLinks,
                                 onRegionDenial: @Sendable () -> Void) async -> (String, [MediaLink], String?) {
        let source = KodikSource(session: session, token: token)
        let trace = SourceDiscoveryLog.current
        var checked = Set<String>()
        func check(_ rows: [LibraryItem], target: PlaybackDiscoveryTarget, imdb: String? = nil, mal: Int? = nil) async -> Bool {
            trace?.results(rows.count)
            var found = false
            for row in rows {
                guard !Task.isCancelled, checked.count < 8, let kodik = row.kodik else { break }
                let id = kodik.providerID
                let names = [row.title, row.originalTitle].compactMap { $0 } + (row.alternateTitles ?? [])
                if let mal, kodik.shikimoriID != mal { trace?.reject(.identity, candidate: id); continue }
                if let imdb, kodik.imdbID != imdb { trace?.reject(.identity, candidate: id); continue }
                if target.releaseScoped, let expected = target.malID, let actual = kodik.shikimoriID, expected != actual {
                    trace?.reject(.identity, candidate: id)
                    continue
                }
                if let reason = target.rejection(names: names, year: row.year, kind: row.kind, identified: mal != nil || imdb != nil) {
                    trace?.reject(reason, candidate: id)
                    continue
                }
                let selected = target.releaseScoped ? target.local : target.global
                if target.item.kind == .series, selected == nil { trace?.reject(.episode, candidate: id); continue }
                let links = Self.kodikLinks(in: kodik, fallbackSources: row.sources, selected: selected)
                if links.isEmpty {
                    let hasSeason = selected.map { selected in kodik.episodes.contains { Int($0.season) == selected.season } } ?? false
                    trace?.reject(hasSeason ? .episode : .season, candidate: id)
                }
                for embed in links {
                    guard let url = httpsURL(embed.url), checked.count < 8,
                          checked.insert(embed.url).inserted else { continue }
                    let batch = await KodikStreamResolver.resolve(embedURL: url, voice: kodik.translation?.label ?? embed.voice,
                                                                  session: session, onRegionDenial: onRegionDenial)
                    if !batch.isEmpty { onLinks(batch); found = true }
                }
            }
            return found
        }
        var transportFailed = false
        func query(_ key: String, _ value: String, target: PlaybackDiscoveryTarget,
                   imdb: String? = nil, mal: Int? = nil, fetch: () async throws -> [LibraryItem]) async -> Bool {
            guard !Task.isCancelled, !transportFailed else { return false }
            trace?.attempt(key, value)
            do { return await check(try await fetch(), target: target, imdb: imdb, mal: mal) }
            catch {
                trace?.failure(error)
                switch NetworkFailureKind.classify(error) {
                case .timeout, .tlsTimeout, .dnsBlocked, .connectionReset:
                    transportFailed = true
                    await OnlineSessionCache.shared.recordFailure(host: "kodik-api.com", error: error)
                default:
                    break
                }
                return false
            }
        }
        guard await !OnlineSessionCache.shared.shouldSkip(host: "kodik-api.com") else {
            return ("Kodik", [], nil)
        }
        if let release = plan.release, let mal = release.shikimoriID,
           await query("shikimori", String(mal), target: release, mal: mal, fetch: { try await source.search(shikimoriID: mal) }) {
            return ("Kodik", [], nil)
        }
        if !transportFailed, let imdb = plan.imdbID,
           await query("imdb", imdb, target: plan.target, imdb: imdb, fetch: { try await source.search(imdbID: imdb) }) {
            return ("Kodik", [], nil)
        }
        for scope in Self.scopes(plan.target, plan.release) {
            for name in scope.queries(limit: 4) {
                if await query("title", name, target: scope, fetch: { try await source.search(name) }) { return ("Kodik", [], nil) }
                if Task.isCancelled || transportFailed { return ("Kodik", [], nil) }
            }
        }
        return ("Kodik", [], nil)
    }

    static func kodikLinks(in kodik: KodikReference, fallbackSources: [MediaLink],
                           selected: PlaybackDiscoveryTarget.Episode?) -> [MediaLink] {
        if let selected {
            return kodik.episodes.filter { Int($0.season) == selected.season && Int($0.episode) == selected.number }.map(\.link)
        }
        guard kodik.episodes.isEmpty else { return [] }
        return fallbackSources.filter { link in
            guard let host = httpsURL(link.url)?.host else { return false }
            return KodikStreamResolver.isPlayerHost(host)
        }
    }

    // MARK: - HDRezka Resolution & Caching

    private func resolveHDRezkaWithFallback(
        target: PlaybackDiscoveryTarget,
        release: PlaybackDiscoveryTarget?,
        onLinks: @escaping DeliverLinks
    ) async -> (String, [MediaLink], String?) {
        var warning: String?
        for scope in Self.scopes(target, release) {
            let result = await resolveRezkaScope(scope, onLinks: onLinks)
            warning = result.warning ?? warning
            if result.found { return ("HDRezka", [], warning) }
        }
        return ("HDRezka", [], warning)
    }

    private func resolveRezkaScope(_ target: PlaybackDiscoveryTarget, onLinks: @escaping DeliverLinks) async -> (found: Bool, warning: String?) {
        let selected = target.releaseScoped ? target.local : target.global
        let item = target.item
        let effectiveSeason = selected?.season
        let episode = selected?.number
        let targetSeason = effectiveSeason ?? 1
        let isLikelySeries = item.kind == .series || effectiveSeason != nil
        if isLikelySeries, selected == nil { return (false, nil) }
        let trace = SourceDiscoveryLog.current
        let cacheKey = "\(item.id)|\(target.malID ?? 0)|s\(targetSeason)|\(target.releaseScoped)|m\(config.hdRezkaMirror)|auth\(!config.hdRezkaCookies.isEmpty)"
        let configuredMirror = HDRezkaSource(session: session, mirrorString: config.hdRezkaMirror).mirror
        func sourceForMirror(_ mirror: String) -> HDRezkaSource {
            let anonymous = HDRezkaSource(session: session, mirrorString: mirror)
            let cookie = HDRezkaSource.origin(of: anonymous.mirror) == HDRezkaSource.origin(of: configuredMirror)
                ? config.hdRezkaCookies : ""
            return HDRezkaSource(session: session, mirrorString: mirror, cookieHeader: cookie)
        }

        if let cached = await OnlineSessionCache.shared.getHDRezka(key: cacheKey) {
            let result = await resolveHDRezkaEpisodeOrMovie(
                source: sourceForMirror(cached.mirror), details: cached.details,
                matchSeason: cached.matchSeason,
                targetSeason: targetSeason, episode: episode, onLinks: onLinks
            )
            if !result.links.isEmpty { return (true, Self.rezkaAuthWarning(result.authRequired)) }
        }

        var mirrorCandidates = [configuredMirror.absoluteString]
        if let preferred = await MainActor.run(body: { NetworkManager.shared.preferredHost(for: "HDRezka") }) {
            mirrorCandidates.append("https://\(preferred)")
        }
        mirrorCandidates += HDRezkaSource.fallbackMirrors.map(\.absoluteString)

        var seenMirrors = Set<String>()
        let orderedMirrors = mirrorCandidates.filter { seenMirrors.insert($0.lowercased()).inserted }.prefix(3)

        var lastWarning: String?
        for mirrorStr in orderedMirrors {
            guard !Task.isCancelled else { break }
            let source = sourceForMirror(mirrorStr)
            if let host = source.mirror.host, await OnlineSessionCache.shared.shouldSkip(host: host) {
                trace?.attempt("mirror_cooldown", host)
                continue
            }
            trace?.attempt("mirror", source.mirror.host ?? "-")
            var matchedTitle: String?
            do {
                var seen = Set<URL>()
                for query in target.queries(limit: 4) {
                    try Task.checkCancellation()
                    let rows = try await source.search(query, maxVariants: 1) { rows in
                        rows.contains { Self.rezkaRejection($0, target: target, isSeries: isLikelySeries) == nil }
                    }
                    trace?.results(rows.count)
                    let matches = rows.filter { match in
                        if let reason = Self.rezkaRejection(match, target: target, isSeries: isLikelySeries) {
                            trace?.reject(reason, candidate: HDRezkaSource.extractFilmID(from: match.url))
                            return false
                        }
                        return true
                    }
                    let selectedMatch: HDRezkaSource.SearchResult?
                    if Set(matches.map(\.url)).count > 1 {
                        selectedMatch = Self.pickRezkaMatch(
                            from: matches,
                            titles: target.queries(limit: 4),
                            year: target.item.year,
                            season: targetSeason,
                            globalSeason: target.global?.season,
                            isSeries: isLikelySeries
                        )
                        if selectedMatch == nil { trace?.reject(.ambiguous); continue }
                    } else {
                        selectedMatch = matches.first
                    }
                    guard let match = selectedMatch, seen.count < 3, seen.insert(match.url).inserted else { continue }
                    matchedTitle = String(match.title.prefix(120))
                    trace?.attempt("matched_page", HDRezkaSource.extractFilmID(from: match.url) ?? "-")
                    guard let initial = try await source.fetchDetails(pageURL: match.url) else {
                        trace?.failure(MediaLocationError.invalidCatalog)
                        continue
                    }
                    guard !initial.isBlocked else {
                        trace?.reject(.unavailable, candidate: initial.filmID)
                        lastWarning = "HDRezka: страница недоступна для текущего региона или аккаунта."
                        continue
                    }
                    guard initial.isSeries == isLikelySeries else { trace?.reject(.kind, candidate: initial.filmID); continue }
                    let details = isLikelySeries && !target.releaseScoped
                        ? await source.resolvePartForSeason(details: initial, season: targetSeason) : initial
                    let matchSeason = target.releaseScoped || details.pageURL != initial.pageURL ? targetSeason : nil
                    let result = await resolveHDRezkaEpisodeOrMovie(
                        source: source, details: details, matchSeason: matchSeason,
                        targetSeason: targetSeason, episode: episode, onLinks: onLinks
                    )
                    lastWarning = Self.rezkaAuthWarning(result.authRequired) ?? lastWarning
                    if !result.links.isEmpty {
                        await OnlineSessionCache.shared.setHDRezka(
                            .init(mirror: mirrorStr, match: match, details: details, matchSeason: matchSeason), key: cacheKey
                        )
                        if let host = source.mirror.host {
                            await OnlineSessionCache.shared.recordSuccess(host: host)
                            await MainActor.run { NetworkManager.shared.rememberWorkingHost(host, for: "HDRezka") }
                        }
                        return (true, Self.rezkaAuthWarning(result.authRequired))
                    }
                }
            } catch let err as HDRezkaSource.AuthError {
                trace?.failure(err)
                if let matchedTitle {
                    lastWarning = "HDRezka: найдена карточка «\(matchedTitle)». \(err.localizedDescription)"
                } else if lastWarning == nil {
                    lastWarning = err.localizedDescription
                }
                DebugDiagnosticsStore.log("HDRezka", "domain=\(source.mirror.host ?? "") AuthError=\(err.localizedDescription)")
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { break }
                trace?.failure(error)
                if case MediaLocationError.http(let status) = error {
                    let note = status == 403 && source.cookieHeader.isEmpty
                        ? " Для этого адреса нет сохранённой сессии." : ""
                    lastWarning = lastWarning ?? "HDRezka: \(source.mirror.host ?? "зеркало") ответило HTTP \(status).\(note)"
                }
                if let host = source.mirror.host {
                    await OnlineSessionCache.shared.recordFailure(host: host, error: error)
                }
                DebugDiagnosticsStore.log("HDRezka", "domain=\(source.mirror.host ?? "") error=\(NetworkFailureKind.classify(error).shortLabel)")
            }
        }
        return (false, lastWarning)
    }

    static func rezkaAliasNames(for match: HDRezkaSource.SearchResult) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        func add(_ raw: String?) {
            guard let raw else { return }
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return }
            if seen.insert(clean.lowercased()).inserted {
                out.append(clean)
            }
            if clean.contains(" / ") {
                for part in clean.components(separatedBy: " / ") {
                    let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted {
                        out.append(trimmed)
                    }
                }
            }
        }
        add(match.title)
        add(match.originalTitle)
        return out
    }

    private static func rezkaRejection(_ match: HDRezkaSource.SearchResult, target: PlaybackDiscoveryTarget,
                                       isSeries: Bool) -> PlaybackDiscoveryTarget.Rejection? {
        let category = match.url.pathComponents.dropFirst().first
        if (isSeries && category == "films") || (!isSeries && category == "series") { return .kind }
        return target.rejection(names: Self.rezkaAliasNames(for: match), year: match.year, kind: nil)
    }

    private func resolveHDRezkaEpisodeOrMovie(
        source: HDRezkaSource,
        details: HDRezkaSource.PageDetails,
        matchSeason: Int?,
        targetSeason: Int,
        episode: Int?,
        onLinks: @escaping @Sendable ([MediaLink]) -> Void
    ) async -> (links: [MediaLink], authRequired: Bool) {
        let known = Set(details.seasons.map(\.id) + details.episodes.map(\.season))
        let ordinal = episode ?? 1
        let namedSeason = details.seasons.first { TitleMatching.extractedSeason(from: $0.name) == targetSeason }?.id
        var seasonID = namedSeason ?? String(targetSeason)
        // Only a page identified as this particular season can use a local
        // season number. Never borrow episode 1 from an unrelated season.
        if details.isSeries, namedSeason == nil, !known.contains(seasonID), matchSeason == targetSeason, known.count == 1,
           let local = known.first { seasonID = local }
        let listed = details.isSeries ? HDRezkaSource.advertisedEpisode(
            lineup: (details.seasons, details.episodes), season: targetSeason, episode: ordinal, standalone: matchSeason == targetSeason
        ) : nil
        if details.isSeries, listed == nil {
            SourceDiscoveryLog.current?.reject(known.contains(seasonID) ? .episode : .season, candidate: details.filmID)
        }
        return await source.probeTranslators(
            details.translators, filmID: details.filmID, pageURL: details.pageURL, favs: details.favs,
            isSeries: details.isSeries, season: listed?.season ?? seasonID, episode: listed?.episode ?? String(ordinal),
            chronologicalSeason: targetSeason, chronologicalEpisode: ordinal,
            standaloneSeason: matchSeason == targetSeason, requiresAdvertisedEpisode: listed == nil, onLinks: onLinks
        )
    }

    private static func rezkaAuthWarning(_ required: Bool) -> String? {
        required ? "HDRezka: часть вариантов недоступна для текущей сессии." : nil
    }

    static func pickRezkaMatch(from results: [HDRezkaSource.SearchResult], titles: [String], year: Int?, season: Int?,
                               globalSeason: Int? = nil, isSeries: Bool? = nil, exactSeasonOnly: Bool = false) -> HDRezkaSource.SearchResult? {
        let targetSeason = season ?? 1
        var best: (score: Double, result: HDRezkaSource.SearchResult)?
        for r in results {
            let category = r.url.pathComponents.dropFirst().first
            if (isSeries == true && category == "films") || (isSeries == false && category == "series") { continue }
            let aliases = Self.rezkaAliasNames(for: r)
            let titleScore = aliases.map { TitleMatching.similarityScore(candidate: $0, queries: titles) }.max() ?? 0
            guard titleScore >= 0.65 else { continue }

            var score = titleScore * 10
            let detectedSeason = TitleMatching.extractedSeason(from: r.title)
                ?? r.originalTitle.flatMap(TitleMatching.extractedSeason)
            let matchesGlobal = globalSeason != nil && detectedSeason == globalSeason
            if isSeries == false || season == nil {
                if let year, let ry = r.year, abs(year - ry) > 1 { continue }
            } else if exactSeasonOnly {
                if targetSeason > 1, detectedSeason != targetSeason, !matchesGlobal { continue }
                if targetSeason == 1, (detectedSeason ?? 1) != 1, !matchesGlobal { continue }
                if targetSeason == 1, !matchesGlobal, let year, let ry = r.year, abs(year - ry) > 1 { continue }
            } else if let detectedSeason, detectedSeason != targetSeason, detectedSeason != 1, !matchesGlobal {
                continue
            }
            if targetSeason > 1 || matchesGlobal {
                if detectedSeason == targetSeason || matchesGlobal { score += 5 }
                else if detectedSeason == 1 { score -= 1 }
            } else {
                if detectedSeason == nil || detectedSeason == 1 { score += 2 }
                else if (detectedSeason ?? 1) > 1 { score -= 2 }
            }
            if let year, let ry = r.year, abs(year - ry) <= 1, (targetSeason == 1 || detectedSeason == targetSeason || matchesGlobal) {
                score += 2
            }
            if best == nil || score > best!.score {
                best = (score, r)
            }
        }
        return best?.result
    }

    static func titleCandidates(for item: LibraryItem) -> [String] {
        var candidates: [String] = []
        func add(_ raw: String?) {
            guard let raw else { return }
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty, !candidates.contains(clean) {
                candidates.append(clean)
            }
        }
        add(item.title)
        add(item.originalTitle)
        for title in item.alternateTitles ?? [] { add(title) }
        return PlaybackDiscoveryTarget.names(candidates)
    }
}
