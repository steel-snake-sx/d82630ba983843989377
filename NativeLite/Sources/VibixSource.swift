import Foundation

/// Native Vibix Full HD balancer ported from `lampac-nextgen/lampac` (`Modules/OnlineRUS/Vibix`).
/// Renders the `graphicslab.io` Rendex SDK embed inside `HeadlessStreamSniffer` and captures the `.m3u8` stream.
struct VibixSource {
    private static let baseURL = URL(string: "https://coldfilm.ink/")!

    static func resolve(imdbID: String?, kinopoiskID: String? = nil) async -> [MediaLink] {
        let attr: String
        if let kp = kinopoiskID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !kp.isEmpty, kp.allSatisfy(\.isNumber) {
            attr = #"data-type="kp" data-id="\#(kp)""#
        } else if let imdb = imdbID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  CatalogIdentity.imdbID(imdb) {
            attr = #"data-type="imdb" data-id="\#(imdb)""#
        } else {
            return []
        }

        let html = """
        <!DOCTYPE html>
        <html lang="ru">
        <head>
            <meta charset="UTF-8">
            <meta name="viewport" content="width=device-width, initial-scale=1.0">
            <script src="https://graphicslab.io/sdk/v2/rendex-sdk.min.js"></script>
        </head>
        <body>
            <ins data-publisher-id="674784070" \(attr)></ins>
        </body>
        </html>
        """

        guard let captured = await HeadlessStreamSniffer.captureM3U8(html: html, baseURL: baseURL, timeoutSeconds: 24) else {
            return []
        }
        return [
            MediaLink(
                title: "Vibix · Full HD",
                url: captured.url,
                voice: "Vibix",
                quality: "1080p",
                playbackContainer: .hls
            )
        ]
    }
}
