import Foundation

struct CatalogFilters: Equatable {
    enum Format: String, CaseIterable, Codable {
        case movie = "Фильм"
        case series = "Сериал"
        case anime = "Аниме"
        case special = "Спецвыпуск"

        var scope: CatalogScope? {
            switch self {
            case .movie: .movie
            case .series: .tv
            case .anime: .anime
            case .special: nil
            }
        }

        func matches(_ item: LibraryItem) -> Bool {
            switch self {
            case .movie: return item.kind == .movie
            case .series: return item.kind == .series
            case .anime: return item.anime == true
            case .special: return item.kind == .special
            }
        }
    }

    struct Genre: Hashable, Codable {
        let key: String
        let title: String

        init?(_ raw: String) {
            let label = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !label.isEmpty else { return nil }
            let folded = Self.fold(label)
            title = label
            key = folded
        }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key }
        func hash(into hasher: inout Hasher) { hasher.combine(key) }

        private static func fold(_ value: String) -> String {
            value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                          locale: Locale(identifier: "en_US_POSIX"))
        }

    }

    enum Rating: Hashable, Codable {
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

    struct YearRange: Equatable, Codable {
        var from: Int?
        var through: Int?

        var isEmpty: Bool { from == nil && through == nil }

        var label: String? {
            switch (from, through) {
            case let (from?, through?): return from == through ? "\(from)" : "\(from)–\(through)"
            case (let from?, nil): return "С \(from)"
            case (nil, let through?): return "По \(through)"
            case (nil, nil): return nil
            }
        }

        func contains(_ year: Int) -> Bool {
            (from.map { year >= $0 } ?? true) && (through.map { year <= $0 } ?? true)
        }

        func startOptions(in years: [Int]) -> [Int] {
            guard let through else { return years }
            return years.filter { $0 <= through }
        }

        func endOptions(in years: [Int]) -> [Int] {
            guard let from else { return years }
            return years.filter { $0 >= from }
        }
    }

    enum SortOrder: String, CaseIterable, Codable {
        case original = "Исходный порядок"
        case newest = "Сначала новые"
        case oldest = "Сначала старые"
        case rating = "По оценке"
        case title = "По названию"

        fileprivate func apply(to items: [LibraryItem]) -> [LibraryItem] {
            switch self {
            case .original: return items
            case .newest: return sorted(items, by: CatalogFilters.validYear, before: >)
            case .oldest: return sorted(items, by: CatalogFilters.validYear, before: <)
            case .rating: return sorted(items, by: CatalogFilters.validRating, before: >)
            case .title:
                return items.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            }
        }

        private func sorted<Value>(_ items: [LibraryItem], by value: (LibraryItem) -> Value?,
                                   before: (Value, Value) -> Bool) -> [LibraryItem] {
            // Swift's stable sort keeps relative source/relevance order for ties and missing values.
            items.sorted {
                switch (value($0), value($1)) {
                case let (left?, right?): return before(left, right)
                case (_?, nil): return true
                case (nil, _): return false
                }
            }
        }
    }

    var format: Format?
    var years = YearRange()
    var genres: Set<Genre> = []
    var rating: Rating?
    var country: CatalogClassification.Country?
    var ageRating: CatalogClassification.AgeRating?
    var releaseStatus: CatalogClassification.ReleaseStatus?
    var sortOrder = SortOrder.original
    var providerFacets: Set<CatalogFacet> = []

    var facetIDs: Set<CatalogFacet.ID> { Set(providerFacets.map(\.id)) }

    var hasFilters: Bool {
        format != nil || !years.isEmpty || !genres.isEmpty || rating != nil ||
            country != nil || ageRating != nil || releaseStatus != nil || !providerFacets.isEmpty
    }
    var isEmpty: Bool { !hasFilters && sortOrder == .original }

    var labels: [String] {
        let selected = genres.map(\.title) + providerFacets.map(\.title)
        let genreLabel: String? = switch selected.count {
        case 0: nil
        case 1...2: selected.sorted().joined(separator: ", ")
        default: "Категории: \(selected.count)"
        }
        return [format?.rawValue, years.label, genreLabel, rating?.title, country?.title, ageRating?.title, releaseStatus?.title,
                sortOrder == .original ? nil : sortOrder.rawValue].compactMap { $0 }
    }

    func apply(to items: [LibraryItem]) -> [LibraryItem] {
        let matchingItems = hasFilters ? items.filter(matches) : items
        return sortOrder.apply(to: matchingItems)
    }

    private func matches(_ item: LibraryItem) -> Bool {
        if let format, !format.matches(item) { return false }
        if !years.isEmpty, Self.validYear(item).map(years.contains) != true { return false }
        if let rating, Self.validRating(item).map(rating.matches) != true { return false }
        if let country, item.catalogClassification?.countries.contains(country) != true { return false }
        if let ageRating, item.catalogClassification?.ageRatings.contains(ageRating) != true { return false }
        if let releaseStatus, item.catalogClassification?.releaseStatus != releaseStatus { return false }
        if !providerFacets.isEmpty, !facetIDs.isSubset(of: item.catalogClassification?.facets ?? []) { return false }
        return genres.isEmpty || genres.isSubset(of: (item.genres ?? []).compactMap(Genre.init))
    }

    static func validYear(_ item: LibraryItem) -> Int? {
        guard let year = item.year, year > 0 else { return nil }
        return year
    }

    static func validRating(_ item: LibraryItem) -> Double? {
        guard let rating = item.rating, rating.isFinite, (0.01...10).contains(rating) else { return nil }
        return rating
    }

    struct Options {
        let formats: [Format]
        let years: [Int]
        let genres: [Genre]
        let ratings: [Rating]
        let sortOrders: [SortOrder]
        let hasRatings: Bool
        let countries: [CatalogClassification.Country]
        let ageRatings: [CatalogClassification.AgeRating]
        let releaseStatuses: [CatalogClassification.ReleaseStatus]
        let unavailableClassificationFields: [String]

        init(items: [LibraryItem], including selection: CatalogFilters = .init()) {
            formats = Format.allCases.filter { format in
                selection.format == format || items.contains(where: format.matches)
            }

            var knownYears = Set(items.compactMap(CatalogFilters.validYear))
            let hasYears = !knownYears.isEmpty
            if let year = selection.years.from { knownYears.insert(year) }
            if let year = selection.years.through { knownYears.insert(year) }
            years = knownYears.sorted(by: >)

            var knownGenres = Set<Genre>()
            for item in items {
                for raw in item.genres ?? [] {
                    if let genre = Genre(raw) { knownGenres.insert(genre) }
                }
            }
            knownGenres.formUnion(selection.genres)
            genres = knownGenres.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }

            var availableRatings: [Rating] = []
            let highestRating = items.lazy.compactMap(CatalogFilters.validRating).max()
            hasRatings = highestRating != nil
            if let highestRating {
                availableRatings = [.rated] + [6, 7, 8, 9].map(Rating.atLeast).filter { $0.matches(highestRating) }
            }
            if let rating = selection.rating, !availableRatings.contains(rating) { availableRatings.append(rating) }
            ratings = availableRatings

            sortOrders = SortOrder.allCases.filter { order in
                if order == .original || order == selection.sortOrder { return true }
                guard items.count > 1 else { return false }
                switch order {
                case .original, .title: return true
                case .newest, .oldest: return hasYears
                case .rating: return highestRating != nil
                }
            }

            let classifications = items.compactMap(\.catalogClassification)
            var actualCountries = Set(classifications.flatMap(\.countries))
            var actualAgeRatings = Set(classifications.flatMap(\.ageRatings))
            var actualStatuses = Set(classifications.compactMap(\.releaseStatus))
            unavailableClassificationFields = [
                actualCountries.isEmpty ? "страна происхождения" : nil,
                actualAgeRatings.isEmpty ? "возрастная маркировка" : nil,
                actualStatuses.isEmpty ? "статус выпуска" : nil
            ].compactMap { $0 }
            if let country = selection.country { actualCountries.insert(country) }
            if let ageRating = selection.ageRating { actualAgeRatings.insert(ageRating) }
            if let status = selection.releaseStatus { actualStatuses.insert(status) }
            countries = actualCountries.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            ageRatings = actualAgeRatings.sorted {
                if $0.system != $1.system { return $0.system.rawValue < $1.system.rawValue }
                return $0.code.localizedStandardCompare($1.code) == .orderedAscending
            }
            releaseStatuses = CatalogClassification.ReleaseStatus.allCases.filter(actualStatuses.contains)
        }
    }
}

extension CatalogFilters: Codable {}
