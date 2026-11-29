import Foundation

/// A catalog work and the episode coordinates that are actually known for it.
/// Display labels, provider-local numbers and franchise numbers are not interchangeable.
struct PlaybackDiscoveryTarget: Sendable {
    struct Episode: Hashable, Sendable {
        let season: Int
        let number: Int
    }

    enum Rejection: String, Sendable {
        case title, year, kind, duration, season, episode, identity, ambiguous, unavailable
    }

    let item: LibraryItem
    let titles: [String]
    let malID: Int?
    let shikimoriID: Int?
    let local: Episode?
    let global: Episode?
    let releaseScoped: Bool
    var seasonNames: [String] = []
    var adjacentMALIDs: Set<Int> = []
    var durationMinutes: Int?

    var verifiedReleaseEpisode: Int? {
        guard let malID, malID > 0 else { return nil }
        return releaseEpisode
    }

    var releaseEpisode: Int? {
        guard releaseScoped, let local, local.season == 1,
              let count = item.episodeCount, local.number > 0, local.number <= count else { return nil }
        return local.number
    }

    init(item: LibraryItem, titles: [String]? = nil, malID: Int? = nil, shikimoriID: Int? = nil, local: Episode?, global: Episode?,
         releaseScoped: Bool? = nil) {
        self.item = item
        self.titles = titles ?? OnlineResolver.titleCandidates(for: item)
        self.malID = malID ?? Self.malID(for: item)
        self.shikimoriID = shikimoriID ?? CatalogIdentity.shikimoriID(item) ?? item.kodik?.shikimoriID
        self.local = local
        self.global = global
        self.releaseScoped = releaseScoped ?? Self.isReleaseCard(item)
    }

    static func malID(for item: LibraryItem) -> Int? {
        let prefix = "mal:anime:"
        guard item.id.hasPrefix(prefix), let id = Int(item.id.dropFirst(prefix.count)), id > 0 else { return nil }
        return id
    }

    static func isReleaseCard(_ item: LibraryItem) -> Bool {
        malID(for: item) != nil || item.id.hasPrefix("shiki:") || item.id.hasPrefix("anilibria:")
            || (item.kodik?.shikimoriID ?? 0) > 0
    }

    static func names(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.compactMap { value in
            guard let clean = CatalogIdentity.nonblank(value), clean.count <= 120,
                  !CatalogTitleSearch.tokens(clean).isEmpty,
                  seen.insert(clean.lowercased()).inserted else { return nil }
            return clean
        }
    }

