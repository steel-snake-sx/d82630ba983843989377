import Foundation

/// Deduplication of catalog cards, not episode or playback identities.
enum CatalogIdentity {
    private struct TMDBKey: Hashable {
        let type: String
        let id: Int
    }

    static func merged(_ items: [LibraryItem]) -> [LibraryItem] {
        merge(items).map { $0.item }
    }

    /// Deduplicate across rows, not just within each row. A card stays in
    /// the first shelf that supplied it, with metadata from compatible rows.
    static func shelves(_ shelves: [CatalogIdentityShelf]) -> [CatalogIdentityShelf] {
        let owners = shelves.indices.flatMap { index in shelves[index].items.map { _ in index } }
        let rows = merge(shelves.flatMap(\.items))
        var itemsByShelf: [Int: [LibraryItem]] = [:]
        for row in rows {
            itemsByShelf[owners[row.index], default: []].append(row.item)
        }
        return shelves.enumerated().compactMap { index, shelf in
            guard let items = itemsByShelf[index], !items.isEmpty else { return nil }
            return .init(id: shelf.id, title: shelf.title, items: items)
        }
    }

    /// Resolve an AniLibria record with a conflicting MAL claim only when a
    /// single Shikimori row independently agrees on release metadata and title.
    /// A normal exact MAL match is never reassigned by this search-only pass.
    static func alignAnimeSearchReleases(_ items: [LibraryItem]) -> [LibraryItem] {
        let anchors = items.filter { $0.id.hasPrefix("mal:anime:") && $0.catalogShikimoriID != nil }
        return items.map { item in
            guard item.aniLibriaIDs?.count == 1, item.catalogShikimoriID == nil,
                  let claim = item.year, let kind = item.kind,
                  let count = item.episodeCount, count > 0,
                  anchors.contains(where: { $0.id == item.id }),
                  !anchors.contains(where: { $0.id == item.id && compatible($0, item) }) else { return item }
            let names = titleKeys(item)
            let qualifiedSeason = PlaybackDiscoveryTarget.explicitSeason(
                [item.title, item.originalTitle].compactMap { $0 } + (item.alternateTitles ?? []))
            let matches = anchors.filter { candidate in
                guard candidate.kind == kind, candidate.year == claim, candidate.episodeCount == count,
                      !names.isDisjoint(with: titleKeys(candidate)) else { return false }
                let season = PlaybackDiscoveryTarget.explicitSeason(
                    [candidate.title, candidate.originalTitle].compactMap { $0 } + (candidate.alternateTitles ?? []))
                return qualifiedSeason == nil || season == nil || qualifiedSeason == season
            }
            guard Set(matches.map(\.id)).count == 1, let verified = matches.first else { return item }
            return copy(item, id: verified.id)
        }
    }

