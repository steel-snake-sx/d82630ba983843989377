import SwiftUI
import UIKit

/// Keep the selection on the navigation stack while the originating rows update.
struct MediaDetailRoute: Hashable {
    let item: LibraryItem
    let episodeID: String?

    init(_ item: LibraryItem, episodeID: String? = nil) {
        self.item = item
        self.episodeID = episodeID
    }

    private var target: WatchTarget { WatchTarget(itemID: item.id, episodeID: episodeID) }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.target == rhs.target }

    func hash(into hasher: inout Hasher) { hasher.combine(target) }
}

enum CatalogCategory: String, CaseIterable, Codable, Identifiable {
    case all = "В тренде"
    case movies = "Фильмы"
    case series = "Сериалы"
    case anime = "Аниме"
    case favorites = "Избранное"
    case archive = "Архив"

    var id: Self { self }

    var sectionTitle: String {
        switch self {
        case .all: return "Популярное сейчас"
        case .favorites: return "Мой список"
        default: return rawValue
        }
    }

    func includes(_ item: LibraryItem) -> Bool {
        switch self {
        case .all: return true
        case .movies: return item.kind == .movie
        case .series: return item.kind == .series
        case .anime: return item.anime == true
        case .favorites: return false // Membership comes from the user's saved catalog.
        case .archive: return PublicMediaSource.handles(item.id) || OpenCinemaSource.handles(item.id)
        }
    }
}

struct CategoryChips: View {
    @Binding var category: CatalogCategory
    @State private var scrollTarget: CatalogCategory?

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 7) {
                ForEach(CatalogCategory.allCases) { choice in
                    Button { category = choice } label: {
                        Text(choice.rawValue)
                            .font(.footnote.weight(.semibold))
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(category == choice ? UXColor.text : UXColor.surface, in: Capsule())
                            .foregroundStyle(category == choice ? UXColor.background : UXColor.muted)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(category == choice ? .isSelected : [])
                    .id(choice)
                }
            }
            .scrollTargetLayout()
        }
        .scrollPosition(id: $scrollTarget)
        .scrollIndicators(.hidden)
        .onChange(of: category, initial: true) { _, newValue in
            if newValue != .all || scrollTarget != nil { scrollTarget = newValue }
        }
    }
}

struct LiteCatalogScreen: View {
    let items: [LibraryItem]
    let loading: Bool
    let messages: [String]
    @Binding var category: CatalogCategory
    let saved: [LibraryItem]
    let history: [WatchRecord]
    let artwork: (LibraryItem) -> PersonalArtwork?
    let onReload: () -> Void
    let onOpenSearch: () -> Void
    @State private var filtersByCategory: [CatalogCategory: CatalogFilters] = [:]
    @Binding var catalogFilters: CatalogFilters
    var remoteScopes: [CatalogScope] = []
    var fixedScope: CatalogScope?
    var taxonomies: [CatalogScope: CatalogTaxonomy] = [:]
    var agePolicy = CatalogAgePolicy(showAdult: false, unknown: .include)

    init(items: [LibraryItem], loading: Bool, messages: [String], category: Binding<CatalogCategory>,
         saved: [LibraryItem], history: [WatchRecord], artwork: @escaping (LibraryItem) -> PersonalArtwork?,
         onReload: @escaping () -> Void, onOpenSearch: @escaping () -> Void,
         catalogFilters: Binding<CatalogFilters> = .constant(.init()), remoteScopes: [CatalogScope] = [],
         fixedScope: CatalogScope? = nil,
         taxonomies: [CatalogScope: CatalogTaxonomy] = [:],
         agePolicy: CatalogAgePolicy = .init(showAdult: false, unknown: .include)) {
        self.items = items
        self.loading = loading
        self.messages = messages
        _category = category
        self.saved = saved
        self.history = history
        self.artwork = artwork
        self.onReload = onReload
        self.onOpenSearch = onOpenSearch
        _catalogFilters = catalogFilters
        self.remoteScopes = remoteScopes
        self.fixedScope = fixedScope
        self.taxonomies = taxonomies
        self.agePolicy = agePolicy
    }

