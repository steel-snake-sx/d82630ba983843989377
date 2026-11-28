import Foundation

/// Native Videasy (ENG Full HD) source ported from `lampac-nextgen/lampac` (`Modules/OnlineENG/Videasy`).
/// Uses `HeadlessStreamSniffer` to capture the `.m3u8` stream from `player.videasy.to/{movie|tv}/{tmdbID}`.
struct VideasySource {
    private static let host = "https://player.videasy.to"

    static func resolve(tmdbID: Int, season: Int?, episode: Int?) async -> [MediaLink] {
        guard tmdbID > 0 else { return [] }
        let path: String
        if let season, let episode, season > 0, episode > 0 {
            path = "/tv/\(tmdbID)/\(season)/\(episode)"
        } else {
            path = "/movie/\(tmdbID)"
        }
        guard let embedURL = URL(string: host + path),
              let captured = await HeadlessStreamSniffer.captureM3U8(from: embedURL, timeoutSeconds: 12) else {
            return []
        }
        return [
            MediaLink(
                title: "Videasy · ENG",
                url: captured.url,
                voice: "English (Original)",
                quality: "HLS",
                playbackContainer: .hls
            )
        ]
    }
}
