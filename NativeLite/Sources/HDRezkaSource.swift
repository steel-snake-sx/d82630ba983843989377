import Foundation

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
        case loginFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidMirror: return "Некорректный HTTPS-адрес зеркала HDRezka."
            case .invalidCredentials: return "Введите логин и пароль или cookie-сессию HDRezka."
            case .antiBotChallenge: return "Зеркало HDRezka вернуло антибот-проверку. Проверьте зеркало или cookie-сессию."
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
        ("238", "Оригинал (+субтитры)"),
        ("56", "Дубляж"),
        ("105", "AniLibria"),
        ("376", "Студийная Банда"),
        ("110", "LostFilm"),
        ("111", "HDRezka Studio"),
        ("59", "NewStudio"),
        ("66", "AlexFilm"),
        ("82", "Кубик в Кубе"),
        ("35", "Пифагор"),
        ("3", "Red Head Sound"),
        ("1", "Русский (по умолчанию)"),
        ("37", "AnimeVost"),
        ("259", "Dream Cast")
    ]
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

    // MARK: - Authentication

    static func login(mirror: URL, username: String, password: String, session: URLSession) async throws -> String {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty, !password.isEmpty else { throw AuthError.invalidCredentials }
        let loginURL = mirror.appendingPathComponent("ajax/login/")
        var req = URLRequest(url: loginURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(mirror.absoluteString + "/", forHTTPHeaderField: "Referer")
        req.setValue(mirror.absoluteString, forHTTPHeaderField: "Origin")
        req.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        if mirror.host?.localizedCaseInsensitiveContains("hdrzk") == true {
            req.setValue("1", forHTTPHeaderField: "X-Hdrezka-Android-App")
            req.setValue("2.2.2", forHTTPHeaderField: "X-Hdrezka-Android-App-Version")
        }

        var parts = URLComponents()
        parts.queryItems = [
            .init(name: "login_name", value: user),
            .init(name: "login_password", value: password),
            .init(name: "login_not_save", value: "0")
        ]
        req.httpBody = Data((parts.percentEncodedQuery ?? "").utf8)

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw AuthError.loginFailed("Некорректный ответ сервера HDRezka.")
        }
        DebugDiagnosticsStore.log("HDRezka", "login POST \(loginURL.absoluteString) -> HTTP \(http.statusCode)")
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let success = json["success"] as? Bool ?? false
            let message = json["message"] as? String ?? ""
            if !success && !message.contains("Уже авторизован") {
                throw AuthError.loginFailed(message.isEmpty ? "Неверный логин или пароль HDRezka." : message)
            }
        } else if (400...599).contains(http.statusCode) {
            throw AuthError.loginFailed("HDRezka ответил HTTP \(http.statusCode).")
        }

        let responseCookies = HTTPCookie.cookies(withResponseHeaderFields: allStringHeaders(http), for: mirror)
        let storedCookies = session.configuration.httpCookieStorage?.cookies(for: mirror) ?? []
        var merged: [String: String] = [:]
        for c in storedCookies + responseCookies {
            merged[c.name] = c.value
        }
        let header = merged.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "; ")
        DebugDiagnosticsStore.log("HDRezka", "login cookies captured: \(merged.keys.sorted().joined(separator: ", "))")
        guard !header.isEmpty else {
            throw AuthError.loginFailed("Авторизация прошла, но сервер не выдал cookie. Используйте импорт cookie.")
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

    func search(_ query: String) async throws -> [SearchResult] {
        let variants = Self.queryVariants(for: query)
        var lastError: Error?
        var combined: [SearchResult] = []
        var seenURLs = Set<URL>()

        for q in variants {
            // 1. Live AJAX search (/engine/ajax/search.php/ — reliable on hdrzk.org even when HTML search has AMSP stub)
            let ajaxResults = await ajaxSearch(q)
            if !ajaxResults.isEmpty {
                DebugDiagnosticsStore.log("HDRezka", "stage=ajaxSearch domain=\(mirror.host ?? "") query='\(q)' -> \(ajaxResults.count) items")
                for r in ajaxResults where seenURLs.insert(r.url).inserted {
                    combined.append(r)
                }
            }

            // 2. Standard HTML search
            var parts = URLComponents(url: mirror.appendingPathComponent("search/"), resolvingAgainstBaseURL: false)!
            parts.queryItems = [
                .init(name: "do", value: "search"),
                .init(name: "subaction", value: "search"),
                .init(name: "q", value: q)
            ]
            if let url = parts.url {
                do {
                    let html = try await fetchHTML(url: url, referer: mirror.absoluteString + "/")
                    let parsed = Self.parseSearchHTML(html, mirror: mirror)
                    DebugDiagnosticsStore.log("HDRezka", "stage=htmlSearch domain=\(mirror.host ?? "") query='\(q)' -> \(parsed.count) items (HTML \(html.count)B)")
                    for r in parsed where seenURLs.insert(r.url).inserted {
                        combined.append(r)
                    }
                } catch {
                    lastError = error
                    DebugDiagnosticsStore.log("HDRezka", "stage=htmlSearch domain=\(mirror.host ?? "") query='\(q)' error=\(NetworkFailureKind.classify(error).shortLabel)")
                }
            }

            if !combined.isEmpty { return combined }
        }
        if let lastError { throw lastError }
        return []
    }

    private func ajaxSearch(_ query: String) async -> [SearchResult] {
        let url = mirror.appendingPathComponent("engine/ajax/search.php/")
        var parts = URLComponents()
        parts.queryItems = [.init(name: "q", value: query)]
        do {
            let data = try await postForm(url: url, formQuery: parts.percentEncodedQuery ?? "", referer: mirror.absoluteString + "/")
            guard let html = String(data: data, encoding: .utf8) else { return [] }
            return Self.parseAjaxSearchHTML(html, mirror: mirror)
        } catch {
            DebugDiagnosticsStore.log("HDRezka", "stage=ajaxSearch domain=\(mirror.host ?? "") error=\(NetworkFailureKind.classify(error).shortLabel)")
            return []
        }
    }

    func fetchDetails(pageURL: URL) async throws -> PageDetails? {
        let targetURL = Self.rewriteToMirror(pageURL, mirror: mirror)
        let html = try await fetchHTML(url: targetURL, referer: mirror.absoluteString + "/")
        let details = Self.parsePageHTML(html, pageURL: targetURL, mirror: mirror)
        DebugDiagnosticsStore.log(
            "HDRezka",
            "stage=page domain=\(mirror.host ?? "") path=\(targetURL.path) (\(html.count)B) -> filmID=\(details?.filmID ?? "nil"), translators=\(details?.translators.count ?? 0), isSeries=\(details?.isSeries ?? false)"
        )
        return details
    }

    /// Direct `/ajax/get_cdn_series/?t=...` fallback when HTML detail page returns HTTP 403/Anubis.
    /// Probes known HDRezka translator IDs using `get_episodes` (series) or `get_movie` (movies).
    func resolveDirectByFilmID(filmID: String, pageURL: URL, isSeries: Bool, season: Int?, episode: Int?) async -> (links: [MediaLink], authRequired: Bool) {
        let s = String(season ?? 1)
        let e = String(episode ?? 1)
        var collected: [MediaLink] = []
        var authRequired = false

        await withTaskGroup(of: ([MediaLink], Bool).self) { group in
            for known in Self.knownTranslators {
                group.addTask {
                    let tr = Translator(id: known.id, name: known.name, isCamrip: "0", isAds: "0", isDirector: "0")
                    if isSeries {
                        let res = await self.resolveAJAXWithMeta(
                            formItems: [
                                .init(name: "id", value: filmID),
                                .init(name: "translator_id", value: tr.id),
                                .init(name: "season", value: s),
                                .init(name: "episode", value: e),
                                .init(name: "favs", value: ""),
                                .init(name: "action", value: "get_stream")
                            ],
                            referer: pageURL.absoluteString,
                            voice: tr.name
                        )
                        return res
                    } else {
                        let res = await self.resolveAJAXWithMeta(
                            formItems: [
                                .init(name: "id", value: filmID),
                                .init(name: "translator_id", value: tr.id),
                                .init(name: "is_camrip", value: "0"),
                                .init(name: "is_ads", value: "0"),
                                .init(name: "is_director", value: "0"),
                                .init(name: "favs", value: ""),
                                .init(name: "action", value: "get_movie")
                            ],
                            referer: pageURL.absoluteString,
                            voice: tr.name
                        )
                        return res
                    }
                }
            }
            for await (links, needsAuth) in group {
                collected.append(contentsOf: links)
                if needsAuth { authRequired = true }
            }
        }
        DebugDiagnosticsStore.log("HDRezka", "stage=directAjaxFallback domain=\(mirror.host ?? "") filmID=\(filmID) s=\(s) e=\(e) -> \(collected.count) streams, authRequired=\(authRequired)")
        return (collected, authRequired)
    }

    static func extractFilmID(from url: URL) -> String? {
        firstCapture(#"/(\d+)-[^/]+\.html"#, in: url.path)
    }

    func resolvePartForSeason(details: PageDetails, season: Int) async -> PageDetails {
        guard !details.otherParts.isEmpty else { return details }
        let existingSeasons = Set(details.seasons.compactMap { Int($0.id) })
        if existingSeasons.contains(season) { return details }

        let pattern = "(?:\\[(?:ТВ|TV)-?\(season)\\]|\\b\(season)\\s*(?:сезон|season)\\b)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return details }
        for part in details.otherParts {
            let range = NSRange(part.title.startIndex..., in: part.title)
            if regex.firstMatch(in: part.title, range: range) != nil,
               let sub = try? await fetchDetails(pageURL: part.url) {
                return sub
            }
        }
        return details
    }

    func fetchEpisodes(filmID: String, translatorID: String, favs: String, referer: URL) async -> (seasons: [(id: String, name: String)], episodes: [EpisodeItem])? {
        let url = cdnEndpointURL()
        var parts = URLComponents()
        parts.queryItems = [
            .init(name: "id", value: filmID),
            .init(name: "translator_id", value: translatorID),
            .init(name: "favs", value: favs),
            .init(name: "action", value: "get_episodes")
        ]
        guard let data = try? await postForm(url: url, formQuery: parts.percentEncodedQuery ?? "", referer: referer.absoluteString),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let seasonsHTML = json["seasons"] as? String ?? ""
        let episodesHTML = json["episodes"] as? String ?? ""
        return (Self.parseSeasons(in: seasonsHTML), Self.parseEpisodes(in: episodesHTML))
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

    private func resolveAJAXWithMeta(formItems: [URLQueryItem], referer: String, voice: String) async -> (links: [MediaLink], authRequired: Bool) {
        let url = cdnEndpointURL()
        var parts = URLComponents()
        parts.queryItems = formItems
        let formQuery = parts.percentEncodedQuery ?? ""
        do {
            let data = try await postForm(url: url, formQuery: formQuery, referer: referer)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                DebugDiagnosticsStore.log("HDRezka", "stage=get_cdn_series voice=\(voice) invalid JSON")
                return ([], false)
            }
            guard let rawURL = json["url"] as? String, !rawURL.isEmpty else {
                let msg = json["message"] as? String ?? "empty url"
                let needsAuth = msg.localizedCaseInsensitiveContains("авториз") || msg.localizedCaseInsensitiveContains("войт")
                DebugDiagnosticsStore.log("HDRezka", "stage=get_cdn_series voice=\(voice) no url: \(msg)")
                return ([], needsAuth)
            }
            let decoded = Self.decodeStreamString(rawURL)
            let subtitles = Self.parseSubtitles(json["subtitle"] as? String)
            let parsed = Self.parseQualityPlaylist(decoded)
            DebugDiagnosticsStore.log("HDRezka", "stage=get_cdn_series domain=\(mirror.host ?? "") voice=\(voice) -> \(parsed.count) qualities, \(subtitles.count) subs")
            let links = parsed.map { entry in
                MediaLink(
                    title: "HDRezka · \(voice) · \(entry.quality)",
                    url: entry.url,
                    voice: voice,
                    quality: entry.quality,
                    externalSubtitles: subtitles.isEmpty ? nil : subtitles
                )
            }
            return (links, false)
        } catch {
            DebugDiagnosticsStore.log("HDRezka", "stage=get_cdn_series domain=\(mirror.host ?? "") voice=\(voice) err=\(NetworkFailureKind.classify(error).shortLabel)")
            return ([], false)
        }
    }

    // MARK: - Networking

    private func applyAppHeadersIfNeeded(_ req: inout URLRequest, forceAppHeaders: Bool = false) {
        if forceAppHeaders || mirror.host?.localizedCaseInsensitiveContains("hdrzk") == true {
            req.setValue("1", forHTTPHeaderField: "X-Hdrezka-Android-App")
            req.setValue("2.2.2", forHTTPHeaderField: "X-Hdrezka-Android-App-Version")
        }
    }

    private func fetchHTML(url: URL, referer: String) async throws -> String {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        req.setValue("ru-RU,ru;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        if !cookieHeader.isEmpty {
            req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        applyAppHeadersIfNeeded(&req)

        let data: Data
        do {
            data = try await boundedHTTPSData(session: session, request: req, limit: 3 * 1024 * 1024)
        } catch MediaLocationError.http(403) {
            applyAppHeadersIfNeeded(&req, forceAppHeaders: true)
            data = try await boundedHTTPSData(session: session, request: req, limit: 3 * 1024 * 1024)
        }
        let html = String(data: data, encoding: .utf8) ?? ""
        if html.contains("/.within.website/") || html.contains("Проверяем, что вы не бот") {
            throw AuthError.antiBotChallenge
        }
        return html
    }

    private func postForm(url: URL, formQuery: String, referer: String) async throws -> Data {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        req.httpMethod = "POST"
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
        return try await boundedHTTPSData(session: session, request: req, limit: 2 * 1024 * 1024)
    }

    // MARK: - Helpers & Decoders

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
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return [] }
        var out: [String] = [base]
        let noYo = base.replacingOccurrences(of: "ё", with: "е").replacingOccurrences(of: "Ё", with: "Е")
        if noYo != base { out.append(noYo) }
        if let split = base.range(of: #"[:—]"#, options: .regularExpression) {
            let short = String(base[..<split.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !short.isEmpty && !out.contains(short) { out.append(short) }
        }
        let words = base.split(whereSeparator: \.isWhitespace).map(String.init)
        if words.count >= 4, let keyword = words.max(by: { $0.count < $1.count }), keyword.count >= 5 {
            // Useful when word order differs across databases (e.g. "Провожающая в последний путь Фрирен" -> "Фрирен").
            let cleanKeyword = keyword.trimmingCharacters(in: .punctuationCharacters)
            if !cleanKeyword.isEmpty && !out.contains(cleanKeyword) {
                out.append(cleanKeyword)
            }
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
        guard !decoded.isEmpty else { return [] }
        let segments = decoded.components(separatedBy: ",")
        var results: [(quality: String, url: String)] = []
        for seg in segments {
            let trimmed = seg.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") else { continue }
            let label = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            let urlsPart = String(trimmed[trimmed.index(after: close)...])
            let candidates = urlsPart.components(separatedBy: " or ").map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let chosen = candidates.first(where: { $0.lowercased().contains(".m3u8") && httpsURL($0) != nil })
                ?? candidates.first(where: { httpsURL($0) != nil })
            if let url = chosen.flatMap(httpsURL)?.absoluteString {
                results.append((label, url))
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
        let pattern = #"<li>\s*<a[^>]*href="([^"]+)"[^>]*>(.*?)</li>"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: single, range: NSRange(single.startIndex..., in: single)).prefix(20).enumerated().compactMap { idx, m in
            guard let hrefR = Range(m.range(at: 1), in: single),
                  let bodyR = Range(m.range(at: 2), in: single),
                  let rawURL = URL(string: String(single[hrefR]), relativeTo: mirror)?.absoluteURL,
                  httpsURL(rawURL.absoluteString) != nil else { return nil }
            let body = String(single[bodyR])
            let title = stripTags(firstCapture(#"<span class="enty"[^>]*>(.*?)</span>"#, in: body) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            let stripped = stripTags(body)
            let paren = firstCapture(#"\(([^)]+)\)"#, in: stripped)
            let original = paren?.components(separatedBy: ",").first?
                .components(separatedBy: "/").first?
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
        var defVoice = Translator(id: "0", name: "Оригинал", isCamrip: "0", isAds: "0", isDirector: "0")

        if let m = captures(#"initCDNSeriesEvents\(\s*['"]?(\d+)['"]?\s*,\s*['"]?(\d+)['"]?"#, in: single) {
            isSeries = true
            filmID = m[1]
            defVoice = Translator(id: m[2], name: "По умолчанию", isCamrip: "0", isAds: "0", isDirector: "0")
        } else if let m = captures(#"initCDNMoviesEvents\(\s*['"]?(\d+)['"]?\s*,\s*['"]?(\d+)['"]?\s*,\s*['"]?(\d+)['"]?\s*,\s*['"]?(\d+)['"]?\s*,\s*['"]?(\d+)['"]?"#, in: single) {
            filmID = m[1]
            defVoice = Translator(id: m[2], name: "По умолчанию", isCamrip: m[3], isAds: m[4], isDirector: m[5])
        } else if let m = captures(#"initCDNMoviesEvents\(\s*['"]?(\d+)['"]?\s*,\s*['"]?(\d+)['"]?"#, in: single) {
            filmID = m[1]
            defVoice = Translator(id: m[2], name: "По умолчанию", isCamrip: "0", isAds: "0", isDirector: "0")
        }

        var translators = parseTranslators(in: single)
        let seasons = parseSeasons(in: single)
        let episodes = parseEpisodes(in: single)
        if !seasons.isEmpty || !episodes.isEmpty { isSeries = true }

        if filmID.isEmpty, !translators.isEmpty,
           let fallbackID = firstCapture(#"/(\d+)-[^/]+\.html"#, in: pageURL?.path ?? "")
            ?? firstCapture(#"data-post_id="(\d+)""#, in: single) {
            filmID = fallbackID
        }
        guard !filmID.isEmpty else { return nil }
        if translators.isEmpty { translators = [defVoice] }

        let favs = firstCapture(#"id="ctrl_favs"[^>]*value="([^"]*)""#, in: single)
            ?? firstCapture(#"value="([^"]*)"[^>]*id="ctrl_favs""#, in: single)
            ?? ""
        let blocked = single.contains("b-player__restricted__block_message")
        let otherParts = parseOtherParts(in: single, mirror: mirror)

        return PageDetails(pageURL: pageURL ?? mirror, filmID: filmID, isSeries: isSeries, favs: favs,
                           translators: translators, seasons: seasons, episodes: episodes,
                           otherParts: otherParts, isBlocked: blocked)
    }

    private static func parseTranslators(in html: String) -> [Translator] {
        let pattern = #"<li\b([^>]*\bb-translator__item\b[^>]*)>(.*?)</li>"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { m in
            guard let attrR = Range(m.range(at: 1), in: html),
                  let bodyR = Range(m.range(at: 2), in: html) else { return nil }
            let attrs = String(html[attrR])
            guard let id = firstCapture(#"data-translator_id="(\d+)""#, in: attrs) else { return nil }
            let name = firstCapture(#"title="([^"]+)""#, in: attrs)
                ?? stripTags(String(html[bodyR])).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            return Translator(
                id: id,
                name: name,
                isCamrip: firstCapture(#"data-camrip="([^"]*)""#, in: attrs) ?? "0",
                isAds: firstCapture(#"data-ads="([^"]*)""#, in: attrs) ?? "0",
                isDirector: firstCapture(#"data-director="([^"]*)""#, in: attrs) ?? "0"
            )
        }
    }

    private static func parseSeasons(in html: String) -> [(id: String, name: String)] {
        let pattern = #"<li\b([^>]*\bb-simple_season__item\b[^>]*)>(.*?)</li>"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { m in
            guard let attrR = Range(m.range(at: 1), in: html),
                  let nameR = Range(m.range(at: 2), in: html),
                  let id = firstCapture(#"data-tab_id="(\d+)""#, in: String(html[attrR])) else { return nil }
            return (id, stripTags(String(html[nameR])).trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private static func parseEpisodes(in html: String) -> [EpisodeItem] {
        let pattern = #"<li\b([^>]*\bb-simple_episode__item\b[^>]*)>(.*?)</li>"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { m in
            guard let attrR = Range(m.range(at: 1), in: html),
                  let nameR = Range(m.range(at: 2), in: html) else { return nil }
            let attrs = String(html[attrR])
            guard let season = firstCapture(#"data-season_id="(\d+)""#, in: attrs),
                  let episode = firstCapture(#"data-episode_id="(\d+)""#, in: attrs) else { return nil }
            return EpisodeItem(
                season: season,
                episode: episode,
                title: stripTags(String(html[nameR])).trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    private static func parseOtherParts(in html: String, mirror: URL) -> [(title: String, url: URL)] {
        let pattern = #"<div\b([^>]*\bb-post__partcontent_item\b[^>]*)>(.*?)</div>"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { m in
            guard let attrR = Range(m.range(at: 1), in: html),
                  let tR = Range(m.range(at: 2), in: html),
                  let urlStr = firstCapture(#"data-url="([^"]+)""#, in: String(html[attrR])),
                  let raw = URL(string: urlStr, relativeTo: mirror)?.absoluteURL,
                  httpsURL(raw.absoluteString) != nil else { return nil }
            let title = stripTags(String(html[tR])).trimmingCharacters(in: .whitespacesAndNewlines)
            return (title, rewriteToMirror(raw, mirror: mirror))
        }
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
        text.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
    }
}
