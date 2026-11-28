import Foundation

/// Relevance applies to displayed catalog names and known aliases. Provider
/// result order remains a tiebreaker, never evidence that a title matches.
enum CatalogTitleSearch {
    private static let locale = Locale(identifier: "en_US_POSIX")
    private static let yearSuffix = try! NSRegularExpression(
        pattern: #"\s+[\[(]?\s*([12][0-9]{3})\s*[\])]?(?:\s+года)?[\p{P}\s]*\z"#, options: .caseInsensitive
    )
    private static let seasonSuffix = try! NSRegularExpression(
        pattern: #"(?:\s|[:(\[])+(?:(?:season|сезон)\s+([0-9]{1,2})|([0-9]{1,2})(?:st|nd|rd|th|-й|-ый)?\s+(?:season|сезон)|s([0-9]{1,2}))[\p{P}\s]*\z"#,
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

    /// Recover candidates at the provider before ranking. Limit fallback fan-out
    /// and skip it entirely when the literal query already found a full title.
    static func load(query: String, recovery: Bool = false,
                     fetch: @escaping (String) async throws -> [LibraryItem]) async throws -> [LibraryItem] {
        let title = Query(query).title
        guard title != query else { return try await fetchTitle(query, recovery: recovery, fetch: fetch) }
        async let literal = fetch(query)
        let baseItems = try? await fetchTitle(title, recovery: recovery, fetch: fetch)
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

    private static func fetchTitle(_ title: String, recovery: Bool,
                                   fetch: @escaping (String) async throws -> [LibraryItem]) async throws -> [LibraryItem] {
        let rows = try await fetch(title)
        guard recovery, !hasFullMatch(rows, words: tokens(title)) else { return rows }
        return try await recover(title: title, rows: rows, fetch: fetch)
    }

    private static func recover(title: String, rows: [LibraryItem],
                                fetch: @escaping (String) async throws -> [LibraryItem]) async throws -> [LibraryItem] {
        let words = tokens(title)
        let normalized = words.joined(separator: " ")
        let latin = transliterated(normalized)
        let longest = words.max(by: { $0.count < $1.count }) ?? ""
        var candidates = [normalized]
        if longest.count >= 7 {
            // Try common unstressed Russian vowel spellings, without maintaining
            // a title-specific correction dictionary.
            let letters = Array(longest)
            let vowels: [Character: Character] = ["и": "е", "е": "и", "а": "о", "о": "а"]
            if let index = letters.indices.prefix(4).first(where: { vowels[letters[$0]] != nil }),
               let replacement = vowels[letters[index]] {
                var corrected = letters
                corrected[index] = replacement
                candidates.append(String(corrected))
            }
            candidates.append(String(longest.prefix(max(4, longest.count / 2))))
            if letters.count >= 8 {
                var swapped = letters
                swapped.swapAt(1, 2)
                candidates.append(String(swapped))
            }
        } else if words.count > 1, longest.count >= 4 {
            candidates.append(longest)
        }
        if latin != normalized.replacingOccurrences(of: " ", with: "") {
            let latinPhrase = words.map(transliterated).joined(separator: " ")
            candidates.insert(latinPhrase, at: min(2, candidates.count))
        }
        var seen: Set<String> = [title.lowercased()]
        let probes = candidates.filter { $0.count >= 3 && seen.insert($0.lowercased()).inserted }.prefix(3)
        let batches = await withTaskGroup(of: (Int, [LibraryItem]).self) { group in
            for (index, term) in probes.enumerated() {
                group.addTask {
                    guard !Task.isCancelled else { return (index, []) }
                    return (index, (try? await fetch(term)) ?? [])
                }
            }
            var batches: [(Int, [LibraryItem])] = []
            for await batch in group { batches.append(batch) }
            return batches.sorted { $0.0 < $1.0 }
        }
        try Task.checkCancellation()
        // Keep conflicting representations with the same ID for identity
        // validation. Only drop repeated identical rows from recovery probes.
        var result = rows
        for row in batches.flatMap(\.1) where !result.contains(row) { result.append(row) }
        return result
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
        let joined = query.joined()
        let latin = transliterated(joined)
        return titles.compactMap { title -> Int? in
            let words = tokens(title)
            if words == query { return 0 }
            let compact = words.joined()
            if compact == joined { return 10 }
            let latinTitle = transliterated(compact)
            if latin.count >= 4, latinTitle == latin { return 30 }
            let romanizedWords = latin.count >= 4 && (latin != joined || latinTitle != compact)
                ? words.map(transliterated) : nil
            if words.count >= query.count {
                for offset in 0...(words.count - query.count) {
                    let range = offset..<(offset + query.count)
                    let window = words[range]
                    if window.elementsEqual(query) {
                        return (offset == 0 ? 100 : 200) + min(words.count - query.count, 99)
                    }
                    if let romanizedWords, romanizedWords[range].joined() == latin {
                        return (offset == 0 ? 150 : 250) + min(words.count - query.count, 49)
                    }
                    if let typed = query.last, let candidate = window.last, typed.count >= (query.count == 1 ? 4 : 5),
                       window.dropLast().elementsEqual(query.dropLast()), candidate.hasPrefix(typed) {
                        return 300 + min(candidate.count - typed.count, 99)
                    }
                    if joined.count >= 5, zip(window, query).allSatisfy({ left, right in
                        left == right || (right.count >= 5 && oneEditApart(left, right))
                    }), zip(window, query).filter({ $0.0 != $0.1 }).count == 1 {
                        return 400 + min(words.count - query.count, 99)
                    }
                    // A two-edit typo is only useful in a long, otherwise
                    // identical phrase. A shared short word cannot anchor it.
                    if query.count >= 3 {
                        let pairs = Array(zip(window, query))
                        let different = pairs.filter { $0.0 != $0.1 }
                        if different.count == 1, let (left, right) = different.first, min(left.count, right.count) >= 6,
                           pairs.contains(where: { $0.0 == $0.1 && $0.0.count >= 6 }),
                           twoEditsApart(left, right) {
                            return 500 + min(words.count - query.count, 99)
                        }
                    }
                }
            }
            return nil
        }.min()
    }

    static func hasFullMatch(_ items: [LibraryItem], words: [String]) -> Bool {
        items.contains { (score(for: $0, query: words) ?? Int.max) < 100 }
    }

    private static func transliterated(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { (0x0400...0x052F).contains($0.value) }) else { return text }
        return tokens(text.applyingTransform(.toLatin, reverse: false) ?? text).joined()
    }

    /// Damerau–Levenshtein with a one-edit budget; no matrix allocations.
    private static func oneEditApart(_ left: String, _ right: String) -> Bool {
        guard abs(left.count - right.count) <= 1 else { return false }
        let a = Array(left), b = Array(right)
        var index = 0
        while index < min(a.count, b.count), a[index] == b[index] { index += 1 }
        if a.count < b.count { return a.dropFirst(index).elementsEqual(b.dropFirst(index + 1)) }
        if b.count < a.count { return a.dropFirst(index + 1).elementsEqual(b.dropFirst(index)) }
        guard index < a.count else { return false }
        if a.dropFirst(index + 1).elementsEqual(b.dropFirst(index + 1)) { return true }
        return index + 1 < a.count && a[index] == b[index + 1] && a[index + 1] == b[index]
            && a.dropFirst(index + 2).elementsEqual(b.dropFirst(index + 2))
    }

    private static func twoEditsApart(_ left: String, _ right: String) -> Bool {
        guard abs(left.count - right.count) <= 2, max(left.count, right.count) <= 32 else { return false }
        let a = Array(left), b = Array(right)
        var previous = Array(0...b.count)
        var beforePrevious = previous
        for (i, first) in a.enumerated() {
            var row = [i + 1]
            for (j, second) in b.enumerated() {
                let cost = first == second ? 0 : 1
                var value = min(previous[j + 1] + 1, row[j] + 1, previous[j] + cost)
                if i > 0, j > 0, first == b[j - 1], second == a[i - 1] {
                    value = min(value, beforePrevious[j - 1] + 1)
                }
                row.append(value)
            }
            if row.min() ?? 3 > 2 { return false }
            beforePrevious = previous
            previous = row
        }
        return (previous.last ?? 3) <= 2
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
