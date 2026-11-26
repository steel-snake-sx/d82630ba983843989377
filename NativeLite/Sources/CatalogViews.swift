import SwiftUI
import UIKit

enum CatalogCategory: String, CaseIterable, Identifiable {
    case all = "В тренде"
    case movies = "Фильмы"
    case series = "Сериалы"
    case anime = "Аниме"
    case archive = "Архив"

    var id: Self { self }

    func includes(_ item: LibraryItem) -> Bool {
        switch self {
        case .all: return true
        case .movies: return item.kind == .movie
        case .series: return item.kind == .series
        case .anime: return item.anime == true
        case .archive: return PublicMediaSource.handles(item.id)
        }
    }
}

struct CategoryChips: View {
    @Binding var category: CatalogCategory

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(CatalogCategory.allCases) { choice in
                    Button { category = choice } label: {
                        Text(choice.rawValue)
                            .font(.subheadline.bold())
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(category == choice ? Color.blue : Color(uiColor: .secondarySystemBackground))
                            .foregroundStyle(category == choice ? Color.white : Color.primary)
                            .cornerRadius(18)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(category == choice ? .isSelected : [])
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .background(Color(uiColor: .systemBackground))
    }
}

/// Native 3-column poster catalog matching original iLampa's `CatalogView`.
struct LiteCatalogScreen<Detail: View>: View {
    let items: [LibraryItem]
    let itemsQuery: String?
    let loading: Bool
    let messages: [String]
    @Binding var query: String
    @Binding var category: CatalogCategory
    let artwork: (LibraryItem) -> PersonalArtwork?
    let onReload: () -> Void
    let onSearchSubmit: (String) -> Void
    let detail: (LibraryItem) -> Detail

    @FocusState private var searchFocused: Bool
    @State private var homeItems: [LibraryItem] = []

