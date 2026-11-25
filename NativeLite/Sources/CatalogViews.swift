import SwiftUI
import UIKit

private enum CatalogPalette {
    static var page: Color { Color(uiColor: .systemGroupedBackground) }
    static var surface: Color { Color(uiColor: .secondarySystemGroupedBackground) }
    static var field: Color { Color(uiColor: .tertiarySystemFill) }
    static var outline: Color { Color(uiColor: .separator) }
}

enum CatalogCategory: String, CaseIterable, Identifiable {
    case all = "Все"
    case movies = "Фильмы"
    case series = "Сериалы"
    case anime = "Аниме"
    case archive = "Архивные фильмы"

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
                            .font(.subheadline.weight(.semibold))
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .foregroundStyle(category == choice ? Color.accentColor : Color.primary)
                            .background(category == choice ? Color.accentColor.opacity(0.14) : CatalogPalette.field,
                                         in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(category == choice ? .isSelected : [])
                }
            }
            .padding(.horizontal, 16)
        }
    }
}

/// The query tag is that of the published items, not the current text field.
/// Lite owns provider requests/debouncing; this view only presents their state.
struct LiteCatalogScreen<Detail: View>: View {
    let items: [LibraryItem]
    let itemsQuery: String?
    let loading: Bool
    let messages: [String]
    @Binding var query: String
    @Binding var category: CatalogCategory
    let artwork: (LibraryItem) -> PersonalArtwork?
    let onReload: () -> Void
    let detail: (LibraryItem) -> Detail

    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .subheadline) private var tileWidth: CGFloat = 100
    @FocusState private var searchFocused: Bool
    @State private var searchActive = false
    @State private var homeItems: [LibraryItem] = []

    init(items: [LibraryItem], itemsQuery: String?, loading: Bool, messages: [String],
         query: Binding<String>, category: Binding<CatalogCategory>,
         artwork: @escaping (LibraryItem) -> PersonalArtwork?, onReload: @escaping () -> Void,
         @ViewBuilder detail: @escaping (LibraryItem) -> Detail) {
        self.items = items
        self.itemsQuery = itemsQuery
        self.loading = loading
        self.messages = messages
        _query = query
        _category = category
        self.artwork = artwork
        self.onReload = onReload
        self.detail = detail
    }

    private var searchQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isSearching: Bool { searchActive || !searchQuery.isEmpty }
    private var columns: [GridItem] {
        if typeSize.isAccessibilitySize { return [GridItem(.flexible(), alignment: .top)] }
        return [GridItem(.adaptive(minimum: tileWidth), spacing: 10, alignment: .top)]
    }

    var body: some View {
        VStack(spacing: 0) {
            searchField
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 10)
                .frame(maxWidth: 840)

            // Keep the home scroll view mounted while the search surface is open.
            ZStack(alignment: .top) {
                browse
                    .opacity(isSearching ? 0 : 1)
                    .allowsHitTesting(!isSearching)
                    .accessibilityHidden(isSearching)
                if isSearching { searchResults }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(CatalogPalette.page.ignoresSafeArea())
        .navigationTitle("Каталог")
        .navigationBarTitleDisplayMode(isSearching ? .inline : .large)
        .toolbar(isSearching ? .hidden : .automatic, for: .tabBar)
        .toolbar {
            if isSearching {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Готово") { searchFocused = false }
                }
            }
        }
        .onChange(of: searchFocused) { _, focused in
            if focused { searchActive = true }
        }
        .onChange(of: items, initial: true) { _, published in
            if itemsQuery == "" { homeItems = published }
        }
        .onChange(of: itemsQuery) { _, tag in
            if tag == "" { homeItems = items }
        }
    }

    private var searchField: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 2))
            : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                    .onTapGesture { searchFocused = true }
                TextField("Найти фильм, сериал или аниме", text: $query)
                    .accessibilityLabel("Поиск по каталогу")
                    .accessibilityIdentifier("catalogSearchEntry")
                    .focused($searchFocused)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit { searchFocused = false }
                    .frame(minHeight: 44)
                if !query.isEmpty {
                    Button {
                        query = ""
                        searchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Очистить запрос")
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, query.isEmpty ? 12 : 0)
            .background(CatalogPalette.field, in: RoundedRectangle(cornerRadius: 12))

            if isSearching {
                Button {
                    searchFocused = false
                    searchActive = false
                    query = ""
                } label: {
                    Text("Отмена")
                        .font(.subheadline.weight(.semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
            }
        }
    }

    private var browse: some View {
        let visible = homeItems.filter(category.includes)
        let openMovies = category == .all ? visible.filter { OpenCinemaSource.handles($0.id) } : []
        let openMovieIDs = Set(openMovies.map(\.id))
        let catalog = visible.filter { !openMovieIDs.contains($0.id) }
        let featured = category == .all ? catalog.first(where: hasArtwork) : nil
        let posters = catalog.filter { $0.id != featured?.id }
        return ScrollViewReader { scroll in
            VStack(spacing: 0) {
                CategoryChips(category: $category)
                    .frame(maxWidth: 840)
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Color.clear.frame(height: 0).id("catalog-top").accessibilityHidden(true)
                        if itemsQuery == "", !loading, !messages.isEmpty {
                            sourceNotice
                        }
                        if let featured {
                            NavigationLink { detail(featured) } label: {
                                CatalogFeature(item: featured, artwork: artwork(featured))
                            }
                            .buttonStyle(.plain)
                        }
                        if !openMovies.isEmpty {
                            openCinemaShelf(openMovies)
                        }
                        if !posters.isEmpty {
                            Text(category == .all ? "В каталоге" : category.rawValue)
                                .font(.title2.bold())
                                .accessibilityAddTraits(.isHeader)
                            LazyVGrid(columns: columns, alignment: .leading, spacing: 18) {
                                ForEach(posters) { item in
                                    posterLink(item)
                                }
                            }
                        }
                        if loading && itemsQuery == "" && !visible.isEmpty {
                            loadingIndicator("Обновление каталога…")
                        } else if visible.isEmpty {
                            if loading || itemsQuery != "" {
                                loadingIndicator("Загрузка каталога…")
                            } else {
                                ContentUnavailableView(
                                    category == .all ? "Каталог пуст" : "Нет материалов в этой категории",
                                    systemImage: "film.stack",
                                    description: Text(category == .all
                                        ? "Проверьте подключённые источники."
                                        : "Выберите другую категорию.")
                                )
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 24)
                    .frame(maxWidth: 840)
                    .frame(maxWidth: .infinity)
                }
                .refreshable { await MainActor.run { onReload() } }
                .onChange(of: category) { _, _ in scroll.scrollTo("catalog-top", anchor: .top) }
            }
        }
    }

    private func openCinemaShelf(_ movies: [LibraryItem]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Смотреть без аккаунта")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            Text("Открытые фильмы Blender")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            if typeSize.isAccessibilitySize {
                ForEach(movies) { item in
                    NavigationLink { detail(item) } label: {
                        CatalogMediaRow(item: item, artwork: artwork(item), showsChevron: true)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 10) {
                        ForEach(movies) { item in
                            posterLink(item).frame(width: min(tileWidth + 8, 150))
                        }
                    }
                    .padding(.bottom, 4)
                }
            }
        }
    }

    private func posterLink(_ item: LibraryItem) -> some View {
        NavigationLink { detail(item) } label: {
            PosterTile(item: item, artwork: artwork(item))
        }
        .buttonStyle(.plain)
    }

    private var searchResults: some View {
        let matches = itemsQuery == searchQuery
        let results = matches ? items : []
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if searchQuery.isEmpty {
                    ContentUnavailableView("Поиск по каталогу", systemImage: "magnifyingglass",
                                           description: Text("Введите название фильма, сериала или аниме."))
                } else {
                    if matches, !loading, !messages.isEmpty { sourceNotice }
                    if !results.isEmpty {
                        Text("Результаты поиска")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .textCase(.uppercase)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(results) { item in
                            NavigationLink { detail(item) } label: {
                                CatalogMediaRow(item: item, artwork: artwork(item), showsChevron: true)
                            }
                            .buttonStyle(.plain)
                            Divider().accessibilityHidden(true)
                        }
                        if loading { loadingIndicator("Поиск продолжается…") }
                    } else if loading || !matches {
                        loadingIndicator("Ищем в каталоге…")
                    } else if messages.isEmpty {
                        ContentUnavailableView("Ничего не найдено", systemImage: "magnifyingglass",
                                               description: Text("Попробуйте другое название."))
                    } else {
                        ContentUnavailableView("Нет результатов от доступных источников", systemImage: "magnifyingglass",
                                               description: Text("Некоторые источники не ответили. Повторите поиск или измените запрос."))
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.top)
        .scrollDismissesKeyboard(.interactively)
    }

    private var sourceNotice: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(messages.indices, id: \.self) { index in
                    Text(messages[index]).font(.footnote).foregroundStyle(.secondary)
                }
                Button("Повторить", action: onReload)
                    .frame(minHeight: 44)
            }
            .padding(.top, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Не все источники ответили", systemImage: "wifi.exclamationmark")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .frame(minHeight: 44)
        }
        .padding(.horizontal, 12)
        .background(CatalogPalette.surface, in: RoundedRectangle(cornerRadius: 12))
    }

    private func loadingIndicator(_ title: LocalizedStringKey) -> some View {
        ProgressView(title)
            .font(.subheadline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
    }

    private func hasArtwork(_ item: LibraryItem) -> Bool {
        item.poster.flatMap(httpsURL) != nil || (item.personal != nil && artwork(item) != nil)
    }
}

