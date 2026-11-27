import SwiftUI

struct CatalogFiltersButton: View {
    @Binding var filters: CatalogFilters
    let items: [LibraryItem]
    let identifier: String
    var onOpen: () -> Void = {}
    @State private var presented = false

    var body: some View {
        Group {
            if !filters.isEmpty || !items.isEmpty {
                let count = filters.labels.count
                Button {
                    onOpen()
                    presented = true
                } label: {
                    Label(count == 0 ? "Фильтры" : "Фильтры · \(count)",
                          systemImage: "line.3.horizontal.decrease")
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Фильтры и сортировка")
                .accessibilityValue(count == 0 ? "Нет активных" : "Активных: \(count)")
                .accessibilityIdentifier(identifier)
            }
        }
        .sheet(isPresented: $presented) {
            CatalogFiltersSheet(filters: $filters, items: items)
        }
    }
}

struct CatalogFiltersSummary: View {
    let filters: CatalogFilters
    let count: Int
    var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if !loading {
                Text("Найдено: \(count.formatted(.number))")
            }
            if !filters.isEmpty {
                Text(filters.labels.joined(separator: " · "))
                    .accessibilityIdentifier("catalogFiltersSelection")
            }
            switch filters.sortOrder {
            case .newest, .oldest: Text("Без года — в конце списка.")
            case .rating: Text("Без оценки — в конце списка.")
            case .original, .title: EmptyView()
            }
        }
        .font(.footnote)
        .foregroundStyle(UXColor.muted)
        .padding(.bottom, loading && filters.isEmpty ? 0 : 8)
    }
}

struct CatalogFiltersEmpty: View {
    let reset: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            UXLibraryEmpty("Нет совпадений по фильтрам",
                           subtitle: "Измените условия или сбросьте фильтры.",
                           symbol: "line.3.horizontal.decrease")
                .accessibilityIdentifier("catalogFiltersEmpty")
            Button(action: reset) { UXLibrarySectionAction("Сбросить фильтры") }
                .buttonStyle(.plain)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(UXColor.accent)
                .accessibilityIdentifier("catalogFiltersReset")
        }
        .frame(maxWidth: .infinity)
    }
}

private struct CatalogFiltersSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding private var filters: CatalogFilters
    @State private var draft: CatalogFilters
    let items: [LibraryItem]

    init(filters: Binding<CatalogFilters>, items: [LibraryItem]) {
        _filters = filters
        _draft = State(initialValue: filters.wrappedValue)
        self.items = items
    }

    var body: some View {
        let options = CatalogFilters.Options(items: items, including: draft)
        NavigationStack {
            Form {
                Section {
                    if !options.formats.isEmpty {
                        CatalogFilterPicker(title: "Тип", anyTitle: "Любой", identifier: "filterFormat",
                                            selection: $draft.format, options: options.formats, label: \.rawValue)
                    }
                    if !options.years.isEmpty {
                        NavigationLink {
                            CatalogFilterYears(years: options.years, selection: $draft.years)
                        } label: {
                            CatalogFilterFacetLabel(title: "Годы выпуска", value: draft.years.label ?? "Любые")
                        }
                        .accessibilityLabel("Годы выпуска")
                        .accessibilityValue(draft.years.label ?? "Любые")
                        .accessibilityIdentifier("filterYear")
                    }
                    if !options.genres.isEmpty {
                        NavigationLink {
                            CatalogFilterGenres(genres: options.genres, selection: $draft.genres)
                        } label: {
                            CatalogFilterFacetLabel(title: "Жанры",
                                                    value: draft.genres.isEmpty ? "Любые" : "Выбрано: \(draft.genres.count)")
                        }
                        .accessibilityLabel("Жанры")
                        .accessibilityValue(draft.genres.isEmpty ? "Любые" : "Выбрано: \(draft.genres.count)")
                        .accessibilityIdentifier("filterGenre")
                    }
                    if !options.ratings.isEmpty {
                        CatalogFilterPicker(title: "Оценка", anyTitle: "Любая", identifier: "filterRating",
                                            selection: $draft.rating, options: options.ratings, label: \.title)
                    }
                    if options.sortOrders.count > 1 {
                        CatalogFilterPicker(title: "Сортировка", identifier: "catalogSortOrder", selection: $draft.sortOrder,
                                            options: options.sortOrders, label: \.rawValue,
                                            optionID: { String(describing: $0) })
                    }
                }
                classificationSection(options)
                Section {
                    Button("Сбросить всё") { draft = CatalogFilters() }
                        .disabled(draft.isEmpty)
                } footer: {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("Фильтры действуют на загруженные карточки. Если у карточки нет выбранного поля, она не попадёт в результаты.")
                        if !options.hasRatings {
                            Text("В этих карточках нет оценок.")
                        }
                    }
                }
            }
            .navigationTitle("Фильтры")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") {
                        filters = draft
                        dismiss()
                    }
                    .accessibilityIdentifier("catalogFiltersDone")
                }
            }
        }
        .tint(UXColor.accent)
    }

    private func classificationSection(_ options: CatalogFilters.Options) -> some View {
        let unavailable = options.unavailableClassificationFields
        return Section("Данные от источников") {
            if !options.countries.isEmpty {
                CatalogFilterPicker(title: "Страна происхождения", anyTitle: "Любая", identifier: "filterCountry",
                                    selection: $draft.country, options: options.countries, label: \.title)
            }
            if !options.ageRatings.isEmpty {
                CatalogFilterPicker(title: "Возрастная маркировка", anyTitle: "Любая", identifier: "filterAgeRating",
                                    selection: $draft.ageRating, options: options.ageRatings, label: \.title)
            }
            if !options.releaseStatuses.isEmpty {
                CatalogFilterPicker(title: "Статус выпуска", anyTitle: "Любой", identifier: "filterReleaseStatus",
                                    selection: $draft.releaseStatus, options: options.releaseStatuses, label: \.title)
            }
            if !unavailable.isEmpty {
                Text("Нет данных: \(unavailable.joined(separator: ", ")).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("catalogFiltersUnavailableMetadata")
            }
        }
    }
}

