import Foundation

struct CatalogIdentityShelf: Identifiable, Equatable {
    let id: String
    let title: String
    let items: [LibraryItem]

    /// Preserve provider order inside each shelf without putting a full page of
    /// one source ahead of the rest when displaying a flat home catalog.
    static func interleaved(_ shelves: [Self]) -> [LibraryItem] {
        let longest = shelves.map(\.items.count).max() ?? 0
        return (0..<longest).flatMap { index in
            shelves.compactMap { $0.items.indices.contains(index) ? $0.items[index] : nil }
        }
    }
}

extension CinemetaCatalog {
    struct ShelfRequest: Equatable {
        let id: String
        let title: String
        let type: String
        let catalogID: String
        var genre: String?
        var fallbackGenre: String?
        var fallbackTitle: String?
    }

    static func homeRequests(year: Int) -> [ShelfRequest] {
        [
            .init(id: "cinemeta-popular-movies", title: "Популярные фильмы", type: "movie", catalogID: "top",
                  fallbackGenre: "Action", fallbackTitle: "Популярные боевики"),
            .init(id: "cinemeta-popular-series", title: "Популярные сериалы", type: "series", catalogID: "top",
                  fallbackGenre: "Drama", fallbackTitle: "Популярные драматические сериалы"),
            .init(id: "cinemeta-year-movies", title: "Фильмы \(year) года", type: "movie", catalogID: "year",
                  genre: String(year)),
            .init(id: "cinemeta-year-series", title: "Сериалы \(year) года", type: "series", catalogID: "year",
                  genre: String(year))
        ]
    }

    /// Independent metadata rows. A missing row does not discard other rows,
    /// and every request (including fallbacks) follows the official manifest.
    static func homeShelves(session: URLSession, year: Int = Calendar(identifier: .gregorian)
                            .component(.year, from: Date())) async throws -> [CatalogIdentityShelf] {
        let manifest = try await officialManifest(session: session)
        let catalogs = manifest.catalogs ?? []
        let requests = homeRequests(year: year)
        let shelves = await withTaskGroup(of: (Int, CatalogIdentityShelf?).self) { group in
            for (index, request) in requests.enumerated() {
                group.addTask {
                    (index, await homeShelf(request, catalogs: catalogs, session: session))
                }
            }
            var result: [(Int, CatalogIdentityShelf)] = []
            for await (index, shelf) in group {
                if let shelf { result.append((index, shelf)) }
            }
            return result.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
        try Task.checkCancellation()
        guard !shelves.isEmpty else { throw MediaLocationError.invalidCatalog }
        return shelves
    }

    static func search(_ query: String, session: URLSession) async throws -> [LibraryItem] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        let manifest = try await officialManifest(session: session)
        let catalogs = manifest.catalogs ?? []
        let movie = catalogs.first { $0.type == "movie" && $0.id == "top" && $0.supports(query: term) }
        let series = catalogs.first { $0.type == "series" && $0.id == "top" && $0.supports(query: term) }
        async let films = fetch(movie, session: session, query: term)
        async let shows = fetch(series, session: session, query: term)
        let (filmCards, seriesCards) = await (films, shows)
        try Task.checkCancellation()
        guard filmCards != nil || seriesCards != nil else { throw MediaLocationError.invalidCatalog }
        return CatalogIdentityShelf.interleaved([
            .init(id: "cinemeta-search-movies", title: "", items: filmCards ?? []),
            .init(id: "cinemeta-search-series", title: "", items: seriesCards ?? [])
        ])
    }

    /// The Cinemeta search response usually omits TMDB IDs. When TMDB is
    /// enabled, resolve a bounded number of promising hits by *exact* IMDb ID.
    /// Titles are a request-budget hint only; they never link two cards.
    static func resolveSearchAliases(_ items: [LibraryItem], against tmdb: [LibraryItem],
                                     session: URLSession) async -> [LibraryItem] {
        let candidates = items.indices.compactMap { index -> (Int, StremioReference, Bool)? in
            let item = items[index]
            guard item.catalogTMDBID == nil, let reference = item.stremio,
                  item.id == "stremio:\(reference.type):\(reference.itemID)",
                  CatalogIdentity.imdbID(reference.itemID) else { return nil }
            let titles = CatalogIdentity.titleKeys(item)
            let plausible = tmdb.filter { candidate in
                candidate.kind == item.kind && CatalogIdentity.yearsAgree(candidate, item)
            }
            let sharesTitle = plausible.contains { !titles.isDisjoint(with: CatalogIdentity.titleKeys($0)) }
            let sameYear = item.year != nil && plausible.contains { $0.year == item.year }
            return sharesTitle || sameYear ? (index, reference, sharesTitle) : nil
        }.sorted { lhs, rhs in
            lhs.2 == rhs.2 ? lhs.0 < rhs.0 : lhs.2
        }.prefix(8)
        guard !candidates.isEmpty else { return items }
        return await withTaskGroup(of: (Int, Int?).self) { group in
            for (index, reference, _) in candidates {
                group.addTask {
                    let tmdb = try? await verifiedTMDBID(for: reference, session: session)
                    return (index, tmdb)
                }
            }
            var revised = items
            for await (index, tmdbID) in group {
                revised[index].catalogTMDBID = tmdbID
            }
            return revised
        }
    }