    func queries(limit: Int) -> [String] {
        // Russian, Romaji and English are useful first in the current
        // integrations. Keep Japanese for APIs that need it after aliases.
        let unicodeJapanese = { (title: String) in
            title.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value) }
        }
        let ordered = titles.filter { !unicodeJapanese($0) } + titles.filter(unicodeJapanese)
        var candidates = ordered
        if !releaseScoped, let season = global?.season, season > 1 {
            let named = seasonNames.filter {
                let words = CatalogTitleSearch.tokens($0)
                return words.contains { !$0.allSatisfy(\.isNumber) && !["season", "сезон"].contains($0) }
            }
            let bases = Array(ordered.prefix(2))
            let qualified = bases.map { title in
                let isCyrillic = title.unicodeScalars.contains { (0x0400...0x052F).contains($0.value) }
                return isCyrillic ? "\(title) \(season) сезон" : "\(title) Season \(season)"
            }
            // Base names are still needed for providers storing the whole show.
            candidates = Array(bases.prefix(1)) + named + qualified + ordered
        }
        return Array(Self.names(candidates).prefix(limit))
    }

    /// Exact normalized titles retain numerals and subtitles. A match by
    /// provider ID still has to agree with the type and selected coordinates.
    func rejection(names: [String], year: Int?, kind: MediaKind?, identified: Bool = false,
                   expectedEpisodeCount: Int? = nil, candidateEpisodeCount: Int? = nil,
                   candidateDuration: Int? = nil) -> Rejection? {
        if let expected = item.kind, let kind, expected != kind { return .kind }
        if let expected = item.year, let year, !Self.yearsAgree(expected, year) { return .year }
        if identified { return nil }
        let keys = Set(titles.map(CatalogTitleSearch.tokens))
        let exact = names.contains { keys.contains(CatalogTitleSearch.tokens($0)) }
        let allowedReleaseSeasons = Set([local?.season, global?.season].compactMap { $0 })
        let explicitTitleSeasons = Set(titles.compactMap(TitleMatching.extractedSeason))
        let yearMatches = item.year != nil && item.year == year
        let countMatches = expectedEpisodeCount.map { $0 > 0 && $0 == candidateEpisodeCount } ?? false
        let strippedReleaseMatch = !exact && (yearMatches || countMatches) && titles.contains { title in
            let base = CatalogTitleSearch.tokens(TitleMatching.withoutSeasonSuffix(title))
            guard !base.isEmpty else { return false }
            let titleSeason = TitleMatching.extractedSeason(from: title)
            return names.contains { name in
                let nameBase = CatalogTitleSearch.tokens(TitleMatching.withoutSeasonSuffix(name))
                guard nameBase == base else { return false }
                let nameSeason = TitleMatching.extractedSeason(from: name)
                if let titleSeason, let nameSeason {
                    return titleSeason == nameSeason
                }
                guard titleSeason == nil, let nameSeason else { return false }
                if !explicitTitleSeasons.isEmpty, !explicitTitleSeasons.contains(nameSeason) {
                    return false
                }
                return allowedReleaseSeasons.contains(nameSeason)
            }
        }
        guard exact || strippedReleaseMatch else { return .title }
        let durationMatches: Bool
        if let durationMinutes, let candidateDuration, (1...600).contains(durationMinutes), (1...600).contains(candidateDuration) {
            durationMatches = abs(durationMinutes - candidateDuration) <= max(5, durationMinutes / 5)
            if !durationMatches { return .duration }
        } else { durationMatches = false }
        guard yearMatches || countMatches || (kind == item.kind && durationMatches) ||
                (kind != nil && kind == item.kind && item.year != nil && year != nil) else { return .identity }
        return nil
    }

    static func yearsAgree(_ expected: Int, _ actual: Int) -> Bool {
        (1...9999).contains(expected) && (1...9999).contains(actual) && abs(expected - actual) <= 1
    }

    /// Bare sequel numbers are useful as queries but are never evidence that
    /// season 1 of a different work is the selected episode.
    static func explicitSeason(_ names: [String]) -> Int? {
        let values = Set(names.compactMap(TitleMatching.extractedSeason))
        return values.count == 1 ? values.first : nil
    }
}

/// Reuse source discovery's catalog mapping for metadata requested after the
/// player starts. No streaming provider URLs are needed for this lookup.
actor PlaybackMetadataLookup {
    let item: LibraryItem
    let imdbID: String?
    let local: PlaybackDiscoveryTarget.Episode?
    let displayed: PlaybackDiscoveryTarget.Episode?
    let tmdbOrder: Bool
    let tmdbToken: String
    private var loading: Task<PlaybackDiscoveryPlan, Never>?

    init(item: LibraryItem, imdbID: String?, local: PlaybackDiscoveryTarget.Episode?,
         displayed: PlaybackDiscoveryTarget.Episode?, tmdbOrder: Bool, tmdbToken: String) {
        self.item = item
        self.imdbID = imdbID
        self.local = local
        self.displayed = displayed
        self.tmdbOrder = tmdbOrder
        self.tmdbToken = tmdbToken
    }

    func load(session: URLSession) async -> PlaybackDiscoveryPlan {
        if let loading { return await loading.value }
        let task = Task(priority: .utility) {
            await PlaybackDiscoveryPlan.load(item: item, imdbID: imdbID, local: local, displayed: displayed,
                                             tmdbOrder: tmdbOrder, session: session, tmdbToken: tmdbToken, runID: UUID()) { _ in }
        }
        loading = task
        return await task.value
    }

    func cancel() { loading?.cancel(); loading = nil }
}

