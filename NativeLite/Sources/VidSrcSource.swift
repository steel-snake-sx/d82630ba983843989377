import Foundation

/// Native VidSrc (ENG) source ported from `lampac-nextgen/lampac` (`Modules/OnlineENG/VidSrc`).
/// Uses `HeadlessStreamSniffer` (offscreen `WKWebView` JS hook) to intercept the `.m3u8` stream
/// from `vidsrc.pm/v2/embed/{movie|tv}/{tmdbID}`.
struct VidSrcSource {
    private static let hosts = ["https://vidsrc.pm", "https://vidsrc.xyz", "https://vidsrc.in"]

    static func resolve(tmdbID: Int, season: Int?, episode: Int?) async -> [MediaLink] {
        guard tmdbID > 0 else { return [] }
        for host in hosts {
            if Task.isCancelled { return [] }
            let path: String
            if let season, let episode, season > 0, episode > 0 {
                path = "/v2/embed/tv/\(tmdbID)/\(season)/\(episode)?autoPlay=true&poster=false"
            } else {
                path = "/v2/embed/movie/\(tmdbID)?autoPlay=true&poster=false"
            }
            guard let embedURL = URL(string: host + path) else { continue }
            if let captured = await HeadlessStreamSniffer.captureM3U8(from: embedURL, timeoutSeconds: 12) {
                return [
                    MediaLink(
                        title: "VidSrc · ENG",
                        url: captured.url,
                        voice: "English (Original)",
                        quality: "HLS"
                    )
                ]
            }
        }
        return []
    }
}