struct LiteMyLibraryScreen<Detail: View>: View {
    let saved: [LibraryItem]
    let history: [WatchRecord]
    let artwork: (LibraryItem) -> PersonalArtwork?
    let removeSaved: (IndexSet) -> Void
    let removeHistory: (IndexSet) -> Void
    let detail: (LibraryItem, String?) -> Detail

    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var selection: LibrarySection = .resume

    init(saved: [LibraryItem], history: [WatchRecord], artwork: @escaping (LibraryItem) -> PersonalArtwork?,
         removeSaved: @escaping (IndexSet) -> Void, removeHistory: @escaping (IndexSet) -> Void,
         @ViewBuilder detail: @escaping (LibraryItem, String?) -> Detail) {
        self.saved = saved
        self.history = history
        self.artwork = artwork
        self.removeSaved = removeSaved
        self.removeHistory = removeHistory
        self.detail = detail
    }

    private enum LibrarySection: String, CaseIterable, Identifiable {
        case resume = "Продолжить"
        case saved = "Сохранено"
        case history = "История"

        var id: Self { self }
    }

    var body: some View {
        VStack(spacing: 0) {
            if typeSize.isAccessibilitySize {
                sectionPicker.pickerStyle(.menu)
            } else {
                sectionPicker.pickerStyle(.segmented)
            }
            List {
                switch selection {
                case .resume:
                    let resumable = history.filter(\.canResume)
                    if resumable.isEmpty {
                        emptyState("Пока нечего продолжить", symbol: "play.circle",
                                   hint: "Здесь появятся фильмы и серии, просмотр которых вы не закончили.")
                    } else {
                        ForEach(resumable) { record in historyLink(record, showProgress: true) }
                    }
                case .saved:
                    if saved.isEmpty {
                        emptyState("В избранном пока ничего нет", symbol: "bookmark",
                                   hint: "Откройте карточку в каталоге и добавьте её в свой список.")
                    } else {
                        ForEach(saved) { item in
                            NavigationLink { detail(item, nil) } label: {
                                CatalogMediaRow(item: item, artwork: artwork(item))
                            }
                        }
                        .onDelete(perform: removeSaved)
                    }
                case .history:
                    if history.isEmpty {
                        emptyState("История просмотров пуста", symbol: "clock",
                                   hint: "Здесь сохраняется история фильмов и серий, которые вы смотрели.")
                    } else {
                        ForEach(history) { record in historyLink(record, showProgress: false) }
                            .onDelete(perform: removeHistory)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .id(selection)
        }
        .background(CatalogPalette.page.ignoresSafeArea())
        .navigationTitle("Моё")
        .navigationBarTitleDisplayMode(.large)
    }

    private var sectionPicker: some View {
        Picker("Раздел медиатеки", selection: $selection) {
            ForEach(LibrarySection.allCases) { section in Text(section.rawValue).tag(section) }
        }
        .frame(minHeight: 44)
        .padding(.horizontal, 16)
        .padding(.top, 6)
    }

    private func historyLink(_ record: WatchRecord, showProgress: Bool) -> some View {
        NavigationLink { detail(record.item, record.episodeID) } label: {
            CatalogMediaRow(item: record.item, artwork: artwork(record.item),
                            subtitle: record.episodeLabel, progress: showProgress ? record.fraction : nil)
        }
    }

    private func emptyState(_ title: LocalizedStringKey, symbol: String, hint: LocalizedStringKey) -> some View {
        ContentUnavailableView(title, systemImage: symbol, description: Text(hint))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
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
            .fill(CatalogPalette.field)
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
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image): image.resizable().scaledToFill()
                case .failure: placeholder("photo")
                default: placeholder("film")
                }
            }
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
                            .foregroundStyle(.yellow)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 3)
                            .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 4))
                            .padding(4)
                            .accessibilityHidden(true)
                    }
                }
            Text(item.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2, reservesSpace: true)
            Text(mediaSubtitle(item)).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(ratingAccessibilityValue(item))
    }
}

