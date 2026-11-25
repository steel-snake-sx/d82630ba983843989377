import Foundation

/// Curated Creative Commons films, available without credentials or an add-on.
/// Source files and license/credit record: NativeLite/OPEN-CINEMA.md.
enum OpenCinemaSource {
    struct Episode: Equatable {
        let id: String
        let title: String
        let season: Int
        let number: Int
    }

    static let name = "Blender Open Movies"
    private static let seriesID = "open-cinema:caminandes"
    private static let filmSites = "https://studio.blender.org/files/public/thumbnail/"
    private static let archive = "https://archive.org/download/"

    private struct Entry {
        let episode: Episode
        let archivePath: String
        let commonsTranscode: String
    }

    private static let caminandes = [
        Entry(episode: .init(id: "caminandes:1", title: "Llama Drama", season: 1, number: 1),
              archivePath: "Caminandes1LlamaDrama/01_llama_drama_1080p.mp4",
              commonsTranscode: "d/d0/Caminandes-_Llama_Drama_-_Short_Movie.ogv"),
        Entry(episode: .init(id: "caminandes:2", title: "Gran Dillama", season: 1, number: 2),
              archivePath: "Caminandes2GranDillama/02_gran_dillama_1080p.mp4",
              commonsTranscode: "7/7c/Caminandes_-_Gran_Dillama_-_Blender_Foundation%27s_new_Open_Movie.webm"),
        Entry(episode: .init(id: "caminandes:3", title: "Llamigos", season: 1, number: 3),
              archivePath: "CaminandesLlamigos/Caminandes_%20Llamigos-1080p.mp4",
              commonsTranscode: "a/ab/Caminandes_3_-_Llamigos_-_Blender_Animated_Short.webm")
    ]

    static let items: [LibraryItem] = [
        .init(id: seriesID, title: "Камина́ндес",
              overview: "Три коротких эпизода о ламе Коро из Патагонии. Pablo Vazquez, Beorn Leonard и Francesco Siddi; музыка Jan Morgenstern. Blender Open Movies · Creative Commons 3.0.",
              poster: filmSites + "6e/84/6e84fd08dda59d66aeb2152cb879f160_m.webp",
              kind: .series, year: 2013, episodeCount: 3, originalTitle: "Caminandes",
              backdrop: "https://studio.blender.org/files/public/header/project/2f/89/2f897cfe4d6092c3ce77566de98019e1.jpg",
              genres: ["Анимация", "Комедия"]),
        .init(id: "open-cinema:sintel", title: "Синтел",
              overview: "Юная путешественница отправляется на поиски дракона, которого когда-то спасла. © Blender Foundation · CC BY 3.0.",
              poster: filmSites + "03/f7/03f7b0d15c55b428680d4c6bb313f742_m.webp",
              sources: [link(archive + "Sintel/sintel-2048-stereo.mp4", height: 872)],
              kind: .movie, year: 2010, originalTitle: "Sintel", genres: ["Анимация", "Фэнтези"]),
        .init(id: "open-cinema:elephants-dream", title: "Слоновий сон",
              overview: "Двое героев бродят внутри сюрреалистической машины. © Orange Open Movie Project Studio · CC BY 3.0.",
              poster: filmSites + "04/77/0477dfea1d88a94ba1a75f99f433b8f6_m.webp",
              sources: [link(archive + "ElephantsDream/ed_hd.mp4", height: 360)],
              kind: .movie, year: 2006, originalTitle: "Elephants Dream", genres: ["Анимация", "Фантастика"]),
        .init(id: "open-cinema:tears-of-steel", title: "Слёзы стали",
              overview: "В будущем Амстердаме группа бойцов и учёных пытается остановить роботов. © Blender Foundation · CC BY 3.0.",
              poster: filmSites + "3c/83/3c833d978e7de4b58eaa1a12be541664_m.webp",
              sources: [link("https://download.blender.org/demo/movies/ToS/tears_of_steel_720p.mov", height: 720)],
              kind: .movie, year: 2012, originalTitle: "Tears of Steel", genres: ["Фантастика"])
    ]

    static func handles(_ itemID: String) -> Bool { items.contains { $0.id == itemID } }

    static func catalog(query: String) -> [LibraryItem] {
        let words = folded(query).split(separator: " ")
        guard !words.isEmpty else { return items }
        return items.filter { item in
            let episodeNames = episodes(for: item.id).map(\.title)
            let candidates = ([item.title, item.originalTitle ?? ""] + episodeNames).map(folded)
            return candidates.contains { title in words.allSatisfy { title.contains($0) } }
        }
    }

    static func episodes(for itemID: String) -> [Episode] {
        itemID == seriesID ? caminandes.map(\.episode) : []
    }

    static func streams(for itemID: String, episodeID: String?) -> [MediaLink] {
        if itemID == seriesID {
            guard let entry = caminandes.first(where: { $0.episode.id == episodeID }),
                  let file = entry.commonsTranscode.split(separator: "/").last else { return [] }
            let transcode = "https://upload.wikimedia.org/wikipedia/commons/transcoded/\(entry.commonsTranscode)/\(file).360p.mpeg4.mov"
            return [link(archive + entry.archivePath, height: 1080), link(transcode, height: 360)]
        }
        guard episodeID == nil else { return [] }
        return items.first { $0.id == itemID }?.sources ?? []
    }

    private static func link(_ url: String, height: Int) -> MediaLink {
        MediaLink(title: name, url: url, quality: "\(height)p")
    }

    private static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "ru"))
    }
}