struct PlaybackDiscoveryWork: Sendable {
    let release: Task<PlaybackDiscoveryTarget?, Never>
    let plan: Task<PlaybackDiscoveryPlan, Never>

    init(item: LibraryItem, imdbID: String?, local: PlaybackDiscoveryTarget.Episode?,
         displayed: PlaybackDiscoveryTarget.Episode?, tmdbOrder: Bool, session: URLSession,
         tmdbToken: String, runID: UUID) {
        let (updates, output) = AsyncStream<PlaybackDiscoveryTarget>.makeStream(bufferingPolicy: .bufferingNewest(1))
        release = Task {
            var iterator = updates.makeAsyncIterator()
            return await iterator.next()
        }
        plan = Task {
            defer { output.finish() }
            return await PlaybackDiscoveryPlan.load(item: item, imdbID: imdbID, local: local, displayed: displayed,
                                                    tmdbOrder: tmdbOrder, session: session, tmdbToken: tmdbToken,
                                                    runID: runID) { known in
                if let known { output.yield(known) }
                output.finish()
            }
        }
    }

    func cancel() {
        release.cancel()
        plan.cancel()
    }
}

struct PlaybackDiscoveryPlan: Sendable {
    var target: PlaybackDiscoveryTarget
    var release: PlaybackDiscoveryTarget?
    var imdbID: String?
    var kitsuID: Int?
    var anilistID: Int?

    var subtitleVideos: [StremioReference] {
        var videos: [StremioReference] = []
        if let kitsuID, kitsuID > 0, let release {
            if release.item.kind == .movie {
                videos.append(.init(type: "movie", itemID: "kitsu:\(kitsuID)"))
            } else if let episode = release.verifiedReleaseEpisode {
                videos.append(.init(type: "series", itemID: "kitsu:\(kitsuID):\(episode)"))
            }
        }
        if let imdbID, CatalogIdentity.imdbID(imdbID) {
            if target.item.kind == .movie {
                videos.append(.init(type: "movie", itemID: imdbID))
            } else if let global = target.global, global.season > 0, global.number > 0 {
                videos.append(.init(type: "series", itemID: "\(imdbID):\(global.season):\(global.number)"))
            }
        }
        return videos
    }