    private static func merge(_ items: [LibraryItem]) -> [(index: Int, item: LibraryItem)] {
        // Resolve links across the whole batch. If two IMDb IDs claim a TMDB
        // work, or one IMDb ID claims two TMDB works, do not choose a winner.
        var tmdbClaims: [TMDBKey: Set<String>] = [:]
        var imdbClaims: [String: Set<TMDBKey>] = [:]
        for item in items {
            guard let key = bridge(item) else { continue }
            tmdbClaims[key, default: []].insert(item.id)
            imdbClaims[item.id, default: []].insert(key)
        }
        let ambiguousAnime = ambiguousAniLibriaReleases(items)
        var shikimoriClaims: [Int: Set<String>] = [:]
        var malClaims: [String: Set<Int>] = [:]
        for item in items where item.id.hasPrefix("mal:anime:") {
            guard let shikimori = shikimoriID(item) else { continue }
            shikimoriClaims[shikimori, default: []].insert(item.id)
            malClaims[item.id, default: []].insert(shikimori)
        }

        var groups: [(index: Int, items: [LibraryItem])] = []
        var index: [String: [Int]] = [:]
        for (position, original) in items.enumerated() {
            var item = original
            if let release = aniLibriaRelease(item),
               conflictsWithVerifiedAnimeRelease(item) || ambiguousAnime[item.id]?.contains(release) == true {
                item = copy(item, id: "anilibria:\(release)")
            }
            let target: String
            if let key = tmdbKey(item),
               let claims = tmdbClaims[key], claims.count == 1, let imdb = claims.first,
               imdbClaims[imdb]?.count == 1 {
                target = imdb
            } else if item.id.hasPrefix("shiki:"), let shikimori = shikimoriID(item),
                      let claims = shikimoriClaims[shikimori], claims.count == 1, let mal = claims.first,
                      malClaims[mal]?.count == 1 {
                target = mal
            } else {
                target = item.id
            }
            if let group = index[target]?.first(where: { slot in
                groups[slot].items.allSatisfy { compatible($0, item) }
            }) {
                groups[group].items.append(item)
            } else {
                index[target, default: []].append(groups.count)
                groups.append((position, [item]))
            }
        }

        var used = Set<String>()
        let originalIDs = Set(items.map(\.id))
        var canonicalMAL: [String: Int] = [:]
        for (index, group) in groups.enumerated() {
            guard let first = group.items.first(where: { $0.id.hasPrefix("mal:anime:") }) else { continue }
            if let previous = canonicalMAL[first.id],
               groups[previous].items.contains(where: { aniLibriaRelease($0) == nil }) { continue }
            if canonicalMAL[first.id] == nil || group.items.contains(where: { aniLibriaRelease($0) == nil }) {
                canonicalMAL[first.id] = index
            }
        }
        return groups.enumerated().compactMap { groupIndex, cluster in
            let (position, group) = cluster
            guard let first = group.first else { return nil }
            // Keep known IMDb card IDs stable with or without a TMDB token,
            // but prefer TMDB's localized title and summary if they exist.
            let imdb = group.first { bridge($0) != nil }
            let base: LibraryItem
            var id: String
            if let imdb, let localized = group.first(where: { tmdbKey($0) != nil }) {
                id = imdb.id
                base = localized
            } else if let mal = group.first(where: { $0.id.hasPrefix("mal:anime:") && shikimoriID($0) != nil }) {
                id = mal.id
                base = mal
            } else {
                id = first.id
                base = first
            }
            let noncanonicalMAL = canonicalMAL[id].map { $0 != groupIndex } ?? false
            if (noncanonicalMAL || used.contains(id)), let release = aniLibriaRelease(first) {
                let fallback = "anilibria:\(release)"
                if !originalIDs.contains(fallback), !used.contains(fallback) { id = fallback }
            }
            if canonicalMAL[id].map({ $0 != groupIndex }) == true || !used.insert(id).inserted {
                let discriminator = "\(first.kind?.rawValue ?? "unknown"):\(first.year ?? 0):\(first.episodeCount ?? 0)"
                let prefix = "catalog-conflict:\(id):\(discriminator)"
                id = prefix
                var suffix = 1
                while originalIDs.contains(id) || !used.insert(id).inserted {
                    id = "\(prefix):\(suffix)"
                    suffix += 1
                }
            }
            let ordered = [base] + group
            var card = LibraryItem.merged(ordered.map { copy($0, id: id) }).first ?? copy(base, id: id)
            if imdb != nil, tmdbKey(base) != nil, let genres = base.genres, !genres.isEmpty {
                card.genres = genres // Prefer the localized taxonomy for the joined row.
            }
            if let imdb, let key = bridge(imdb),
               (imdbClaims[imdb.id]?.count ?? 0) > 1 || (tmdbClaims[key]?.count ?? 0) > 1 {
                card.catalogTMDBID = nil
            }
            return (position, card)
        }
    }