private struct CatalogFilterPicker<Value: Hashable>: View {
    let title: String
    let identifier: String
    @Binding var selection: Value
    let options: [Value]
    let label: (Value) -> String
    let optionID: (Value) -> String

    var body: some View {
        NavigationLink {
            CatalogFilterChoices(title: title, identifier: identifier, selection: $selection,
                                 options: options, label: label, optionID: optionID)
        } label: {
            CatalogFilterFacetLabel(title: title, value: label(selection))
        }
        .accessibilityLabel(title)
        .accessibilityValue(label(selection))
        .accessibilityIdentifier(identifier)
    }
}

private extension CatalogFilterPicker {
    init<Choice: Hashable>(title: String, anyTitle: String, identifier: String, selection: Binding<Choice?>,
                           options: [Choice], label: @escaping (Choice) -> String) where Value == Choice? {
        self.init(title: title, identifier: identifier, selection: selection, options: [nil] + options.map(Optional.some),
                  label: { $0.map(label) ?? anyTitle },
                  optionID: { $0.map { String(describing: $0) } ?? "any" })
    }
}

private struct CatalogFilterChoices<Value: Hashable>: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let identifier: String
    @Binding var selection: Value
    let options: [Value]
    let label: (Value) -> String
    let optionID: (Value) -> String

    var body: some View {
        List(options, id: \.self) { option in
            CatalogFilterOption(title: label(option), selected: selection == option,
                                identifier: "\(identifier)-option-\(optionID(option))") {
                selection = option
                dismiss()
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct CatalogFilterOption: View {
    let title: String
    let selected: Bool
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(title).multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(UXColor.accent)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }
}

private struct CatalogFilterFacetLabel: View {
    let title: String
    let value: String
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        layout {
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
            Text(value).foregroundStyle(.secondary)
        }
    }
}

private struct CatalogFilterYears: View {
    let years: [Int]
    @Binding var selection: CatalogFilters.YearRange

    var body: some View {
        Form {
            Section {
                CatalogFilterPicker(title: "Начальный год", anyTitle: "Без ограничения", identifier: "filterStartYear",
                                    selection: $selection.from, options: selection.startOptions(in: years), label: { String($0) })
                CatalogFilterPicker(title: "Конечный год", anyTitle: "Без ограничения", identifier: "filterEndYear",
                                    selection: $selection.through, options: selection.endOptions(in: years), label: { String($0) })
            } footer: {
                Text("Обе границы включены. Для одного года выберите его в обеих строках.")
            }
        }
        .navigationTitle("Годы выпуска")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct CatalogFilterGenres: View {
    let genres: [CatalogFilters.Genre]
    @Binding var selection: Set<CatalogFilters.Genre>

    var body: some View {
        List {
            Section {
                ForEach(genres, id: \.self) { genre in
                    let selected = selection.contains(genre)
                    CatalogFilterOption(title: genre.title, selected: selected, identifier: "filterGenre-option-\(genre.key)") {
                        if selected { selection.remove(genre) }
                        else { selection.insert(genre) }
                    }
                }
            } header: {
                Text("В карточке должны быть все выбранные жанры.")
            }
            Section {
                Button("Очистить выбор") { selection.removeAll() }
                    .disabled(selection.isEmpty)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Жанры")
        .navigationBarTitleDisplayMode(.inline)
    }
}