    static func load(item: LibraryItem, imdbID: String?, local: PlaybackDiscoveryTarget.Episode?,
                     displayed: PlaybackDiscoveryTarget.Episode?, tmdbOrder: Bool, session: URLSession,
                     tmdbToken: String, runID: UUID,
                     onCanonicalRelease: @Sendable (PlaybackDiscoveryTarget?) -> Void) async -> Self {
        let suppliedID = [imdbID, item.kodik?.imdbID].compactMap { $0 }.first(where: CatalogIdentity.imdbID)
        let raw = PlaybackDiscoveryTarget(item: item, local: local, global: displayed)
        var plan = Self(target: raw, release: raw.releaseScoped ? raw : nil, imdbID: suppliedID)
        let metadataLog = SourceDiscoveryLog(id: runID, provider: "Метаданные", item: item,
                                             season: displayed?.season, episode: displayed?.number)
        defer { _ = metadataLog.finish() }
        let tmdb = TMDBCatalog(session: session, token: tmdbToken)
        let cache = OnlineSessionCache.shared
        let idParts = item.id.split(separator: ":")
        let directTMDB = item.catalogTMDBID ?? (idParts.count == 3 && idParts[0] == "tmdb" ? Int(idParts[2]) : nil)
        let isSeries = item.kind == .series

        @Sendable func tmdbID() async -> Int? {
            if let directTMDB { return directTMDB }
            guard let suppliedID, !raw.releaseScoped, item.kind == .series || item.kind == .movie else { return nil }
            let key = "\(isSeries):\(suppliedID)"
            if let cached = await cache.getPlaybackID(key: key) { return cached.value }
            metadataLog.attempt("imdb_to_tmdb", suppliedID)
            do {
                let id = try await tmdb.playbackID(imdbID: suppliedID, isSeries: isSeries)
                await cache.setPlaybackID(id, key: key)
                return id
            } catch { metadataLog.failure(error); return nil }
        }

        @Sendable func details(_ id: Int?, isSeries: Bool) async -> TMDBCatalog.PlaybackDetails? {
            guard let id, id > 0, !Task.isCancelled else { return nil }
            let key = "\(isSeries):\(id)"
            if let saved = await cache.getPlaybackTMDB(key: key) { return saved }
            metadataLog.attempt("tmdb", key)
            do {
                let value = try await tmdb.playbackDetails(id: id, isSeries: isSeries)
                await cache.setPlaybackTMDB(value, key: key)
                metadataLog.results(1)
                return value
            } catch { metadataLog.failure(error); return nil }
        }

        @Sendable func works(_ ids: [Int]) async -> [Int: ShikimoriCatalog.PlaybackWork] {
            let ids = Array(Set(ids)).sorted()
            guard !ids.isEmpty, ids.count <= 24, !Task.isCancelled else { return [:] }
            var found: [Int: ShikimoriCatalog.PlaybackWork] = [:]
            var missing: [Int] = []
            for id in ids {
                if let saved = await cache.getPlaybackAnime(id: id) { found[id] = saved }
                else { missing.append(id) }
            }
            if !missing.isEmpty {
                metadataLog.attempt("mal", missing.map(String.init).joined(separator: ","))
                do {
                    let fetched = try await ShikimoriCatalog(session: session).playbackWorks(ids: missing)
                    metadataLog.results(fetched.count)
                    for row in fetched {
                        guard let id = row.id.isEmpty ? nil : Int(row.id), missing.contains(id) else { continue }
                        found[id] = row
                        await cache.setPlaybackAnime(row, id: id)
                    }
                } catch { metadataLog.failure(error) }
            }
            return found
        }

        async let originalWork = works([raw.shikimoriID ?? raw.malID].compactMap { $0 })
        let cardTMDB = await tmdbID()
        let catalog = await details(cardTMDB, isSeries: isSeries)
        let origin = await originalWork
        var work = (raw.shikimoriID ?? raw.malID).flatMap { origin[$0] }
        var updated = item
        // Provider-supplied bridge IDs can be wrong. Keep an exact AniLibria
        // release playable from its own card, but do not attach a different
        // work's aliases, numbering or IMDb sources to it.
        if let release = item.aniLibriaIDs?.first, item.aniLibriaIDs?.count == 1,
           let titleYear = item.year, let workYear = work?.airedOn?.year,
           !PlaybackDiscoveryTarget.yearsAgree(titleYear, workYear) {
            metadataLog.reject(.year, candidate: work?.malId)
            updated.id = "anilibria:\(release)"
            work = nil
        }
        if catalog != nil || work != nil { metadataLog.confirmedMetadata() }
        let season = catalog?.seasons?.first { $0.season_number == displayed?.season }
        if let work, work.mediaKind == item.kind {
            updated.year = work.airedOn?.year ?? item.year
            updated.episodeCount = work.episodeCount ?? item.episodeCount
        }
        let canonical = work?.titles ?? catalog?.names ?? []
        let names = PlaybackDiscoveryTarget.names(canonical.isEmpty ? raw.titles : canonical)
        let catalogIMDb = catalog?.external_ids?.imdb_id.flatMap { CatalogIdentity.imdbID($0) ? $0 : nil }
        let anime = catalog.map(\.isJapaneseAnimation) ?? (item.anime == true)
        let requiresMapping = tmdbOrder && anime && item.kind == .series
        if !raw.releaseScoped {
            updated.catalogTMDBID = updated.catalogTMDBID ?? cardTMDB
            updated.year = (catalog?.first_air_date ?? catalog?.release_date).flatMap { Int($0.prefix(4)) } ?? item.year
            updated.anime = anime
            var target = PlaybackDiscoveryTarget(item: updated, titles: names, local: local,
                                                  global: requiresMapping ? nil : displayed)
            target.seasonNames = [season?.name].compactMap { $0 }
            target.durationMinutes = catalog?.runtime
            plan = .init(target: target, imdbID: requiresMapping ? nil : (suppliedID ?? catalogIMDb))
        } else {
            var exact = PlaybackDiscoveryTarget(item: updated, titles: names, malID: work?.malId.flatMap(Int.init),
                                                 shikimoriID: work.flatMap { Int($0.id) }, local: local, global: displayed)
            exact.adjacentMALIDs = adjacentIDs(work)
            exact.durationMinutes = work?.duration
            plan = .init(target: exact, release: exact, imdbID: item.kind == .series ? nil : suppliedID)
        }
        // Release-local APIs can start using these IDs and names immediately.
        // They do not need to wait for franchise episode maps to download.
        onCanonicalRelease(plan.release)

        let animeMappingNeeded = plan.release?.malID != nil || (anime && cardTMDB != nil)
        guard animeMappingNeeded, !Task.isCancelled else { return plan }
        let index: AnimePlaybackMappings.Index
        do {
            index = try await AnimePlaybackMappings.shared.index(session: session)
        } catch {
            metadataLog.failure(error)
            return plan
        }
        if let mal = plan.release?.malID {
            guard let rows = index.byMAL[mal], rows.count == 1, let ids = rows.first else { return plan }
            plan.kitsuID = ids.kitsu_id
            plan.anilistID = ids.anilist_id
            if item.kind == .movie {
                let imdb = Set((ids.imdb_id ?? []).filter(CatalogIdentity.imdbID))
                if ids.themoviedb_id?.movie?.count == 1, imdb.count == 1, let candidate = imdb.first,
                   let verified = await details(ids.themoviedb_id?.movie?.first, isSeries: false),
                   verified.external_ids?.imdb_id == candidate {
                    plan.imdbID = candidate
                    plan = .init(target: .init(item: updated, titles: PlaybackDiscoveryTarget.names(names + verified.names),
                                               local: nil, global: nil),
                                  release: plan.release, imdbID: candidate, kitsuID: plan.kitsuID, anilistID: plan.anilistID)
                }
            } else if let local, let global = index.global(local, for: ids, order: .tvdb),
                      let franchise = await details(ids.themoviedb_id?.tv, isSeries: true),
                      franchise.external_ids?.tvdb_id == ids.tvdb_id,
                      let imdb = franchise.external_ids?.imdb_id, CatalogIdentity.imdbID(imdb) {
                var franchiseItem = item
                franchiseItem.year = franchise.first_air_date.flatMap { Int($0.prefix(4)) }
                let target = PlaybackDiscoveryTarget(item: franchiseItem, titles: PlaybackDiscoveryTarget.names(franchise.names),
                                                     local: local, global: global, releaseScoped: false)
                plan = .init(target: target, release: plan.release, imdbID: imdb, kitsuID: plan.kitsuID, anilistID: plan.anilistID)
                metadataLog.attempt("mapped_tvdb", "\(ids.tvdb_id ?? 0):\(global.season):\(global.number)")
            }
            return plan
        }

        guard let cardTMDB else { return plan }
        let order: AnimePlaybackMappings.Index.Order = tmdbOrder ? .tmdb : .tvdb
        let seriesIDs = tmdbOrder ? index.byTMDBSeries[cardTMDB] : catalog?.external_ids?.tvdb_id.flatMap { index.byTVDB[$0] }
        let candidates = item.kind == .movie ? index.byTMDBMovie[cardTMDB] : seriesIDs
        guard let candidates, candidates.count <= 24 else { return plan }
        let mapped = await works(candidates.compactMap(\.mal_id))
        let releases = candidates.compactMap { ids -> (AnimePlaybackMappings.IDs, ShikimoriCatalog.PlaybackWork, PlaybackDiscoveryTarget.Episode?)? in
            guard let mal = ids.mal_id, let work = mapped[mal], work.malId.flatMap(Int.init) == mal else { return nil }
            if item.kind == .movie {
                guard work.mediaKind == .movie, ids.themoviedb_id?.movie?.count == 1 else { return nil }
                return (ids, work, nil)
            }
            guard let displayed, let count = work.episodeCount,
                  let exact = index.local(displayed, for: ids, order: order, count: count) else { return nil }
            return (ids, work, exact)
        }
        guard releases.count == 1, let (ids, work, exact) = releases.first else {
            if releases.count > 1 { metadataLog.reject(.ambiguous) }
            if tmdbOrder, item.kind == .series {
                plan.imdbID = nil
            }
            return plan
        }
        var releaseItem = item
        releaseItem.year = work.airedOn?.year
        releaseItem.episodeCount = work.episodeCount
        releaseItem.kind = work.mediaKind ?? item.kind
        releaseItem.aniLibriaIDs = nil
        var release = PlaybackDiscoveryTarget(item: releaseItem, titles: PlaybackDiscoveryTarget.names(work.titles),
                                               malID: ids.mal_id, shikimoriID: Int(work.id),
                                               local: exact, global: displayed, releaseScoped: true)
        release.adjacentMALIDs = adjacentIDs(work)
        release.durationMinutes = work.duration
        plan.release = release
        plan.kitsuID = ids.kitsu_id
        plan.anilistID = ids.anilist_id
        if let exact, let global = index.global(exact, for: ids, order: .tvdb) {
            plan = .init(target: .init(item: updated, titles: names, local: local, global: global, releaseScoped: false),
                         release: release, imdbID: suppliedID ?? catalogIMDb, kitsuID: plan.kitsuID, anilistID: plan.anilistID)
        } else if tmdbOrder, item.kind == .series {
            plan.imdbID = nil
        }
        if let name = CatalogIdentity.nonblank(season?.name) { plan.target.seasonNames = [name] }
        return plan
    }

