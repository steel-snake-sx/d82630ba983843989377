import Foundation

/// Built-in Russian/international torrent tracker aggregator (JacRed)
/// that works out of the box without Cloudflare TLS blocks.
struct JacRedSource {
    struct Entry: Decodable, Sendable {
        let tracker: String?
        let title: String?
        let size: Int64?
        let sizeName: String?
        let sid: Int?
        let pir: Int?
        let magnet: String?
    }

    let session: URLSession

    private static let mirrors = [
        "https://jr.maxvol.pro/api/v1.0/torrents",
        "https://jac.red/api/v1.0/torrents"
    ]

    func search(target: PlaybackDiscoveryTarget) async -> [MediaLink] {
        let trace = SourceDiscoveryLog.current
        for q in target.queries(limit: 3) {
            guard !Task.isCancelled else { return [] }
            let trimmed = q.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            for base in Self.mirrors {
                guard var parts = URLComponents(string: base) else { continue }
                parts.queryItems = [.init(name: "search", value: String(trimmed.prefix(100)))]
                guard let url = parts.url,
                      let host = url.host,
                      await !OnlineSessionCache.shared.shouldSkip(host: host) else { continue }
                var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
                req.httpShouldHandleCookies = false
                req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")

                do {
                    trace?.attempt("title", trimmed)
                    let data = try await boundedHTTPSData(session: session, request: req, limit: 3 * 1024 * 1024)
                    // Avoid HTML redirect stubs from deprecated mirrors.
                    let entries = try JSONDecoder().decode([Entry].self, from: data)
                    trace?.results(entries.count)
                    let safe = entries.filter { row in
                        if let reason = Self.rejection(row, target: target) {
                            trace?.reject(reason, candidate: row.title)
                            return false
                        }
                        return true
                    }
                    let links = Self.links(from: safe)
                    if !links.isEmpty {
                        await MainActor.run { NetworkManager.shared.rememberWorkingHost(host, for: "JacRed") }
                        DebugDiagnosticsStore.log("JacRed", "domain=\(host) query='\(trimmed)' -> \(links.count) раздач")
                        return links
                    }
                } catch {
                    trace?.failure(error)
                    await OnlineSessionCache.shared.recordFailure(host: host, error: error)
                    DebugDiagnosticsStore.log("JacRed", "domain=\(host) error=\(NetworkFailureKind.classify(error).shortLabel)")
                }
            }
        }
        return []
    }

