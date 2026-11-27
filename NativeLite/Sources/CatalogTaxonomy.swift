import Foundation

enum CatalogScope: String, CaseIterable, Codable, Sendable {
    case movie, tv, anime

    var title: String {
        switch self {
        case .movie: "Фильмы · TMDB"
        case .tv: "Сериалы · TMDB"
        case .anime: "Аниме · Shikimori"
        }
    }
}

struct CatalogAgePolicy: Equatable, Sendable {
    enum Unknown: String, CaseIterable, Sendable {
        case include, hide, only

        var title: String {
            switch self {
            case .include: "Показывать"
            case .hide: "Скрывать"
            case .only: "Только без маркировки"
            }
        }
    }

    let showAdult: Bool
    let unknown: Unknown

    func matches(_ item: LibraryItem) -> Bool {
        let fields = item.catalogClassification
        if !showAdult, fields?.adult == true { return false }
        let hasRating = fields?.ageRatings.isEmpty == false
        switch unknown {
        case .include: return true
        case .hide: return hasRating
        case .only:
            // Do not label unsuccessful TMDB detail requests as unrated.
            return !hasRating && (item.catalogTMDBID == nil || fields?.regionalRatingChecked == true)
        }
    }
}

struct CatalogFacet: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, CaseIterable, Codable, Sendable {
        case genre, theme, demographic

        var title: String {
            switch self {
            case .genre: "Жанры"
            case .theme: "Тематики"
            case .demographic: "Аудитория"
            }
        }
    }

    struct ID: Codable, Hashable, Sendable {
        let scope: CatalogScope
        let value: Int
    }

    let id: ID
    let title: String
    let kind: Kind
}

struct CatalogTaxonomy: Codable, Sendable {
    let facets: [CatalogFacet]
    let ratings: [CatalogClassification.AgeRating]
    let storedAt: Date

    init(facets: [CatalogFacet], ratings: [CatalogClassification.AgeRating], storedAt: Date = .now) {
        var seen = Set<CatalogFacet.ID>()
        self.facets = facets.filter { seen.insert($0.id).inserted }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        self.ratings = ratings
        self.storedAt = storedAt
    }
}

actor CatalogTaxonomyCache {
    static let shared = CatalogTaxonomyCache()
    private var values: [CatalogScope: CatalogTaxonomy] = [:]
    private var requests: [CatalogScope: Task<CatalogTaxonomy, Error>] = [:]

    func cached(_ scope: CatalogScope) -> CatalogTaxonomy? {
        if let value = values[scope] { return value }
        guard let data = try? Data(contentsOf: path(scope)), data.count <= 256 * 1024,
              let value = try? JSONDecoder().decode(CatalogTaxonomy.self, from: data) else { return nil }
        values[scope] = value
        return value
    }

    func refresh(_ scope: CatalogScope,
                 fetch: @escaping @Sendable () async throws -> CatalogTaxonomy) async throws -> CatalogTaxonomy {
        if let value = cached(scope), Date.now.timeIntervalSince(value.storedAt) < 24 * 3_600 { return value }
        if let request = requests[scope] { return try await request.value }
        let request = Task { try await fetch() }
        requests[scope] = request
        defer { requests[scope] = nil }
        let value = try await request.value
        values[scope] = value
        if let data = try? JSONEncoder().encode(value) {
            let url = path(scope)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
        return value
    }

    private func path(_ scope: CatalogScope) -> URL {
        StoragePaths.cachesDirectory.appendingPathComponent("CatalogTaxonomy-\(scope.rawValue).json")
    }
}