    init(items: [LibraryItem], itemsQuery: String?, loading: Bool, messages: [String],
         query: Binding<String>, category: Binding<CatalogCategory>,
         artwork: @escaping (LibraryItem) -> PersonalArtwork?,
         onReload: @escaping () -> Void,
         onSearchSubmit: @escaping (String) -> Void = { _ in },
         @ViewBuilder detail: @escaping (LibraryItem) -> Detail) {
        self.items = items
        self.itemsQuery = itemsQuery
        self.loading = loading
        self.messages = messages
        _query = query
        _category = category
        self.artwork = artwork
        self.onReload = onReload
        self.onSearchSubmit = onSearchSubmit
        self.detail = detail
    }

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        VStack(spacing: 0) {
            // Search bar matching original iLampa CatalogView
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Поиск фильмов, сериалов, аниме…", text: $query)
                    .focused($searchFocused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .onSubmit {
                        let submitted = query.trimmingCharacters(in: .whitespacesAndNewlines)
                        searchFocused = false
                        if !submitted.isEmpty { onSearchSubmit(submitted) }
                    }
                    .accessibilityIdentifier("catalogSearchEntry")
                if !query.isEmpty {
                    Button {
                        query = ""
                        searchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Очистить запрос")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 16)
            .padding(.vertical, 6)

            CategoryChips(category: $category)
            Divider()

            let visible = homeItems.filter(category.includes)
            ScrollView {
                if loading && visible.isEmpty {
                    ProgressView("Загрузка каталога…")
                        .frame(maxWidth: .infinity)
                        .padding(.top, 48)
                } else if visible.isEmpty {
                    ContentUnavailableView(
                        category == .all ? "Каталог пуст" : "Нет материалов в этой категории",
                        systemImage: "film.stack",
                        description: Text("Потяните вниз для обновления или выберите другую категорию.")
                    )
                    .padding(.top, 40)
                } else {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(visible) { item in
                            NavigationLink { detail(item) } label: {
                                PosterTile(item: item, artwork: artwork(item))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(16)
                }
            }
            .refreshable { await MainActor.run { onReload() } }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .navigationTitle("Каталог")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { searchFocused = true } label: {
                    Image(systemName: "magnifyingglass")
                }
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Готово") { searchFocused = false }
            }
        }
        .onChange(of: items, initial: true) { _, published in
            if itemsQuery == "" { homeItems = published }
        }
        .onChange(of: itemsQuery) { _, tag in
            if tag == "" { homeItems = items }
        }
    }
}

/// Dedicated Search tab matching original iLampa's `SearchView`.
struct LiteSearchScreen<Detail: View>: View {
    @Binding var query: String
    let results: [LibraryItem]
    let resultsQuery: String?
    let loading: Bool
    let artwork: (LibraryItem) -> PersonalArtwork?
    let onSubmitSearch: (String) -> Void
    let detail: (LibraryItem) -> Detail

    @AppStorage("save_search_history") private var saveSearchHistory = true
    @FocusState private var isFocused: Bool
    @State private var recentSearches: [String] = UserDefaults.standard.stringArray(forKey: "ilampa_recent_searches") ?? []

    private let suggestions = [
        "Фильмы 2026", "Топ сериалов", "Новинки", "Marvel", "Аниме", "Детективы", "Фантастика"
    ]

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Фильмы, сериалы, аниме...", text: $query)
                    .textInputAutocapitalization(.sentences)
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
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            if !trimmedQuery.isEmpty {
                if loading && results.isEmpty {
                    ProgressView("Ищем в каталоге…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if results.isEmpty && resultsQuery == trimmedQuery {
                    ContentUnavailableView("Ничего не найдено", systemImage: "magnifyingglass",
                                           description: Text("Попробуйте другое название."))
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 14) {
                            ForEach(results) { item in
                                NavigationLink { detail(item) } label: {
                                    PosterTile(item: item, artwork: artwork(item))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(16)
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
            } else {
                List {
                    Section("Быстрый выбор") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(suggestions, id: \.self) { chip in
                                    Button {
                                        query = chip
                                        submit(chip)
                                    } label: {
                                        Text(chip)
                                            .font(.subheadline)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 6)
                                            .background(Color(uiColor: .secondarySystemBackground))
                                            .foregroundStyle(.primary)
                                            .cornerRadius(16)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                    }

                    Section("История поиска") {
                        Toggle("Сохранять запросы", isOn: $saveSearchHistory)
                        if saveSearchHistory && !recentSearches.isEmpty {
                            ForEach(recentSearches, id: \.self) { item in
                                Button {
                                    query = item
                                    submit(item)
                                } label: {
                                    HStack {
                                        Image(systemName: "clock").foregroundStyle(.secondary)
                                        Text(item).foregroundStyle(.primary)
                                        Spacer()
                                        Image(systemName: "arrow.up.left").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .onDelete { offsets in
                                recentSearches.remove(atOffsets: offsets)
                                UserDefaults.standard.set(recentSearches, forKey: "ilampa_recent_searches")
                            }
                            Button("Очистить историю поиска", role: .destructive) {
                                recentSearches.removeAll()
                                UserDefaults.standard.removeObject(forKey: "ilampa_recent_searches")
                            }
                        }
                    }
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("Поиск")
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Готово") { isFocused = false }
            }
        }
    }

    private func submit(_ raw: String) {
        isFocused = false
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if saveSearchHistory {
            recentSearches.removeAll { $0 == clean }
            recentSearches.insert(clean, at: 0)
            if recentSearches.count > 12 { recentSearches.removeLast() }
            UserDefaults.standard.set(recentSearches, forKey: "ilampa_recent_searches")
        }
        onSubmitSearch(clean)
    }
}

/// Native "Моё" screen matching original iLampa's `MyLibraryView`.
struct LiteMyLibraryScreen<Detail: View>: View {
    let saved: [LibraryItem]
    let history: [WatchRecord]
    let artwork: (LibraryItem) -> PersonalArtwork?
    let removeSaved: (IndexSet) -> Void
    let removeHistory: (IndexSet) -> Void
    let clearHistory: () -> Void
    let playOffline: (DownloadItem) -> Void
    let detail: (LibraryItem, String?) -> Detail

    @ObservedObject private var downloads = DownloadManager.shared
    @State private var showClearAlert = false

    private var downloadsSubtitle: String {
        let completed = downloads.completedCount
        if completed == 0 && downloads.activeCount == 0 {
            return "Офлайн-медиатека"
        }
        let totalBytes = downloads.items
            .filter { $0.status == .completed }
            .reduce(0) { $0 + $1.bytesDownloaded }
        return "Скачано: \(completed) · \(StorageManager.formatBytes(totalBytes))"
    }

    init(saved: [LibraryItem], history: [WatchRecord], artwork: @escaping (LibraryItem) -> PersonalArtwork?,
         removeSaved: @escaping (IndexSet) -> Void, removeHistory: @escaping (IndexSet) -> Void,
         clearHistory: @escaping () -> Void = {},
         playOffline: @escaping (DownloadItem) -> Void = { _ in },
         @ViewBuilder detail: @escaping (LibraryItem, String?) -> Detail) {
        self.saved = saved
        self.history = history
        self.artwork = artwork
        self.removeSaved = removeSaved
        self.removeHistory = removeHistory
        self.clearHistory = clearHistory
        self.playOffline = playOffline
        self.detail = detail
    }

    var body: some View {
        List {
            Section {
                NavigationLink {
                    DownloadsView(history: history, playOffline: playOffline)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Загрузки")
                                .font(.headline)
                                .foregroundStyle(.primary)
                            Text(downloadsSubtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if downloads.activeCount > 0 {
                            Text("\(downloads.activeCount) акт.")
                                .font(.caption.monospacedDigit().bold())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.blue.opacity(0.14), in: Capsule())
                                .foregroundStyle(.blue)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            let resumable = history.filter(\.canResume)
            if !resumable.isEmpty {
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 14) {
                            ForEach(resumable) { record in
                                NavigationLink { detail(record.item, record.episodeID) } label: {
                                    ContinueTile(record: record, artwork: artwork(record.item))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                } header: {
                    Label("Продолжить просмотр", systemImage: "play.circle.fill")
                }
            }

            Section {
                if saved.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "bookmark").font(.title2).foregroundStyle(.secondary)
                        Text("В избранном пока ничего нет").font(.subheadline).foregroundStyle(.secondary)
                        Text("Нажмите значок закладки на странице фильма или сериала.")
                            .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                } else {
                    ForEach(saved) { item in
                        NavigationLink { detail(item, nil) } label: {
                            CatalogMediaRow(item: item, artwork: artwork(item))
                        }
                    }
                    .onDelete(perform: removeSaved)
                }
            } header: {
                Label("Избранное и закладки", systemImage: "bookmark.fill")
            }

            Section {
                if history.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "clock.arrow.circlepath").font(.title2).foregroundStyle(.secondary)
                        Text("История просмотров пуста").font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                } else {
                    ForEach(history) { record in
                        NavigationLink { detail(record.item, record.episodeID) } label: {
                            CatalogMediaRow(item: record.item, artwork: artwork(record.item),
                                            subtitle: record.episodeLabel, progress: record.canResume ? record.fraction : nil)
                        }
                    }
                    .onDelete(perform: removeHistory)
                }
            } header: {
                HStack {
                    Label("История просмотров", systemImage: "clock.arrow.circlepath")
                    Spacer()
                    if !history.isEmpty {
                        Button("Очистить") { showClearAlert = true }
                            .font(.caption)
                    }
                }
            }
        }
        .navigationTitle("Моё")
        .alert("Очистить историю?", isPresented: $showClearAlert) {
            Button("Очистить", role: .destructive) { clearHistory() }
            Button("Отмена", role: .cancel) {}
        }
    }
}

private final class RoutedImageCache: @unchecked Sendable {
    static let shared = RoutedImageCache()
    private let cache: NSCache<NSURL, UIImage> = {
        let c = NSCache<NSURL, UIImage>()
        c.countLimit = 350
        c.totalCostLimit = 64 * 1024 * 1024
        return c
    }()

    func image(for url: URL) -> UIImage? {
        cache.object(forKey: url as NSURL)
    }

    func store(_ image: UIImage, for url: URL, byteCount: Int) {
        cache.setObject(image, forKey: url as NSURL, cost: byteCount)
    }
}

/// Poster/backdrop image loader that respects `RoutedNetworkCore` split routing (Direct / Xray / DoH)
/// instead of `SwiftUI.AsyncImage` (`URLSession.shared`).
struct RoutedRemoteImage: View {
    let url: URL
    var contentMode: ContentMode = .fill
    var placeholderSymbol: String = "film"

    @ObservedObject private var xray = XrayCoreService.shared
    @State private var loadedImage: UIImage?
    @State private var failed = false

    private struct LoadKey: Equatable {
        let url: URL
        let xrayPort: UInt16?
    }

    var body: some View {
        Group {
            if let img = loadedImage ?? RoutedImageCache.shared.image(for: url) {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                Image(systemName: failed ? "photo" : placeholderSymbol)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: LoadKey(url: url, xrayPort: xray.activeHTTPPort)) {
            if let cached = RoutedImageCache.shared.image(for: url) {
                loadedImage = cached
                failed = false
                return
            }
            failed = false
            var req = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 10)
            req.httpShouldHandleCookies = false
            req.setValue("image/webp,image/png,image/jpeg,*/*;q=0.8", forHTTPHeaderField: "Accept")
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
            do {
                let (data, resp) = try await RoutedNetworkCore.shared.routedResponse(for: req, sourceHint: "Постер")
                guard !Task.isCancelled,
                      let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                      let uiImage = UIImage(data: data) else {
                    failed = true
                    return
                }
                RoutedImageCache.shared.store(uiImage, for: url, byteCount: data.count)
                loadedImage = uiImage
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
            }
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
            .clipShape(.rect(cornerRadius: 8))
    }
}

private struct CatalogArtwork: View {
    let address: String?
    let artwork: PersonalArtwork?
    let ratio: CGFloat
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
            .fill(Color(uiColor: .secondarySystemBackground))
            .aspectRatio(ratio, contentMode: .fit)
            .overlay {
                GeometryReader { bounds in
                    image
                        .frame(width: bounds.size.width, height: bounds.size.height)
                        .clipped()
                }
            }
            .accessibilityHidden(true)
            .task(id: personalArtwork?.identity) {
                authenticatedImage = nil
                guard let artwork = personalArtwork,
                      let data = try? await artwork.source.artwork(for: artwork.itemID),
                      !Task.isCancelled, let image = UIImage(data: data) else { return }
                authenticatedImage = AuthenticatedImage(identity: artwork.identity, image: image)
            }
    }

    @ViewBuilder private var image: some View {
        if let personalArtwork {
            if let authenticatedImage, authenticatedImage.identity == personalArtwork.identity {
                Image(uiImage: authenticatedImage.image).resizable().scaledToFill()
            } else {
                placeholder("film")
            }
        } else if let url = address.flatMap(httpsURL) {
            RoutedRemoteImage(url: url, contentMode: .fill, placeholderSymbol: "film")
        } else {
            placeholder("film")
        }
    }

    private func placeholder(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.body).foregroundStyle(.secondary)
    }
}

struct PersonalArtwork {
    let source: PersonalLibrarySource
    let itemID: String
    var identity: String { "\(source.connection.id.uuidString):\(itemID)" }
}

/// Poster card matching original iLampa's `CatalogView` card layout (2:3 poster, yellow rating pill, caption bold title, year).
struct PosterTile: View {
    let item: LibraryItem
    var artwork: PersonalArtwork? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LitePoster(address: item.poster, artwork: artwork)
                .overlay(alignment: .topTrailing) {
                    if let rating = validRating(item) {
                        Text(rating.formatted(.number.precision(.fractionLength(1))))
                            .font(.caption2.bold())
                            .monospacedDigit()
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.75))
                            .foregroundStyle(.yellow)
                            .cornerRadius(4)
                            .padding(4)
                            .accessibilityHidden(true)
                    }
                }
            Text(item.title)
                .font(.caption.bold())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(mediaSubtitle(item))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(ratingAccessibilityValue(item))
    }
}

private struct CatalogMediaRow: View {
    let item: LibraryItem
    let artwork: PersonalArtwork?
    var subtitle: String? = nil
    var progress: Double? = nil

    var body: some View {
        HStack(spacing: 12) {
            LitePoster(address: item.poster, artwork: artwork).frame(width: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).font(.body.bold()).foregroundStyle(.primary).lineLimit(1)
                HStack(spacing: 6) {
                    Text(subtitle ?? mediaSubtitle(item)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if let rating = validRating(item) {
                        Text("•").foregroundStyle(.secondary)
                        Text("★ \(rating.formatted(.number.precision(.fractionLength(1))))")
                            .font(.caption.bold())
                            .foregroundStyle(.yellow)
                    }
                }
                if let progress {
                    ProgressView(value: progress).tint(.blue).accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
    }
}

private func mediaSubtitle(_ item: LibraryItem) -> String {
    if let year = item.year {
        return year.formatted(.number.grouping(.never))
    }
    if item.anime == true { return "Аниме" }
    switch item.kind {
    case .movie: return "Фильм"
    case .series: return "Сериал"
    case .special: return "Спецвыпуск"
    case nil: return ""
    }
}

private func validRating(_ item: LibraryItem) -> Double? {
    guard let rating = item.rating, rating.isFinite, (0.01...10).contains(rating) else { return nil }
    return rating
}

private func ratingAccessibilityValue(_ item: LibraryItem) -> Text {
    guard let rating = validRating(item) else { return Text("") }
    return Text("Оценка \(rating.formatted(.number.precision(.fractionLength(1)))) из 10")
}

struct ContinueTile: View {
    let record: WatchRecord
    var artwork: PersonalArtwork? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                CatalogArtwork(address: record.item.backdrop ?? record.item.poster, artwork: artwork, ratio: 16 / 9)
                    .frame(width: 160, height: 95)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(Color.black.opacity(0.25).clipShape(RoundedRectangle(cornerRadius: 10)))

                Image(systemName: "play.circle.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(.white.opacity(0.9))

                VStack {
                    Spacer()
                    ProgressView(value: record.fraction)
                        .tint(.blue)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 6)
                }
            }
            .frame(width: 160, height: 95)

            Text(record.item.title)
                .font(.caption.bold())
                .lineLimit(1)
                .frame(width: 160, alignment: .leading)

            HStack {
                Text(record.episodeLabel ?? "Продолжить")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text(record.fraction.formatted(.percent.precision(.fractionLength(0))))
                    .font(.caption2)
                    .foregroundStyle(.blue)
            }
            .frame(width: 160)
        }
    }
}
