import Foundation

/// Relevance applies to displayed catalog names and known aliases. Provider
/// result order remains a tiebreaker, never evidence that a title matches.
enum CatalogTitleSearch {
    private static let locale = Locale(identifier: "en_US_POSIX")
    private static let yearSuffix = try! NSRegularExpression(
        pattern: #"\s+[\[(]?\s*([12][0-9]{3})\s*[\])]?(?:\s+года)?\s*\z"#, options: .caseInsensitive
    )
    private static let seasonSuffix = try! NSRegularExpression(
        pattern: #"\s+(?:(?:season|сезон)\s+([0-9]{1,2})|([0-9]{1,2})(?:st|nd|rd|th|-й|-ый)?\s+(?:season|сезон)|s([0-9]{1,2}))\s*\z"#,
        options: .caseInsensitive
    )

    private struct Query {
        var title: String
        var year: Int?
        var season: Int?

        init(_ text: String) {
            title = text
            for _ in 0..<2 {
                if season == nil, let suffix = Self.suffix(seasonSuffix, in: title, allowed: 1...30) {
                    (title, season) = (suffix.title, suffix.number)
                } else if year == nil, let suffix = Self.suffix(yearSuffix, in: title, allowed: 1917...2099) {
                    (title, year) = (suffix.title, suffix.number)
                }
            }
        }

        private static func suffix(_ regex: NSRegularExpression, in text: String,
                                   allowed: ClosedRange<Int>) -> (title: String, number: Int)? {
            guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range, in: text) else { return nil }
            let title = text[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: ":")))
            guard !tokens(title).isEmpty else { return nil }
            for index in 1..<match.numberOfRanges {
                if let value = Range(match.range(at: index), in: text),
                   let number = Int(text[value]), allowed.contains(number) {
                    return (title, number)
                }
            }
            return nil
        }
    }

    static func tokens(_ title: String) -> [String] {
        title.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: locale)
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// Also ask for the base title: some catalogs rank other works mentioning
    /// the year or season number ahead of the requested work.
    static func load(query: String, fetch: @escaping (String) async throws -> [LibraryItem]) async throws -> [LibraryItem] {
        let title = Query(query).title
        guard title != query else { return try await fetch(query) }
        async let literal = fetch(query)
        let baseItems = try? await fetch(title)
        do {
            let literalItems = try await literal
            try Task.checkCancellation()
            return literalItems + (baseItems ?? []).filter { !literalItems.contains($0) }
        } catch {
            try Task.checkCancellation()
            if let baseItems { return baseItems }
            throw error
        }
    }

    static func score(for item: LibraryItem, query: [String]) -> Int? {
        score(titles: titles(for: item) + OpenCinemaSource.episodes(for: item.id).map(\.title), query: query)
    }

    private static func titles(for item: LibraryItem) -> [String] {
        [item.title, item.originalTitle].compactMap { $0 } + (item.alternateTitles ?? [])
            + (seasonMetadata(for: item)?.aliases ?? [])
    }

    private static func seasonMetadata(for item: LibraryItem) -> AnimeSeasonMetadata.Entry? {
        AnimeSeasonMetadata.entry(for: CatalogIdentity.animeMALID(item), aniLibriaID: item.aniLibriaIDs?.first)
    }

    private static func score(titles: [String], query: [String]) -> Int? {
        guard !query.isEmpty else { return nil }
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
        let literal = tokens(query)
        let parsed = Query(query)
        let base = tokens(parsed.title)
        return items.enumerated().compactMap { index, item in
            let match = base == literal ? score(for: item, query: literal)
                : qualifiedScore(for: item, query: parsed, literal: literal, base: base)
            return match.map { (score: $0, index: index, item: item) }
        }.sorted { ($0.score, $0.index) < ($1.score, $1.index) }.map(\.item)
    }

    private static func qualifiedScore(for item: LibraryItem, query: Query, literal: [String], base: [String]) -> Int? {
        let titles = titles(for: item)
        let verified = seasonMetadata(for: item)?.number
        if let season = query.season, let verified, season != verified { return nil }
        // Preserve actual titles such as "Blade Runner 2049".
        if (titles + OpenCinemaSource.episodes(for: item.id).map(\.title)).contains(where: { tokens($0) == literal }) {
            return 0
        }
        if let year = query.year, item.year != year { return nil }
        return titles.compactMap { title -> Int? in
            if let season = query.season,
               (item.kind != .series || (verified ?? Query(title).season) != season) { return nil }
            let words = tokens(title)
            guard words.starts(with: base) else { return nil }
            return 100 + min(words.count - base.count, 99)
        }.min()
    }
}
