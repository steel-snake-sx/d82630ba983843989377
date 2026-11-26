import SwiftUI

struct CustomCatalogConfiguration: Codable, Identifiable, Sendable {
    static let storageKey = "catalog-configurations-v1"
    let name: String
    let address: String
    let token: String?

    var id: String { address }
    var url: URL? { httpsURL(address) }

    static func load() -> [Self] {
        if let serialized = AddonSettings.load(storageKey).first,
           let settings = try? JSONDecoder().decode([Self].self, from: Data(serialized.utf8)) {
            return settings
        }
        return AddonSettings.load("catalog-feeds-v1").compactMap(Self.legacy)
    }

    static func legacy(_ address: String) -> Self? {
        guard let url = httpsURL(address) else { return nil }
        return .init(name: url.host ?? "Каталог", address: url.absoluteString, token: nil)
    }

    static func save(_ settings: [Self]) -> Bool {
        guard let data = try? JSONEncoder().encode(settings), let serialized = String(data: data, encoding: .utf8) else { return false }
        return AddonSettings.save([serialized], account: storageKey)
    }

    static func validated(name: String, address: String, token: String) -> Self? {
        guard let url = httpsURL(address), let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host?.lowercased(), components.query == nil, components.fragment == nil,
              host != "themoviedb.org", !host.hasSuffix(".themoviedb.org") else { return nil }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanName.count <= 100, cleanToken.utf8.count <= 4096,
              cleanToken.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        return .init(name: cleanName.isEmpty ? host : cleanName, address: url.absoluteString,
                     token: cleanToken.isEmpty ? nil : cleanToken)
    }
}

struct UXCatalogEditor: View {
    @Environment(\.dismiss) private var dismiss
    let existing: CustomCatalogConfiguration?
    let session: URLSession
    let save: (CustomCatalogConfiguration) -> String?
    let delete: (() -> Bool)?

    @State private var name: String
    @State private var address: String
    @State private var token: String
    @State private var validation: Task<Void, Never>?
    @State private var error: String?
    @State private var showingDelete = false

    init(existing: CustomCatalogConfiguration?, session: URLSession,
         save: @escaping (CustomCatalogConfiguration) -> String?, delete: (() -> Bool)? = nil) {
        self.existing = existing
        self.session = session
        self.save = save
        self.delete = delete
        _name = State(initialValue: existing?.name ?? "")
        _address = State(initialValue: existing?.address ?? "")
        _token = State(initialValue: existing?.token ?? "")
    }

    var body: some View {
        NavigationStack {
            UXSettingsPage(existing == nil ? "Добавить JSON-каталог" : "Изменить каталог") {
                UXSettingsSection("Каталог") {
                    TextField("Название", text: $name).uxSettingInsets()
                    UXRule()
                    TextField("HTTPS-адрес", text: $address).keyboardType(.URL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().uxSettingInsets()
                    UXRule()
                    SecretKeyField(placeholder: "Bearer-токен (необязательно)", text: $token).uxSettingInsets()
                }
                .disabled(validation != nil)
                Text("Поддерживаются каталоги JSON версии 1. Используйте отдельное поле для токена; для TMDB предусмотрен встроенный адаптер.")
                    .font(.footnote).foregroundStyle(UXColor.muted)
                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
                if delete != nil {
                    Button("Удалить каталог", role: .destructive) { showingDelete = true }.uxSettingInsets()
                        .disabled(validation != nil)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if validation != nil { ProgressView() }
                    else { Button("Сохранить", action: verify).disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
                }
            }
            .confirmationDialog("Удалить каталог?", isPresented: $showingDelete, titleVisibility: .visible) {
                Button("Удалить", role: .destructive) {
                    if delete?() == true { dismiss() }
                    else { error = "Не удалось изменить настройки каталога." }
                }
            }
        }
        .presentationCornerRadius(24)
        .presentationDragIndicator(.visible)
        .onDisappear { validation?.cancel() }
    }

    private func verify() {
        error = nil
        guard let entry = CustomCatalogConfiguration.validated(name: name, address: address, token: token),
              let url = entry.url else {
            error = "Проверьте HTTPS-адрес без параметров, название и токен."
            return
        }
        validation = Task { @MainActor in
            defer { validation = nil }
            do {
                // Editing only a name does not require a network round-trip.
                if entry.address != existing?.address || entry.token != existing?.token {
                    _ = try await MediaFeed(session: session).load(from: url, bearer: entry.token)
                }
                try Task.checkCancellation()
                if let message = save(entry) { error = message }
                else { dismiss() }
            } catch is CancellationError {
                return
            } catch let e as MediaLocationError {
                error = e.localizedDescription
            } catch is DecodingError {
                error = "Сервер не вернул поддерживаемый JSON-каталог версии 1."
            } catch {
                self.error = "Не удалось проверить каталог. Проверьте адрес, доступ и подключение."
            }
        }
    }
}
