import Foundation

/// SkipDB reports an unshifted duration match (its published tolerance is
/// two seconds). It does not return the original duration for those matches.
struct SkipDBSource {
    struct Target: Equatable {
        let imdb: String
        let season: Int?
        let episode: Int?

        init?(_ video: StremioReference) {
            let pieces = video.itemID.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            guard let imdb = pieces.first, CatalogIdentity.imdbID(imdb) else { return nil }
            if video.type == "movie", pieces.count == 1 {
                season = nil
                episode = nil
            } else if video.type == "series", pieces.count == 3, let season = Int(pieces[1]), season > 0,
                      let episode = Int(pieces[2]), episode > 0 {
                self.season = season
                self.episode = episode
            } else {
                return nil
            }
            self.imdb = imdb
        }
    }

    private struct Response: Decodable {
        struct Segment: Decodable {
            let start_ms: Int64
            let end_ms: Int64
            let adjusted: Bool
            let offset_ms: Int64
            let match: String
            let confidence: Double
        }

        let imdb_id: String
        let season: Int?
        let episode: Int?
        let segments: [String: CatalogClassification.Field<Segment>]
    }

    let session: URLSession

    func segments(for target: Target, milliseconds: Int64) async throws -> [ReferenceSkipSegment] {
        var address = URLComponents()
        address.scheme = "https"
        address.host = "api.skipdb.tv"
        address.path = "/api/segments"
        var query = [
            URLQueryItem(name: "imdb_id", value: target.imdb),
            URLQueryItem(name: "duration", value: String(Double(milliseconds) / 1000)),
            URLQueryItem(name: "adjust", value: "none")
        ]
        if let season = target.season, let episode = target.episode {
            query.append(.init(name: "season", value: String(season)))
            query.append(.init(name: "episode", value: String(episode)))
        }
        address.queryItems = query
        guard let url = address.url else { return [] }
        let request = NetworkManager.mediaRequest(for: url, sourceHint: "SkipDB", timeout: 8)
        let data = try await boundedHTTPSData(session: session, request: request, limit: 64 * 1024)
        return try Self.decode(data, target: target, milliseconds: milliseconds)
    }

    static func decode(_ data: Data, target: Target, milliseconds: Int64) throws -> [ReferenceSkipSegment] {
        let response = try JSONDecoder().decode(Response.self, from: data)
        guard response.imdb_id == target.imdb, response.season == target.season,
              response.episode == target.episode else { return [] }
        let kinds: [(String, MediaSkipInterval.Kind)] = [("intro", .opening), ("recap", .recap), ("outro", .credits)]
        return kinds.compactMap { key, kind in
            // The API can report "exact" with a nonzero offset under
            // adjust=none. Never treat that as evidence of the same runtime.
            guard let row = response.segments[key]?.value, row.match == "exact", !row.adjusted,
                  row.offset_ms == 0, row.confidence >= 0.8, row.confidence <= 1,
                  let interval = MediaSkipInterval(kind: kind, start: Double(row.start_ms) / 1000,
                                                   end: Double(row.end_ms) / 1000) else { return nil }
            return .init(interval: interval, matchedRequest: milliseconds)
        }
    }
}