    private static func adjacentIDs(_ work: ShikimoriCatalog.PlaybackWork?) -> Set<Int> {
        Set((work?.related ?? []).filter { ["prequel", "sequel"].contains($0.relationKind) }
            .compactMap { $0.anime?.malId.flatMap(Int.init) })
    }
}

/// Correlates bounded provider attempts without including credentials, stream
/// URLs, headers or URLSession's token-bearing error descriptions.
final class SourceDiscoveryLog: @unchecked Sendable {
    @TaskLocal static var current: SourceDiscoveryLog?

    private let id: UUID
    private let provider: String
    private let started = ContinuousClock.now
    private let lock = NSLock()
    private var requests = 0
    private var received = 0
    private var rejected = 0
    private var delivered = 0
    private var problem: Outcome?
    private var httpStatus: Int?
    private var filtered = 0
    private var reasons: Set<String> = []
    private var completedSearch = false

    enum Outcome: String, Sendable {
        case found, confirmed, notFound, wrongSeason, wrongEpisode, rejected, noPlayableLinks, filtered
        case unavailable, dns, network, timeout, http, parsing, apiError, cancelled, missingIdentity, notApplicable

        var warning: String? {
            switch self {
            case .notFound: "произведение отсутствует."
            case .wrongSeason: "найдено, но нужный сезон отсутствует."
            case .wrongEpisode: "найдено, но нужный эпизод отсутствует."
            case .rejected: "кандидаты отклонены при сопоставлении."
            case .noPlayableLinks, .filtered: "найдено, но нет поддерживаемых вариантов."
            case .unavailable: "сервер недоступен или ограничил доступ."
            case .dns: "не удалось разрешить имя сервера (DNS)."
            case .network: "ошибка сетевого соединения."
            case .timeout: "истекло время поиска."
            case .http: "ошибка HTTP."
            case .parsing: "не удалось разобрать ответ."
            case .apiError: "не удалось проверить источник."
            case .missingIdentity: "нет проверенного идентификатора произведения или эпизода."
            case .found, .confirmed, .cancelled, .notApplicable: nil
            }
        }
    }