    static func rejection(_ entry: Entry, target: PlaybackDiscoveryTarget) -> PlaybackDiscoveryTarget.Rejection? {
        guard let title = entry.title, !title.isEmpty, let magnet = entry.magnet,
              magnet.lowercased().hasPrefix("magnet:?") else { return .unavailable }
        let segments = title.replacingOccurrences(of: #"\s+[|/]\s+"#, with: "\n", options: .regularExpression)
            .split(separator: "\n").map(String.init)
        let annotations = segments.map { segment in
            segment.range(of: #"(?i)\s*(?:\[|\(|\bS\d{1,3}(?:E\d{1,4})?\b|\b\d{1,3}x\d{1,4}\b|\b(?:сезон|season)\s+\d|\b\d+(?:st|nd|rd|th)?\s+(?:сезон|season))"#,
                          options: .regularExpression)
        }
        let names = zip(segments, annotations).flatMap { segment, boundary -> [String] in
            guard let boundary else { return [segment] }
            return [segment, String(segment[..<boundary.lowerBound])]
        }
        let year = segments.compactMap { segment -> Int? in
            if let year = Int(segment.trimmingCharacters(in: .whitespaces)), (1900...2099).contains(year) { return year }
            return firstNumber(in: segment, pattern: #"[\[(]\s*((?:19|20)\d{2})(?=[,\])])"#)
        }.first
        if let reason = target.rejection(names: names, year: year, kind: nil) { return reason }
        if let selected = target.releaseScoped ? target.local : target.global {
            let found = numbering(in: title)
            guard let season = found.seasons.first, found.seasons.count == 1,
                  season == selected.season || (target.releaseScoped && season == PlaybackDiscoveryTarget.explicitSeason(target.titles)) else {
                return .season
            }
            if found.hasEpisodeMarker,
               found.episodes.isEmpty || !found.episodes.allSatisfy({ $0.contains(selected.number) }) { return .episode }
        } else if target.item.kind != .movie { return .season }
        return nil
    }

    private static func numbering(in title: String) -> (seasons: Set<Int>, episodes: [ClosedRange<Int>], hasEpisodeMarker: Bool) {
        let markers = [
            #"(?i)\bS(\d{1,3})(?:E\d{1,4})?\b"#,
            #"(?i)\b(\d{1,3})x\d{1,4}\b"#,
            #"(?i)\b(?:сезон|season|тв|tv)[-\s]*(\d{1,3})\b"#,
            #"(?i)\b(\d{1,3})(?:st|nd|rd|th)?\s+(?:сезон|season)\b"#
        ]
        let seasons = Set(markers.flatMap { captures(in: title, pattern: $0).compactMap { $0.first ?? nil } })
        let explicitEpisodes = [
            #"(?i)\bS\d{1,3}E(\d{1,4})(?:\s*[-–]\s*E?(\d{1,4}))?"#,
            #"(?i)\b\d{1,3}x(\d{1,4})(?:\s*[-–]\s*(\d{1,4}))?"#
        ].flatMap { captures(in: title, pattern: $0) }
        let ranges = explicitEpisodes.isEmpty
            ? captures(in: title, pattern: #"\[\s*(\d{1,3})\s*[-–]\s*(\d{1,3})\s*\]"#)
            : explicitEpisodes
        let episodes = ranges.compactMap { values -> ClosedRange<Int>? in
            guard let start = values[0] else { return nil }
            let end = values[1] ?? start
            return end >= start ? start...end : nil
        }
        return (seasons, episodes, !ranges.isEmpty)
    }

    private static func firstNumber(in text: String, pattern: String) -> Int? {
        captures(in: text, pattern: pattern).first?.first ?? nil
    }

    private static func captures(in text: String, pattern: String) -> [[Int?]] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            (1..<match.numberOfRanges).map { index in
                Range(match.range(at: index), in: text).flatMap { Int(text[$0]) }
            }
        }
    }

    static func convert(_ entries: [Entry], queries: [String], year: Int?, isSeries: Bool) -> [MediaLink] {
        let filtered = entries
            .filter { entry in
                guard let magnet = entry.magnet, magnet.lowercased().hasPrefix("magnet:?"),
                      let title = entry.title, !title.isEmpty else { return false }
                let score = TitleMatching.similarityScore(candidate: title, queries: queries)
                if score < 0.50 { return false }
                if !isSeries, let year, let y = extractYear(from: title), abs(y - year) > 2 {
                    return false
                }
                return true
            }
        return links(from: filtered)
    }

    private static func links(from entries: [Entry]) -> [MediaLink] {
        let ranked = entries
            .sorted { ($0.sid ?? 0, $0.size ?? 0) > ($1.sid ?? 0, $1.size ?? 0) }
            .prefix(12)

        return ranked.map { entry in
            let title = entry.title ?? "Раздача"
            let tracker = entry.tracker ?? "JacRed"
            let size = entry.sizeName ?? ""
            let seeds = entry.sid.map { "S:\($0)" } ?? ""
            let quality = StreamQuality.declared(in: title) ?? "Торрент"
            let label = [tracker, size, seeds].filter { !$0.isEmpty }.joined(separator: " · ")
            return MediaLink(
                title: title,
                url: entry.magnet ?? "",
                voice: label.isEmpty ? title : label,
                quality: quality
            )
        }
    }

    private static func extractYear(from text: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: #"\b(19\d{2}|20\d{2})\b"#),
              let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return Int(text[r])
    }
}
