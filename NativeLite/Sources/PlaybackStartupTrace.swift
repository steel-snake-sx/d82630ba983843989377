import Foundation

/// Monotonic, credential-free stage timing for one selected playback route.
struct PlaybackStartupTrace: Sendable {
    enum Stage: String {
        case selected, routeStarted, routeReady, routeFailed, cancelled
        case torrentEngine, torrentMetadata, firstPeer, fileSelected, peerWaitExpired
        case firstUsefulBytes, torrentStartupData, firstRange, rangeTimedOut
        case engineOpen, engineReady, engineFailed, engineRetry, firstFrame, stablePlayback
        case dns, tcp, tls, demuxOpen, streamInfo, readVideo, decodeVideo, bufferReady
        case sourceLookup, sourceResolved, upstreamResponse, upstreamRetry
        case sourceSearchStarted, sourceSearchFirst, sourceSearchFinished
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

    func networkDelegate() -> URLSessionTaskDelegate? {
        #if DEBUG
        NetworkTiming(trace: self)
        #else
        nil
        #endif
    }

    #if DEBUG
    private final class NetworkTiming: NSObject, URLSessionTaskDelegate {
        let trace: PlaybackStartupTrace

        init(trace: PlaybackStartupTrace) { self.trace = trace }

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            for transaction in metrics.transactionMetrics {
                record(.dns, transaction.domainLookupStartDate, transaction.domainLookupEndDate)
                record(.tcp, transaction.connectStartDate, transaction.secureConnectionStartDate ?? transaction.connectEndDate)
                record(.tls, transaction.secureConnectionStartDate, transaction.secureConnectionEndDate)
            }
        }

        private func record(_ stage: Stage, _ start: Date?, _ end: Date?) {
            guard let start, let end, end >= start else { return }
            trace.mark(stage, count: Int(end.timeIntervalSince(start) * 1_000))
        }
    }
    #endif
}
