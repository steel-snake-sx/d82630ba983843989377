import Foundation

/// Resolves Kodik embed pages (`kodik.info`, `kodikplayer.com`, `aniqit.com`)
/// into direct HLS/MP4 streams using the `/ftor` endpoint and ROT18+Base64
/// decoder ported from Compass `bridges/server.js`.
enum KodikStreamResolver {
    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
    static let playerHosts = ["kodikplayer.com", "aniqit.com", "kodik.info", "kodik.cc"]
    static let regionWarning = "Kodik: этот эпизод недоступен для текущего IP. Если напрямую он работает, настройте DIRECT для Kodik в VPN-клиенте."
    private enum PlayerError: Error { case regionRestricted }

    static func isPlayerHost(_ host: String) -> Bool {
        let name = host.lowercased()
        return (playerHosts + ["kodik.biz", "kodik.online"]).contains { name == $0 || name.hasSuffix("." + $0) }
    }

    static func isRegionDenial(_ body: String) -> Bool {
        let text = MetadataTextCleaner.cleanQualityLabel(body)
        return ["запрещено к просмотру в данной стране", "недоступно в вашей стране", "not available in your country"]
            .contains { text.localizedCaseInsensitiveContains($0) }
    }

    static func decodeSrc(_ encoded: String) -> String? {
        var rotated = String()
        rotated.reserveCapacity(encoded.count)
        for scalar in encoded.unicodeScalars {
            let v = scalar.value
            if (65...90).contains(v) {
                rotated.append(Character(UnicodeScalar(((v - 65 + 18) % 26) + 65)!))
            } else if (97...122).contains(v) {
                rotated.append(Character(UnicodeScalar(((v - 97 + 18) % 26) + 97)!))
            } else {
                rotated.append(Character(scalar))
            }
        }
        let remainder = rotated.count % 4
        if remainder != 0 {
            rotated += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: rotated),
              var decoded = String(data: data, encoding: .utf8) else { return nil }
        if decoded.hasPrefix("//") { decoded = "https:" + decoded }
        return httpsURL(decoded)?.absoluteString
    }

