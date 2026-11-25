import Foundation

/// Native HDRezka client ported from `online_mod.js` (`rezka2`) and `bridges/rezka_service.py`.
/// Supports mirror configuration, login via `/ajax/login/`, manual cookie-session import
/// (including `dle_user_id`, `dle_password`, `PHPSESSID` for Premium/VIP), search,
/// translators, seasons/episodes, and `#h` stream URL decoding.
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
        let filmID: String
        let isSeries: Bool
        let favs: String
        let translators: [Translator]
        let seasons: [(id: String, name: String)]
        let episodes: [EpisodeItem]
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
            case .antiBotChallenge: return "Зеркало HDRezka требует проверку от ботов. Попробуйте другое зеркало или импортируйте cookie-сессию."
            case .loginFailed(let msg): return msg
            }
        }
    }

    let session: URLSession
    let mirror: URL
    let cookieHeader: String

    static let defaultMirror = URL(string: "https://rezka.ag")!
    private static let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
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
        req.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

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
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let success = json["success"] as? Bool ?? false
            let message = json["message"] as? String ?? ""
            if !success && !message.contains("Уже авторизован") {
                throw AuthError.loginFailed(message.isEmpty ? "Неверный логин или пароль HDRezka." : message)
            }
        } else if (400...599).contains(http.statusCode) {
            throw AuthError.loginFailed("HDRezka ответил HTTP \(http.statusCode).")
        }

        let cookies = HTTPCookie.cookies(withResponseHeaderFields: allStringHeaders(http), for: mirror)
        let header = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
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
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var parts = URLComponents(url: mirror.appendingPathComponent("search/"), resolvingAgainstBaseURL: false)!
        parts.queryItems = [
            .init(name: "do", value: "search"),
            .init(name: "subaction", value: "search"),
            .init(name: "q", value: trimmed)
        ]
        guard let url = parts.url else { return [] }
        let html = try await fetchHTML(url: url)
        return Self.parseSearchHTML(html, mirror: mirror)
    }

    func fetchDetails(pageURL: URL) async throws -> PageDetails? {
        let html = try await fetchHTML(url: pageURL)
        return Self.parsePageHTML(html)
    }

    func fetchEpisodes(filmID: String, translatorID: String, favs: String) async -> (seasons: [(id: String, name: String)], episodes: [EpisodeItem])? {
        let url = mirror.appendingPathComponent("ajax/get_cdn_series/")
        var parts = URLComponents()
        parts.queryItems = [
            .init(name: "id", value: filmID),
            .init(name: "translator_id", value: translatorID),
            .init(name: "favs", value: favs),
            .init(name: "action", value: "get_episodes")
        ]
        guard let data = try? await postForm(url: url, formQuery: parts.percentEncodedQuery ?? ""),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let seasonsHTML = json["seasons"] as? String ?? ""
        let episodesHTML = json["episodes"] as? String ?? ""
        return (Self.parseSeasons(in: seasonsHTML), Self.parseEpisodes(in: episodesHTML))
    }

    func resolveMovieStreams(details: PageDetails, translator: Translator) async -> [MediaLink] {
        let url = mirror.appendingPathComponent("ajax/get_cdn_series/")
        var parts = URLComponents()
        parts.queryItems = [
            .init(name: "id", value: details.filmID),
            .init(name: "translator_id", value: translator.id),
            .init(name: "is_camrip", value: translator.isCamrip),
            .init(name: "is_ads", value: translator.isAds),
            .init(name: "is_director", value: translator.isDirector),
            .init(name: "favs", value: details.favs),
            .init(name: "action", value: "get_movie")
        ]
        return await resolveAJAXStreams(url: url, formQuery: parts.percentEncodedQuery ?? "", voice: translator.name)
    }

    func resolveEpisodeStreams(details: PageDetails, translator: Translator, season: String, episode: String) async -> [MediaLink] {
        let url = mirror.appendingPathComponent("ajax/get_cdn_series/")
        var parts = URLComponents()
        parts.queryItems = [
            .init(name: "id", value: details.filmID),
            .init(name: "translator_id", value: translator.id),
            .init(name: "season", value: season),
            .init(name: "episode", value: episode),
            .init(name: "favs", value: details.favs),
            .init(name: "action", value: "get_stream")
        ]
        return await resolveAJAXStreams(url: url, formQuery: parts.percentEncodedQuery ?? "", voice: translator.name)
    }

    private func resolveAJAXStreams(url: URL, formQuery: String, voice: String) async -> [MediaLink] {
        guard let data = try? await postForm(url: url, formQuery: formQuery),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawURL = json["url"] as? String, !rawURL.isEmpty else { return [] }

        let decoded = Self.decodeStreamString(rawURL)
        let subtitles = Self.parseSubtitles(json["subtitle"] as? String)
        let parsed = Self.parseQualityPlaylist(decoded)

        return parsed.map { entry in
            MediaLink(
                title: "HDRezka · \(voice) · \(entry.quality)",
                url: entry.url,
                voice: voice,
                quality: entry.quality,
                externalSubtitles: subtitles.isEmpty ? nil : subtitles
            )
        }
    }

    // MARK: - Networking

    private func fetchHTML(url: URL) async throws -> String {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(mirror.absoluteString + "/", forHTTPHeaderField: "Referer")
        if !cookieHeader.isEmpty {
            req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        let data = try await boundedHTTPSData(session: session, request: req, limit: 3 * 1024 * 1024)
        let html = String(data: data, encoding: .utf8) ?? ""
        if html.contains("/.within.website/") || html.contains("Проверяем, что вы не бот") {
            throw AuthError.antiBotChallenge
        }
        return html
    }

    private func postForm(url: URL, formQuery: String) async throws -> Data {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        req.httpMethod = "POST"
        req.httpBody = Data(formQuery.utf8)
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(mirror.absoluteString + "/", forHTTPHeaderField: "Referer")
        req.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        if !cookieHeader.isEmpty {
            req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        return try await boundedHTTPSData(session: session, request: req, limit: 2 * 1024 * 1024)
    }

    // MARK: - Decoders & HTML Parsers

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
            // Prefer HLS .m3u8 for adaptive iOS playback, fallback to .mp4
            let chosen = candidates.first(where: { $0.lowercased().contains(".m3u8") && httpsURL($0) != nil })
                ?? candidates.first(where: { httpsURL($0) != nil })
            if let url = chosen.flatMap(httpsURL)?.absoluteString {
                results.append((label, url))
            }
        }
        return results.reversed() // Highest quality first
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
        let single = html.replacingOccurrences(of: "\n", with: " ")
        let itemPattern = #"<div class="b-content__inline_item"[^>]*data-id="(\d+)"[^>]*data-url="([^"]+)"[^>]*>(.*?)</div>\s*</div>"#
        guard let regex = try? NSRegularExpression(pattern: itemPattern) else { return [] }
        let matches = regex.matches(in: single, range: NSRange(single.startIndex..., in: single))
        return matches.prefix(20).compactMap { m -> SearchResult? in
            guard let idRange = Range(m.range(at: 1), in: single),
                  let urlRange = Range(m.range(at: 2), in: single),
                  let bodyRange = Range(m.range(at: 3), in: single) else { return nil }
            let id = String(single[idRange])
            let rawURL = String(single[urlRange])
            let body = String(single[bodyRange])
            guard let pageURL = URL(string: rawURL, relativeTo: mirror)?.absoluteURL,
                  httpsURL(pageURL.absoluteString) != nil else { return nil }

            let title = firstCapture(#"<a[^>]*>([^<]+)</a>"#, in: body)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty else { return nil }

            let poster = firstCapture(#"<img[^>]+src="([^"]+)""#, in: body).flatMap {
                URL(string: $0, relativeTo: mirror)?.absoluteString
            }
            let info = firstCapture(#"<div>(\d{4})[^<]*</div>"#, in: body)
            let year = info.flatMap { Int($0) }
            return SearchResult(id: id, title: title, originalTitle: nil, year: year, url: pageURL, posterURL: poster)
        }
    }

    static func parsePageHTML(_ html: String) -> PageDetails? {
        let single = html.replacingOccurrences(of: "\n", with: " ")
        var filmID = ""
        var isSeries = false
        var defVoice = Translator(id: "0", name: "Оригинал", isCamrip: "0", isAds: "0", isDirector: "0")

        if let m = captures(#"initCDNSeriesEvents\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)"#, in: single) {
            isSeries = true
            filmID = m[1]
            defVoice = Translator(id: m[2], name: "По умолчанию", isCamrip: "0", isAds: "0", isDirector: "0")
        } else if let m = captures(#"initCDNMoviesEvents\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)"#, in: single) {
            filmID = m[1]
            defVoice = Translator(id: m[2], name: "По умолчанию", isCamrip: m[3], isAds: m[4], isDirector: m[5])
        }
        guard !filmID.isEmpty else { return nil }

        var translators = parseTranslators(in: single)
        if translators.isEmpty { translators = [defVoice] }

        let seasons = isSeries ? parseSeasons(in: single) : []
        let episodes = isSeries ? parseEpisodes(in: single) : []
        let favs = firstCapture(#"id="ctrl_favs"\s+value="([^"]*)""#, in: single) ?? ""
        let blocked = single.contains("b-player__restricted__block_message")

        return PageDetails(filmID: filmID, isSeries: isSeries, favs: favs,
                           translators: translators, seasons: seasons, episodes: episodes, isBlocked: blocked)
    }

    private static func parseTranslators(in html: String) -> [Translator] {
        let pattern = #"<li[^>]*class="b-translator__item[^"]*"[^>]*data-translator_id="(\d+)"[^>]*>(.*?)</li>"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { m in
            guard let idR = Range(m.range(at: 1), in: html),
                  let tagR = Range(m.range(at: 0), in: html),
                  let bodyR = Range(m.range(at: 2), in: html) else { return nil }
            let fullTag = String(html[tagR])
            let name = firstCapture(#"title="([^"]+)""#, in: fullTag)
                ?? stripTags(String(html[bodyR])).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            return Translator(
                id: String(html[idR]),
                name: name,
                isCamrip: firstCapture(#"data-camrip="([^"]*)""#, in: fullTag) ?? "0",
                isAds: firstCapture(#"data-ads="([^"]*)""#, in: fullTag) ?? "0",
                isDirector: firstCapture(#"data-director="([^"]*)""#, in: fullTag) ?? "0"
            )
        }
    }

    private static func parseSeasons(in html: String) -> [(id: String, name: String)] {
        let pattern = #"<li[^>]*class="b-simple_season__item[^"]*"[^>]*data-tab_id="(\d+)"[^>]*>(.*?)</li>"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { m in
            guard let idR = Range(m.range(at: 1), in: html),
                  let nameR = Range(m.range(at: 2), in: html) else { return nil }
            return (String(html[idR]), stripTags(String(html[nameR])).trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private static func parseEpisodes(in html: String) -> [EpisodeItem] {
        let pattern = #"<li[^>]*class="b-simple_episode__item[^"]*"[^>]*data-season_id="(\d+)"[^>]*data-episode_id="(\d+)"[^>]*>(.*?)</li>"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { m in
            guard let sR = Range(m.range(at: 1), in: html),
                  let eR = Range(m.range(at: 2), in: html),
                  let nR = Range(m.range(at: 3), in: html) else { return nil }
            return EpisodeItem(
                season: String(html[sR]),
                episode: String(html[eR]),
                title: stripTags(String(html[nR])).trimmingCharacters(in: .whitespacesAndNewlines)
            )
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