private struct CatalogFeature: View {
    let item: LibraryItem
    let artwork: PersonalArtwork?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CatalogArtwork(address: item.poster, artwork: artwork, ratio: 16 / 9)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title).font(.title2.bold()).foregroundStyle(.primary)
                    Text(featureSubtitle).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.tint)
                    .frame(width: 44, height: 44)
                    .background(Color.accentColor.opacity(0.14), in: Circle())
                    .accessibilityHidden(true)
            }
            .padding(14)
        }
        .background(CatalogPalette.surface)
        .clipShape(.rect(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14).strokeBorder(CatalogPalette.outline, lineWidth: 0.5)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var featureSubtitle: String {
        guard let rating = validRating(item) else { return mediaSubtitle(item) }
        return "\(mediaSubtitle(item)) · \(rating.formatted(.number.precision(.fractionLength(1))))"
    }
}

private struct CatalogMediaRow: View {
    let item: LibraryItem
    let artwork: PersonalArtwork?
    var subtitle: String? = nil
    var progress: Double? = nil
    var showsChevron = false

    var body: some View {
        HStack(spacing: 12) {
            LitePoster(address: item.poster, artwork: artwork).frame(width: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).font(.body.weight(.semibold)).foregroundStyle(.primary)
                Text(subtitle ?? mediaSubtitle(item)).font(.subheadline).foregroundStyle(.secondary)
                if let progress {
                    ProgressView(value: progress).accessibilityHidden(true)
                    Text(progress.formatted(.percent.precision(.fractionLength(0))))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if showsChevron {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private func mediaSubtitle(_ item: LibraryItem) -> String {
    let kind: String
    if item.anime == true {
        kind = "Аниме"
    } else {
        switch item.kind {
        case .movie: kind = "Фильм"
        case .series: kind = "Сериал"
        case .special: kind = "Спецвыпуск"
        case nil: kind = "Видео"
        }
    }
    guard let year = item.year else { return kind }
    return "\(kind) · \(year.formatted(.number.grouping(.never)))"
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

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 10)
                    .fill(.quaternary)
                    .frame(height: 86)
                    .overlay { Image(systemName: "play.circle.fill").font(.title).foregroundStyle(.tint) }
                ProgressView(value: record.fraction).padding(8)
            }
            Text(record.item.title).font(.subheadline.bold()).lineLimit(1)
            Text(record.episodeLabel ?? "Продолжить").font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(width: 150)
    }
}