    private static func ambiguousAniLibriaReleases(_ items: [LibraryItem]) -> [String: Set<Int>] {
        var ambiguous: [String: Set<Int>] = [:]
        let batches = Dictionary(grouping: items.filter { $0.id.hasPrefix("mal:anime:") }, by: \.id)
        for (id, batch) in batches {
            let releases = batch.compactMap { item in aniLibriaRelease(item).map { ($0, item) } }
            guard Set(releases.map { $0.0 }).count > 1 else { continue }
            let anchors = batch.filter { aniLibriaRelease($0) == nil }
            for anchor in anchors.isEmpty ? releases.map({ $0.1 }) : anchors {
                let candidates = Set(releases.filter { compatible(anchor, $0.1) }.map { $0.0 })
                if candidates.count > 1 { ambiguous[id, default: []].formUnion(candidates) }
            }
        }
        return ambiguous
    }

    private static func aniLibriaRelease(_ item: LibraryItem) -> Int? {
        guard item.id.hasPrefix("mal:anime:"), item.anime == true,
              let releases = item.aniLibriaIDs, releases.count == 1,
              let release = releases.first, release > 0 else { return nil }
        return release
    }

    private static func conflictsWithVerifiedAnimeRelease(_ item: LibraryItem) -> Bool {
        guard let release = aniLibriaRelease(item),
              let verified = AnimeSeasonMetadata.entry(for: animeMALID(item)) else { return false }
        return release != verified.aniLibriaID
    }

    /// Recover the current row for an older bookmark saved under its TMDB ID.
    /// As with ordering, title or year alone is never enough to link two rows.
    static func matches(_ lhs: LibraryItem, _ rhs: LibraryItem) -> Bool {
        guard compatible(lhs, rhs) else { return false }
        if lhs.id == rhs.id { return true }
        if sameLegacyAniLibriaRelease(lhs, rhs) || sameLegacyAniLibriaRelease(rhs, lhs) { return true }
        if sameShikimoriRelease(lhs, rhs) || sameShikimoriRelease(rhs, lhs) { return true }
        if let tmdb = tmdbKey(lhs) { return bridge(rhs) == tmdb }
        if let tmdb = tmdbKey(rhs) { return bridge(lhs) == tmdb }
        return false
    }

    /// Refresh a bookmark/history item's metadata without changing its item or
    /// episode IDs. For a cross-ID lookup, multiple candidates are ambiguous.
    static func enriched(_ item: LibraryItem, from catalog: [LibraryItem]) -> LibraryItem {
        let exact = catalog.filter { $0.id == item.id && matches(item, $0) }
        let candidates = exact.isEmpty ? catalog.filter { matches(item, $0) } : exact
        guard candidates.count == 1, let current = candidates.first else { return item }
        if !containsCyrillic(item.title) && containsCyrillic(current.title) {
            return LibraryItem.merged([copy(current, id: item.id), item]).first ?? item
        }
        var merged = LibraryItem.merged([item, copy(current, id: item.id)]).first ?? item
        if !containsCyrillic(merged.overview) && containsCyrillic(current.overview) {
            merged.overview = current.overview
        }
        return merged
    }