    static func resolve(embedURL: URL, voice: String? = nil, session: URLSession,
                        onRegionDenial: @Sendable () -> Void = {}) async -> [MediaLink] {
        guard let embedHost = embedURL.host, isPlayerHost(embedHost) else { return [] }
        let hostCandidates = [embedHost] + playerHosts.filter { $0 != embedHost }
        var html: String?
        var activeEmbedURL = embedURL

        for candidateHost in hostCandidates {
            guard !Task.isCancelled else { return [] }
            guard await !OnlineSessionCache.shared.shouldSkip(host: candidateHost) else { continue }
            var comps = URLComponents(url: embedURL, resolvingAgainstBaseURL: false)
            comps?.scheme = "https"
            comps?.host = candidateHost
            guard let targetURL = comps?.url else { continue }
            var pageReq = URLRequest(url: targetURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5.5)
            pageReq.httpShouldHandleCookies = false
            pageReq.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            pageReq.setValue("https://anixart.tv/", forHTTPHeaderField: "Referer")

            do {
                let data = try await boundedHTTPSData(session: session, request: pageReq, limit: 1024 * 1024) { status, prefix in
                    if isRegionDenial(String(decoding: prefix, as: UTF8.self)) { return PlayerError.regionRestricted }
                    return MediaLocationError.http(status)
                }
                let body = String(decoding: data, as: UTF8.self)
                if isRegionDenial(body) { throw PlayerError.regionRestricted }
                if body.contains("vInfo") {
                    html = body
                    activeEmbedURL = targetURL
                    break
                }
            } catch PlayerError.regionRestricted {
                DebugDiagnosticsStore.log("Kodik", "stage=embed domain=\(candidateHost) regional restriction")
                onRegionDenial()
                return []
            } catch MediaLocationError.http(let status) where status == 401 || status == 403 || status == 451 {
                DebugDiagnosticsStore.log("Kodik", "stage=embed domain=\(candidateHost) HTTP \(status)")
                return []
            } catch {
                await OnlineSessionCache.shared.recordFailure(host: candidateHost, error: error)
                DebugDiagnosticsStore.log("Kodik", "stage=embed domain=\(candidateHost) error=\(NetworkFailureKind.classify(error).shortLabel)")
            }
        }

        guard let html,
              let vHash = firstMatch(#"vInfo\.hash\s*=\s*['"]([^'"]+)['"]"#, in: html),
              let vId = firstMatch(#"vInfo\.id\s*=\s*['"]([^'"]+)['"]"#, in: html),
              let vType = firstMatch(#"vInfo\.type\s*=\s*['"]([^'"]+)['"]"#, in: html) else {
            return []
        }

        let host = activeEmbedURL.host ?? "kodikplayer.com"
        let endpoints = host == "kodikplayer.com" ? ["https://\(host)/ftor"]
            : ["https://\(host)/ftor", "https://kodikplayer.com/ftor"]
        var bodyParts = URLComponents()
        bodyParts.queryItems = [
            .init(name: "type", value: vType),
            .init(name: "hash", value: vHash),
            .init(name: "id", value: vId)
        ]
        let bodyData = Data((bodyParts.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)

        for endpoint in endpoints {
            guard let ftorURL = URL(string: endpoint),
                  let ftorHost = ftorURL.host,
                  await !OnlineSessionCache.shared.shouldSkip(host: ftorHost) else { continue }
            var req = URLRequest(url: ftorURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
            req.httpShouldHandleCookies = false
            req.httpMethod = "POST"
            req.httpBody = bodyData
            req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            req.setValue(activeEmbedURL.absoluteString, forHTTPHeaderField: "Referer")
            req.setValue("https://\(host)", forHTTPHeaderField: "Origin")
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

            guard let data = try? await boundedHTTPSData(session: session, request: req, limit: 512 * 1024),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let linksMap = json["links"] as? [String: [[String: Any]]] else { continue }

            var resolved: [MediaLink] = []
            let sortedQualities = linksMap.keys.sorted { (Int($0) ?? 0) > (Int($1) ?? 0) }
            for q in sortedQualities {
                guard let first = linksMap[q]?.first,
                      let rawSrc = first["src"] as? String,
                      let url = decodeSrc(rawSrc) else { continue }
                let qLabel = q.allSatisfy(\.isNumber) ? "\(q)p" : q
                let voicePart = voice.map { " · \($0)" } ?? ""
                resolved.append(MediaLink(title: "Kodik\(voicePart) · \(qLabel)",
                                          url: url,
                                          voice: voice,
                                          quality: qLabel))
            }
            if !resolved.isEmpty { return resolved }
        }
        DebugDiagnosticsStore.log("Kodik", "stage=ftor domain=\(host) no media links")
        return []
    }

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}

/// Anixart + Kodik anime stream resolver ported from Compass `bridges/server.js`.
/// Queries the Anixart API mirrors and resolves Kodik player embeds natively.
struct AnixartSource {
    static let apiHosts = ["api-s.anixsekai.com", "api.anixsekai.com", "api.anixart.tv"]
    struct Release: Decodable, Sendable {
        let id: Int
        let title_ru: String?
        let title_original: String?
        let year: String?
        let episodes_total: Int?
    }

    struct Dubber: Decodable, Sendable {
        let id: Int
        let name: String
    }

    struct SourceEntry: Decodable, Sendable {
        let id: Int
        let name: String
    }

    struct EpisodeEntry: Decodable, Sendable {
        let position: Int?
        let url: String?
    }

    let session: URLSession

    private static let priorityDubbers = [
        "Studio Band", "Студийная банда", "AniLibria", "АниЛибрия", "AniDUB", "АниДАБ",
        "SHIZA Project", "Dream Cast", "TVShows", "Kansai", "Кансай", "AniFilm",
        "AniMedia", "АниМедиа", "AniStar", "АниСтар", "Amazing Dubbing", "2x2"
    ]

    func search(queries: [String], season: Int? = nil, kind: MediaKind? = nil) async -> Release? {
        for raw in queries.prefix(3) {
            guard !Task.isCancelled else { return nil }
            do {
                let releases = try await searchReleases(raw)
                if let picked = Self.pickBestRelease(from: releases, queries: queries, season: season, kind: kind) {
                    DebugDiagnosticsStore.log("Anixart", "matched '\(picked.title_ru ?? picked.title_original ?? "\(picked.id)")' (id=\(picked.id), season=\(season ?? 1))")
                    return picked
                }
            } catch {
                break
            }
        }
        return nil
    }

    func searchReleases(_ query: String) async throws -> [Release] {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return [] }
        struct Response: Decodable { let content: [Release] }
        let body = try JSONSerialization.data(withJSONObject: ["query": clean, "searchBy": 0])
        SourceDiscoveryLog.current?.attempt("title", clean)
        let value = try await api(Response.self, path: "search/releases/0", body: body)
        SourceDiscoveryLog.current?.results(value.content.count)
        return value.content
    }

    private func api<Value: Decodable>(_ type: Value.Type, path: String, body: Data? = nil) async throws -> Value {
        let preferred = await NetworkManager.shared.preferredHost(for: "Anixart")
        let primary = preferred.flatMap { Self.apiHosts.contains($0) ? $0 : nil } ?? Self.apiHosts[0]
        let hosts = [primary] + Self.apiHosts.filter { $0 != primary }
        var lastError: Error = URLError(.cannotConnectToHost)
        for host in hosts {
            try Task.checkCancellation()
            guard await !OnlineSessionCache.shared.shouldSkip(host: host),
                  let url = URL(string: "https://\(host)/\(path)") else { continue }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
            request.httpShouldHandleCookies = false
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            if let body {
                request.httpMethod = "POST"
                request.httpBody = body
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            do {
                let data = try await boundedHTTPSData(session: session, request: request, limit: 1024 * 1024)
                let value = try JSONDecoder().decode(type, from: data)
                await OnlineSessionCache.shared.recordSuccess(host: host)
                await NetworkManager.shared.rememberWorkingHost(host, for: "Anixart")
                return value
            } catch MediaLocationError.http(let status) where status == 401 || status == 403 || status == 451 {
                throw MediaLocationError.http(status)
            } catch {
                lastError = error
                await OnlineSessionCache.shared.recordFailure(host: host, error: error)
                DebugDiagnosticsStore.log("Anixart", "domain=\(host) error=\(NetworkFailureKind.classify(error).shortLabel)")
            }
        }
        throw lastError
    }

    static func pickBestRelease(from releases: [Release], queries: [String], season: Int?, kind: MediaKind?) -> Release? {
        let targetSeason = season ?? 1
        var best: (score: Double, release: Release)?
        for r in releases {
            let names = [r.title_ru, r.title_original].compactMap { $0 }
            let titleScore = names.map { TitleMatching.similarityScore(candidate: $0, queries: queries) }.max() ?? 0
            guard titleScore >= 0.65 else { continue }

            var score = titleScore * 10
            let titleRu = r.title_ru ?? ""
            let isRecapOrExtra = titleRu.localizedCaseInsensitiveContains("Рекап")
                || titleRu.localizedCaseInsensitiveContains("Спешл")
            if isRecapOrExtra { score -= 5 }
            if kind != .movie && titleRu.localizedCaseInsensitiveContains("Фильм") { score -= 4 }
            if (r.episodes_total ?? 0) > 3 && kind != .movie { score += 2.5 }

            let detectedSeason = names.compactMap(TitleMatching.extractedSeason).first
            if kind != .movie, kind != .special {
                // Each Anixart release has a local episode list; selecting the
                // wrong release cannot be corrected by the episode number.
                guard (detectedSeason ?? 1) == targetSeason else { continue }
            }

            if best == nil || score > best!.score {
                best = (score, r)
            }
        }
        return best?.release
    }

    func resolveStreams(releaseID: Int, episode: Int,
                        onLinks: @escaping @Sendable ([MediaLink]) -> Void = { _ in },
                        onRegionDenial: @escaping @Sendable () -> Void = {}) async -> [MediaLink] {
        struct TypesResp: Decodable { let types: [Dubber]? }
        let types: [Dubber]
        do {
            types = try await api(TypesResp.self, path: "episode/\(releaseID)").types ?? []
        } catch {
            SourceDiscoveryLog.current?.failure(error)
            return []
        }

        let dubbers = types
            .sorted { a, b in
                let aSub = a.name.localizedCaseInsensitiveContains("Субтитры")
                let bSub = b.name.localizedCaseInsensitiveContains("Субтитры")
                if aSub != bSub { return !aSub }
                let ia = Self.priorityDubbers.firstIndex { a.name.localizedCaseInsensitiveContains($0) }
                let ib = Self.priorityDubbers.firstIndex { b.name.localizedCaseInsensitiveContains($0) }
                switch (ia, ib) {
                case let (x?, y?): return x < y
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return false
                }
            }
            .prefix(6)

        return await withTaskGroup(of: [MediaLink].self) { group in
            var queue = dubbers.makeIterator()
            func enqueue() {
                guard !Task.isCancelled, let dubber = queue.next() else { return }
                group.addTask {
                    await resolveDubber(releaseID: releaseID, dubber: dubber, episode: episode, onRegionDenial: onRegionDenial)
                }
            }
            for _ in 0..<2 { enqueue() }
            var all: [MediaLink] = []
            for await batch in group {
                all.append(contentsOf: batch)
                if !batch.isEmpty, !Task.isCancelled { onLinks(batch) }
                enqueue()
            }
            return all
        }
    }

    private func resolveDubber(releaseID: Int, dubber: Dubber, episode: Int,
                               onRegionDenial: @Sendable () -> Void) async -> [MediaLink] {
        struct SourcesResp: Decodable { let sources: [SourceEntry]? }
        struct EpisodesResp: Decodable { let episodes: [EpisodeEntry]? }

        let path = "episode/\(releaseID)/\(dubber.id)"
        let episodes: [EpisodeEntry]
        do {
            guard let sources = try await api(SourcesResp.self, path: path).sources,
                  let kodikSrc = sources.first(where: { $0.name.localizedCaseInsensitiveContains("kodik") }) else { return [] }
            episodes = try await api(EpisodesResp.self, path: "\(path)/\(kodikSrc.id)").episodes ?? []
        } catch {
            SourceDiscoveryLog.current?.failure(error)
            return []
        }

        let epObj = Self.episode(in: episodes, number: episode)
        if epObj == nil { SourceDiscoveryLog.current?.reject(.episode, candidate: String(releaseID)) }
        guard let rawURL = epObj?.url,
              let embedURL = httpsURL(rawURL.hasPrefix("//") ? "https:" + rawURL : rawURL),
              let host = embedURL.host, KodikStreamResolver.isPlayerHost(host) else { return [] }

        return await KodikStreamResolver.resolve(embedURL: embedURL, voice: dubber.name, session: session, onRegionDenial: onRegionDenial)
    }

    static func episode(in episodes: [EpisodeEntry], number: Int) -> EpisodeEntry? {
        let zeroBased = episodes.enumerated().allSatisfy { $0.element.position == $0.offset }
        let position = zeroBased && number > 0 ? number - 1 : number
        let matches = episodes.filter { $0.position == position }
        return matches.count == 1 ? matches.first : nil
    }
}
