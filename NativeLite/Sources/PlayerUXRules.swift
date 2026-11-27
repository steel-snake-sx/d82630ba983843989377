import Foundation

enum PlayerSpeedMode: String, CaseIterable {
    case quick, fine
}

enum PlayerSideButtonAction: String, CaseIterable {
    static let key = "player-side-button-action-v1"
    case seek, episodes

    var title: String {
        switch self {
        case .seek: "Перемотка на 10 секунд"
        case .episodes: "Предыдущая и следующая серия"
        }
    }

    func forPlayback(hasEpisodes: Bool) -> Self { hasEpisodes ? self : .seek }
}

enum PlayerUXRules {
    static let transportTargetSize: CGFloat = 64

    static func transportTarget(in contentFrame: CGRect) -> CGRect {
        let half = transportTargetSize / 2
        return CGRect(x: contentFrame.midX - half, y: contentFrame.midY - half,
                      width: transportTargetSize, height: transportTargetSize)
    }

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

struct PlayerZoom: Equatable {
    var scale: CGFloat = 1
    var offset: CGSize = .zero

    struct Geometry {
        let viewport: CGSize
        let fitted: CGSize
        let fillScale: CGFloat

        init(viewport: CGSize, video: CGSize, landscape: Bool) {
            self.viewport = viewport
            guard viewport.width > 0, viewport.height > 0,
                  video.width.isFinite, video.height.isFinite, video.width > 0, video.height > 0 else {
                fitted = viewport
                fillScale = 1
                return
            }
            let ratio = min(viewport.width / video.width, viewport.height / video.height)
            fitted = CGSize(width: video.width * ratio, height: video.height * ratio)
            let widthScale = viewport.width / fitted.width
            // A wide video in portrait starts edge to edge, with its original
            // aspect ratio. Only fullscreen landscape snaps to cover both edges.
            fillScale = landscape ? max(widthScale, viewport.height / fitted.height) : widthScale
        }

        func clamped(_ zoom: PlayerZoom) -> PlayerZoom {
            let x = max(0, (fitted.width * zoom.scale - viewport.width) / 2)
            let y = max(0, (fitted.height * zoom.scale - viewport.height) / 2)
            return PlayerZoom(scale: zoom.scale, offset: CGSize(
                width: min(x, max(-x, zoom.offset.width)),
                height: min(y, max(-y, zoom.offset.height))
            ))
        }

        func magnify(_ initial: PlayerZoom, by amount: CGFloat, at anchor: CGPoint) -> PlayerZoom {
            let scale = min(max(8, fillScale), max(1, initial.scale * amount))
            let ratio = scale / initial.scale
            let x = (anchor.x - 0.5) * viewport.width
            let y = (anchor.y - 0.5) * viewport.height
            return clamped(PlayerZoom(scale: scale, offset: CGSize(
                width: x + (initial.offset.width - x) * ratio,
                height: y + (initial.offset.height - y) * ratio
            )))
        }

        func settled(_ zoom: PlayerZoom, by amount: CGFloat, wasFit: Bool, wasFill: Bool) -> Settlement {
            if wasFit && fillScale > 1.02 && amount > 1.02 { return .fill }
            if zoom.scale <= 1.02 || (wasFill && amount <= 0.95) ||
                (amount <= 0.92 && zoom.scale <= fillScale * 1.02) {
                return .fit
            }
            if wasFill && abs(amount - 1) < 0.08 { return .fill }
            return .detail(zoom)
        }
    }

    enum Settlement: Equatable {
        case fit, fill, detail(PlayerZoom)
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

enum PlayerResumeRecovery {
    static func seekTime(_ position: Double, duration: Double) -> Double {
        let target = PlayerUXRules.absoluteTime(position, duration: duration)
        // A shorter rendition must land in playable media rather than at EOF.
        if duration.isFinite, duration > 0, target >= duration {
            return max(0, duration - 0.1)
        }
        return target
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
