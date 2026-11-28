import Foundation

/// Uses the public Anime365 routes verified by Hayase Russian Subs. Native
/// URLSession can read the original ASS without the extension's CORS worker.
struct Anime365SubtitleSource {
    let session: URLSession

    struct Series: Decodable {
        let id: Int
        let myAnimeListId: Int?
        let anilistId: Int?
        let isActive: Int
        let year: Int?
        let type: String
        let numberOfEpisodes: Int?
        let allTitles: [String]?
        let titles: [String: String]?
    }

    private struct Episode: Decodable {
        let id: Int
        let seriesId: Int
        let isActive: Int
        let episodeInt: Int
        let episodeType: String
    }

    private struct Translation: Decodable {
        let id: Int
        let episodeId: Int
        let seriesId: Int
        let isActive: Int
        let type: String
        let authorsSummary: String?
        let authorsList: [String]?
        let priority: Int?
        let duration: Double?
    }

    private struct Response<Value: Decodable>: Decodable {
        let data: [CatalogClassification.Field<Value>]
    }

    func search(release: PlaybackDiscoveryTarget, anilistID: Int?, videoDuration: Double) async throws -> [SubtitleSearchResult] {
        let isMovie = release.item.kind == .movie
        guard release.releaseScoped, let number = isMovie ? 1 : release.releaseEpisode else { return [] }
        var candidates: [Int: Series] = [:]
        var failure: Error?
        var completedQuery = false
        // Anime365's direct AniList/MAL filters may silently return unrelated
        // titles. Search aliases and compare catalog IDs in the returned rows.
        for title in release.queries(limit: 3) {
            try Task.checkCancellation()
            do {
                let results: [Series] = try await get("series", [("query", title), ("limit", "8")])
                completedQuery = true
                for candidate in results { candidates[candidate.id] = candidate }
                if Self.series(in: Array(candidates.values), release: release, anilistID: anilistID)?.match == .identifier { break }
            } catch {
                try Task.checkCancellation()
                if case MediaLocationError.http(429) = error { throw error }
                failure = error
            }
        }
        if !completedQuery, let failure { throw failure }
        guard let selected = Self.series(in: Array(candidates.values), release: release, anilistID: anilistID) else { return [] }
        let id = selected.series.id
        let episodes: [Episode] = try await get("episodes", [
            ("seriesId", String(id)), ("episodeInt", String(number)), ("isActive", "1"), ("limit", "20")
        ])
        let episodeIDs = Set(episodes.filter {
            $0.id > 0 && $0.seriesId == id && $0.isActive == 1 && $0.episodeInt == number &&
                $0.episodeType == selected.series.type
        }.map(\.id))
        guard episodeIDs.count == 1, let episodeID = episodeIDs.first else { return [] }
        let translations: [Translation] = try await get("translations", [
            ("episodeId", String(episodeID)), ("type", "subRu"), ("isActive", "1"), ("limit", "20")
        ])
        return translations.compactMap { entry in
            guard entry.id > 0, entry.isActive == 1, entry.type == "subRu",
                  entry.episodeId == episodeID, entry.seriesId == id else { return nil }
            let name = SubtitleSearchResult.safeLabel(entry.authorsSummary ?? entry.authorsList?.joined(separator: ", "))
            let difference = entry.duration.flatMap { duration in
                duration.isFinite && duration > 0 && videoDuration.isFinite && videoDuration > 0 ? duration - videoDuration : nil
            }
            return .init(id: "anime365:\(entry.id)", url: "https://smotret-anime.org/translations/ass/\(entry.id)?download=1",
                         language: .russian, provider: "Anime365", release: name, match: selected.match,
                         durationDifference: difference, priority: entry.priority ?? 0)
        }
    }

    static func series(in candidates: [Series], release: PlaybackDiscoveryTarget,
                       anilistID: Int?) -> (series: Series, match: SubtitleSearchResult.Match)? {
        let compatible = candidates.filter { row in
            guard row.id > 0, row.isActive == 1, kind(row.type) == release.item.kind else { return false }
            if let mal = release.malID, let candidate = row.myAnimeListId, candidate > 0, candidate != mal { return false }
            if let ani = anilistID, let candidate = row.anilistId, candidate > 0, candidate != ani { return false }
            return true
        }
        let byID = compatible.filter {
            (release.malID != nil && $0.myAnimeListId == release.malID) || (anilistID != nil && $0.anilistId == anilistID)
        }
        if let row = byID.first, byID.count == 1 { return (row, .identifier) }
        guard byID.isEmpty else { return nil }
        // Reuse discovery's exact normalized titles, keeping Part/Cour and
        // sequel numbers intact. Require a consistent year and release size.
        let byName = compatible.filter { row in
            let names = (row.allTitles ?? []) + (row.titles?.values.map { $0 } ?? [])
            return row.year != nil && row.year == release.item.year &&
                (release.item.kind == .movie || (row.numberOfEpisodes != nil && row.numberOfEpisodes == release.item.episodeCount)) &&
                release.rejection(names: names, year: row.year, kind: kind(row.type)) == nil
        }
        guard let row = byName.first, byName.count == 1 else { return nil }
        return (row, .metadata)
    }

    private static func kind(_ value: String) -> MediaKind? {
        switch value {
        case "tv", "ona": .series
        case "ova", "special": .special
        case "movie": .movie
        default: nil
        }
    }

    private func get<Value: Decodable>(_ path: String, _ query: [(String, String)]) async throws -> [Value] {
        var url = URLComponents()
        url.scheme = "https"
        url.host = "smotret-anime.org"
        url.path = "/api/\(path)"
        url.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let address = url.url else { throw MediaLocationError.invalidURL }
        let request = NetworkManager.mediaRequest(for: address, sourceHint: "Anime365", timeout: 7)
        let data = try await boundedHTTPSData(session: session, request: request, limit: 1024 * 1024)
        return try JSONDecoder().decode(Response<Value>.self, from: data).data.compactMap(\.value)
    }
}
