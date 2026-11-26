import Foundation

/// Relevance applies to displayed catalog names and known aliases. Provider
/// result order remains a tiebreaker, never evidence that a title matches.
enum CatalogTitleSearch {
    private static let locale = Locale(identifier: "en_US_POSIX")

    static func tokens(_ title: String) -> [String] {
        title.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: locale)
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    static func score(for item: LibraryItem, query: [String]) -> Int? {
        guard !query.isEmpty else { return nil }
        let titles = [item.title, item.originalTitle].compactMap { $0 } + (item.alternateTitles ?? [])
            + OpenCinemaSource.episodes(for: item.id).map(\.title)
        return titles.compactMap { title -> Int? in
            let words = tokens(title)
            if words == query { return 0 }
            guard words.count >= query.count else { return nil }
            for offset in 0...(words.count - query.count) {
                if words[offset..<(offset + query.count)].elementsEqual(query) {
                    return (offset == 0 ? 100 : 200) + min(words.count - query.count, 99)
                }
            }
            return nil
        }.min()
    }

    static func rank(_ items: [LibraryItem], query: String) -> [LibraryItem] {
        let query = tokens(query)
        return items.enumerated().compactMap { index, item in
            score(for: item, query: query).map { (score: $0, index: index, item: item) }
        }.sorted { ($0.score, $0.index) < ($1.score, $1.index) }.map(\.item)
    }
}
