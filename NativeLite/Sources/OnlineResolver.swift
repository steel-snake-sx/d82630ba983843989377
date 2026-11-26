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
            #"\b(?:season|сезон|часть|part)[-\s]*(\d+)\b"#,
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
        let details: HDRezkaSource.PageDetails?
        let filmID: String?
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

    /// Streams each source's resolved links incrementally as soon as that source finishes,
    /// so fast sources display immediately without waiting for slow mirrors or timeouts.
    func streamResolve(
        for item: LibraryItem,
        imdbID: String?,
        season: Int?,
        episode: Int?
    ) -> AsyncStream<(sourceName: String, links: [MediaLink], warning: String?)> {
        let titleCandidates = Self.titleCandidates(for: item)
        let isAnime = Self.isAnimeLike(item)
        let effectiveSeason = TitleMatching.effectiveSeason(for: item, selectedSeason: season)

        return AsyncStream { continuation in
            let worker = Task {
                await withTaskGroup(of: (String, [MediaLink], String?).self) { group in
                    // 1. CDN VideoHub
                    if config.cdnVideoHubEnabled, let imdbID {
                        group.addTask {
                            await resolveCDNVideoHub(imdbID: imdbID, season: effectiveSeason, episode: episode)
                        }
                    }

                    // 2. Collaps
                    if config.collapsEnabled, let imdbID {
                        group.addTask {
                            await resolveCollaps(imdbID: imdbID, season: effectiveSeason, episode: episode)
                        }
                    }

                    // 3. HDRezka
                    if config.hdRezkaEnabled, !titleCandidates.isEmpty {
                        group.addTask {
                            await resolveHDRezkaWithFallback(
                                item: item,
                                titles: titleCandidates,
                                uiSeason: season,
                                effectiveSeason: effectiveSeason,
                                episode: episode
                            )
                        }
                    }

                    // 4. Filmix
                    if config.filmixEnabled, !titleCandidates.isEmpty {
                        group.addTask {
                            await resolveFilmix(item: item, titles: titleCandidates, uiSeason: season, effectiveSeason: effectiveSeason, episode: episode)
                        }
                    }

                    // 5. AniLibria
                    if config.aniLibriaEnabled, isAnime, !titleCandidates.isEmpty {
                        let targetEp = episode ?? 1
                        group.addTask {
                            await resolveAniLibria(item: item, titles: titleCandidates, season: effectiveSeason, episode: targetEp)
                        }
                    }

                    // 6. Anixart + Kodik
                    if config.anixartKodikEnabled, isAnime, !titleCandidates.isEmpty {
                        let targetEp = episode ?? 1
                        group.addTask {
                            await resolveAnixartKodik(item: item, titles: titleCandidates, season: effectiveSeason, episode: targetEp)
                        }
                    }

                    // 7. Kodik API search (when token is configured)
                    let token = config.kodikToken.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !token.isEmpty, (isAnime || item.kodik != nil), !titleCandidates.isEmpty {
                        group.addTask {
                            await resolveKodikAPI(token: token, titles: titleCandidates, uiSeason: season, effectiveSeason: effectiveSeason, episode: episode)
                        }
                    }

                    // Embedded Kodik links on catalog item
                    if let kodik = item.kodik {
                        let targetLinks = Self.kodikLinks(in: kodik, fallbackSources: item.sources, uiSeason: season, effectiveSeason: effectiveSeason, episode: episode)
                        for embed in targetLinks.prefix(4) {
                            if let url = httpsURL(embed.url) {
                                group.addTask {
                                    let resolved = await KodikStreamResolver.resolve(embedURL: url, voice: embed.voice, session: session)
                                    return ("Kodik", resolved, nil)
                                }
                            }
                        }
                    }

                    // 8. JacRed built-in torrents
                    if config.jacRedEnabled, !titleCandidates.isEmpty {
                        group.addTask {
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

                    for await result in group {
                        if Task.isCancelled { break }
                        if !result.1.isEmpty || result.2 != nil {
                            continuation.yield(result)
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
        for await (name, links, warning) in streamResolve(for: item, imdbID: imdbID, season: season, episode: episode) {
            for link in links {
                out.variants.append((name, link))
            }
            if let warning { out.warnings.append(warning) }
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
        var cachedEpisodes = await OnlineSessionCache.shared.getAniLibria(key: cacheKey)

        if cachedEpisodes == nil {
            var releaseIDs: [Int] = []
            if let matched = await al.findBestRelease(queries: titles, year: item.year, season: season, kind: item.kind) {
                releaseIDs.append(matched.id)
            } else if let direct = item.aniLibriaIDs, !direct.isEmpty {
                releaseIDs.append(contentsOf: direct.prefix(2))
            }
            for rid in releaseIDs {
                if let eps = try? await al.episodes(for: rid), !eps.isEmpty {
                    cachedEpisodes = eps
                    await OnlineSessionCache.shared.setAniLibria(eps, key: cacheKey)
                    break
                }
            }
        }

        guard let episodes = cachedEpisodes else { return ("AniLibria", [], nil) }
        if let ep = episodes.first(where: { abs($0.ordinal - Double(episode)) < 0.01 })
            ?? episodes.first(where: { Int($0.ordinal.rounded()) == episode })
            ?? (episodes.count == 1 && item.kind == .movie ? episodes.first : nil) {
            return ("AniLibria", ep.links, nil)
        }
        return ("AniLibria", [], nil)
    }

    private func resolveAnixartKodik(item: LibraryItem, titles: [String], season: Int?, episode: Int) async -> (String, [MediaLink], String?) {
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
        let links = await anixart.resolveStreams(releaseID: releaseID, episode: episode)
        return ("Kodik", links, nil)
    }

    private func resolveKodikAPI(token: String, titles: [String], uiSeason: Int?, effectiveSeason: Int?, episode: Int?) async -> (String, [MediaLink], String?) {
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
                        let batch = await KodikStreamResolver.resolve(embedURL: url, voice: kItem.kodik?.translation?.label ?? embed.voice, session: session)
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
        return fallbackSources.filter { $0.url.contains("kodik") }
    }

    // MARK: - HDRezka Resolution & Caching

    private func resolveHDRezkaWithFallback(
        item: LibraryItem,
        titles: [String],
        uiSeason: Int?,
        effectiveSeason: Int?,
        episode: Int?
    ) async -> (String, [MediaLink], String?) {
        let targetSeason = effectiveSeason ?? 1
        let isLikelySeries = item.kind == .series || effectiveSeason != nil || uiSeason != nil
        let cacheKey = "\(item.id)|s\(targetSeason)|m\(config.hdRezkaMirror)|auth\(!config.hdRezkaCookies.isEmpty)"

        if let cached = await OnlineSessionCache.shared.getHDRezka(key: cacheKey) {
            let source = HDRezkaSource(session: session, mirrorString: cached.mirror, cookieHeader: config.hdRezkaCookies)
            if let details = cached.details {
                let links = await resolveHDRezkaEpisodeOrMovie(
                    source: source,
                    details: details,
                    targetSeason: targetSeason,
                    uiSeason: uiSeason,
                    episode: episode
                )
                if !links.isEmpty { return ("HDRezka", links, nil) }
            } else if let filmID = cached.filmID {
                let direct = await source.resolveDirectByFilmID(
                    filmID: filmID,
                    pageURL: cached.match.url,
                    isSeries: isLikelySeries,
                    season: targetSeason,
                    episode: episode,
                    alternateSeason: uiSeason
                )
                if !direct.links.isEmpty { return ("HDRezka", direct.links, nil) }
            }
        }

        let configuredTrimmed = config.hdRezkaMirror.trimmingCharacters(in: .whitespacesAndNewlines)
        var mirrorCandidates: [String] = []
        if let preferred = await MainActor.run(body: { NetworkManager.shared.preferredHost(for: "HDRezka") }) {
            mirrorCandidates.append("https://\(preferred)")
        }
        if !configuredTrimmed.isEmpty && !configuredTrimmed.localizedCaseInsensitiveContains("rezka.ag") {
            mirrorCandidates.append(configuredTrimmed)
        }
        mirrorCandidates.append("https://hdrzk.org")
        if !configuredTrimmed.isEmpty {
            mirrorCandidates.append(configuredTrimmed)
        }
        mirrorCandidates.append("https://rezka.ag")

        var seenMirrors = Set<String>()
        let orderedMirrors = mirrorCandidates.filter { seenMirrors.insert($0.lowercased()).inserted }

        var lastWarning: String?
        for mirrorStr in orderedMirrors {
            let source = HDRezkaSource(session: session, mirrorString: mirrorStr, cookieHeader: config.hdRezkaCookies)
            if let host = source.mirror.host, await OnlineSessionCache.shared.shouldSkip(host: host) {
                continue
            }
            do {
                guard let match = try await findRezkaMatch(source: source, titles: titles, year: item.year, season: effectiveSeason) else {
                    continue
                }
                let matchSeries = isLikelySeries || TitleMatching.extractedSeason(from: match.title) != nil

                do {
                    if let initialDetails = try await source.fetchDetails(pageURL: match.url) {
                        let details = await source.resolvePartForSeason(details: initialDetails, season: targetSeason)
                        if details.isBlocked {
                            lastWarning = "HDRezka: контент недоступен для текущего региона или требует авторизации."
                            continue
                        }
                        let links = await resolveHDRezkaEpisodeOrMovie(
                            source: source,
                            details: details,
                            targetSeason: targetSeason,
                            uiSeason: uiSeason,
                            episode: episode
                        )
                        if !links.isEmpty {
                            await OnlineSessionCache.shared.setHDRezka(
                                .init(mirror: mirrorStr, match: match, details: details, filmID: details.filmID),
                                key: cacheKey
                            )
                            if let host = source.mirror.host {
                                await MainActor.run { NetworkManager.shared.rememberWorkingHost(host, for: "HDRezka") }
                            }
                            return ("HDRezka", links, nil)
                        }
                    }
                } catch {
                    DebugDiagnosticsStore.log("HDRezka", "stage=pageError domain=\(source.mirror.host ?? "") err=\(NetworkFailureKind.classify(error).shortLabel) -> пробуем direct AJAX")
                }

                // Direct AJAX fallback by filmID when detail HTML is blocked by 403/Anubis
                if let filmID = HDRezkaSource.extractFilmID(from: match.url) ?? (match.id.allSatisfy(\.isNumber) ? match.id : nil) {
                    let direct = await source.resolveDirectByFilmID(
                        filmID: filmID,
                        pageURL: match.url,
                        isSeries: matchSeries,
                        season: targetSeason,
                        episode: episode,
                        alternateSeason: uiSeason
                    )
                    if !direct.links.isEmpty {
                        await OnlineSessionCache.shared.setHDRezka(
                            .init(mirror: mirrorStr, match: match, details: nil, filmID: filmID),
                            key: cacheKey
                        )
                        if let host = source.mirror.host {
                            await MainActor.run { NetworkManager.shared.rememberWorkingHost(host, for: "HDRezka") }
                        }
                        return ("HDRezka", direct.links, nil)
                    }
                    if direct.authRequired && config.hdRezkaCookies.isEmpty {
                        lastWarning = "HDRezka: для сериалов на этом зеркале требуется вход в аккаунт (Настройки → Источники → HDRezka)."
                    }
                }
            } catch let err as HDRezkaSource.AuthError {
                lastWarning = err.localizedDescription
                DebugDiagnosticsStore.log("HDRezka", "domain=\(source.mirror.host ?? "") AuthError=\(err.localizedDescription)")
            } catch {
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
        targetSeason: Int,
        uiSeason: Int?,
        episode: Int?
    ) async -> [MediaLink] {
        let translators = Array(details.translators.prefix(24))
        guard details.isSeries else {
            return await source.probeTranslators(
                translators,
                filmID: details.filmID,
                pageURL: details.pageURL,
                favs: details.favs,
                isSeries: false,
                season: "1",
                episode: "1"
            ).links
        }

        let targetStr = String(targetSeason)
        let uiStr = uiSeason.map(String.init)
        let chosenSeasonID: String = {
            if details.seasons.contains(where: { $0.id == targetStr }) { return targetStr }
            if let uiStr, details.seasons.contains(where: { $0.id == uiStr }) { return uiStr }
            if let only = details.seasons.first?.id, details.seasons.count == 1 { return only }
            return targetStr
        }()
        let epStr = String(episode ?? 1)
        let primary = await source.probeTranslators(
            translators,
            filmID: details.filmID,
            pageURL: details.pageURL,
            favs: details.favs,
            isSeries: true,
            season: chosenSeasonID,
            episode: epStr
        ).links
        if !primary.isEmpty { return primary }
        if let uiStr, uiStr != chosenSeasonID {
            return await source.probeTranslators(
                translators,
                filmID: details.filmID,
                pageURL: details.pageURL,
                favs: details.favs,
                isSeries: true,
                season: uiStr,
                episode: epStr
            ).links
        }
        return []
    }

    private func findRezkaMatch(source: HDRezkaSource, titles: [String], year: Int?, season: Int?) async throws -> HDRezkaSource.SearchResult? {
        for q in titles.prefix(3) {
            let results = try await source.search(q)
            guard !results.isEmpty else { continue }
            if let best = Self.pickRezkaMatch(from: results, titles: titles, year: year, season: season) {
                return best
            }
        }
        return nil
    }

    static func pickRezkaMatch(from results: [HDRezkaSource.SearchResult], titles: [String], year: Int?, season: Int?) -> HDRezkaSource.SearchResult? {
        let targetSeason = season ?? 1
        var best: (score: Double, result: HDRezkaSource.SearchResult)?
        for r in results {
            let primaryScore = TitleMatching.similarityScore(candidate: r.title, queries: titles)
            let origScore = r.originalTitle.map { TitleMatching.similarityScore(candidate: $0, queries: titles) } ?? 0
            let titleScore = max(primaryScore, origScore)
            guard titleScore >= 0.45 || results.count == 1 else { continue }

            var score = titleScore * 10
            let detectedSeason = TitleMatching.extractedSeason(from: r.title)
                ?? r.originalTitle.flatMap(TitleMatching.extractedSeason)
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
        return best?.result ?? results.first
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
        for base in [item.title, item.originalTitle].compactMap({ $0 }) {
            let stripped = base
                .replacingOccurrences(of: #"(?i)\s+(?:\d+(?:st|nd|rd|th)?\s+season|season\s+\d+|\d+\s+сезон|\d+)$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            add(stripped)
        }
        return candidates
    }
}
