import SwiftUI

struct CatalogFiltersButton: View {
    @Binding var filters: CatalogFilters
    let items: [LibraryItem]
    let identifier: String
    var onOpen: () -> Void = {}
    @State private var presented = false

    var body: some View {
        Group {
            if !filters.isEmpty || items.contains(where: CatalogFilters.hasMetadata) {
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
                .accessibilityLabel("Фильтры")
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
                        facet("Тип", id: "filterFormat", selection: $draft.format, options: options.formats, label: \.rawValue)
                    }
                    if !options.years.isEmpty {
                        facet("Год", id: "filterYear", selection: $draft.year, options: options.years, label: { String($0) })
                    }
                    if !options.genres.isEmpty {
                        facet("Жанр", id: "filterGenre", selection: $draft.genre, options: options.genres, label: \.title)
                    }
                    if !options.ratings.isEmpty {
                        facet("Оценка", id: "filterRating", selection: $draft.rating, options: options.ratings, label: \.title)
                    }
                } footer: {
                    Text("Фильтры действуют на загруженные карточки. Если у карточки нет выбранного поля, она не попадёт в результаты.")
                }
                Section {
                    Button("Сбросить фильтры") { draft = CatalogFilters() }
                        .disabled(draft.isEmpty)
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
                }
            }
        }
        .tint(UXColor.accent)
    }

    private func facet<Value: Hashable>(_ title: String, id: String, selection: Binding<Value?>,
                                       options: [Value], label: @escaping (Value) -> String) -> some View {
        Picker(title, selection: selection) {
            Text("Любой").tag(nil as Value?)
            ForEach(options, id: \.self) { option in
                Text(label(option)).tag(Optional(option))
            }
        }
        .pickerStyle(.navigationLink)
        .accessibilityIdentifier(id)
    }
}
