import Foundation

/// Native Filmix API client ported from `online_mod.js` (`filmix`).
/// Supports anonymous 480p playback and optional user PRO token for 1080p/4K.
struct FilmixSource {
    struct SearchEntry: Decodable, Sendable {
        let id: Int
        let title: String?
        let original_title: String?
        let year: Int?
        let poster: String?
    }

    struct MovieFile: Decodable, Sendable {
        let link: String?
        let translation: String?
        let quality: String?
    }

    struct PostResponse: Decodable, Sendable {
        struct PlayerLinks: Decodable, Sendable {
            let movie: [MovieFile]?
            // Series playlist is [season: [translation: [episode: ["link": ..., "qualities": [Int]]]]]
            let playlist: [String: [String: [String: PlaylistEpisode]]]?
        }
        struct PlaylistEpisode: Decodable, Sendable {
            let link: String?
            let qualities: [Int]?
        }
        let id: Int
        let title: String?
        let player_links: PlayerLinks?
    }

    let session: URLSession
    let userToken: String

    private static let host = "https://filmixapp.cyou"
    private static let userAgent = "okhttp/3.10.0"

    func search(_ query: String) async throws -> [SearchEntry] {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty,
              await !OnlineSessionCache.shared.shouldSkip(host: "filmixapp.cyou") else { throw URLError(.cannotConnectToHost) }
        guard var parts = URLComponents(string: "\(Self.host)/api/v2/search") else { return [] }
        parts.queryItems = authItems() + [.init(name: "story", value: clean)]
        guard let url = parts.url else { return [] }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        req.httpShouldHandleCookies = false
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        do {
            let data = try await boundedHTTPSData(session: session, request: req, limit: 1024 * 1024)
            return try JSONDecoder().decode([SearchEntry].self, from: data)
        } catch {
            await OnlineSessionCache.shared.recordFailure(host: "filmixapp.cyou", error: error)
            throw error
        }
    }

    func post(id: Int) async throws -> PostResponse? {
        guard await !OnlineSessionCache.shared.shouldSkip(host: "filmixapp.cyou"),
              var parts = URLComponents(string: "\(Self.host)/api/v2/post/\(id)") else { throw URLError(.cannotConnectToHost) }
        parts.queryItems = authItems()
        guard let url = parts.url else { return nil }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        req.httpShouldHandleCookies = false
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        do {
            let data = try await boundedHTTPSData(session: session, request: req, limit: 2 * 1024 * 1024)
            return try JSONDecoder().decode(PostResponse.self, from: data)
        } catch {
            await OnlineSessionCache.shared.recordFailure(host: "filmixapp.cyou", error: error)
            throw error
        }
    }

    static func links(from post: PostResponse, season: Int?, episode: Int?) -> [MediaLink] {
        var result: [MediaLink] = []
        if let season, let episode {
            guard let playlist = post.player_links?.playlist else { return [] }
            let sKey = String(season)
            let eKey = String(episode)
            if let translations = playlist[sKey] {
                for (voice, episodesMap) in translations.sorted(by: { $0.key < $1.key }) {
                    guard let ep = episodesMap[eKey], let template = ep.link else { continue }
                    let qualities = (ep.qualities ?? [720, 480]).sorted(by: >)
                    for q in qualities {
                        let expanded = template.replacingOccurrences(of: "%s", with: String(q))
                        guard let url = httpsURL(expanded)?.absoluteString else { continue }
                        result.append(MediaLink(
                            title: "Filmix · \(voice) · \(q)p",
                            url: url,
                            voice: voice,
                            quality: "\(q)p"
                        ))
                    }
                }
            }
        } else if let movies = post.player_links?.movie {
            for movie in movies {
                guard let raw = movie.link, let url = httpsURL(raw)?.absoluteString else { continue }
                let voice = movie.translation ?? "Озвучка"
                let q = movie.quality ?? "HD"
                result.append(MediaLink(
                    title: "Filmix · \(voice) · \(q)",
                    url: url,
                    voice: voice,
                    quality: q
                ))
            }
        }
        return result
    }

    private func authItems() -> [URLQueryItem] {
        let token = userToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeToken = token.isEmpty ? "aaaabbbbccccddddeeeeffffaaaabbbb" : token
        return [
            .init(name: "user_dev_id", value: "a1b2c3d4e5f60718"),
            .init(name: "user_dev_name", value: "Xiaomi"),
            .init(name: "user_dev_token", value: activeToken),
            .init(name: "user_dev_vendor", value: "Xiaomi"),
            .init(name: "user_dev_os", value: "14"),
            .init(name: "user_dev_apk", value: "2.2.0"),
            .init(name: "app_lang", value: "ru-rRU")
        ]
    }
}
