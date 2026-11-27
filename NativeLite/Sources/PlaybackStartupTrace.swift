import Foundation

/// Monotonic, credential-free stage timing for one selected playback route.
struct PlaybackStartupTrace: Sendable {
    enum Stage: String {
        case selected, routeStarted, routeReady, routeFailed, cancelled
        case torrentEngine, torrentMetadata, firstPeer, fileSelected, peerWaitExpired
        case firstUsefulBytes, torrentStartupData, firstRange, rangeTimedOut
        case engineOpen, engineReady, engineFailed, engineRetry, firstFrame, stablePlayback
        case dns, tcp, demuxOpen, streamInfo, readVideo, decodeVideo, bufferReady
    }

    let id = UUID()
    private let start = ContinuousClock.now

    func mark(_ stage: Stage, count: Int? = nil) {
        #if DEBUG
        let elapsed = start.duration(to: .now).components
        let milliseconds = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
        let metric = count.map { " value=\($0)" } ?? ""
        DebugDiagnosticsStore.log("Запуск видео", "attempt=\(id.uuidString) stage=\(stage.rawValue) elapsed_ms=\(milliseconds)\(metric)")
        #endif
    }
}
