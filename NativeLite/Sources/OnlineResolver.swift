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
        let lower = text.lowercased()
        let patterns = [
            #"\[(?:тв|tv)[-\s]*(\d+)\]"#,
            #"(\d+)\s*(?:сезон|season)"#,
            #"\s(\d+)$"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let m = regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
               let r = Range(m.range(at: 1), in: lower),
               let n = Int(lower[r]), (1...30).contains(n) {
                return n
            }
        }
        return nil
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

/// Unified native stream & episode resolver across CDNVideoHub, Collaps,
/// HDRezka, Filmix, AniLibria, and Anixart/Kodik.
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

    /// Resolves movie streams or a specific episode's streams across all enabled native sources.
    func resolveStreams(for item: LibraryItem, imdbID: String?, season: Int?, episode: Int?) async -> ResolvedResult {
        let titleCandidates = Self.titleCandidates(for: item)
        let isAnime = Self.isAnimeLike(item)

        return await withTaskGroup(of: (String, [MediaLink], String?).self) { group in
            // 1. CDN VideoHub
            if config.cdnVideoHubEnabled, imdbID != nil {
                group.addTask {
                    let source = CDNVideoHubPlayerSource(session: session)
                    guard let playlist = try? await source.playlist(imdbID: imdbID) else {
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
            }

            // 2. Collaps
            if config.collapsEnabled, imdbID != nil {
                group.addTask {
                    let source = CollapsSource(session: session)
                    guard let res = await source.fetch(imdbID: imdbID) else {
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
            }

            // 3. HDRezka (with mirror fallback: hdrzk.org -> rezka.ag, plus direct AJAX filmID fallback if page returns 403/Anubis)
            if config.hdRezkaEnabled, !titleCandidates.isEmpty {
                group.addTask {
                    await self.resolveHDRezkaWithFallback(item: item, titles: titleCandidates, season: season, episode: episode)
                }
            }

            // 4. Filmix
            if config.filmixEnabled, !titleCandidates.isEmpty {
                group.addTask {
                    let source = FilmixSource(session: session, userToken: config.filmixToken)
                    for query in titleCandidates.prefix(2) {
                        let results = await source.search(query)
                        let picked = results.first { entry in
                            if let year = item.year, let ey = entry.year, abs(year - ey) > 1 { return false }
                            return true
                        } ?? results.first
                        if let picked, let post = await source.post(id: picked.id) {
                            let links = FilmixSource.links(from: post, season: season, episode: episode)
                            if !links.isEmpty { return ("Filmix", links, nil) }
                        }
                    }
                    return ("Filmix", [], nil)
                }
            }

            // 5. AniLibria (direct resolution for any anime item, even from TMDB/Shikimori/Cinemeta)
            if config.aniLibriaEnabled, isAnime, !titleCandidates.isEmpty {
                let targetEp = episode ?? 1
                group.addTask {
                    let al = AniLibriaSource(session: session)
                    var releaseIDs: [Int] = []
                    if let matched = await al.findBestRelease(queries: titleCandidates, year: item.year, season: season, kind: item.kind) {
                        releaseIDs.append(matched.id)
                    } else if let direct = item.aniLibriaIDs, !direct.isEmpty {
                        releaseIDs.append(contentsOf: direct.prefix(2))
                    }
                    var links: [MediaLink] = []
                    for rid in releaseIDs {
                        guard let episodes = try? await al.episodes(for: rid) else { continue }
                        if let ep = episodes.first(where: { abs($0.ordinal - Double(targetEp)) < 0.01 })
                            ?? episodes.first(where: { Int($0.ordinal.rounded()) == targetEp })
                            ?? (episodes.count == 1 && item.kind == .movie ? episodes.first : nil) {
                            links.append(contentsOf: ep.links)
                            if !links.isEmpty { break }
                        }
                    }
                    return ("AniLibria", links, nil)
                }
            }

            // 6. Anixart + Kodik (works without Kodik API token for anime series & movies)
            if config.anixartKodikEnabled, isAnime, !titleCandidates.isEmpty {
                let targetEp = episode ?? 1
                group.addTask {
                    let anixart = AnixartSource(session: session)
                    guard let release = await anixart.search(queries: titleCandidates, season: season, kind: item.kind) else {
                        return ("Kodik", [], nil)
                    }
                    let links = await anixart.resolveStreams(releaseID: release.id, episode: targetEp)
                    return ("Kodik", links, nil)
                }
            }

            // 7. Kodik API search (when user configured kodikToken) & embedded Kodik links
            let token = config.kodikToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty, (isAnime || item.kodik != nil), !titleCandidates.isEmpty {
                group.addTask {
                    let source = KodikSource(session: session, token: token)
                    var resolved: [MediaLink] = []
                    for q in titleCandidates.prefix(2) {
                        guard let items = try? await source.search(q), !items.isEmpty else { continue }
                        let filtered = items.filter {
                            TitleMatching.similarityScore(candidate: $0.title, queries: titleCandidates) >= 0.65
                                || TitleMatching.similarityScore(candidate: $0.originalTitle ?? "", queries: titleCandidates) >= 0.65
                        }
                        let candidates = filtered.isEmpty ? Array(items.prefix(2)) : Array(filtered.prefix(4))
                        for kItem in candidates {
                            let targetLinks: [MediaLink]
                            if let kodik = kItem.kodik, let season, let episode {
                                targetLinks = kodik.episodes
                                    .filter { Int($0.season) == season && Int($0.episode) == episode }
                                    .map(\.link)
                            } else if let kodik = kItem.kodik, let episode {
                                targetLinks = kodik.episodes
                                    .filter { Int($0.episode) == episode }
                                    .map(\.link)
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
            }

            if let kodik = item.kodik {
                let targetLinks: [MediaLink]
                if let season, let episode {
                    targetLinks = kodik.episodes
                        .filter { Int($0.season) == season && Int($0.episode) == episode }
                        .map(\.link)
                } else {
                    targetLinks = item.sources.filter { $0.url.contains("kodik") }
                }
                for embed in targetLinks.prefix(4) {
                    if let url = httpsURL(embed.url) {
                        group.addTask {
                            let resolved = await KodikStreamResolver.resolve(embedURL: url, voice: embed.voice, session: session)
                            return ("Kodik", resolved, nil)
                        }
                    }
                }
            }

            // 8. JacRed built-in torrents (works without Cloudflare TLS blocks)
            if config.jacRedEnabled, !titleCandidates.isEmpty {
                group.addTask {
                    let jac = JacRedSource(session: session)
                    let links = await jac.search(
                        queries: titleCandidates,
                        year: item.year,
                        isSeries: item.kind == .series || season != nil
                    )
                    return ("JacRed (Торренты)", links, nil)
                }
            }

            var out = ResolvedResult()
            for await (name, links, warning) in group {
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
    }

    private func resolveHDRezkaWithFallback(
        item: LibraryItem,
        titles: [String],
        season: Int?,
        episode: Int?
    ) async -> (String, [MediaLink], String?) {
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
            do {
                guard let match = try await findRezkaMatch(source: source, titles: titles, year: item.year, season: season) else {
                    continue
                }
                let isLikelySeries = item.kind == .series || season != nil || TitleMatching.extractedSeason(from: match.title) != nil

                do {
                    if let initialDetails = try await source.fetchDetails(pageURL: match.url) {
                        let details = await source.resolvePartForSeason(details: initialDetails, season: season ?? 1)
                        if details.isBlocked {
                            lastWarning = "HDRezka: контент недоступен для текущего региона или требует авторизации."
                            continue
                        }
                        let translators = Array(details.translators.prefix(6))
                        let allLinks = await withTaskGroup(of: [MediaLink].self) { trGroup in
                            for tr in translators {
                                trGroup.addTask {
                                    if details.isSeries {
                                        let s = String(season ?? 1)
                                        let e = String(episode ?? 1)
                                        return await source.resolveEpisodeStreams(details: details, translator: tr, season: s, episode: e)
                                    } else {
                                        return await source.resolveMovieStreams(details: details, translator: tr)
                                    }
                                }
                            }
                            var collected: [MediaLink] = []
                            for await batch in trGroup { collected.append(contentsOf: batch) }
                            return collected
                        }
                        if !allLinks.isEmpty {
                            if let host = source.mirror.host {
                                await MainActor.run { NetworkManager.shared.rememberWorkingHost(host, for: "HDRezka") }
                            }
                            return ("HDRezka", allLinks, nil)
                        }
                    }
                } catch {
                    DebugDiagnosticsStore.log("HDRezka", "stage=pageError domain=\(source.mirror.host ?? "") err=\(NetworkFailureKind.classify(error).shortLabel) -> пробуем direct AJAX")
                }

                // Direct AJAX fallback by filmID when detail HTML is blocked by 403/Anubis (works out of the box on hdrzk.org)
                if let filmID = HDRezkaSource.extractFilmID(from: match.url) ?? (match.id.allSatisfy(\.isNumber) ? match.id : nil) {
                    let direct = await source.resolveDirectByFilmID(
                        filmID: filmID,
                        pageURL: match.url,
                        isSeries: isLikelySeries,
                        season: season,
                        episode: episode
                    )
                    if !direct.links.isEmpty {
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
                DebugDiagnosticsStore.log("HDRezka", "domain=\(source.mirror.host ?? "") error=\(NetworkFailureKind.classify(error).shortLabel)")
            }
        }
        return ("HDRezka", [], lastWarning)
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
            if targetSeason > 1 {
                if detectedSeason == targetSeason { score += 4 }
                else if detectedSeason == 1 { score -= 1 }
            } else {
                if detectedSeason == nil || detectedSeason == 1 { score += 2 }
                else if (detectedSeason ?? 1) > 1 { score -= 2 }
            }
            if targetSeason == 1, let year, let ry = r.year, abs(year - ry) <= 1 {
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
        let primary = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !primary.isEmpty { candidates.append(primary) }
        if let orig = item.originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !orig.isEmpty, orig != primary {
            candidates.append(orig)
        }
        return candidates
    }
}
