import Foundation

struct CatalogFilters: Equatable {
    enum Format: String, CaseIterable {
        case movie = "Фильм"
        case series = "Сериал"
        case anime = "Аниме"
        case special = "Спецвыпуск"

        func matches(_ item: LibraryItem) -> Bool {
            switch self {
            case .movie: return item.kind == .movie
            case .series: return item.kind == .series
            case .anime: return item.anime == true
            case .special: return item.kind == .special
            }
        }
    }

    struct Genre: Hashable {
        let key: String
        let title: String

        init?(_ raw: String) {
            let label = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !label.isEmpty else { return nil }
            let folded = Self.fold(label)
            title = Self.localizedAliases[folded] ?? label
            key = Self.fold(title)
        }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key }
        func hash(into hasher: inout Hasher) { hasher.combine(key) }

        private static func fold(_ value: String) -> String {
            value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                          locale: Locale(identifier: "en_US_POSIX"))
        }

        // Curated equivalents of individual genres from the catalog taxonomies.
        // Leave provider-specific labels and compound genres as supplied.
        private static let localizedAliases: [String: String] = {
            let labels: [(String, String)] = [
                ("Action", "Боевик"), ("Adventure", "Приключения"), ("Animation", "Анимация"),
                ("Comedy", "Комедия"), ("Crime", "Криминал"), ("Documentary", "Документальный"),
                ("Drama", "Драма"), ("Family", "Семейный"), ("Fantasy", "Фэнтези"),
                ("History", "История"), ("Horror", "Ужасы"), ("Music", "Музыка"),
                ("Mystery", "Детектив"), ("Romance", "Мелодрама"), ("Sci-Fi", "Фантастика"),
                ("Science Fiction", "Фантастика"), ("Thriller", "Триллер"), ("War", "Военный"),
                ("Western", "Вестерн")
            ]
            var aliases: [String: String] = [:]
            for (source, localized) in labels {
                aliases[fold(source)] = localized
                aliases[fold(localized)] = localized
            }
            return aliases
        }()
    }

    enum Rating: Hashable {
        case rated
        case atLeast(Int)

        var title: String {
            switch self {
            case .rated: return "С оценкой"
            case .atLeast(let minimum): return "От \(minimum) из 10"
            }
        }

        func matches(_ value: Double) -> Bool {
            switch self {
            case .rated: return true
            case .atLeast(let minimum): return value >= Double(minimum)
            }
        }
    }

    var format: Format?
    var year: Int?
    var genre: Genre?
    var rating: Rating?

    var isEmpty: Bool { self == Self() }

    var labels: [String] {
        [format?.rawValue, year.map { String($0) }, genre?.title, rating?.title].compactMap { $0 }
    }

    func apply(to items: [LibraryItem]) -> [LibraryItem] {
        guard !isEmpty else { return items }
        return items.filter { item in
            if let format, !format.matches(item) { return false }
            if let year, item.year != year { return false }
            if let rating, Self.validRating(item).map(rating.matches) != true { return false }
            if let genre, item.genres?.contains(where: { Genre($0) == genre }) != true { return false }
            return true
        }
    }

    static func validRating(_ item: LibraryItem) -> Double? {
        guard let rating = item.rating, rating.isFinite, (0.01...10).contains(rating) else { return nil }
        return rating
    }

    static func hasMetadata(_ item: LibraryItem) -> Bool {
        item.kind != nil || item.anime == true || item.year.map { $0 > 0 } == true
            || validRating(item) != nil || item.genres?.contains { Genre($0) != nil } == true
    }

    struct Options {
        let formats: [Format]
        let years: [Int]
        let genres: [Genre]
        let ratings: [Rating]

        init(items: [LibraryItem], including selection: CatalogFilters = .init()) {
            formats = Format.allCases.filter { format in
                selection.format == format || items.contains(where: format.matches)
            }

            var knownYears = Set(items.compactMap(\.year).filter { $0 > 0 })
            if let year = selection.year { knownYears.insert(year) }
            years = knownYears.sorted(by: >)

            var knownGenres = Set<Genre>()
            for item in items {
                for raw in item.genres ?? [] {
                    if let genre = Genre(raw) { knownGenres.insert(genre) }
                }
            }
            if let genre = selection.genre { knownGenres.insert(genre) }
            genres = knownGenres.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }

            var availableRatings: [Rating] = []
            if let highestRating = items.lazy.compactMap(CatalogFilters.validRating).max() {
                availableRatings = [.rated] + [6, 7, 8, 9].map(Rating.atLeast).filter { $0.matches(highestRating) }
            }
            if let rating = selection.rating, !availableRatings.contains(rating) { availableRatings.append(rating) }
            ratings = availableRatings
        }
    }
}
