import Foundation

/// Native Collaps embed parser ported from `online_mod.js` (`collaps`).
/// Queries `api.nextembed.ws/embed/{imdb|kp}/{id}` (with fallback to `api.kinogram.best`)
/// and extracts direct HLS `.m3u8` streams and VTT subtitles.
struct CollapsSource {
    struct EpisodeEntry: Sendable {
        let season: Int
        let episode: Int
        let title: String
        let hlsURL: String
        let audioNames: [String]
        let subtitles: [ExternalSubtitle]
    }

    struct Result: Sendable {
        let title: String?
        let movieHLS: String?
        let movieAudioNames: [String]
        let movieSubtitles: [ExternalSubtitle]
        let episodes: [EpisodeEntry]
    }

    let session: URLSession
    private static let hosts = ["api.nextembed.ws", "api.kinogram.best"]

    func fetch(imdbID: String? = nil, kinopoiskID: String? = nil) async -> Result? {
        var paths: [String] = []
        if let kp = kinopoiskID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !kp.isEmpty, kp.allSatisfy(\.isNumber) {
            paths.append("kp/\(kp)")
        }
        if let imdb = imdbID?.trimmingCharacters(in: .whitespacesAndNewlines),
           imdb.range(of: #"^tt\d+$"#, options: .regularExpression) != nil {
            paths.append("imdb/\(imdb)")
        }
        guard !paths.isEmpty else { return nil }

        for path in paths {
            for host in Self.hosts {
                if Task.isCancelled { return nil }
                guard await !OnlineSessionCache.shared.shouldSkip(host: host),
                      let url = URL(string: "https://\(host)/embed/\(path)") else { continue }
                var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
                req.httpShouldHandleCookies = false
                req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
                req.setValue("https://\(host)/", forHTTPHeaderField: "Referer")

                do {
                    SourceDiscoveryLog.current?.attempt("lookup", path)
                    let data = try await boundedHTTPSData(session: session, request: req, limit: 2 * 1024 * 1024)
                    if let html = String(data: data, encoding: .utf8),
                       let parsed = Self.parseHTML(html) {
                        return parsed
                    }
                    SourceDiscoveryLog.current?.failure(MediaLocationError.invalidCatalog)
                } catch {
                    SourceDiscoveryLog.current?.failure(error)
                    await OnlineSessionCache.shared.recordFailure(host: host, error: error)
                    continue
                }
            }
        }
        return nil
    }

