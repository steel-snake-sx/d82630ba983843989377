import Foundation

struct TorrentPeerWait {
    static let key = "torrent-peer-wait-seconds-v1"
    static let presets = [15, 30, 60, 90, 120, 180]
    static let defaultSeconds = 60
    static let customRange = 1...600
    static let startupBytes: Int64 = 64 * 1024

    let deadline: ContinuousClock.Instant

    init(seconds: Int, now: ContinuousClock.Instant = .now) {
        let value = Self.customRange.contains(seconds) ? seconds : Self.defaultSeconds
        deadline = now.advanced(by: .seconds(value))
    }

    func remaining(at now: ContinuousClock.Instant = .now) -> Int {
        guard now < deadline else { return 0 }
        let interval = now.duration(to: deadline).components
        return Int(interval.seconds) + (interval.attoseconds > 0 ? 1 : 0)
    }
}
