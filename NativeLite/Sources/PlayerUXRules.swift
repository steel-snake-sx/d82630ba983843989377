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
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        let numeric = #"^[0-9]+(?:[.,][0-9]+)?$"#
        if query.range(of: numeric, options: .regularExpression) != nil {
            let locale = Locale(identifier: "en_US_POSIX")
            let candidate = number ?? label.range(of: #"(?<=Серия )[0-9]+(?:[.,][0-9]+)?"#, options: .regularExpression)
                .map { String(label[$0]) }
            return candidate.flatMap { Decimal(string: $0.replacingOccurrences(of: ",", with: "."), locale: locale) }
                == Decimal(string: query.replacingOccurrences(of: ",", with: "."), locale: locale)
        }
        return name?.localizedStandardContains(query) == true || label.localizedStandardContains(query)
    }

    static let episodePageSize = 100

    static func episodePages(_ count: Int) -> Int {
        max(1, (count + episodePageSize - 1) / episodePageSize)
    }

    static func canAutoAdvance(hasLegacyNext: Bool, hasVariantAwareNext: Bool,
                               hasProvenVariant: Bool, switched: Bool) -> Bool {
        if hasVariantAwareNext { return hasProvenVariant }
        return hasLegacyNext && !switched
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