    var body: some View {
        let currentCategory = category
        let remote = !remoteScopes.isEmpty && currentCategory != .favorites && currentCategory != .archive
        let filters = remote ? $catalogFilters : Binding(
            get: { filtersByCategory[currentCategory] ?? CatalogFilters() },
            set: { filtersByCategory[currentCategory] = $0.isEmpty ? nil : $0 }
        )
        let selection = filters.wrappedValue
        let candidates = currentCategory == .favorites
            ? saved.map { CatalogIdentity.enriched($0, from: items) }
            : items.filter { currentCategory.includes($0) && agePolicy.matches($0) }
        let visible = selection.apply(to: candidates)

        UXLibraryPage {
            HStack(alignment: .center) {
                UXHeading("Каталог", subtitle: "Фильмы, сериалы и аниме")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(action: onOpenSearch) {
                    Image(systemName: "magnifyingglass")
                        .font(.title3)
                        .foregroundStyle(UXColor.accent)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Поиск")
                .accessibilityIdentifier("catalogSearchEntry")
            }
            CategoryChips(category: $category)
                .padding(.top, 10)
                .padding(.bottom, 8)

            if category == .all, !selection.hasFilters,
               let record = history.first(where: { $0.canResume && agePolicy.matches($0.item) }) {
                let item = CatalogIdentity.enriched(record.item, from: items)
                NavigationLink(value: MediaDetailRoute(item, episodeID: record.episodeID)) {
                    CatalogContinueHero(record: record, item: item, artwork: artwork(item))
                }
                .buttonStyle(.plain)
                .padding(.bottom, 28)
            }

            UXLibrarySectionHeader(title: category.sectionTitle) {
                CatalogFiltersButton(filters: filters, items: candidates, identifier: "catalogFilters",
                                     remoteScopes: remote ? remoteScopes : nil, fixedScope: fixedScope, taxonomies: taxonomies,
                                     allowsAgeRating: agePolicy.unknown != .only)
            }
            .padding(.bottom, 6)
            if !selection.isEmpty {
                CatalogFiltersSummary(filters: selection, count: visible.count, loading: loading && category != .favorites)
            }
            catalogGrid(visible, hasFilteredOutItems: !loading && selection.hasFilters || visible.count < candidates.count) {
                filters.wrappedValue = CatalogFilters(sortOrder: selection.sortOrder)
            }

            if category == .all, !selection.hasFilters {
                let anime = Array(items.lazy.filter { CatalogCategory.anime.includes($0) && agePolicy.matches($0) }.prefix(3))
                if !anime.isEmpty {
                    UXLibrarySectionHeader(title: "Аниме") {
                        Button { category = .anime } label: { UXLibrarySectionAction("Все") }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Все аниме")
                    }
                    .padding(.top, 25)
                    .padding(.bottom, 10)
                    posterGrid(anime)
                }
            }

            if category != .favorites, !messages.isEmpty {
                DisclosureGroup("Не все каталоги ответили") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(messages.enumerated()), id: \.offset) { _, message in
                            Text(message).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.top, 8)
                }
                .font(.footnote)
                .foregroundStyle(UXColor.muted)
                .tint(UXColor.accent)
                .padding(.top, 16)
            }
        }
        .refreshable { await MainActor.run { onReload() } }
        .toolbar(.hidden, for: .navigationBar)
    }

    @ViewBuilder private func catalogGrid(_ visible: [LibraryItem], hasFilteredOutItems: Bool,
                                          reset: @escaping () -> Void) -> some View {
        if loading && visible.isEmpty && category != .favorites {
            UXSkeleton(label: "Загрузка каталога") {
                CatalogPosterGrid {
                    ForEach(0..<6, id: \.self) { _ in
                        VStack(alignment: .leading, spacing: 5) {
                            UXSkeletonBlock(radius: 10).aspectRatio(2 / 3, contentMode: .fit)
                            Text("Название фильма").font(.caption.weight(.semibold)).redacted(reason: .placeholder)
                            Text("Фильм").font(.caption2).redacted(reason: .placeholder)
                        }
                    }
                }
            }
        } else if visible.isEmpty && hasFilteredOutItems {
            CatalogFiltersEmpty(reset: reset)
        } else if visible.isEmpty {
            UXLibraryEmpty(
                category == .favorites ? "В избранном пока ничего нет"
                    : category == .all ? "Каталог пуст" : "Нет материалов в этой категории",
                subtitle: category == .favorites ? "Добавьте фильм или сериал с его страницы."
                    : "Потяните вниз для обновления или выберите другую категорию.",
                symbol: category == .favorites ? "bookmark" : "film.stack"
            )
        } else {
            posterGrid(visible)
        }
    }

    private func posterGrid(_ visible: [LibraryItem]) -> some View {
        CatalogPosterGrid {
            ForEach(visible) { item in
                NavigationLink(value: MediaDetailRoute(item)) {
                    PosterTile(item: item, artwork: artwork(item),
                               progress: history.first { CatalogIdentity.matches($0.item, item) }?.fraction)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

struct LiteSearchScreen<Detail: View>: View {
    @Binding var query: String
    let results: [LibraryItem]
    let browseItems: [LibraryItem]
    let resultsQuery: String?
    let loading: Bool
    let artwork: (LibraryItem) -> PersonalArtwork?
    let onSubmitSearch: (String) -> Void
    let onBrowseCategory: ((CatalogCategory) -> Void)?
    let detail: (LibraryItem) -> Detail

    @AppStorage(UXSearchHistory.enabledKey) private var saveSearchHistory = true
    @AppStorage(UXSearchHistory.queriesKey) private var queryHistoryData = Data()
    @AppStorage(UXSearchHistory.openedKey) private var openedHistoryData = Data()
    @FocusState private var isFocused: Bool
    @Binding private var filters: CatalogFilters
    let remoteScopes: [CatalogScope]
    let taxonomies: [CatalogScope: CatalogTaxonomy]
    let failure: String?
    let agePolicy: CatalogAgePolicy

    init(query: Binding<String>, results: [LibraryItem], browseItems: [LibraryItem] = [], resultsQuery: String?, loading: Bool,
         artwork: @escaping (LibraryItem) -> PersonalArtwork?, onSubmitSearch: @escaping (String) -> Void,
         onBrowseCategory: ((CatalogCategory) -> Void)? = nil,
         filters: Binding<CatalogFilters> = .constant(.init()), remoteScopes: [CatalogScope] = [],
         taxonomies: [CatalogScope: CatalogTaxonomy] = [:], failure: String? = nil,
         agePolicy: CatalogAgePolicy = .init(showAdult: false, unknown: .include),
         @ViewBuilder detail: @escaping (LibraryItem) -> Detail) {
        _query = query
        self.results = results
        self.browseItems = browseItems
        self.resultsQuery = resultsQuery
        self.loading = loading
        self.artwork = artwork
        self.onSubmitSearch = onSubmitSearch
        self.onBrowseCategory = onBrowseCategory
        self.detail = detail
        _filters = filters
        self.remoteScopes = remoteScopes
        self.taxonomies = taxonomies
        self.failure = failure
        self.agePolicy = agePolicy
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var showsResults: Bool { !trimmedQuery.isEmpty || !filters.isEmpty }
    private var recentQueries: [String] { UXSearchHistory.decode(queryHistoryData, as: String.self) }
    private var recentOpens: [LibraryItem] { UXSearchHistory.decode(openedHistoryData, as: LibraryItem.self) }

    var body: some View {
        UXLibraryPage {
            UXHeading("Поиск")
                .padding(.bottom, 14)
            searchField
            filterHeader
            if showsResults {
                searchResults
            } else {
                idleContent
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(for: MediaDetailRoute.self) { route in
            SearchOpenedDetail(content: detail(route.item)) {
                isFocused = false
                guard saveSearchHistory else { return }
                if !trimmedQuery.isEmpty { recordQuery(query) }
                openedHistoryData = UXSearchHistory.encode(UXSearchHistory.recording(opened: route.item, in: recentOpens))
            }
        }
        .onAppear { UXSearchHistory.migrate() }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(UXColor.muted)
                .accessibilityHidden(true)
            TextField("Поиск по названию", text: $query,
                      prompt: Text("Фильмы, сериалы, аниме").foregroundStyle(UXColor.muted))
                .font(.subheadline)
                .foregroundStyle(UXColor.text)
                .tint(UXColor.accent)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($isFocused)
                .onSubmit { submit(query) }
                .accessibilityIdentifier("catalogSearchInput")
            if !query.isEmpty {
                Button {
                    query = ""
                    isFocused = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.footnote)
                        .foregroundStyle(UXColor.muted)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Очистить запрос")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, query.isEmpty ? 14 : 0)
        .frame(minHeight: 44)
        .background(UXColor.surface, in: .rect(cornerRadius: 12))
    }

    @ViewBuilder private var idleContent: some View {
        if saveSearchHistory {
            UXLibrarySectionHeader(title: "Недавние запросы") {
                if !recentQueries.isEmpty {
                    Button { queryHistoryData = Data() } label: { UXLibrarySectionAction("Очистить") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Очистить недавние запросы")
                }
            }
            .padding(.top, 22)

            if recentQueries.isEmpty {
                historyNote("История запросов пуста.")
            } else {
                UXGroup {
                    ForEach(Array(recentQueries.enumerated()), id: \.offset) { index, entry in
                        if index > 0 { UXRule() }
                        Button {
                            query = entry
                            submit(entry)
                        } label: {
                            UXLibraryRow(entry) {
                                Image(systemName: "clock").foregroundStyle(UXColor.text)
                            }
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) {
                                removeQuery(entry)
                            } label: {
                                Label("Удалить запрос", systemImage: "trash")
                            }
                        }
                        .accessibilityAction(named: Text("Удалить запрос")) { removeQuery(entry) }
                    }
                }
            }

            UXLibrarySectionHeader(title: "Недавно открытые") {
                if !recentOpens.isEmpty {
                    Button { openedHistoryData = Data() } label: { UXLibrarySectionAction("Очистить") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Очистить недавно открытые")
                }
            }
            .padding(.top, 22)

            if recentOpens.isEmpty {
                historyNote("Откройте произведение из поиска, чтобы оно появилось здесь.")
            } else {
                CatalogPosterGrid {
                    ForEach(recentOpens) { item in
                        resultLink(item) { PosterTile(item: item, artwork: artwork(item)) }
                    }
                }
            }
        }

        UXSectionTitle("Быстрый выбор")
            .padding(.top, 24)
            .padding(.bottom, 7)
        ScrollView(.horizontal) {
            HStack(spacing: 7) {
                ForEach([CatalogCategory.anime, .movies, .all]) { category in
                    Button {
                        isFocused = false
                        if let onBrowseCategory { onBrowseCategory(category) }
                        else { query = category.rawValue; submit(query) }
                    } label: {
                        quickChip(category.rawValue)
                    }
                    .buttonStyle(.plain)
                }
                ForEach(suggestions, id: \.self) { preset in
                    Button {
                        query = preset
                        submit(preset)
                    } label: {
                        quickChip(preset)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private var suggestions: [String] {
        let year = Calendar.current.component(.year, from: .now)
        return ["Фильмы \(year)", "Топ сериалов", "Новинки", "Marvel", "Детективы", "Фантастика"]
    }

    private var filterHeader: some View {
        let choices = trimmedQuery.isEmpty ? browseItems + (resultsQuery == "" ? results : [])
            : (resultsQuery == trimmedQuery ? results : [])
        return UXLibrarySectionHeader(title: showsResults ? "Результаты" : "По жанрам") {
            CatalogFiltersButton(filters: $filters, items: choices.filter(agePolicy.matches), identifier: "searchFilters",
                                 remoteScopes: remoteScopes.isEmpty ? nil : remoteScopes, taxonomies: taxonomies,
                                 allowsAgeRating: agePolicy.unknown != .only, alwaysVisible: true) {
                isFocused = false
            }
        }
        .padding(.top, 16)
        .padding(.bottom, 6)
    }

    @ViewBuilder private var searchResults: some View {
        let current = resultsQuery == trimmedQuery
        let busy = loading || !current
        let candidates = current ? results.filter(agePolicy.matches) : []
        let visible = filters.apply(to: candidates)
        let showRatings = filters.sortOrder == .rating || filters.rating != nil
        if !busy || !filters.isEmpty {
            CatalogFiltersSummary(filters: filters, count: visible.count, loading: busy)
        }

        if busy && visible.isEmpty {
            UXSkeleton(label: "Ищем в каталоге") {
                UXGroup {
                    ForEach(0..<5, id: \.self) { index in
                        if index > 0 { UXRule() }
                        UXLibraryRow("Название фильма", subtitle: "Фильм") {
                            UXSkeletonBlock(radius: 8).frame(width: 42, height: 63)
                        }
                        .redacted(reason: .placeholder)
                    }
                }
            }
        } else if candidates.isEmpty, let failure {
            UXLibraryEmpty("Не удалось загрузить результаты", subtitle: failure, symbol: "exclamationmark.triangle")
        } else if candidates.isEmpty && filters.hasFilters {
            CatalogFiltersEmpty { filters = CatalogFilters(sortOrder: filters.sortOrder) }
        } else if candidates.isEmpty {
            UXLibraryEmpty("Ничего не найдено",
                           subtitle: trimmedQuery.isEmpty ? "Попробуйте другие фильтры." : "Попробуйте другое название.",
                           symbol: "magnifyingglass")
        } else if visible.isEmpty {
            CatalogFiltersEmpty { filters = CatalogFilters(sortOrder: filters.sortOrder) }
        } else {
            UXGroup {
                LazyVStack(spacing: 0) {
                    ForEach(visible) { item in
                        if item.id != visible.first?.id { UXRule() }
                        resultLink(item) {
                            UXLibraryRow(item.title, subtitle: mediaSubtitle(item, includeKind: true, includeRating: showRatings)) {
                                LitePoster(address: item.poster, artwork: artwork(item))
                                    .frame(width: 42, height: 63)
                            }
                        }
                        .accessibilityIdentifier("catalogSearchResult-\(item.id)")
                    }
                }
            }
        }
    }

    private func resultLink<Label: View>(_ item: LibraryItem, @ViewBuilder label: () -> Label) -> some View {
        NavigationLink(value: MediaDetailRoute(item), label: label)
            .buttonStyle(.plain)
    }

    private func quickChip(_ title: String) -> some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(UXColor.text)
            .padding(.horizontal, 13)
            .padding(.vertical, 9)
            .background { RoundedRectangle(cornerRadius: 10).strokeBorder(UXColor.line) }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }

    private func historyNote(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(UXColor.muted)
            .padding(.top, 8)
    }

    private func removeQuery(_ entry: String) {
        queryHistoryData = UXSearchHistory.encode(recentQueries.filter { $0 != entry })
    }

    private func recordQuery(_ raw: String) {
        guard saveSearchHistory else { return }
        queryHistoryData = UXSearchHistory.encode(UXSearchHistory.recording(query: raw, in: recentQueries))
    }

    private func submit(_ raw: String) {
        isFocused = false
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        recordQuery(clean)
        onSubmitSearch(clean)
    }
}

private struct SearchOpenedDetail<Content: View>: View {
    let content: Content
    let didOpen: () -> Void
    @State private var recorded = false

    var body: some View {
        content.onAppear {
            guard !recorded else { return }
            recorded = true
            didOpen()
        }
    }
}

/// Respects RoutedNetworkCore split routing, unlike `AsyncImage`.
struct RoutedRemoteImage: View {
    let url: URL
    var contentMode: ContentMode = .fill
    var placeholderSymbol: String = "film"
    var pixels = 1_280

    @State private var xrayPort = XrayCoreService.shared.activeHTTPPort
    @State private var loadedURL: URL?
    @State private var loadedImage: UIImage?
    @State private var failed = false

    private struct LoadKey: Equatable {
        let url: URL
        let xrayPort: UInt16?
        let pixels: Int
    }

    var body: some View {
        Group {
            if loadedURL == url, let img = loadedImage {
                Image(uiImage: img).resizable().aspectRatio(contentMode: contentMode)
            } else {
                Image(systemName: failed ? "photo" : placeholderSymbol)
                    .font(.body)
                    .foregroundStyle(UXColor.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onReceive(XrayCoreService.shared.$activeHTTPPort) { if xrayPort != $0 { xrayPort = $0 } }
        .task(id: LoadKey(url: url, xrayPort: xrayPort, pixels: pixels)) {
            let image = await CatalogArtworkLoader.shared.image(at: url, pixels: pixels, routePort: xrayPort)
            guard !Task.isCancelled else { return }
            loadedURL = url
            loadedImage = image
            failed = image == nil
        }
    }
}

struct LitePoster: View {
    let address: String?
    let artwork: PersonalArtwork?

    init(address: String?, artwork: PersonalArtwork? = nil) {
        self.address = address
        self.artwork = artwork
    }

    var body: some View {
        CatalogArtwork(address: address, artwork: artwork, ratio: 2 / 3)
            .clipShape(.rect(cornerRadius: 9))
    }
}

struct CatalogArtwork: View {
    let address: String?
    let artwork: PersonalArtwork?
    let ratio: CGFloat
    @Environment(\.displayScale) private var displayScale
    @State private var authenticatedImage: AuthenticatedImage?

    private struct AuthenticatedImage {
        let identity: String
        let image: UIImage
    }

    private var personalArtwork: PersonalArtwork? {
        guard let artwork, !artwork.itemID.isEmpty else { return nil }
        return artwork
    }

    var body: some View {
        Rectangle()
            .fill(UXColor.surface)
            .aspectRatio(ratio, contentMode: .fit)
            .overlay {
                GeometryReader { bounds in
                    let demand = max(bounds.size.width, bounds.size.height) * displayScale
                    let pixels = [192, 384, 640, 1_280].first { CGFloat($0) >= demand } ?? 1_280
                    image(pixels: pixels)
                        .frame(width: bounds.size.width, height: bounds.size.height).clipped()
                        .task(id: personalArtwork.map { "\($0.identity):\(pixels)" }) {
                            guard let artwork = personalArtwork,
                                  let data = try? await artwork.source.artwork(for: artwork.itemID),
                                  !Task.isCancelled,
                                  let image = await CatalogArtworkLoader.decodePersonalArtwork(data, pixels: pixels),
                                  !Task.isCancelled else { return }
                            authenticatedImage = AuthenticatedImage(identity: artwork.identity, image: image)
                        }
                }
            }
            .accessibilityHidden(true)
    }

    @ViewBuilder private func image(pixels: Int) -> some View {
        if let personalArtwork {
            if let authenticatedImage, authenticatedImage.identity == personalArtwork.identity {
                Image(uiImage: authenticatedImage.image).resizable().scaledToFill()
            } else {
                placeholder
            }
        } else if let url = address.flatMap(httpsURL) {
            RoutedRemoteImage(url: url, pixels: pixels)
        } else {
            placeholder
        }
    }

    private var placeholder: some View {
        Image(systemName: "film").font(.body).foregroundStyle(UXColor.muted)
    }
}

struct PersonalArtwork {
    let source: PersonalLibrarySource
    let itemID: String
    var identity: String { "\(source.connection.id.uuidString):\(itemID)" }
}

struct CatalogPosterGrid<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ViewBuilder let content: () -> Content

    private var columns: [GridItem] {
        let count = dynamicTypeSize >= .accessibility3 ? 1 : dynamicTypeSize.isAccessibilitySize ? 2 : 3
        return Array(repeating: GridItem(.flexible(minimum: 0), spacing: 10, alignment: .top), count: count)
    }

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 15, content: content)
    }
}

struct PosterTile: View {
    let item: LibraryItem
    var artwork: PersonalArtwork? = nil
    var progress: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            LitePoster(address: item.poster, artwork: artwork)
                .overlay(alignment: .topTrailing) {
                    if let rating = CatalogFilters.validRating(item) {
                        Text(rating.formatted(.number.precision(.fractionLength(1))))
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.8), in: .rect(cornerRadius: 5))
                            .foregroundStyle(.yellow)
                            .padding(4)
                            .accessibilityHidden(true)
                    }
                }
                .overlay(alignment: .bottom) {
                    if let progress, progress > 0 {
                        UXLibraryProgress(fraction: progress, decorative: true)
                            .padding(.horizontal, 4)
                            .padding(.bottom, 1)
                    }
                }
            Text(item.title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(UXColor.text)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            let subtitle = mediaSubtitle(item)
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(UXColor.muted)
                    .lineLimit(1)
            }
        }
        .multilineTextAlignment(.leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(ratingAccessibilityValue(item))
    }
}

struct CatalogContinueHero: View {
    let record: WatchRecord
    let item: LibraryItem
    let artwork: PersonalArtwork?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(spacing: 0) {
            CatalogArtwork(address: item.backdrop ?? item.poster, artwork: artwork, ratio: 25 / 16)
                .overlay(alignment: .bottomLeading) {
                    if !dynamicTypeSize.isAccessibilitySize {
                        LinearGradient(stops: [.init(color: .clear, location: 0.28), .init(color: .black.opacity(0.94), location: 1)],
                                       startPoint: .top, endPoint: .bottom)
                            .overlay(alignment: .bottomLeading) {
                                callout(titleColor: .white, mutedColor: Color.white.opacity(0.87))
                                    .padding(15)
                            }
                    }
                }
            if dynamicTypeSize.isAccessibilitySize {
                callout(titleColor: UXColor.text, mutedColor: UXColor.muted)
                    .padding(14)
            }
        }
        .background(UXColor.surface)
        .clipShape(.rect(cornerRadius: 16))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(record.fraction.formatted(.percent.precision(.fractionLength(0))))
    }

    private func callout(titleColor: Color, mutedColor: Color) -> some View {
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Продолжить просмотр")
                    .font(.caption2.weight(.bold))
                    .tracking(0.7)
                    .textCase(.uppercase)
                    .foregroundStyle(mutedColor)
                Text(item.title)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(titleColor)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                Text(record.displayEpisodeLabel ?? "\(uxWatchTimestamp(record.seconds)) просмотрено")
                    .font(.caption)
                    .foregroundStyle(mutedColor)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            if !dynamicTypeSize.isAccessibilitySize {
                Image(systemName: "play.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.black)
                    .frame(width: 44, height: 44)
                    .background(.white, in: Circle())
                    .accessibilityHidden(true)
            }
        }
    }
}

func mediaSubtitle(_ item: LibraryItem, includeKind: Bool = false, includeRating: Bool = false) -> String {
    let year = CatalogFilters.validYear(item)?.formatted(.number.grouping(.never))
    let kind: String? = if year != nil && !includeKind {
        nil
    } else if item.anime == true {
        "Аниме"
    } else {
        switch item.kind {
        case .movie: "Фильм"
        case .series: "Сериал"
        case .special: "Спецвыпуск"
        case nil: nil
        }
    }
    let rating = includeRating ? CatalogFilters.validRating(item)?.formatted(.number.precision(.fractionLength(1))) : nil
    return [year, kind, rating.map { "Оценка \($0)" }].compactMap { $0 }.joined(separator: " · ")
}

private func ratingAccessibilityValue(_ item: LibraryItem) -> Text {
    guard let rating = CatalogFilters.validRating(item) else { return Text("") }
    return Text("Оценка \(rating.formatted(.number.precision(.fractionLength(1)))) из 10")
}
