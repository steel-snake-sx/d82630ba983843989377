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
            #"\[(?:тв|tv)[-\s]*(\d+)\]"#,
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
            of: #"(?i)\s+(?:\[(?:тв|tv)[-\s]*\d+\]|\d+(?:st|nd|rd|th)?\s+(?:сезон|season)|(?:season|сезон|тв|tv)[-\s]*\d+|\d+|ii|iii|iv|v)$"#,
            with: "", options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Resolves standalone sequel cards (e.g. Shikimori "Фрирен 2" with UI season=1)
    /// into their true chronological season number (`2`) for multi-season sources.
    static func effectiveSeason(for item: LibraryItem, selectedSeason: Int?) -> Int? {
        guard let selectedSeason else { return nil }
        guard item.kind != .movie else { return selectedSeason }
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
    private var hdRezkaMatches: [String: CachedEntry<HDRezkaCachedMatch>] = [:]
    private var aniLibriaEpisodes: [String: CachedEntry<[AniLibriaSource.Episode]>] = [:]
    private var anixartReleases: [String: CachedEntry<Int>] = [:]
    private var filmixPosts: [String: CachedEntry<FilmixSource.PostResponse>] = [:]
    private var jacRedResults: [String: CachedEntry<[MediaLink]>] = [:]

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

    func getHDRezka(key: String) -> HDRezkaCachedMatch? { fresh(&hdRezkaMatches, key: key) }
    func setHDRezka(_ value: HDRezkaCachedMatch, key: String) { store(&hdRezkaMatches, key: key, value: value) }

    func getAniLibria(key: String) -> [AniLibriaSource.Episode]? { fresh(&aniLibriaEpisodes, key: key) }
    func setAniLibria(_ value: [AniLibriaSource.Episode], key: String) { store(&aniLibriaEpisodes, key: key, value: value) }

    func getAnixart(key: String) -> Int? { fresh(&anixartReleases, key: key) }
    func setAnixart(_ value: Int, key: String) { store(&anixartReleases, key: key, value: value) }

    func getFilmix(key: String) -> FilmixSource.PostResponse? { fresh(&filmixPosts, key: key) }
    func setFilmix(_ value: FilmixSource.PostResponse, key: String) { store(&filmixPosts, key: key, value: value) }

    func getJacRed(key: String) -> [MediaLink]? { fresh(&jacRedResults, key: key) }
    func setJacRed(_ value: [MediaLink], key: String) { store(&jacRedResults, key: key, value: value) }
}

/// Unified native stream & episode resolver across CDNVideoHub, Collaps,
/// HDRezka, Filmix, AniLibria, Anixart/Kodik, and JacRed.
struct OnlineResolver {
    struct Configuration: Equatable, Sendable {
        var cdnVideoHubEnabled: Bool = true
        var collapsEnabled: Bool = true
        var hdRezkaEnabled: Bool = true
        var hdRezkaMirror: String = ""
        var hdRezkaCookies: String = ""
        var filmixEnabled: Bool = true
        var filmixToken: String = ""
        var anixartKodikEnabled: Bool = true
        var aniLibriaEnabled: Bool = true
        var kodikToken: String = ""
        var jacRedEnabled: Bool = true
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

