import Foundation

struct AniSkipSource {
    let session: URLSession

    private struct Response: Decodable {
        struct Segment: Decodable {
            struct TimeRange: Decodable {
                let startTime: Double
                let endTime: Double
            }

            let interval: TimeRange
            let skipType: String
            let episodeLength: Double
        }

        let found: Bool
        let results: [Segment]?
    }

    func segments(for release: PlaybackDiscoveryTarget, duration: Double) async throws -> [ReferenceSkipSegment] {
        guard let malID = release.malID, let episode = release.verifiedReleaseEpisode,
              duration.isFinite, duration > 0 else { return [] }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.aniskip.com"
        components.path = "/v2/skip-times/\(malID)/\(episode)"
        // Mixed OP/ED can contain plot while the music plays.
        components.queryItems = ["op", "ed", "recap"].map { URLQueryItem(name: "types", value: $0) }
            + [URLQueryItem(name: "episodeLength", value: String(duration))]
        guard let url = components.url else { return [] }
        let request = NetworkManager.mediaRequest(for: url, sourceHint: "AniSkip", timeout: 8)
        do {
            let data = try await boundedHTTPSData(session: session, request: request, limit: 64 * 1024)
            return try Self.decode(data)
        } catch MediaLocationError.http(404) {
            return []
        }
    }

    static func decode(_ data: Data) throws -> [ReferenceSkipSegment] {
        let response = try JSONDecoder().decode(Response.self, from: data)
        guard response.found else { return [] }
        return (response.results ?? []).compactMap { segment in
            let kind: MediaSkipInterval.Kind
            switch segment.skipType {
            case "op": kind = .opening
            case "ed": kind = .ending
            case "recap": kind = .recap
            default: return nil
            }
            guard let interval = MediaSkipInterval(kind: kind, start: segment.interval.startTime,
                                                   end: segment.interval.endTime),
                  interval.fits(within: segment.episodeLength) else { return nil }
            return .init(interval: interval, duration: segment.episodeLength)
        }
    }
}
