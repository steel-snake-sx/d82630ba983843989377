import Foundation

/// Central diagnostic log strictly for the Debug settings screen.
/// Never surfaces internal URLs, tokens, or stack details in normal user-facing UI.
@MainActor
final class DebugDiagnosticsStore: ObservableObject {
    static let shared = DebugDiagnosticsStore()

    struct Entry: Identifiable {
        let id = UUID()
        let timestamp: Date
        let category: String
        let message: String
    }

    @Published private(set) var entries: [Entry] = []

    private init() {}

    nonisolated static func log(_ category: String, _ message: String) {
        Task { @MainActor in
            shared.append(category: category, message: message)
        }
    }

    func append(category: String, message: String) {
        entries.append(Entry(timestamp: Date(), category: category, message: message))
        if entries.count > 400 {
            entries.removeFirst(entries.count - 400)
        }
    }

    func formattedExport() -> String {
        entries.map { entry in
            "[\(entry.timestamp.formatted(date: .omitted, time: .standard))] [\(entry.category)] \(entry.message)"
        }.joined(separator: "\n")
    }

    func clear() {
        entries.removeAll()
    }
}