    /// Streams providers independently, including incremental voice results
    /// and silent completion. Batch callers can request only one provider.
    func streamResolve(
        for item: LibraryItem,
        imdbID: String?,
        season: Int?,
        episode: Int?,
        onlySource: String? = nil,
        displayedSeason: Int? = nil,
        excludingSource: String? = nil
    ) -> AsyncStream<SourceUpdate> {
        let titleCandidates = Self.titleCandidates(for: item)
        let isAnime = Self.isAnimeLike(item)
        let effectiveSeason = displayedSeason ?? TitleMatching.effectiveSeason(for: item, selectedSeason: season)

        return AsyncStream { continuation in
            let worker = Task {
                await withTaskGroup(of: (String, (String, [MediaLink], String?)).self) { group in
                    var inFlight: [String: Int] = [:]
                    var jobs: [(name: String, work: @Sendable () async -> (String, [MediaLink], String?))] = []
                    func add(_ name: String, _ work: @escaping @Sendable () async -> (String, [MediaLink], String?)) {
                        guard name != excludingSource, onlySource == nil || onlySource == name else { return }
                        jobs.append((name, work))
                    }

                    // 1. CDN VideoHub
                    if config.cdnVideoHubEnabled, let imdbID {
                        add("CDN VideoHub") {
                            await resolveCDNVideoHub(imdbID: imdbID, season: effectiveSeason, episode: episode)
                        }
                    }

                    // 2. Collaps
                    if config.collapsEnabled, let imdbID {
                        add("Collaps") {
                            await resolveCollaps(imdbID: imdbID, season: effectiveSeason, episode: episode)
                        }
                    }

                    // 3. HDRezka
                    if config.hdRezkaEnabled, !titleCandidates.isEmpty {
                        add("HDRezka") {
                            await resolveHDRezkaWithFallback(
                                item: item,
                                titles: titleCandidates,
                                effectiveSeason: effectiveSeason,
                                episode: episode,
                                onLinks: { continuation.yield(.init(sourceName: "HDRezka", links: $0, phase: .result)) }
                            )
                        }
                    }

                    // 4. Filmix
                    if config.filmixEnabled, !titleCandidates.isEmpty {
                        add("Filmix") {
                            await resolveFilmix(item: item, titles: titleCandidates, uiSeason: season, effectiveSeason: effectiveSeason, episode: episode)
                        }
                    }

                    // 5. AniLibria
                    // General TV catalogs do not always classify an anime as
                    // animation. Let AniLibria's title/type/season matcher
                    // decide instead of excluding those cards up front.
                    if config.aniLibriaEnabled, (isAnime || item.kind == .series), !titleCandidates.isEmpty {
                        let targetEp = episode ?? 1
                        add("AniLibria") {
                            await resolveAniLibria(item: item, titles: titleCandidates, season: effectiveSeason, episode: targetEp)
                        }
                    }

                    // 6. Anixart + Kodik
                    if config.anixartKodikEnabled, isAnime, !titleCandidates.isEmpty {
                        let targetEp = episode ?? 1
                        add("Kodik") {
                            await resolveAnixartKodik(
                                item: item, titles: titleCandidates, season: effectiveSeason, episode: targetEp,
                                onLinks: { continuation.yield(.init(sourceName: "Kodik", links: $0, phase: .result)) },
                                onRegionDenial: { continuation.yield(.init(sourceName: "Kodik", warning: KodikStreamResolver.regionWarning, phase: .result)) }
                            )
                        }
                    }

                    // 7. Kodik API search (when token is configured)
                    let token = config.kodikToken.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !token.isEmpty, (isAnime || item.kodik != nil), !titleCandidates.isEmpty {
                        add("Kodik") {
                            await resolveKodikAPI(
                                token: token, titles: titleCandidates, uiSeason: season, effectiveSeason: effectiveSeason, episode: episode,
                                onRegionDenial: { continuation.yield(.init(sourceName: "Kodik", warning: KodikStreamResolver.regionWarning, phase: .result)) }
                            )
                        }
                    }

                    // Embedded Kodik links on catalog item
                    if let kodik = item.kodik {
                        let targetLinks = Self.kodikLinks(in: kodik, fallbackSources: item.sources, uiSeason: season, effectiveSeason: effectiveSeason, episode: episode)
                        for embed in targetLinks.prefix(4) {
                            if let url = httpsURL(embed.url) {
                                add("Kodik") {
                                    let resolved = await KodikStreamResolver.resolve(embedURL: url, voice: embed.voice, session: session) {
                                        continuation.yield(.init(sourceName: "Kodik", warning: KodikStreamResolver.regionWarning, phase: .result))
                                    }
                                    return ("Kodik", resolved, nil)
                                }
                            }
                        }
                    }

                    // 8. JacRed built-in torrents
                    if config.jacRedEnabled, !titleCandidates.isEmpty {
                        add("JacRed (Торренты)") {
                            let cacheKey = "\(item.id)|\(effectiveSeason ?? 0)|\(item.kind?.rawValue ?? "")"
                            if let cached = await OnlineSessionCache.shared.getJacRed(key: cacheKey) {
                                return ("JacRed (Торренты)", cached, nil)
                            }
                            let jac = JacRedSource(session: session)
                            let links = await jac.search(
                                queries: titleCandidates,
                                year: item.year,
                                isSeries: item.kind == .series || effectiveSeason != nil
                            )
                            if !links.isEmpty {
                                await OnlineSessionCache.shared.setJacRed(links, key: cacheKey)
                            }
                            return ("JacRed (Торренты)", links, nil)
                        }
                    }

                    for (name, work) in jobs {
                        if inFlight[name] == nil {
                            continuation.yield(.init(sourceName: name, phase: .started))
                        }
                        inFlight[name, default: 0] += 1
                        group.addTask { (name, await work()) }
                    }
                    for await (name, result) in group {
                        if Task.isCancelled { break }
                        if !result.1.isEmpty || result.2 != nil {
                            continuation.yield(.init(sourceName: result.0, links: result.1, warning: result.2, phase: .result))
                        }
                        inFlight[name, default: 1] -= 1
                        if inFlight[name] == 0 { continuation.yield(.init(sourceName: name, phase: .finished)) }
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

    private func resolveCDNVideoHub(imdbID: String, season: Int?, episode: Int?) async -> (String, [MediaLink], String?) {
        let source = CDNVideoHubPlayerSource(session: session)
        let playlist: CDNVideoHubPlayerSource.Playlist
        if let cached = await OnlineSessionCache.shared.getCDNPlaylist(imdbID: imdbID) {
            playlist = cached
        } else if let fetched = try? await source.playlist(imdbID: imdbID) {
            await OnlineSessionCache.shared.setCDNPlaylist(fetched, imdbID: imdbID)
            playlist = fetched
        } else {
            return ("CDN VideoHub", [], nil)
        }
        let matching: [CDNVideoHubPlayerSource.PlaylistItem]
        if let season, let episode {
            matching = playlist.items.filter { $0.season == season && $0.episode == episode }
        } else {
            matching = playlist.items.filter { $0.season == nil }
        }
        let links = await source.resolveStreams(for: matching)
        return ("CDN VideoHub", links, nil)
    }

    private func resolveCollaps(imdbID: String, season: Int?, episode: Int?) async -> (String, [MediaLink], String?) {
        let source = CollapsSource(session: session)
        let res: CollapsSource.Result
        if let cached = await OnlineSessionCache.shared.getCollaps(imdbID: imdbID) {
            res = cached
        } else if let fetched = await source.fetch(imdbID: imdbID) {
            await OnlineSessionCache.shared.setCollaps(fetched, imdbID: imdbID)
            res = fetched
        } else {
            return ("Collaps", [], nil)
        }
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

    private func resolveFilmix(item: LibraryItem, titles: [String], uiSeason: Int?, effectiveSeason: Int?, episode: Int?) async -> (String, [MediaLink], String?) {
        let source = FilmixSource(session: session, userToken: config.filmixToken)
        let cacheKey = "\(item.id)|\(effectiveSeason ?? 0)"
        if let post = await OnlineSessionCache.shared.getFilmix(key: cacheKey) {
            let links = Self.filmixLinks(from: post, uiSeason: uiSeason, effectiveSeason: effectiveSeason, episode: episode)
            if !links.isEmpty { return ("Filmix", links, nil) }
        }
        for query in titles.prefix(2) {
            let results = await source.search(query)
            let picked = results.first { entry in
                if let year = item.year, let ey = entry.year, abs(year - ey) > 1 { return false }
                return true
            } ?? results.first
            if let picked, let post = await source.post(id: picked.id) {
                await OnlineSessionCache.shared.setFilmix(post, key: cacheKey)
                let links = Self.filmixLinks(from: post, uiSeason: uiSeason, effectiveSeason: effectiveSeason, episode: episode)
                if !links.isEmpty { return ("Filmix", links, nil) }
            }
        }
        return ("Filmix", [], nil)
    }

    private static func filmixLinks(from post: FilmixSource.PostResponse, uiSeason: Int?, effectiveSeason: Int?, episode: Int?) -> [MediaLink] {
        let primary = FilmixSource.links(from: post, season: effectiveSeason, episode: episode)
        if !primary.isEmpty { return primary }
        if let uiSeason, uiSeason != effectiveSeason {
            return FilmixSource.links(from: post, season: uiSeason, episode: episode)
        }
        return []
    }

    private func resolveAniLibria(item: LibraryItem, titles: [String], season: Int?, episode: Int) async -> (String, [MediaLink], String?) {
        let al = AniLibriaSource(session: session)
        let cacheKey = "\(item.id)|\(season ?? 0)"
        func links(in episodes: [AniLibriaSource.Episode]) -> [MediaLink] {
            (episodes.first { $0.ordinal == Double(episode) }
                ?? (episodes.count == 1 && item.kind == .movie ? episodes.first : nil))?.links ?? []
        }
        if let cached = await OnlineSessionCache.shared.getAniLibria(key: cacheKey), !links(in: cached).isEmpty {
            return ("AniLibria", links(in: cached), nil)
        }
        // A single catalog-linked release is already an exact identity for
        // that card's own season, not for every season of a merged TV series.
        let direct = item.aniLibriaIDs ?? []
        let ownSeason = TitleMatching.inferredTitleSeason(for: item) ?? 1
        let directID = direct.count == 1 && ownSeason == (season ?? 1) ? direct.first : nil
        if let directID, let eps = try? await al.episodes(for: directID), !links(in: eps).isEmpty {
            await OnlineSessionCache.shared.setAniLibria(eps, key: cacheKey)
            return ("AniLibria", links(in: eps), nil)
        }
        if let matched = await al.findBestRelease(queries: titles, year: item.year, season: season, kind: item.kind),
           matched.id != directID, let eps = try? await al.episodes(for: matched.id) {
            let found = links(in: eps)
            if !found.isEmpty {
                await OnlineSessionCache.shared.setAniLibria(eps, key: cacheKey)
                return ("AniLibria", found, nil)
            }
        }
        return ("AniLibria", [], nil)
    }

    private func resolveAnixartKodik(item: LibraryItem, titles: [String], season: Int?, episode: Int,
                                    onLinks: @escaping @Sendable ([MediaLink]) -> Void,
                                    onRegionDenial: @escaping @Sendable () -> Void) async -> (String, [MediaLink], String?) {
        let anixart = AnixartSource(session: session)
        let cacheKey = "\(item.id)|\(season ?? 0)"
        let releaseID: Int
        if let cached = await OnlineSessionCache.shared.getAnixart(key: cacheKey) {
            releaseID = cached
        } else if let release = await anixart.search(queries: titles, season: season, kind: item.kind) {
            await OnlineSessionCache.shared.setAnixart(release.id, key: cacheKey)
            releaseID = release.id
        } else {
            return ("Kodik", [], nil)
        }
        _ = await anixart.resolveStreams(releaseID: releaseID, episode: episode, onLinks: onLinks, onRegionDenial: onRegionDenial)
        return ("Kodik", [], nil)
    }

    private func resolveKodikAPI(token: String, titles: [String], uiSeason: Int?, effectiveSeason: Int?, episode: Int?,
                                 onRegionDenial: @Sendable () -> Void) async -> (String, [MediaLink], String?) {
        let source = KodikSource(session: session, token: token)
        var resolved: [MediaLink] = []
        for q in titles.prefix(2) {
            guard let items = try? await source.search(q), !items.isEmpty else { continue }
            let filtered = items.filter {
                TitleMatching.similarityScore(candidate: $0.title, queries: titles) >= 0.65
                    || TitleMatching.similarityScore(candidate: $0.originalTitle ?? "", queries: titles) >= 0.65
            }
            let candidates = (filtered.isEmpty ? items : filtered).sorted { a, b in
                let target = effectiveSeason ?? uiSeason ?? 1
                let sa = TitleMatching.extractedSeason(from: a.title) ?? 1
                let sb = TitleMatching.extractedSeason(from: b.title) ?? 1
                return (sa == target ? 1 : 0) > (sb == target ? 1 : 0)
            }.prefix(4)

            for kItem in candidates {
                let targetLinks: [MediaLink]
                if let kodik = kItem.kodik, let episode {
                    let sPrimary = effectiveSeason ?? uiSeason
                    let primaryMatches = kodik.episodes
                        .filter { ($0.season == String(sPrimary ?? 1)) && Int($0.episode) == episode }
                        .map(\.link)
                    if !primaryMatches.isEmpty {
                        targetLinks = primaryMatches
                    } else if let uiSeason, uiSeason != sPrimary {
                        targetLinks = kodik.episodes
                            .filter { Int($0.season) == uiSeason && Int($0.episode) == episode }
                            .map(\.link)
                    } else {
                        targetLinks = kodik.episodes
                            .filter { Int($0.episode) == episode }
                            .map(\.link)
                    }
                } else {
                    targetLinks = kItem.sources
                }
                for embed in targetLinks.prefix(2) {
                    if let url = httpsURL(embed.url) {
                        let batch = await KodikStreamResolver.resolve(
                            embedURL: url, voice: kItem.kodik?.translation?.label ?? embed.voice,
                            session: session, onRegionDenial: onRegionDenial
                        )
                        resolved.append(contentsOf: batch)
                    }
                }
            }
            if !resolved.isEmpty { break }
        }
        return ("Kodik", resolved, nil)
    }

    private static func kodikLinks(in kodik: KodikReference, fallbackSources: [MediaLink], uiSeason: Int?, effectiveSeason: Int?, episode: Int?) -> [MediaLink] {
        if let episode {
            let seasons = [effectiveSeason, uiSeason].compactMap { $0 }
            for s in seasons {
                let matches = kodik.episodes.filter { Int($0.season) == s && Int($0.episode) == episode }.map(\.link)
                if !matches.isEmpty { return matches }
            }
            return kodik.episodes.filter { Int($0.episode) == episode }.map(\.link)
        }
        return fallbackSources.filter { link in
            guard let host = httpsURL(link.url)?.host else { return false }
            return KodikStreamResolver.isPlayerHost(host)
        }
    }

    // MARK: - HDRezka Resolution & Caching

    private func resolveHDRezkaWithFallback(
        item: LibraryItem,
        titles: [String],
        effectiveSeason: Int?,
        episode: Int?,
        onLinks: @escaping @Sendable ([MediaLink]) -> Void
    ) async -> (String, [MediaLink], String?) {
        let targetSeason = effectiveSeason ?? 1
        let isLikelySeries = item.kind == .series || effectiveSeason != nil
        let cacheKey = "\(item.id)|s\(targetSeason)|m\(config.hdRezkaMirror)|auth\(!config.hdRezkaCookies.isEmpty)"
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
            if !result.links.isEmpty { return ("HDRezka", [], Self.rezkaAuthWarning(result.authRequired)) }
        }

        var mirrorCandidates = [configuredMirror.absoluteString]
        if let preferred = await MainActor.run(body: { NetworkManager.shared.preferredHost(for: "HDRezka") }) {
            mirrorCandidates.append("https://\(preferred)")
        }
        mirrorCandidates += HDRezkaSource.fallbackMirrors.map(\.absoluteString)

        var seenMirrors = Set<String>()
        let orderedMirrors = mirrorCandidates.filter { seenMirrors.insert($0.lowercased()).inserted }

        var lastWarning: String?
        for mirrorStr in orderedMirrors {
            guard !Task.isCancelled else { break }
            let source = sourceForMirror(mirrorStr)
            if let host = source.mirror.host, await OnlineSessionCache.shared.shouldSkip(host: host) {
                continue
            }
            do {
                guard let match = try await findRezkaMatch(
                    source: source, titles: titles, year: item.year, season: effectiveSeason, isSeries: isLikelySeries
                ) else {
                    continue
                }
                guard let initial = try await source.fetchDetails(pageURL: match.url) else { continue }
                guard !initial.isBlocked else {
                    lastWarning = "HDRezka: страница недоступна для текущего региона или аккаунта."
                    continue
                }
                let details = isLikelySeries ? await source.resolvePartForSeason(details: initial, season: targetSeason) : initial
                guard !details.isBlocked, details.isSeries == isLikelySeries else { continue }
                let matchSeason = details.pageURL == initial.pageURL
                    ? TitleMatching.extractedSeason(from: match.title) : targetSeason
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
                    return ("HDRezka", [], Self.rezkaAuthWarning(result.authRequired))
                }
            } catch let err as HDRezkaSource.AuthError {
                lastWarning = lastWarning ?? err.localizedDescription
                DebugDiagnosticsStore.log("HDRezka", "domain=\(source.mirror.host ?? "") AuthError=\(err.localizedDescription)")
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { break }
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
        return ("HDRezka", [], lastWarning)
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
        return await source.probeTranslators(
            details.translators, filmID: details.filmID, pageURL: details.pageURL, favs: details.favs,
            isSeries: details.isSeries, season: listed?.season ?? seasonID, episode: listed?.episode ?? String(ordinal),
            chronologicalSeason: targetSeason, chronologicalEpisode: ordinal,
            standaloneSeason: matchSeason == targetSeason, onLinks: onLinks
        )
    }

    private static func rezkaAuthWarning(_ required: Bool) -> String? {
        required ? "HDRezka: часть вариантов недоступна для текущей сессии." : nil
    }

    private func findRezkaMatch(source: HDRezkaSource, titles: [String], year: Int?, season: Int?, isSeries: Bool) async throws -> HDRezkaSource.SearchResult? {
        var combined: [HDRezkaSource.SearchResult] = []
        var seen = Set<URL>()
        var lastError: Error?
        for q in titles.prefix(3) {
            try Task.checkCancellation()
            do {
                let found = try await source.search(q) { results in
                    Self.pickRezkaMatch(from: results, titles: titles, year: year, season: season, isSeries: isSeries,
                                       exactSeasonOnly: true) != nil
                }
                if let exact = Self.pickRezkaMatch(from: found, titles: titles, year: year, season: season, isSeries: isSeries,
                                                  exactSeasonOnly: true) { return exact }
                combined.append(contentsOf: found.filter { seen.insert($0.url).inserted })
            } catch {
                try Task.checkCancellation()
                lastError = error
                if HDRezkaSource.stopsSearchOnMirror(error) { throw error }
            }
        }
        if let best = Self.pickRezkaMatch(from: combined, titles: titles, year: year, season: season, isSeries: isSeries) {
            return best
        }
        if combined.isEmpty, let lastError { throw lastError }
        return nil
    }

    static func pickRezkaMatch(from results: [HDRezkaSource.SearchResult], titles: [String], year: Int?, season: Int?,
                               isSeries: Bool? = nil, exactSeasonOnly: Bool = false) -> HDRezkaSource.SearchResult? {
        let targetSeason = season ?? 1
        var best: (score: Double, result: HDRezkaSource.SearchResult)?
        for r in results {
            let category = r.url.pathComponents.dropFirst().first
            if (isSeries == true && category == "films") || (isSeries == false && category == "series") { continue }
            let primaryScore = TitleMatching.similarityScore(candidate: r.title, queries: titles)
            let origScore = r.originalTitle.map { TitleMatching.similarityScore(candidate: $0, queries: titles) } ?? 0
            let titleScore = max(primaryScore, origScore)
            guard titleScore >= 0.65 else { continue }

            var score = titleScore * 10
            let detectedSeason = TitleMatching.extractedSeason(from: r.title)
                ?? r.originalTitle.flatMap(TitleMatching.extractedSeason)
            if isSeries == false || season == nil {
                if let year, let ry = r.year, abs(year - ry) > 1 { continue }
            } else if exactSeasonOnly {
                if targetSeason > 1, detectedSeason != targetSeason { continue }
                if targetSeason == 1, (detectedSeason ?? 1) != 1 { continue }
                if targetSeason == 1, let year, let ry = r.year, abs(year - ry) > 1 { continue }
            } else if let detectedSeason, detectedSeason != targetSeason, detectedSeason != 1 {
                continue
            }
            if targetSeason > 1 {
                if detectedSeason == targetSeason { score += 5 }
                else if detectedSeason == 1 { score -= 1 }
            } else {
                if detectedSeason == nil || detectedSeason == 1 { score += 2 }
                else if (detectedSeason ?? 1) > 1 { score -= 2 }
            }
            if let year, let ry = r.year, abs(year - ry) <= 1, (targetSeason == 1 || detectedSeason == targetSeason) {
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
        if item.kind != .movie {
            for base in [item.title, item.originalTitle].compactMap({ $0 }) {
                add(TitleMatching.withoutSeasonSuffix(base))
            }
        }
        return candidates
    }
}