    private static func homeShelf(_ request: ShelfRequest, catalogs: [StremioManifest.Catalog],
                                  session: URLSession) async -> CatalogIdentityShelf? {
        let entry = catalogs.first { $0.type == request.type && $0.id == request.catalogID }
        if let items = await fetch(entry, session: session, genre: request.genre), !items.isEmpty {
            return .init(id: request.id, title: request.title, items: items)
        }
        guard !Task.isCancelled, let genre = request.fallbackGenre, let title = request.fallbackTitle,
              let items = await fetch(entry, session: session, genre: genre), !items.isEmpty else { return nil }
        return .init(id: request.id, title: title, items: items)
    }

    private static func fetch(_ entry: StremioManifest.Catalog?, session: URLSession,
                              query: String = "", genre: String? = nil) async -> [LibraryItem]? {
        guard let entry, genre.map({ entry.supports(genre: $0) }) ?? entry.supports(query: query),
              let url = try? endpoint.url(resource: "catalog", type: entry.type, id: entry.id,
                                          search: query, genre: genre) else { return nil }
        do {
            return try decodeCards(await officialData(at: url, session: session), type: entry.type)
        } catch {
            return nil
        }
    }

    private static func verifiedTMDBID(for reference: StremioReference, session: URLSession) async throws -> Int? {
        let url = try endpoint.url(resource: "meta", type: reference.type, id: reference.itemID)
        return try decodeVerifiedTMDBID(await officialData(at: url, session: session), reference: reference)
    }

    private static func officialData(at url: URL, session: URLSession) async throws -> Data {
        // External IDs only get trusted when fetched from the selected official origin.
        try await boundedHTTPSData(session: session, url: url, delegate: VideoHubCatalog.NoRedirects())
    }

    private static func officialManifest(session: URLSession) async throws -> StremioManifest {
        try JSONDecoder().decode(StremioManifest.self, from: await officialData(at: endpoint.manifest, session: session))
    }

    private struct Metadata: Decodable {
        let id: String
        let type: String?
        let name: String?
        let description: String?
        let poster: String?
        let background: String?
        let genres: [String]?
        let releaseInfo: StremioMetadata.DisplayScalar?
        let imdbRating: StremioMetadata.DisplayScalar?
        let trailers: [StremioMetadata.Trailer]?
        let imdb_id: String?

        // Capture numbers safely without allowing a malformed extra field to
        // discard the otherwise valid metadata card.
        let moviedb_id: StremioMetadata.DisplayScalar?

        var verifiedTMDBID: Int? {
            guard imdb_id == id, let value = moviedb_id?.value,
                  let number = Int(value), number > 0, String(number) == value else { return nil }
            return number
        }
    }

    static func decodeVerifiedTMDBID(_ data: Data, reference: StremioReference) throws -> Int? {
        struct Envelope: Decodable { let meta: Metadata }
        let row = try JSONDecoder().decode(Envelope.self, from: data).meta
        guard row.type == reference.type, row.id == reference.itemID, CatalogIdentity.imdbID(row.id),
              CatalogIdentity.kind(forStremioType: reference.type) != nil else { return nil }
        return row.verifiedTMDBID
    }

    static func decodeCards(_ data: Data, type: String) throws -> [LibraryItem] {
        struct Envelope: Decodable {
            enum Key: CodingKey { case metas }
            let metas: [Metadata]

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: Key.self)
                var rows = try values.nestedUnkeyedContainer(forKey: .metas)
                var valid: [Metadata] = []
                while !rows.isAtEnd, rows.currentIndex < 24 {
                    let row = try rows.superDecoder()
                    if let entry = try? Metadata(from: row) { valid.append(entry) }
                }
                metas = valid
            }
        }
        guard let kind = CatalogIdentity.kind(forStremioType: type) else { throw MediaLocationError.invalidCatalog }
        let rows = try JSONDecoder().decode(Envelope.self, from: data).metas
        return rows.compactMap { row in
            guard row.type == type, CatalogIdentity.imdbID(row.id),
                  let title = CatalogIdentity.nonblank(row.name) else { return nil }
            let ref = StremioReference(type: type, itemID: row.id)
            return LibraryItem(id: "stremio:\(type):\(row.id)", title: title, overview: MetadataTextCleaner.clean(row.description),
                               poster: row.poster.flatMap(httpsURL)?.absoluteString,
                               trailer: row.trailers?.lazy.compactMap { trailer in
                                   CatalogIdentity.trailerURL(trailer.source, type: trailer.type)
                               }.first,
                               stremio: ref, kind: kind,
                               year: row.releaseInfo?.value.flatMap { Int($0.prefix(4)) },
                               rating: row.imdbRating?.value.flatMap { Double($0) },
                               backdrop: row.background.flatMap(httpsURL)?.absoluteString,
                               genres: row.genres?.compactMap { CatalogIdentity.nonblank($0) },
                               catalogTMDBID: row.verifiedTMDBID)
        }
    }
}
