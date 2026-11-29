import Foundation

struct HDRezkaDownloadReference: Codable, Hashable, Sendable {
    let page: String
    let parameters: [String: String]
    let mp4: [String]
}

/// Native HDRezka client ported from `online_mod.js` (`rezka2`), `bridges/rezka_service.py`,
/// and verified endpoints from `HDRezka-1.6.0-NetworkFix` (`/search/?do=search&subaction=search`,
/// `/engine/ajax/search.php`, `/ajax/get_cdn_series/`).
struct HDRezkaSource {
    struct SearchResult: Identifiable, Sendable {
        let id: String
        let title: String
        let originalTitle: String?
        let year: Int?
        let url: URL
        let posterURL: String?
    }

    struct Translator: Hashable, Sendable {
        let id: String
        let name: String
        let isCamrip: String
        let isAds: String
        let isDirector: String
    }

    struct EpisodeItem: Hashable, Sendable {
        let season: String
        let episode: String
        let title: String
    }

    struct PageDetails: Sendable {
        let pageURL: URL
        let filmID: String
        let isSeries: Bool
        let favs: String
        let translators: [Translator]
        let seasons: [(id: String, name: String)]
        let episodes: [EpisodeItem]
        let otherParts: [(title: String, url: URL)]
        let isBlocked: Bool
    }