    init(id: UUID, provider: String, item: LibraryItem, season: Int?, episode: Int?) {
        self.id = id
        self.provider = provider
        write("event=started item=\(Self.value(item.id)) season=\(season.map(String.init) ?? "-") episode=\(episode.map(String.init) ?? "-")")
    }

    func attempt(_ key: String, _ value: String) {
        lock.withLock { requests += 1 }
        write("event=request \(key)=\(Self.value(value))")
    }

    func results(_ count: Int) {
        lock.withLock { received += count; completedSearch = true }
        write("event=response candidates=\(count)")
    }

    func reject(_ reason: PlaybackDiscoveryTarget.Rejection, candidate: String? = nil) {
        let shouldLog = lock.withLock {
            rejected += 1
            reasons.insert(reason.rawValue)
            return rejected <= 20
        }
        if shouldLog {
            write("event=rejected reason=\(reason.rawValue) candidate=\(Self.value(candidate ?? "-"))")
        }
    }

    func failure(_ error: Error) {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
        let status: Int? = if case MediaLocationError.http(let status) = error { status } else { nil }
        let underlying = error as NSError
        let outcome: Outcome
        if let status {
            outcome = [502, 503, 504].contains(status) ? .unavailable : .http
        } else if error is DecodingError {
            outcome = .parsing
        } else if case MediaLocationError.invalidCatalog = error {
            outcome = .parsing
        } else if underlying.domain == NSURLErrorDomain {
            switch underlying.code {
            case NSURLErrorTimedOut: outcome = .timeout
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: outcome = .dns
            case NSURLErrorCannotConnectToHost, NSURLErrorResourceUnavailable: outcome = .unavailable
            default: outcome = .network
            }
        } else if NetworkFailureKind.classify(error) == .antiBotOrGeo {
            outcome = .unavailable
        } else {
            outcome = .apiError
        }
        lock.withLock { problem = outcome; httpStatus = status }
        write("event=error outcome=\(outcome.rawValue) domain=\(Self.value(underlying.domain)) code=\(underlying.code) http=\(status.map(String.init) ?? "-")")
    }

