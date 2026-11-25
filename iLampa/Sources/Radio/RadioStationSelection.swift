import Combine
import Foundation

/// The latest station tap owns the result, even if an older request finishes later.
@MainActor
final class RadioStationSelection: ObservableObject {
    @Published private(set) var loadingStationID: String?
    @Published private(set) var errorMessage: String?

    private let resolve: @MainActor (RadioStation) async throws -> [URL]
    private var pending: Task<Void, Never>?

    init(resolve: @escaping @MainActor (RadioStation) async throws -> [URL] = { station in
        try await SomaFMService.shared.resolveStreamURLs(for: station)
    }) {
        self.resolve = resolve
    }

    @discardableResult
    func select(_ station: RadioStation, player: RadioPlayerModel) -> Task<Void, Never>? {
        if loadingStationID == station.id { return pending }
        cancel()
        if player.currentStation?.id == station.id, player.errorMessage == nil {
            player.togglePlayback()
            return nil
        }

        loadingStationID = station.id
        let task = Task { [weak self, resolve] in
            do {
                let urls = try await resolve(station)
                guard !Task.isCancelled, let self else { return }
                self.finish()
                player.play(station: station, streamURLs: urls)
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.finish()
                self.errorMessage = error.localizedDescription
                DiagnosticsLogManager.shared.log(
                    category: "[Radio]",
                    message: "Failed to resolve stream for \(station.title): \(error.localizedDescription)",
                    level: .error
                )
            }
        }
        pending = task
        return task
    }

    func dismissError() {
        errorMessage = nil
    }

    func cancel() {
        pending?.cancel()
        finish()
        dismissError()
    }

    private func finish() {
        pending = nil
        loadingStationID = nil
    }
}