    enum AuthError: LocalizedError {
        case invalidMirror
        case invalidCredentials
        case antiBotChallenge
        case sessionRequired
        case loginFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidMirror: return "Некорректный HTTPS-адрес зеркала HDRezka."
            case .invalidCredentials: return "Введите логин и пароль или cookie-сессию HDRezka."
            case .antiBotChallenge: return "Зеркало HDRezka вернуло антибот-проверку. Проверьте зеркало или cookie-сессию."
            case .sessionRequired: return "HDRezka: зеркало требует входа для открытия карточки."
            case .loginFailed(let msg): return msg
            }
        }
    }

    let session: URLSession
    let mirror: URL
    let cookieHeader: String

    static let defaultMirror = URL(string: "https://hdrzk.org")!
    static let fallbackMirrors: [URL] = [
        URL(string: "https://hdrzk.org")!,
        URL(string: "https://rezka.ag")!,
        URL(string: "https://hdrezka.ag")!
    ]

    /// Well-known HDRezka translator IDs used as direct API fallback when HTML detail pages return 403/Anubis.
    static let knownTranslators: [(id: String, name: String)] = [
        ("56", "Дубляж"),
        ("238", "Оригинал (+субтитры)"),
        ("111", "HDRezka Studio"),
        ("110", "LostFilm"),
        ("376", "Студийная Банда"),
        ("105", "AniLibria"),
        ("3", "Red Head Sound"),
        ("35", "Пифагор"),
        ("53", "Профессиональный (многоголосый)"),
        ("82", "Кубик в Кубе"),
        ("59", "NewStudio"),
        ("66", "AlexFilm"),
        ("70", "Jaskier"),
        ("145", "TVShows"),
        ("60", "BaibaKo"),
        ("87", "NewStation"),
        ("18", "AniDUB"),
        ("37", "AnimeVost"),
        ("259", "Dream Cast"),
        ("366", "AniStar"),
        ("21", "Украинский дубляж"),
        ("1", "Русский (по умолчанию)")
    ]
    private static let androidAppVersion = "2.2.5"
    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
    private static let trashTokens = [
        "$$!!@$$@^!@#$$@",
        "@@@@@!##!^^^",
        "####^!!##!@@",
        "^^^!@##!!##",
        "$$#!!@#!@##"
    ]

    init(session: URLSession, mirrorString: String = "", cookieHeader: String = "") {
        self.session = session
        let trimmed = mirrorString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let normalized = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
            self.mirror = httpsURL(normalized.hasSuffix("/") ? String(normalized.dropLast()) : normalized) ?? Self.defaultMirror
        } else {
            self.mirror = Self.defaultMirror
        }
        self.cookieHeader = cookieHeader.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func origin(of url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return nil }
        var origin = URLComponents()
        origin.scheme = "https"
        origin.host = host
        origin.port = url.port == 443 ? nil : url.port
        return origin.string
    }

    private final class SameOriginRedirects: NSObject, URLSessionTaskDelegate {
        let origin: String?
        init(_ url: URL) { origin = HDRezkaSource.origin(of: url) }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            let destination = request.url.flatMap(HDRezkaSource.origin)
            completionHandler(origin != nil && destination == origin ? request : nil)
        }
    }

    // MARK: - Authentication

    static func login(mirror: URL, username: String, password: String, session: URLSession) async throws -> String {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty, !password.isEmpty else { throw AuthError.invalidCredentials }
        let loginURL = mirror.appendingPathComponent("ajax/login/")
        var req = URLRequest(url: loginURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.httpShouldHandleCookies = false
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(mirror.absoluteString + "/", forHTTPHeaderField: "Referer")
        req.setValue(mirror.absoluteString, forHTTPHeaderField: "Origin")
        req.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        if mirror.host?.localizedCaseInsensitiveContains("hdrzk") == true {
            req.setValue("1", forHTTPHeaderField: "X-Hdrezka-Android-App")
            req.setValue(androidAppVersion, forHTTPHeaderField: "X-Hdrezka-Android-App-Version")
        }

        var parts = URLComponents()
        parts.queryItems = [
            .init(name: "login_name", value: user),
            .init(name: "login_password", value: password),
            .init(name: "login_not_save", value: "0")
        ]
        req.httpBody = Data(formBody(parts).utf8)

        let (data, response) = try await session.data(for: req, delegate: SameOriginRedirects(mirror))
        guard let http = response as? HTTPURLResponse else {
            throw AuthError.loginFailed("Некорректный ответ сервера HDRezka.")
        }
        DebugDiagnosticsStore.log("HDRezka", "stage=login domain=\(mirror.host ?? "") status=HTTP \(http.statusCode)")
        guard (200...299).contains(http.statusCode) else {
            if (300...399).contains(http.statusCode) {
                throw AuthError.loginFailed("Зеркало перенаправило вход. Укажите конечный адрес зеркала и войдите заново.")
            }
            throw AuthError.loginFailed("HDRezka ответил HTTP \(http.statusCode).")
        }
        var confirmedLogin = false
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let success = json["success"] as? Bool ?? false
            let message = json["message"] as? String ?? ""
            confirmedLogin = success || message.contains("Уже авторизован")
            if !confirmedLogin {
                throw AuthError.loginFailed(message.isEmpty ? "Неверный логин или пароль HDRezka." : message)
            }
        }

        let responseCookies = HTTPCookie.cookies(withResponseHeaderFields: allStringHeaders(http), for: mirror)
        var merged: [String: String] = [:]
        for c in responseCookies {
            let val = c.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !val.isEmpty, val.lowercased() != "deleted" {
                merged[c.name] = val
            } else {
                merged.removeValue(forKey: c.name)
            }
        }
        let header = merged.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "; ")
        guard (merged["dle_user_id"] != nil && merged["dle_password"] != nil)
            || (confirmedLogin && merged["PHPSESSID"] != nil) else {
            throw AuthError.loginFailed("Сервер не выдал cookie учётной записи. Проверьте зеркало или импортируйте собственную сессию.")
        }
        return header
    }

    private static func allStringHeaders(_ http: HTTPURLResponse) -> [String: String] {
        var result: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            if let ks = k as? String, let vs = v as? String {
                result[ks] = vs
            }
        }
        return result
    }

    // MARK: - Search & Page Parsing

    func search(_ query: String, maxVariants: Int = 4,
                accepting: ([SearchResult]) -> Bool = { !$0.isEmpty }) async throws -> [SearchResult] {
        let variants = Array(Self.queryVariants(for: query).prefix(maxVariants))
        var combined: [SearchResult] = []
        var seenURLs = Set<URL>()

        // 1. Live AJAX search first across clean query variants (fast ~150ms JSON/HTML snippet).
        var lastError: Error?
        var ajaxSucceeded = false
        for q in variants {
            try Task.checkCancellation()
            do {
                SourceDiscoveryLog.current?.attempt("suggestion", q)
                let ajaxResults = try await ajaxSearch(q)
                ajaxSucceeded = true
                DebugDiagnosticsStore.log("HDRezka", "stage=ajaxSearch domain=\(mirror.host ?? "") query='\(q)' -> \(ajaxResults.count) items")
                for r in ajaxResults where seenURLs.insert(r.url).inserted {
                    combined.append(r)
                }
                if accepting(combined) { return combined }
            } catch {
                try Task.checkCancellation()
                SourceDiscoveryLog.current?.failure(error)
                // A slow suggestions request does not establish that the
                // work or the separate full-search endpoint is unavailable.
                if Self.stopsSearchOnMirror(error), (error as? URLError)?.code != .timedOut { throw error }
                lastError = error
                break // The full-search endpoint can still work on this mirror.
            }
        }

        // 2. Suggestions may contain the wrong release, while full search
        // still has the exact result. Do not stop on merely nonempty answers.
        for q in variants.prefix(2) {
            try Task.checkCancellation()
            var parts = URLComponents(url: mirror.appendingPathComponent("search/"), resolvingAgainstBaseURL: false)!
            parts.queryItems = [
                .init(name: "do", value: "search"),
                .init(name: "subaction", value: "search"),
                .init(name: "q", value: q)
            ]
            if let url = parts.url {
                do {
                    SourceDiscoveryLog.current?.attempt("search", q)
                    let html = try await fetchHTML(url: url, referer: mirror.absoluteString + "/")
                    let parsed = Self.parseSearchHTML(html, mirror: mirror)
                    DebugDiagnosticsStore.log("HDRezka", "stage=htmlSearch domain=\(mirror.host ?? "") query='\(q)' -> \(parsed.count) items (HTML \(html.count)B)")
                    for r in parsed where seenURLs.insert(r.url).inserted {
                        combined.append(r)
                    }
                    if accepting(combined) { return combined }
                } catch {
                    try Task.checkCancellation()
                    if !(ajaxSucceeded && Self.stopsSearchOnMirror(error)) {
                        SourceDiscoveryLog.current?.failure(error)
                        if Self.stopsSearchOnMirror(error) { throw error }
                    }
                    lastError = error
                    DebugDiagnosticsStore.log("HDRezka", "stage=htmlSearch domain=\(mirror.host ?? "") query='\(q)' error=\(NetworkFailureKind.classify(error).shortLabel)")
                }
            }
        }
        if combined.isEmpty, let lastError, !ajaxSucceeded { throw lastError }
        return combined
    }

    private func ajaxSearch(_ query: String) async throws -> [SearchResult] {
        let url = mirror.appendingPathComponent("engine/ajax/search.php")
        var parts = URLComponents()
        parts.queryItems = [.init(name: "q", value: query)]
        let data = try await postForm(url: url, formQuery: Self.formBody(parts), referer: mirror.absoluteString + "/")
        let html = String(decoding: data, as: UTF8.self)
        try Self.checkHTMLAccess(html)
        return Self.parseAjaxSearchHTML(html, mirror: mirror)
    }

    func fetchDetails(pageURL: URL) async throws -> PageDetails? {
        let targetURL = Self.rewriteToMirror(pageURL, mirror: mirror)
        let html: String
        do {
            html = try await fetchHTML(url: targetURL, referer: mirror.absoluteString + "/")
        } catch MediaLocationError.http(let status) {
            DebugDiagnosticsStore.log("HDRezka", "stage=page domain=\(mirror.host ?? "") status=HTTP \(status) session=\(!cookieHeader.isEmpty)")
            throw MediaLocationError.http(status)
        }
        let details = Self.parsePageHTML(html, pageURL: targetURL, mirror: mirror)
        DebugDiagnosticsStore.log(
            "HDRezka",
            "stage=page domain=\(mirror.host ?? "") path=\(targetURL.path) (\(html.count)B) -> filmID=\(details?.filmID ?? "nil"), translators=\(details?.translators.count ?? 0), isSeries=\(details?.isSeries ?? false)"
        )
        return details
    }

    /// Direct `/ajax/get_cdn_series/?t=...` fallback when HTML detail page returns HTTP 403/Anubis.
    /// Probes known HDRezka translator IDs with bounded concurrency to avoid nginx rate limits.
    func resolveDirectByFilmID(
        filmID: String,
        pageURL: URL,
        isSeries: Bool,
        season: Int?,
        episode: Int?,
        alternateSeason: Int? = nil
    ) async -> (links: [MediaLink], authRequired: Bool) {
        let primarySeason = String(season ?? 1)
        let e = String(episode ?? 1)
        let resPrimary = await probeTranslators(
            Self.knownTranslators.map { Translator(id: $0.id, name: $0.name, isCamrip: "0", isAds: "0", isDirector: "0") },
            filmID: filmID,
            pageURL: pageURL,
            favs: "",
            isSeries: isSeries,
            season: primarySeason,
            episode: e
        )
        if !resPrimary.links.isEmpty || !isSeries {
            DebugDiagnosticsStore.log("HDRezka", "stage=directAjaxFallback domain=\(mirror.host ?? "") filmID=\(filmID) s=\(primarySeason) e=\(e) -> \(resPrimary.links.count) streams, authRequired=\(resPrimary.authRequired)")
            return resPrimary
        }
        if let alt = alternateSeason, String(alt) != primarySeason {
            let resAlt = await probeTranslators(
                Self.knownTranslators.map { Translator(id: $0.id, name: $0.name, isCamrip: "0", isAds: "0", isDirector: "0") },
                filmID: filmID,
                pageURL: pageURL,
                favs: "",
                isSeries: true,
                season: String(alt),
                episode: e
            )
            DebugDiagnosticsStore.log("HDRezka", "stage=directAjaxFallbackAlt domain=\(mirror.host ?? "") filmID=\(filmID) s=\(alt) e=\(e) -> \(resAlt.links.count) streams")
            return resAlt
        }
        return resPrimary
    }

    func probeTranslators(
        _ translators: [Translator],
        filmID: String,
        pageURL: URL,
        favs: String,
        isSeries: Bool,
        season: String,
        episode: String,
        chronologicalSeason: Int? = nil,
        chronologicalEpisode: Int? = nil,
        standaloneSeason: Bool = false,
        requiresAdvertisedEpisode: Bool = false,
        onLinks: @escaping @Sendable ([MediaLink]) -> Void = { _ in }
    ) async -> (links: [MediaLink], authRequired: Bool) {
        guard !translators.isEmpty else { return ([], false) }
        var collected: [MediaLink] = []
        var authRequired = false
        // Sliding window of max 2 concurrent AJAX calls prevents hdrzk.org nginx flood/429 drops.
        let maxConcurrent = 2
        await withTaskGroup(of: ([MediaLink], Bool).self) { group in
            var nextIndex = 0
            func enqueueNext() {
                guard !Task.isCancelled, nextIndex < translators.count else { return }
                let tr = translators[nextIndex]
                nextIndex += 1
                group.addTask {
                    if isSeries {
                        func resolve(_ seasonID: String, _ episodeID: String) async -> StreamResponse {
                            await self.resolveAJAXWithMeta(
                                formItems: [
                                    .init(name: "id", value: filmID),
                                    .init(name: "translator_id", value: tr.id),
                                    .init(name: "season", value: seasonID),
                                    .init(name: "episode", value: episodeID),
                                    .init(name: "favs", value: favs),
                                    .init(name: "action", value: "get_stream")
                                ],
                                referer: pageURL.absoluteString, voice: tr.name
                            )
                        }
                        let displayedEpisode = chronologicalEpisode ?? Int(episode)
                        func episodeForVoice() async -> EpisodeItem? {
                            guard let chronologicalSeason, let displayedEpisode,
                                  let lineup = await self.fetchEpisodes(filmID: filmID, translatorID: tr.id,
                                                                       favs: favs, referer: pageURL) else { return nil }
                            return Self.advertisedEpisode(lineup: lineup, season: chronologicalSeason,
                                                         episode: displayedEpisode, standalone: standaloneSeason)
                        }
                        // If the page already shows IDs different from displayed
                        // numbering, get this translation's own mapping first.
                        let nonCanonical = chronologicalSeason.map(String.init) != season || displayedEpisode.map(String.init) != episode
                        if chronologicalSeason != nil, nonCanonical || requiresAdvertisedEpisode {
                            if let exact = await episodeForVoice() {
                                let stream = await resolve(exact.season, exact.episode)
                                return (stream.links, stream.authRequired)
                            }
                            if requiresAdvertisedEpisode { return ([], false) }
                        }
                        let primary = await resolve(season, episode)
                        if primary.canLookUpEpisode, !nonCanonical, let exact = await episodeForVoice(),
                           exact.season != season || exact.episode != episode {
                            let recovered = await resolve(exact.season, exact.episode)
                            return (recovered.links, recovered.authRequired)
                        }
                        return (primary.links, primary.authRequired)
                    } else {
                        let result = await self.resolveAJAXWithMeta(
                            formItems: [
                                .init(name: "id", value: filmID),
                                .init(name: "translator_id", value: tr.id),
                                .init(name: "is_camrip", value: tr.isCamrip),
                                .init(name: "is_ads", value: tr.isAds),
                                .init(name: "is_director", value: tr.isDirector),
                                .init(name: "favs", value: favs),
                                .init(name: "action", value: "get_movie")
                            ],
                            referer: pageURL.absoluteString,
                            voice: tr.name
                        )
                        return (result.links, result.authRequired)
                    }
                }
            }
            for _ in 0..<min(maxConcurrent, translators.count) { enqueueNext() }
            for await (links, needsAuth) in group {
                collected.append(contentsOf: links)
                if !links.isEmpty, !Task.isCancelled { onLinks(links) }
                if needsAuth { authRequired = true }
                enqueueNext()
            }
        }
        return (collected, authRequired)
    }

    static func extractFilmID(from url: URL) -> String? {
        firstCapture(#"/(\d+)-[^/]+\.html"#, in: url.path)
    }

    func resolvePartForSeason(details: PageDetails, season: Int) async -> PageDetails {
        guard !details.otherParts.isEmpty else { return details }
        let existingSeasons = Set(details.seasons.compactMap { Int($0.id) } + details.episodes.compactMap { Int($0.season) })
        if existingSeasons.contains(season) { return details }

        let candidates = details.otherParts.filter { part in
            part.title.range(of: #"(?i)(?:^|[^\p{L}])(?:season|сезон|tv|тв)(?=[^\p{L}]|\d|$)"#, options: .regularExpression) != nil &&
                TitleMatching.extractedSeason(from: part.title) == season
        }
        if candidates.count == 1, let part = candidates.first,
           let sub = try? await fetchDetails(pageURL: part.url), sub.isSeries, !sub.isBlocked {
            return sub
        }
        return details
    }

    func fetchEpisodes(filmID: String, translatorID: String, favs: String, referer: URL) async -> (seasons: [(id: String, name: String)], episodes: [EpisodeItem])? {
        try? await loadEpisodes(filmID: filmID, translatorID: translatorID, favs: favs, referer: referer)
    }

    private func loadEpisodes(filmID: String, translatorID: String, favs: String, referer: URL) async throws
        -> (seasons: [(id: String, name: String)], episodes: [EpisodeItem]) {
        let url = cdnEndpointURL()
        var parts = URLComponents()
        parts.queryItems = [
            .init(name: "id", value: filmID),
            .init(name: "translator_id", value: translatorID),
            .init(name: "favs", value: favs),
            .init(name: "action", value: "get_episodes")
        ]
        let data = try await postForm(url: url, formQuery: Self.formBody(parts), referer: referer.absoluteString)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw URLError(.cannotParseResponse) }
        let seasonsHTML = json["seasons"] as? String ?? ""
        let episodesHTML = json["episodes"] as? String ?? ""
        return (Self.parseSeasons(in: seasonsHTML), Self.parseEpisodes(in: episodesHTML))
    }

    static func advertisedEpisode(
        lineup: (seasons: [(id: String, name: String)], episodes: [EpisodeItem]),
        season: Int, episode: Int, standalone: Bool
    ) -> EpisodeItem? {
        let known = Set(lineup.seasons.map(\.id) + lineup.episodes.map(\.season))
        let named = lineup.seasons.first { TitleMatching.extractedSeason(from: $0.name) == season }?.id
        guard let seasonID = named ?? (known.contains(String(season)) ? String(season) : nil)
            ?? (standalone && known.count == 1 ? known.first : nil) else { return nil }
        let candidates = lineup.episodes.filter { $0.season == seasonID }
        let labelled = candidates.compactMap { ep -> (EpisodeItem, Int)? in
            firstCapture(#"(?i)^(?:серия|эпизод|episode)\s*(\d+)\b"#, in: ep.title)
                .flatMap(Int.init).map { (ep, $0) }
        }
        let exact = labelled.filter { $0.1 == episode }
        if !exact.isEmpty { return exact.count == 1 ? exact[0].0 : nil }
        return candidates.first { candidate in
            Int(candidate.episode) == episode && !labelled.contains(where: { $0.0.episode == candidate.episode })
        }
    }

    func resolveMovieStreams(details: PageDetails, translator: Translator) async -> [MediaLink] {
        await resolveAJAXWithMeta(
            formItems: [
                .init(name: "id", value: details.filmID),
                .init(name: "translator_id", value: translator.id),
                .init(name: "is_camrip", value: translator.isCamrip),
                .init(name: "is_ads", value: translator.isAds),
                .init(name: "is_director", value: translator.isDirector),
                .init(name: "favs", value: details.favs),
                .init(name: "action", value: "get_movie")
            ],
            referer: details.pageURL.absoluteString,
            voice: translator.name
        ).links
    }

    func resolveEpisodeStreams(details: PageDetails, translator: Translator, season: String, episode: String) async -> [MediaLink] {
        await resolveAJAXWithMeta(
            formItems: [
                .init(name: "id", value: details.filmID),
                .init(name: "translator_id", value: translator.id),
                .init(name: "season", value: season),
                .init(name: "episode", value: episode),
                .init(name: "favs", value: details.favs),
                .init(name: "action", value: "get_stream")
            ],
            referer: details.pageURL.absoluteString,
            voice: translator.name
        ).links
    }

    private func cdnEndpointURL() -> URL {
        let base = mirror.appendingPathComponent("ajax/get_cdn_series/")
        var parts = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        parts.queryItems = [.init(name: "t", value: String(Int64(Date().timeIntervalSince1970 * 1000)))]
        return parts.url ?? base
    }

    private struct StreamResponse {
        var links: [MediaLink] = []
        var authRequired = false
        var canLookUpEpisode = false
    }

    private func resolveAJAXWithMeta(formItems: [URLQueryItem], referer: String, voice: String) async -> StreamResponse {
        let url = cdnEndpointURL()
        var parts = URLComponents()
        parts.queryItems = formItems
        let formQuery = Self.formBody(parts)
        do {
            let data = try await postForm(url: url, formQuery: formQuery, referer: referer)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                DebugDiagnosticsStore.log("HDRezka", "stage=get_cdn_series voice=\(voice) invalid JSON")
                return StreamResponse()
            }
            guard let rawURL = json["url"] as? String, !rawURL.isEmpty else {
                let msg = json["message"] as? String ?? "empty url"
                let needsAuth = ["авториз", "войт", "подпис", "премиум", "premium"].contains { msg.localizedCaseInsensitiveContains($0) }
                let restricted = ["запрещ", "регион", "стран", "правооблад"].contains { msg.localizedCaseInsensitiveContains($0) }
                DebugDiagnosticsStore.log("HDRezka", "stage=get_cdn_series voice=\(voice) no url, auth=\(needsAuth), restricted=\(restricted)")
                return StreamResponse(authRequired: needsAuth, canLookUpEpisode: !needsAuth && !restricted)
            }
            let decoded = Self.decodeStreamString(rawURL)
            let subtitles = Self.parseSubtitles(json["subtitle"] as? String)
            let parsed = Self.parseQualityRenditions(decoded)
            DebugDiagnosticsStore.log("HDRezka", "stage=get_cdn_series domain=\(mirror.host ?? "") voice=\(voice) -> \(parsed.count) qualities, \(subtitles.count) subs")
            let links = parsed.map { entry in
                MediaLink(
                    title: "HDRezka · \(voice) · \(entry.quality)",
                    url: entry.url,
                    voice: voice,
                    quality: entry.quality,
                    externalSubtitles: subtitles.isEmpty ? nil : subtitles,
                    hdRezkaDownload: HDRezkaDownloadReference(
                        page: referer,
                        parameters: Dictionary(uniqueKeysWithValues: formItems.compactMap {
                            guard $0.name != "favs", let value = $0.value else { return nil }
                            return ($0.name, value)
                        }),
                        mp4: entry.mp4
                    )
                )
            }
            return StreamResponse(links: links)
        } catch {
            DebugDiagnosticsStore.log("HDRezka", "stage=get_cdn_series domain=\(mirror.host ?? "") voice=\(voice) err=\(NetworkFailureKind.classify(error).shortLabel)")
            return StreamResponse()
        }
    }

    // MARK: - Networking

    private func applyAppHeadersIfNeeded(_ req: inout URLRequest) {
        if mirror.host?.localizedCaseInsensitiveContains("hdrzk") == true {
            req.setValue("1", forHTTPHeaderField: "X-Hdrezka-Android-App")
            req.setValue(Self.androidAppVersion, forHTTPHeaderField: "X-Hdrezka-Android-App-Version")
        }
    }

    private func fetchHTML(url: URL, referer: String) async throws -> String {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        req.httpShouldHandleCookies = false
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        req.setValue("ru-RU,ru;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        if !cookieHeader.isEmpty {
            req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        applyAppHeadersIfNeeded(&req)

        let delegate = cookieHeader.isEmpty ? nil : SameOriginRedirects(mirror)
        let data = try await boundedHTTPSData(session: session, request: req, limit: 3 * 1024 * 1024, delegate: delegate)
        let html = String(decoding: data, as: UTF8.self)
        try Self.checkHTMLAccess(html)
        return html
    }

    /// Renew only the same advertised stream through the normal session.
    /// No cookies are copied to the media CDN or saved in the download index.
    func refreshDownload(_ reference: HDRezkaDownloadReference, quality: String,
                         episode: (season: Int, number: Int, currentSeason: Int)? = nil) async throws
        -> (url: String, reference: HDRezkaDownloadReference, subtitles: [ExternalSubtitle]) {
        guard let page = httpsURL(reference.page), Self.origin(of: page) == Self.origin(of: mirror),
              let details = try await fetchDetails(pageURL: page),
              details.filmID == reference.parameters["id"] else {
            throw AuthError.loginFailed("HDRezka: не удалось подтвердить исходную карточку загрузки.")
        }
        var parameters = reference.parameters
        if let episode {
            guard details.isSeries, let translator = parameters["translator_id"] else {
                throw OfflineDownloadFailure.qualityUnavailable(quality)
            }
            let lineup = try await loadEpisodes(filmID: details.filmID, translatorID: translator, favs: details.favs, referer: page)
            // On standalone cards (e.g. TV-2) the selected episode may use a
            // local season ID. Only reuse that mapping within the same UI season.
            let match: EpisodeItem?
            if episode.currentSeason == episode.season, let localSeason = parameters["season"], let parsed = Int(localSeason) {
                match = Self.advertisedEpisode(lineup: ([], lineup.episodes.filter { $0.season == localSeason }),
                                               season: parsed, episode: episode.number, standalone: false)
            } else {
                match = Self.advertisedEpisode(lineup: lineup, season: episode.season, episode: episode.number, standalone: false)
            }
            guard let match else {
                throw OfflineDownloadFailure.qualityUnavailable(quality)
            }
            parameters["season"] = match.season
            parameters["episode"] = match.episode
        }
        var form = URLComponents()
        form.queryItems = parameters.sorted(by: { $0.key < $1.key }).map { .init(name: $0.key, value: $0.value) }
            + [.init(name: "favs", value: details.favs)]
        let data = try await postForm(url: cdnEndpointURL(), formQuery: Self.formBody(form), referer: page.absoluteString)
        let response = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let raw = response?["url"] as? String else {
            if let message = response?["message"] as? String, message.localizedCaseInsensitiveContains("permissions to access offline downloads") {
                throw OfflineDownloadFailure.accessDenied("HDRezka")
            }
            throw AuthError.loginFailed("HDRezka не выдал ссылку для сохранённой озвучки и серии.")
        }
        let key = DisplayQualityFilter.renditionKey(quality)
        guard let exact = Self.parseQualityRenditions(Self.decodeStreamString(raw)).first(where: {
            DisplayQualityFilter.renditionKey($0.quality) == key
        }) else { throw OfflineDownloadFailure.qualityUnavailable(quality) }
        return (exact.url, HDRezkaDownloadReference(page: reference.page, parameters: parameters, mp4: exact.mp4),
                Self.parseSubtitles(response?["subtitle"] as? String))
    }

    static func checkHTMLAccess(_ html: String) throws {
        if html.contains("/.within.website/") || html.localizedCaseInsensitiveContains("Проверяем, что вы не бот") {
            throw AuthError.antiBotChallenge
        }
        if let title = firstCapture(#"(?is)<title\b[^>]*>(.*?)</title>"#, in: html),
           ["Вход на HDRezka", "Авторизация на HDRezka"].contains(where: {
               stripTags(title).caseInsensitiveCompare($0) == .orderedSame
           }) {
            throw AuthError.sessionRequired
        }
    }

    static func stopsSearchOnMirror(_ error: Error) -> Bool {
        if error is CancellationError || error is AuthError { return true }
        if case MediaLocationError.http(let status) = error {
            return [401, 403, 429, 451].contains(status)
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled, .timedOut, .notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
                 .dnsLookupFailed, .cannotConnectToHost, .secureConnectionFailed, .serverCertificateUntrusted:
                return true
            default: break
            }
        }
        return false
    }

    private func postForm(url: URL, formQuery: String, referer: String) async throws -> Data {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        req.httpMethod = "POST"
        req.httpShouldHandleCookies = false
        req.httpBody = Data(formQuery.utf8)
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        req.setValue(mirror.absoluteString, forHTTPHeaderField: "Origin")
        req.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        if !cookieHeader.isEmpty {
            req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        applyAppHeadersIfNeeded(&req)
        return try await boundedHTTPSData(session: session, request: req, limit: 2 * 1024 * 1024,
                                          delegate: SameOriginRedirects(mirror))
    }

    // MARK: - Helpers & Decoders

    private static func formBody(_ components: URLComponents) -> String {
        // URLComponents uses URL-query rules, where a literal `+` is legal.
        // Form decoding treats it as a space, including in `favs` and titles.
        (components.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
    }

    static func rewriteToMirror(_ url: URL, mirror: URL) -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return url }
        parts.scheme = mirror.scheme ?? "https"
        parts.host = mirror.host
        parts.port = mirror.port
        return parts.url ?? url
    }

    static func queryVariants(for query: String) -> [String] {
        let base = query
            .replacingOccurrences(of: #"\[[^\]]*\]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return [] }
        var out: [String] = []
        func add(_ s: String) {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !out.contains(trimmed) { out.append(trimmed) }
        }
        add(base)
        let withoutSeason = base
            .replacingOccurrences(of: #"(?i)\s+(?:\d+(?:st|nd|rd|th)?\s+season|season\s+\d+|\d+\s+сезон|\d+)$"#, with: "", options: .regularExpression)
        add(withoutSeason)
        let noYo = base.replacingOccurrences(of: "ё", with: "е").replacingOccurrences(of: "Ё", with: "Е")
        add(noYo)
        if let split = base.range(of: #"[:—]"#, options: .regularExpression) {
            add(String(base[..<split.lowerBound]))
        }
        let words = withoutSeason.split(whereSeparator: \.isWhitespace)
            .map { String($0).trimmingCharacters(in: .punctuationCharacters) }
            .filter { $0.count >= 5 }
        if words.count >= 2, let trailing = words.last {
            add(trailing)
        }
        return out
    }

    static func decodeStreamString(_ raw: String) -> String {
        guard raw.hasPrefix("#") else { return raw }
        var x = String(raw.dropFirst(2))
        for trash in trashTokens {
            let encoded = Data(trash.utf8).base64EncodedString()
            x = x.replacingOccurrences(of: "//_//" + encoded, with: "")
        }
        let rem = x.count % 4
        if rem != 0 { x += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: x),
              let decoded = String(data: data, encoding: .utf8) else { return "" }
        return decoded
    }

    static func parseQualityPlaylist(_ decoded: String) -> [(quality: String, url: String)] {
        parseQualityRenditions(decoded).map { ($0.quality, $0.url) }
    }

    static func parseQualityRenditions(_ decoded: String) -> [(quality: String, url: String, mp4: [String])] {
        guard !decoded.isEmpty else { return [] }
        var results: [(quality: String, url: String, mp4: [String])] = []
        // Brackets and commas can occur inside HTML attributes in a label.
        let pattern = #"(?:^|,)\s*\[([\s\S]{1,2048}?)\]\s*(https?://|//)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let matches = regex.matches(in: decoded, range: NSRange(decoded.startIndex..., in: decoded))
        for (index, match) in matches.enumerated() {
            guard let labelRange = Range(match.range(at: 1), in: decoded),
                  let urlStart = Range(match.range(at: 2), in: decoded)?.lowerBound else { continue }
            let rawLabel = String(decoded[labelRange])
            let label = MetadataTextCleaner.cleanQualityLabel(rawLabel)
            guard !label.isEmpty else { continue }
            let end = index + 1 < matches.count
                ? Range(matches[index + 1].range, in: decoded)?.lowerBound ?? decoded.endIndex
                : decoded.endIndex
            let urlsPart = String(decoded[urlStart..<end])
            let candidates = urlsPart.components(separatedBy: " or ").map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let chosen = candidates.first(where: { $0.lowercased().contains(".m3u8") && httpsURL($0) != nil })
                ?? candidates.first(where: { httpsURL($0) != nil })
            if let url = chosen.flatMap(httpsURL)?.absoluteString {
                var seen = Set<String>()
                let mp4 = candidates.compactMap(httpsURL).filter {
                    $0.pathExtension.caseInsensitiveCompare("mp4") == .orderedSame && seen.insert($0.absoluteString).inserted
                }.map(\.absoluteString)
                results.append((label, url, mp4))
            }
        }
        return results.reversed()
    }

    static func parseSubtitles(_ raw: String?) -> [ExternalSubtitle] {
        guard let raw, !raw.isEmpty else { return [] }
        return raw.components(separatedBy: ",").compactMap { entry in
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") else { return nil }
            let label = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            let urlRaw = String(trimmed[trimmed.index(after: close)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = httpsURL(urlRaw)?.absoluteString, !label.isEmpty else { return nil }
            return ExternalSubtitle(label: label, url: url)
        }
    }

    static func parseSearchHTML(_ html: String, mirror: URL) -> [SearchResult] {
        let single = html.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        let parts = single.components(separatedBy: #"class="b-content__inline_item""#)
        guard parts.count > 1 else {
            return parseItemLinksFallback(single, mirror: mirror)
        }
        var results: [SearchResult] = []
        for chunk in parts.dropFirst().prefix(25) {
            let slice = String(chunk.prefix(2500))
            let id = firstCapture(#"data-id="(\d+)""#, in: slice) ?? String(results.count)
            let linkBlock = firstCapture(#"<div class="b-content__inline_item-link"[^>]*>(.*?)</div>\s*</div>"#, in: slice) ?? slice
            let rawHref = firstCapture(#"data-url="([^"]+)""#, in: slice)
                ?? firstCapture(#"<a[^>]*href="([^"]+)"[^>]*>"#, in: linkBlock)
            guard let rawHref,
                  let resolved = URL(string: rawHref, relativeTo: mirror)?.absoluteURL,
                  httpsURL(resolved.absoluteString) != nil else { continue }
            let mirroredURL = rewriteToMirror(resolved, mirror: mirror)

            let rawTitle = firstCapture(#"<div class="b-content__inline_item-link"[^>]*>\s*<a[^>]*>(.*?)</a>"#, in: slice)
                ?? firstCapture(#"<a[^>]*>([^<]+)</a>"#, in: linkBlock)
            let title = stripTags(rawTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }

            let poster = firstCapture(#"<img[^>]+src="([^"]+)""#, in: slice).flatMap {
                URL(string: $0, relativeTo: mirror)?.absoluteString
            }
            let year = firstCapture(#"<div>\s*(\d{4})\b"#, in: slice).flatMap { Int($0) }
            results.append(SearchResult(id: id, title: title, originalTitle: nil, year: year, url: mirroredURL, posterURL: poster))
        }
        return results.isEmpty ? parseItemLinksFallback(single, mirror: mirror) : results
    }

    private static func parseItemLinksFallback(_ single: String, mirror: URL) -> [SearchResult] {
        let pattern = #"<div class="b-content__inline_item-link"[^>]*>\s*<a[^>]*href="([^"]+)"[^>]*>(.*?)</a>\s*<div>([^<]*)</div>"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: single, range: NSRange(single.startIndex..., in: single)).prefix(20).enumerated().compactMap { idx, m in
            guard let hrefR = Range(m.range(at: 1), in: single),
                  let titleR = Range(m.range(at: 2), in: single),
                  let infoR = Range(m.range(at: 3), in: single),
                  let rawURL = URL(string: String(single[hrefR]), relativeTo: mirror)?.absoluteURL,
                  httpsURL(rawURL.absoluteString) != nil else { return nil }
            let title = stripTags(String(single[titleR])).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            let info = String(single[infoR])
            let year = firstCapture(#"^(\d{4})\b"#, in: info.trimmingCharacters(in: .whitespaces)).flatMap { Int($0) }
            return SearchResult(id: "item-\(idx)", title: title, originalTitle: nil, year: year,
                                url: rewriteToMirror(rawURL, mirror: mirror), posterURL: nil)
        }
    }

    static func parseAjaxSearchHTML(_ html: String, mirror: URL) -> [SearchResult] {
        let single = html.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        let pattern = #"<li\b[^>]*>\s*<a\b[^>]*\bhref\s*=\s*(['"])(.*?)\1[^>]*>(.*?)</li\s*>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        return regex.matches(in: single, range: NSRange(single.startIndex..., in: single)).prefix(20).enumerated().compactMap { idx, m in
            guard let hrefR = Range(m.range(at: 2), in: single),
                  let bodyR = Range(m.range(at: 3), in: single),
                  let rawURL = URL(string: String(single[hrefR]), relativeTo: mirror)?.absoluteURL,
                  httpsURL(rawURL.absoluteString) != nil else { return nil }
            let body = String(single[bodyR])
            let title = stripTags(firstCapture(#"<span\b[^>]*\bclass\s*=\s*['"][^'"]*\benty\b[^'"]*['"][^>]*>(.*?)</span>"#, in: body) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            let stripped = stripTags(body)
            let paren = firstCapture(#"\(([^)]+)\)"#, in: stripped)
            let original = paren?.replacingOccurrences(
                of: #",\s*(?:аниме|сериал|фильм|мультфильм|документальный|телешоу|короткометражка|передача|(?:19|20)\d{2})\b.*$"#,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
            .components(separatedBy: ",").first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            let year = firstCapture(#"\b(19\d{2}|20\d{2})\b"#, in: stripped).flatMap { Int($0) }
            let resolvedURL = rewriteToMirror(rawURL, mirror: mirror)
            let filmID = extractFilmID(from: resolvedURL) ?? "ajax-\(idx)"
            return SearchResult(id: filmID, title: title, originalTitle: (original?.isEmpty == false ? original : nil),
                                year: year, url: resolvedURL, posterURL: nil)
        }
    }

    static func parsePageHTML(_ html: String, pageURL: URL? = nil, mirror: URL = defaultMirror) -> PageDetails? {
        let single = html.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        var filmID = ""
        var isSeries = false
        let voiceName = firstCapture(#"<h2[^>]*>\s*В переводе\s*</h2>\s*:?\s*</td>\s*<td[^>]*>(.*?)</td>"#, in: single)
            .map(stripTags).flatMap(CatalogIdentity.nonblank) ?? "По умолчанию"
        var defVoice: Translator?
        var defaultEpisode: EpisodeItem?

        if let m = captures(#"initCDNSeriesEvents\(\s*['"]?(\d+)['"]?\s*,\s*['"]?(\d+)['"]?"#, in: single) {
            isSeries = true
            filmID = m[1]
            defVoice = Translator(id: m[2], name: voiceName, isCamrip: "0", isAds: "0", isDirector: "0")
            if let numbers = captures(#"initCDNSeriesEvents\(\s*['"]?\d+['"]?\s*,\s*['"]?\d+['"]?\s*,\s*['"]?(\d+)['"]?\s*,\s*['"]?(\d+)['"]?"#, in: single) {
                defaultEpisode = EpisodeItem(season: numbers[1], episode: numbers[2], title: "")
            }
        } else if let m = captures(#"initCDNMoviesEvents\(\s*['"]?(\d+)['"]?\s*,\s*['"]?(\d+)['"]?\s*,\s*['"]?(\d+)['"]?\s*,\s*['"]?(\d+)['"]?\s*,\s*['"]?(\d+)['"]?"#, in: single) {
            filmID = m[1]
            defVoice = Translator(id: m[2], name: voiceName, isCamrip: m[3], isAds: m[4], isDirector: m[5])
        } else if let m = captures(#"initCDNMoviesEvents\(\s*['"]?(\d+)['"]?\s*,\s*['"]?(\d+)['"]?"#, in: single) {
            filmID = m[1]
            defVoice = Translator(id: m[2], name: voiceName, isCamrip: "0", isAds: "0", isDirector: "0")
        }

        var translators = parseTranslators(in: single)
        let seasons = parseSeasons(in: single)
        var episodes = parseEpisodes(in: single)
        if episodes.isEmpty, let defaultEpisode { episodes = [defaultEpisode] }
        if !seasons.isEmpty || !episodes.isEmpty { isSeries = true }

        if filmID.isEmpty, !translators.isEmpty,
           let fallbackID = firstCapture(#"/(\d+)-[^/]+\.html"#, in: pageURL?.path ?? "")
            ?? firstCapture(#"data-post_id="(\d+)""#, in: single) {
            filmID = fallbackID
        }
        guard !filmID.isEmpty else { return nil }
        if let defVoice, !translators.contains(where: { $0.id == defVoice.id }) {
            translators.insert(defVoice, at: 0)
        }

        let favs = firstCapture(#"id="ctrl_favs"[^>]*value="([^"]*)""#, in: single)
            ?? firstCapture(#"value="([^"]*)"[^>]*id="ctrl_favs""#, in: single)
            ?? ""
        let blocked = single.range(of: #"<[a-z][^>]*\bclass\s*=\s*['"][^'"]*\bb-player__restricted__block_message\b[^'"]*['"]"#,
                                   options: [.regularExpression, .caseInsensitive]) != nil
        let otherParts = parseOtherParts(in: single, mirror: mirror)

        return PageDetails(pageURL: pageURL ?? mirror, filmID: filmID, isSeries: isSeries, favs: favs,
                           translators: translators, seasons: seasons, episodes: episodes,
                           otherParts: otherParts, isBlocked: blocked)
    }

    static func parseTranslators(in html: String) -> [Translator] {
        // Match <li>, <a>, <div>, or <span> translator items across both classic and mobile/premium templates.
        let pattern = #"<(li|a|div|span|button|option)\b((?:[^"'<>]|"[^"]*"|'[^']*')*)>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        var seen = Set<Translator>()
        var translators: [Translator] = []
        let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).filter { m in
            Range(m.range(at: 2), in: html).map { html[$0].localizedCaseInsensitiveContains("data-translator_id") } ?? false
        }
        for (index, m) in matches.enumerated() {
            guard let attrR = Range(m.range(at: 2), in: html),
                  let tagR = Range(m.range(at: 1), in: html),
                  let start = Range(m.range, in: html)?.upperBound else { continue }
            let attrs = String(html[attrR])
            guard let id = attribute("data-translator_id", in: attrs), !id.isEmpty,
                  id.utf8.allSatisfy({ (48...57).contains($0) }) else { continue }
            let end = index + 1 < matches.count
                ? Range(matches[index + 1].range, in: html)?.lowerBound ?? html.endIndex : html.endIndex
            let bodyRange = start..<end
            let close = html.range(of: "</\(html[tagR])>", options: .caseInsensitive, range: bodyRange)
            let body = close.map { String(html[start..<$0.lowerBound]) } ?? ""
            let attrTitle = attribute("title", in: attrs)
                .map { MetadataTextCleaner.cleanQualityLabel($0) }
            let bodyText = MetadataTextCleaner.cleanQualityLabel(body)
            let images = (try? NSRegularExpression(pattern: #"<img\b((?:[^"'<>]|"[^"]*"|'[^']*')*)>"#, options: .caseInsensitive))?
                .matches(in: body, range: NSRange(body.startIndex..., in: body)) ?? []
            let languages = images.compactMap { match -> String? in
                guard let r = Range(match.range(at: 1), in: body) else { return nil }
                let attrs = String(body[r])
                return (attribute("title", in: attrs) ?? attribute("alt", in: attrs))
                    .map(MetadataTextCleaner.cleanQualityLabel).flatMap(CatalogIdentity.nonblank)
            }
            let names = [attrTitle, bodyText, languages.first].compactMap { $0 }
            guard var name = names.first(where: { !$0.isEmpty }) else { continue }
            for language in languages where !name.localizedCaseInsensitiveContains(language) {
                name += " (\(language))"
            }
            let translator = Translator(
                id: id,
                name: name,
                isCamrip: attribute("data-camrip", in: attrs) ?? "0",
                isAds: attribute("data-ads", in: attrs) ?? "0",
                isDirector: attribute("data-director", in: attrs) ?? "0"
            )
            if seen.insert(translator).inserted { translators.append(translator) }
        }
        return translators
    }

    private static func parseSeasons(in html: String) -> [(id: String, name: String)] {
        let pattern = #"<li\b([^>]*\bb-simple_season__item\b[^>]*)>(.*?)</li>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        return regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { m in
            guard let attrR = Range(m.range(at: 1), in: html),
                  let nameR = Range(m.range(at: 2), in: html),
                  let id = attribute("data-tab_id", in: String(html[attrR])), Int(id) != nil else { return nil }
            return (id, stripTags(String(html[nameR])).trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private static func parseEpisodes(in html: String) -> [EpisodeItem] {
        let pattern = #"<li\b([^>]*\bb-simple_episode__item\b[^>]*)>(.*?)</li>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        return regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { m in
            guard let attrR = Range(m.range(at: 1), in: html),
                  let nameR = Range(m.range(at: 2), in: html) else { return nil }
            let attrs = String(html[attrR])
            guard let season = attribute("data-season_id", in: attrs), Int(season) != nil,
                  let episode = attribute("data-episode_id", in: attrs), Int(episode) != nil else { return nil }
            return EpisodeItem(
                season: season,
                episode: episode,
                title: stripTags(String(html[nameR])).trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    private static func parseOtherParts(in html: String, mirror: URL) -> [(title: String, url: URL)] {
        let openerPattern = #"(?i)<(?:div|a|li)\b([^>]*\bb-post__partcontent_item\b[^>]*)>"#
        guard let openerRegex = try? NSRegularExpression(pattern: openerPattern) else { return [] }
        let matches = openerRegex.matches(in: html, range: NSRange(html.startIndex..., in: html))
        return matches.enumerated().compactMap { idx, m in
            guard let attrR = Range(m.range(at: 1), in: html),
                  let bodyStart = Range(m.range, in: html)?.upperBound else { return nil }
            let attrs = String(html[attrR])
            if attrs.range(of: #"(?i)(?:^|\s)current(?:\s|$)"#, options: .regularExpression) != nil { return nil }
            let nextStart = idx + 1 < matches.count ? (Range(matches[idx + 1].range, in: html)?.lowerBound ?? html.endIndex) : html.endIndex
            let limitedEnd = html.index(bodyStart, offsetBy: 1500, limitedBy: nextStart) ?? nextStart
            var slice = String(html[bodyStart..<limitedEnd])
            if let stopRange = slice.range(of: #"(?is)(?:</div>\s*</div>\s*(?:<div\b[^>]*\bb-post__|</div|<!--)|<div\b[^>]*\bb-post__(?:rating|infolist|description|title)\b|</section>)"#, options: .regularExpression) {
                slice = String(slice[..<stopRange.lowerBound])
            }
            guard let urlStr = attribute("data-url", in: attrs)
                ?? attribute("href", in: attrs)
                ?? firstCapture(#"(?i)\bhref\s*=\s*(?:"([^"]*)"|'([^']*)')"#, in: slice),
                  let raw = URL(string: urlStr, relativeTo: mirror)?.absoluteURL,
                  httpsURL(raw.absoluteString) != nil else { return nil }
            let titleHTML = firstCapture(#"(?is)<div\b[^>]*\bclass\s*=\s*['"][^'"]*\btitle\b[^'"]*['"][^>]*>(.*?)</div>"#, in: slice)
                ?? firstCapture(#"(?is)<a\b[^>]*>(.*?)</a>"#, in: slice)
                ?? firstCapture(#"(?is)^(.*?)</(?:div|li|a)>"#, in: slice)
                ?? slice
            let title = stripTags(titleHTML).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            return (title, rewriteToMirror(raw, mirror: mirror))
        }
    }

    private static func attribute(_ name: String, in attributes: String) -> String? {
        let pattern = #"(?i)(?:^|\s)"# + NSRegularExpression.escapedPattern(for: name)
            + #"\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#
        return captures(pattern, in: attributes)?.dropFirst().first
    }

    private static func firstCapture(_ pattern: String, in text: String) -> String? {
        captures(pattern, in: text)?[1]
    }

    private static func captures(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (0..<match.numberOfRanges).compactMap { idx in
            Range(match.range(at: idx), in: text).map { String(text[$0]) }
        }
    }

    private static func stripTags(_ text: String) -> String {
        MetadataTextCleaner.cleanQualityLabel(text)
    }
}