    static func parseHTML(_ html: String) -> Result? {
        let singleLine = html.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        // The page can define makePlayer(opts) and call makePlayer(opts)
        // before passing the actual playlist as an inline object.
        guard let call = singleLine.range(of: #"\bmakePlayer\s*\(\s*(?=\{)"#, options: .regularExpression),
              let objEnd = matchingBrace(in: singleLine[...], from: call.upperBound) else { return nil }
        let jsObject = String(singleLine[call.upperBound...objEnd])

        let title = extractString(key: "title", in: jsObject)

        // Series playlist
        if let seasonsRange = jsObject.range(of: "seasons:") {
            let afterSeasons = jsObject[seasonsRange.upperBound...]
            if let arrStart = afterSeasons.firstIndex(of: "["),
               let arrEnd = matchingBracket(in: afterSeasons, from: arrStart) {
                let jsonStr = String(afterSeasons[arrStart...arrEnd])
                if let data = jsonStr.data(using: .utf8),
                   let seasons = try? JSONDecoder().decode([RawSeason].self, from: data) {
                    var episodes: [EpisodeEntry] = []
                    for s in seasons {
                        for ep in s.episodes ?? [] {
                            guard let rawHLS = ep.hls, let hls = httpsURL(rawHLS)?.absoluteString,
                                  let epNum = ep.number, epNum >= 0 else { continue }
                            let subs = (ep.cc ?? []).compactMap { sub -> ExternalSubtitle? in
                                guard let u = sub.url.flatMap(httpsURL)?.absoluteString,
                                      let name = sub.name, !name.isEmpty else { return nil }
                                return ExternalSubtitle(label: name, url: u)
                            }
                            let names = (ep.audio?.names ?? []).filter { !$0.isEmpty && $0 != "delete" }
                            episodes.append(EpisodeEntry(
                                season: s.season,
                                episode: epNum,
                                title: ep.title ?? "Серия \(epNum)",
                                hlsURL: hls,
                                audioNames: names,
                                subtitles: subs
                            ))
                        }
                    }
                    if !episodes.isEmpty {
                        return Result(title: title, movieHLS: nil, movieAudioNames: [], movieSubtitles: [], episodes: episodes)
                    }
                }
            }
            return nil
        }

        // Movie source
        if let hlsRaw = extractString(key: "hls", in: jsObject),
           let hls = httpsURL(hlsRaw)?.absoluteString {
            let subs = extractCC(in: jsObject)
            let audio = extractAudioNames(in: jsObject)
            return Result(title: title, movieHLS: hls, movieAudioNames: audio, movieSubtitles: subs, episodes: [])
        }
        return nil
    }

    private struct RawSeason: Decodable {
        struct RawAudio: Decodable { let names: [String]? }
        struct RawCC: Decodable { let url: String?; let name: String? }
        struct RawEpisode: Decodable {
            enum CodingKeys: CodingKey { case episode, title, hls, audio, cc }
            let number: Int?
            let title: String?
            let hls: String?
            let audio: RawAudio?
            let cc: [RawCC]?

            init(from decoder: Decoder) throws {
                let data = try decoder.container(keyedBy: CodingKeys.self)
                number = (try? data.decode(Int.self, forKey: .episode))
                    ?? (try? data.decode(String.self, forKey: .episode)).flatMap(Int.init)
                title = try? data.decode(String.self, forKey: .title)
                hls = try? data.decode(String.self, forKey: .hls)
                audio = try? data.decode(RawAudio.self, forKey: .audio)
                cc = try? data.decode([RawCC].self, forKey: .cc)
            }
        }
        let season: Int
        let episodes: [RawEpisode]?
    }

    private static func matchingBrace(in text: Substring, from start: String.Index) -> String.Index? {
        matchingDelimiter(in: text, from: start, open: "{", close: "}")
    }

    private static func matchingBracket(in text: Substring, from start: String.Index) -> String.Index? {
        matchingDelimiter(in: text, from: start, open: "[", close: "]")
    }

    private static func matchingDelimiter(in text: Substring, from start: String.Index, open: Character, close: Character) -> String.Index? {
        var depth = 0
        var inString: Character? = nil
        var escaped = false
        var idx = start
        while idx < text.endIndex {
            let ch = text[idx]
            if escaped {
                escaped = false
            } else if ch == "\\" && inString != nil {
                escaped = true
            } else if let q = inString {
                if ch == q { inString = nil }
            } else if ch == "\"" || ch == "'" {
                inString = ch
            } else if ch == open {
                depth += 1
            } else if ch == close {
                depth -= 1
                if depth == 0 { return idx }
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func extractString(key: String, in text: String) -> String? {
        let pattern = "\\b\(NSRegularExpression.escapedPattern(for: key))\\s*:\\s*\"([^\"]+)\""
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private static func extractCC(in text: String) -> [ExternalSubtitle] {
        guard let ccRange = text.range(of: "cc:") else { return [] }
        let after = text[ccRange.upperBound...]
        guard let start = after.firstIndex(of: "["),
              let end = matchingBracket(in: after, from: start) else { return [] }
        let arraySlice = String(after[start...end])
        struct CC: Decodable { let url: String?; let name: String? }
        if let data = arraySlice.data(using: .utf8),
           let list = try? JSONDecoder().decode([CC].self, from: data) {
            return list.compactMap { item in
                guard let url = item.url.flatMap(httpsURL)?.absoluteString,
                      let name = item.name, !name.isEmpty else { return nil }
                return ExternalSubtitle(label: name, url: url)
            }
        }
        // Fallback for unquoted JS keys like `{ url: "...", name: "..." }`
        let objPattern = #"\{[^}]*\}"#
        guard let regex = try? NSRegularExpression(pattern: objPattern) else { return [] }
        return regex.matches(in: arraySlice, range: NSRange(arraySlice.startIndex..., in: arraySlice)).compactMap { m in
            guard let r = Range(m.range, in: arraySlice) else { return nil }
            let obj = String(arraySlice[r])
            guard let rawURL = extractString(key: "url", in: obj),
                  let url = httpsURL(rawURL)?.absoluteString,
                  let name = extractString(key: "name", in: obj), !name.isEmpty else { return nil }
            return ExternalSubtitle(label: name, url: url)
        }
    }

    private static func extractAudioNames(in text: String) -> [String] {
        guard let audioRange = text.range(of: "audio:") else { return [] }
        let after = text[audioRange.upperBound...]
        guard let start = after.firstIndex(of: "{"),
              let end = matchingBrace(in: after, from: start) else { return [] }
        let block = String(after[start...end])
        guard let namesRange = block.range(of: "names:") else { return [] }
        let afterNames = block[namesRange.upperBound...]
        guard let arrStart = afterNames.firstIndex(of: "["),
              let arrEnd = matchingBracket(in: afterNames, from: arrStart),
              let data = String(afterNames[arrStart...arrEnd]).data(using: .utf8),
              let names = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return names.filter { !$0.isEmpty && $0 != "delete" }
    }
}