    func filter(_ count: Int, reason: String) {
        guard count > 0 else { return }
        lock.withLock { filtered += count }
        write("event=filtered count=\(count) reason=\(Self.value(reason))")
    }

    func warning(for outcome: Outcome) -> String? {
        guard let message = outcome.warning else { return nil }
        let status = lock.withLock { outcome == problem ? httpStatus : nil }
        return status.map { "\(provider): \(message) (HTTP \($0))" } ?? "\(provider): \(message)"
    }

    func addLinks(_ count: Int) { lock.withLock { delivered += count } }
    func confirmedMetadata() { lock.withLock { problem = .confirmed } }
    func missingIdentity() { lock.withLock { problem = .missingIdentity } }
    func notApplicable() { lock.withLock { problem = .notApplicable } }

    func finish() -> Outcome {
        let (outcome, counts) = lock.withLock {
            let outcome: Outcome
            if Task.isCancelled { outcome = .cancelled }
            else if delivered > 0 { outcome = .found }
            else if let problem { outcome = problem }
            else if reasons.contains(PlaybackDiscoveryTarget.Rejection.episode.rawValue) { outcome = .wrongEpisode }
            else if reasons.contains(PlaybackDiscoveryTarget.Rejection.season.rawValue) { outcome = .wrongSeason }
            else if reasons.contains(PlaybackDiscoveryTarget.Rejection.unavailable.rawValue) { outcome = .unavailable }
            else if rejected > 0 { outcome = .rejected }
            else if filtered > 0 { outcome = .filtered }
            else if received > 0 { outcome = .noPlayableLinks }
            else if completedSearch { outcome = .notFound }
            else { outcome = .unavailable }
            return (outcome, "requests=\(requests) candidates=\(received) rejected=\(rejected) filtered=\(filtered) links=\(delivered)")
        }
        write("event=finished outcome=\(outcome.rawValue) \(counts)")
        return outcome
    }

    private func write(_ message: String) {
        let span = started.duration(to: .now).components
        let elapsed = span.seconds * 1_000 + span.attoseconds / 1_000_000_000_000_000
        DebugDiagnosticsStore.log("Поиск источников", "id=\(id.uuidString) provider=\(Self.value(provider)) elapsed_ms=\(elapsed) \(message)")
    }

    private static func value(_ text: String) -> String {
        String(text.prefix(140)).debugDescription
    }
}
