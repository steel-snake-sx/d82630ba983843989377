import Foundation

enum PlayerSpeedMode: String, CaseIterable {
    case quick, fine
}

enum PlayerUXRules {
    // Integer hundredths keep both controls in sync without rounding a fine
    // value to the closest preset before the quick +/- button is applied.
    static let speeds = 50...200
    static let quickSpeeds = Array(stride(from: 50, through: 200, by: 25))

    static func speed(_ value: Int, adding step: Int) -> Int {
        min(speeds.upperBound, max(speeds.lowerBound, value + step))
    }

    static func absoluteTime(_ time: Double, duration: Double) -> Double {
        guard time.isFinite else { return 0 }
        return max(0, duration.isFinite && duration > 0 ? min(time, duration) : time)
    }

    static func episodeMatches(_ query: String, number: String?, name: String?, label: String) -> Bool {
        EpisodeSearchQuery(query).matches(number: number, name: name, label: label)
    }

    static let episodePageSize = 100

    static func episodePages(_ count: Int) -> Int {
        max(1, (count + episodePageSize - 1) / episodePageSize)
    }

}

struct EpisodeSearchQuery {
    private let text: String
    private let ordinal: Decimal?

    private static let locale = Locale(identifier: "en_US_POSIX")
    private static let numberPattern = try! NSRegularExpression(pattern: #"^[0-9]+(?:[.,][0-9]+)?$"#)
    private static let labelPattern = try! NSRegularExpression(pattern: #"(?<=Серия )[0-9]+(?:[.,][0-9]+)?"#)

    init(_ query: String) {
        text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        ordinal = Self.capture(Self.numberPattern, in: text).flatMap(Self.decimal)
    }

    var isEmpty: Bool { text.isEmpty }

    func matches(number: String?, name: String?, label: String? = nil) -> Bool {
        if isEmpty { return true }
        if let ordinal {
            let candidate = number ?? label.flatMap { Self.capture(Self.labelPattern, in: $0) }
            return candidate.flatMap(Self.decimal) == ordinal
        }
        return name?.localizedStandardContains(text) == true || label?.localizedStandardContains(text) == true
            || number?.localizedCaseInsensitiveContains(text) == true
    }

    private static func capture(_ pattern: NSRegularExpression, in text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = pattern.firstMatch(in: text, range: range), let found = Range(match.range, in: text) else { return nil }
        return String(text[found])
    }

    private static func decimal(_ value: String) -> Decimal? {
        Decimal(string: value.contains(",") ? value.replacingOccurrences(of: ",", with: ".") : value, locale: locale)
    }
}

/// Carries the original absolute timestamp across decoder reopens. A shorter
/// failed cut may clamp its own seek, but must not lower the next attempt.
struct PlayerResumeRecovery {
    enum Stage: Equatable {
        case primary, sameEngineRetry, alternateEngine
    }

    enum Retry: Equatable {
        case reopenSameEngine, useAlternateEngine
    }

    let position: Double
    let stage: Stage

    init?(position: Double, stage: Stage = .primary) {
        guard position.isFinite, position > 0 else { return nil }
        self.position = position
        self.stage = stage
    }

    func retry(afterSeekFailure: Bool) -> Retry? {
        switch stage {
        case .primary: afterSeekFailure ? .reopenSameEngine : .useAlternateEngine
        case .sameEngineRetry: .useAlternateEngine
        case .alternateEngine: nil
        }
    }

    func target(duration: Double) -> Double {
        PlayerUXRules.absoluteTime(position, duration: duration)
    }

    static func confirmsTick(_ seconds: Double, target: Double) -> Bool {
        // Discard startup samples at zero even for very short resume offsets.
        let tolerance = min(2, target * 0.1)
        return seconds.isFinite && seconds >= target - tolerance
    }
}

enum PlayerScreenDirection: Int {
    case portrait = 0, landscapeLeft = -1, landscapeRight = 1, upsideDown = 2

    static func resolveLandscape(x: Double, y: Double, z: Double,
                                 otherwise previous: Self = .landscapeRight) -> Self {
        // Gravity along +X means the right edge is down: the camera is on
        // the right, and the UIInterfaceOrientation home edge is on the left.
        guard abs(x) >= 0.65, abs(x) > abs(y) + 0.15, abs(x) > abs(z) + 0.15 else { return previous }
        return x > 0 ? .landscapeLeft : .landscapeRight
    }

    var isLandscape: Bool { self == .landscapeLeft || self == .landscapeRight }

    func quarterTurns(relativeTo actual: Self) -> Int {
        let difference = (rawValue - actual.rawValue) % 4
        return difference > 2 ? difference - 4 : difference < -2 ? difference + 4 : difference
    }
}
