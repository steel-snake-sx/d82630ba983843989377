import Foundation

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

    /// Resolves movie streams or a specific episode's streams across all enabled native sources.
    func resolveStreams(for item: LibraryItem, imdbID: String?, season: Int?, episode: Int?) async -> ResolvedResult {
        let titleCandidates = Self.titleCandidates(for: item)
        let isAnime = item.anime == true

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

            // 3. HDRezka
            if config.hdRezkaEnabled, !titleCandidates.isEmpty {
                group.addTask {
                    let source = HDRezkaSource(session: session, mirrorString: config.hdRezkaMirror, cookieHeader: config.hdRezkaCookies)
                    do {
                        guard let match = try await findRezkaMatch(source: source, titles: titleCandidates, year: item.year),
                              let initialDetails = try await source.fetchDetails(pageURL: match.url) else {
                            return ("HDRezka", [], nil)
                        }
                        let details = await source.resolvePartForSeason(details: initialDetails, season: season ?? 1)
                        if details.isBlocked {
                            return ("HDRezka", [], "HDRezka: контент недоступен для текущего региона или требует авторизации.")
                        }
                        let translators = Array(details.translators.prefix(5))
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
                        return ("HDRezka", allLinks, nil)
                    } catch let err as HDRezkaSource.AuthError {
                        DebugDiagnosticsStore.log("HDRezka", "AuthError: \(err.localizedDescription)")
                        return ("HDRezka", [], err.localizedDescription)
                    } catch {
                        DebugDiagnosticsStore.log("HDRezka", "Resolve error: \(error.localizedDescription)")
                        return ("HDRezka", [], nil)
                    }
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

            // 5. Anixart + Kodik (for anime, works without Kodik API token)
            if config.anixartKodikEnabled, isAnime, let episode, !titleCandidates.isEmpty {
                group.addTask {
                    let anixart = AnixartSource(session: session)
                    guard let release = await anixart.search(queries: titleCandidates) else {
                        return ("Kodik", [], nil)
                    }
                    let links = await anixart.resolveStreams(releaseID: release.id, episode: episode)
                    return ("Kodik", links, nil)
                }
            }

            // 6. Kodik API embed -> native stream resolution (if item already has kodik embed links)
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

            var out = ResolvedResult()
            for await (name, links, warning) in group {
                for link in links {
                    out.variants.append((name, link))
                }
                if let warning { out.warnings.append(warning) }
            }
            return out
        }
    }

    private func findRezkaMatch(source: HDRezkaSource, titles: [String], year: Int?) async throws -> HDRezkaSource.SearchResult? {
        for q in titles.prefix(3) {
            let results = try await source.search(q)
            guard !results.isEmpty else { continue }
            let cleanQuery = normalizeTitle(q)
            if let exact = results.first(where: {
                let titleMatch = normalizeTitle($0.title).contains(cleanQuery) || cleanQuery.contains(normalizeTitle($0.title))
                let yearMatch = year == nil || $0.year == nil || abs((year ?? 0) - ($0.year ?? 0)) <= 1
                return titleMatch && yearMatch
            }) {
                return exact
            }
            if let year, let exactYear = results.first(where: { abs(year - ($0.year ?? 0)) <= 1 }) {
                return exactYear
            }
            return results.first
        }
        return nil
    }

    private func normalizeTitle(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "ё", with: "е")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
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
