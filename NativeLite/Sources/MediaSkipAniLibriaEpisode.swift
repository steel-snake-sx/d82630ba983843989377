import Foundation

/// Decode from the same AniLibria API v1 episode object as the HLS links.
/// See https://anilibria.top/api/docs/v1 (`models.anime.releases.v1.release.episode`).
struct MediaSkipAniLibriaEpisode: Decodable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case id, duration, opening, ending, hls_480, hls_720, hls_1080
    }

    private struct Skip: Decodable {
        let start: Double
        let stop: Double

        func interval(kind: MediaSkipInterval.Kind, duration: Double) -> MediaSkipInterval? {
            guard let value = MediaSkipInterval(kind: kind, start: start, end: stop),
                  value.fits(within: duration) else { return nil }
            return value
        }
    }

    private let episodeID: String?
    private let duration: Double?
    private let streamURLs: [String]
    private let intervals: [MediaSkipInterval]

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        episodeID = try? fields.decode(String.self, forKey: .id)
        duration = try? fields.decode(Double.self, forKey: .duration)
        streamURLs = [CodingKeys.hls_480, .hls_720, .hls_1080].compactMap { key in
            guard let raw = try? fields.decode(String.self, forKey: key), let url = httpsURL(raw),
                  url.pathExtension.caseInsensitiveCompare("m3u8") == .orderedSame else { return nil }
            return url.absoluteString
        }

        guard let duration, duration.isFinite, duration > 0 else {
            intervals = []
            return
        }
        // Both fields use offsets from the start of playback in the provider's iOS player.
        let opening = try? fields.decode(Skip.self, forKey: .opening)
        let ending = try? fields.decode(Skip.self, forKey: .ending)
        intervals = [opening?.interval(kind: .opening, duration: duration),
                     ending?.interval(kind: .ending, duration: duration)].compactMap { $0 }
    }

    func metadata(for streamURL: String) -> MediaSkipMetadata? {
        guard let episodeID, let duration, streamURLs.contains(streamURL) else { return nil }
        return MediaSkipMetadata(provider: .aniLibria, episodeID: episodeID, streamURL: streamURL,
                                 referenceDuration: duration, intervals: intervals)
    }
}