    static func containsCyrillic(_ text: String?) -> Bool {
        guard let text else { return false }
        return text.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }
    }

    private static func sameLegacyAniLibriaRelease(_ legacy: LibraryItem, _ current: LibraryItem) -> Bool {
        // Older builds used the MAL key even when this source had no type.
        // Recover only the very same source release; never infer its season.
        guard legacy.id.hasPrefix("mal:anime:"), legacy.anime == true, current.anime == true,
              let releases = legacy.aniLibriaIDs, releases.count == 1, let release = releases.first,
              release > 0, current.id == "anilibria:\(release)", current.aniLibriaIDs == [release] else { return false }
        return yearsAgree(legacy, current)
    }

    private static func compatible(_ lhs: LibraryItem, _ rhs: LibraryItem) -> Bool {
        if let left = lhs.kind, let right = rhs.kind, left != right { return false }
        if lhs.id != rhs.id, (tmdbKey(lhs) != nil && bridge(rhs) != nil || tmdbKey(rhs) != nil && bridge(lhs) != nil),
           !yearsAgree(lhs, rhs) { return false }
        if let left = shikimoriID(lhs), let right = shikimoriID(rhs), left != right { return false }
        if lhs.id.hasPrefix("mal:anime:") && rhs.id.hasPrefix("mal:anime:") ||
            sameShikimoriRelease(lhs, rhs) || sameShikimoriRelease(rhs, lhs) {
            guard lhs.kind != nil, lhs.kind == rhs.kind, yearsAgree(lhs, rhs) else { return false }
            if conflictsWithVerifiedAnimeRelease(lhs) || conflictsWithVerifiedAnimeRelease(rhs) { return false }
            if let left = lhs.episodeCount, let right = rhs.episodeCount,
               left > 0, right > 0, left != right { return false }
        }
        return true
    }

    private static func sameShikimoriRelease(_ shiki: LibraryItem, _ mal: LibraryItem) -> Bool {
        guard shiki.id.hasPrefix("shiki:"), mal.id.hasPrefix("mal:anime:"),
              let id = shikimoriID(shiki) else { return false }
        return id == mal.catalogShikimoriID
    }

    static func shikimoriID(_ item: LibraryItem) -> Int? {
        if let id = item.catalogShikimoriID, id > 0 { return id }
        guard item.id.hasPrefix("shiki:"), let id = Int(item.id.dropFirst("shiki:".count)), id > 0 else { return nil }
        return id
    }

    static func yearsAgree(_ lhs: LibraryItem, _ rhs: LibraryItem) -> Bool {
        guard let left = lhs.year, let right = rhs.year else { return true }
        return left == right
    }

    static func animeMALID(_ item: LibraryItem) -> Int? {
        let prefix = "mal:anime:"
        guard item.anime == true, item.kind == .series, item.id.hasPrefix(prefix) else { return nil }
        let value = item.id.dropFirst(prefix.count)
        guard let id = Int(value), id > 0, String(id) == value else { return nil }
        return id
    }

    static func kind(forStremioType type: String) -> MediaKind? {
        switch type {
        case "movie": return .movie
        case "series": return .series
        default: return nil
        }
    }

    static func imdbID(_ value: String) -> Bool {
        value.range(of: #"\Att[0-9]{7,12}\z"#, options: .regularExpression) != nil
    }

    private static func bridge(_ item: LibraryItem) -> TMDBKey? {
        guard let ref = item.stremio, imdbID(ref.itemID), kind(forStremioType: ref.type) == item.kind,
              item.id == "stremio:\(ref.type):\(ref.itemID)",
              let id = item.catalogTMDBID, id > 0 else { return nil }
        return .init(type: ref.type, id: id)
    }

    private static func tmdbKey(_ item: LibraryItem) -> TMDBKey? {
        let parts = item.id.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "tmdb", let id = Int(parts[2]), id > 0,
              String(id) == parts[2] else { return nil }
        switch (parts[1], item.kind) {
        case ("movie", .movie): return .init(type: "movie", id: id)
        case ("tv", .series): return .init(type: "series", id: id)
        default: return nil
        }
    }

    static func nonblank(_ value: String?) -> String? {
        guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    static func titleKeys(_ item: LibraryItem) -> Set<String> {
        let names = [item.title, item.originalTitle].compactMap { $0 } + (item.alternateTitles ?? [])
        return Set(names.compactMap { title in
            let words = CatalogTitleSearch.tokens(title)
            return words.isEmpty ? nil : words.joined(separator: " ")
        })
    }

    static func trailerURL(_ source: String?, type: String?) -> String? {
        guard let source else { return nil }
        if let url = httpsURL(source) { return url.absoluteString }
        guard ["trailer", "youtube"].contains(type?.lowercased() ?? ""),
              source.range(of: #"\A[A-Za-z0-9_-]{11}\z"#, options: .regularExpression) != nil else { return nil }
        return "https://www.youtube.com/watch?v=\(source)"
    }

    private static func copy(_ item: LibraryItem, id: String) -> LibraryItem {
        var result = item
        result.id = id
        return result
    }
}
