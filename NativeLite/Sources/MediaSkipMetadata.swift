import Foundation

enum MediaSkipMode: String, CaseIterable {
    static let key = "player-media-skip-v1"
    static let endingKey = "player-ending-skip-v1"
    static let recapKey = "player-recap-skip-v1"
    static let creditsKey = "player-credits-skip-v1"
    static let openingDelayKey = "player-opening-skip-delay-v1"
    static let endingDelayKey = "player-ending-skip-delay-v1"
    static let recapDelayKey = "player-recap-skip-delay-v1"
    static let creditsDelayKey = "player-credits-skip-delay-v1"
    static let defaultDelay = 5
    static let delays = [0, 3, 5, 10]
    case off, manual, automatic, countdown

    func automaticDelay(_ seconds: Int) -> Int? {
        switch self {
        case .off, .manual: nil
        case .automatic: 0
        case .countdown: min(60, max(0, seconds))
        }
    }

    var label: String {
        switch self {
        case .off: "Выключен"
        case .manual: "Кнопка"
        case .automatic: "Сразу"
        case .countdown: "С обратным отсчётом"
        }
    }
}

enum NextEpisodeSettings {
    static let modeKey = "player-episode-advance-v1"
    static let legacyAutoplayKey = "auto_next_episode"
    static let delayKey = "auto_next_duration"
    static let delays = [0, 3, 5, 10, 15]

    static func mode(_ stored: String, fallback: Bool) -> MediaSkipMode {
        MediaSkipMode(rawValue: stored) ?? (fallback ? .countdown : .off)
    }
}

struct MediaSkipPreferences: Equatable {
    var openingMode = MediaSkipMode.manual
    var endingMode = MediaSkipMode.manual
    var openingDelay = MediaSkipMode.defaultDelay
    var endingDelay = MediaSkipMode.defaultDelay
    var accuracy = MediaSkipAccuracy.balanced
    var recapMode = MediaSkipMode.manual
    var creditsMode = MediaSkipMode.manual
    var recapDelay = MediaSkipMode.defaultDelay
    var creditsDelay = MediaSkipMode.defaultDelay

    var usesExternalSegments: Bool {
        accuracy != .strict && MediaSkipInterval.Kind.allCases.contains { mode(for: $0) != .off }
    }

    func mode(for kind: MediaSkipInterval.Kind) -> MediaSkipMode {
        switch kind {
        case .opening: openingMode
        case .ending: endingMode
        case .recap: recapMode
        case .credits: creditsMode
        }
    }

    func delay(for kind: MediaSkipInterval.Kind) -> Int? {
        let seconds = switch kind {
        case .opening: openingDelay
        case .ending: endingDelay
        case .recap: recapDelay
        case .credits: creditsDelay
        }
        return mode(for: kind).automaticDelay(seconds)
    }
}

enum MediaSkipAccuracy: String, CaseIterable {
    static let key = "player-media-skip-accuracy-v1"
    static let explanation = "Строгий — метки, привязанные к потоку. Сбалансированный — также кнопка после проверки кадров другой версии. Расширенный разрешает автопропуск после такой проверки. Совпадение по длительности недостаточно."
    case strict, balanced, extended

    func allowsAutomaticSkip(confirmed: Bool) -> Bool { confirmed || self == .extended }

    var label: String {
        switch self {
        case .strict: "Строгий"
        case .balanced: "Сбалансированный"
        case .extended: "Расширенный"
        }
    }
}

/// Only built by a provider queried with verified work and episode coordinates.
/// A reference length belongs to an individual submission, not to the lookup.
struct ReferenceSkipSegment: Hashable, Sendable {
    enum Evidence: Hashable, Sendable {
        case referenceDuration(Double)
        case providerDurationMatch(requestMilliseconds: Int64)
        case comparedFrames(duration: Double)

        func matches(_ duration: Double) -> Bool {
            switch self {
            case .referenceDuration(let reference), .comparedFrames(let reference):
                abs(reference - duration) <= 1
            case .providerDurationMatch(let request):
                Self.milliseconds(duration) == request
            }
        }

        static func milliseconds(_ duration: Double) -> Int64? {
            guard duration.isFinite, (0..<1_000_000).contains(duration) else { return nil }
            return Int64((duration * 1_000).rounded())
        }
    }

    let interval: MediaSkipInterval
    let evidence: Evidence

    init(interval: MediaSkipInterval, duration: Double) {
        self.interval = interval
        evidence = .referenceDuration(duration)
    }

    init(interval: MediaSkipInterval, matchedRequest: Int64) {
        self.interval = interval
        evidence = .providerDurationMatch(requestMilliseconds: matchedRequest)
    }

    init(interval: MediaSkipInterval, comparedDuration: Double) {
        self.interval = interval
        evidence = .comparedFrames(duration: comparedDuration)
    }

    static func verified(_ segments: [Self], duration: Double) -> [MediaSkipInterval] {
        applicable(segments.filter {
            if case .comparedFrames = $0.evidence { return true }
            return false
        }, duration: duration)
    }

    static func applicable(_ segments: [Self], duration: Double) -> [MediaSkipInterval] {
        guard duration.isFinite, duration > 0 else { return [] }
        let matched = Set(segments.filter {
            $0.evidence.matches(duration) && $0.interval.fits(within: duration)
        }.map(\.interval))
        let unambiguous = Dictionary(grouping: matched, by: \.kind).values
            .filter { $0.count == 1 }.compactMap(\.first).sorted { $0.start < $1.start }
        guard zip(unambiguous, unambiguous.dropFirst()).allSatisfy({ $0.end <= $1.start }),
              !(unambiguous.first?.start == 0 && unambiguous.last?.end == duration &&
                zip(unambiguous, unambiguous.dropFirst()).allSatisfy({ $0.end == $1.start })) else { return [] }
        return unambiguous
    }
}

struct MediaSkipInterval: Codable, Hashable, Sendable {
    enum Kind: String, CaseIterable, Codable, Sendable {
        case opening, ending, recap, credits

        var isEnding: Bool { self == .ending || self == .credits }

        var action: String {
            switch self {
            case .opening: "Пропустить заставку"
            case .ending: "Пропустить эндинг"
            case .recap: "Пропустить повтор"
            case .credits: "Пропустить титры"
            }
        }
    }

    let kind: Kind
    let start: Double
    let end: Double

    init?(kind: Kind, start: Double, end: Double) {
        guard start.isFinite, end.isFinite, start >= 0, start < end else { return nil }
        self.kind = kind
        self.start = start
        self.end = end
    }

    func contains(_ seconds: Double) -> Bool {
        seconds.isFinite && start <= seconds && seconds < end
    }

    func fits(within duration: Double) -> Bool {
        duration.isFinite && end <= duration && (start > 0 || end < duration)
    }

    private enum CodingKeys: String, CodingKey { case kind, start, end }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard let interval = try Self(kind: fields.decode(Kind.self, forKey: .kind),
                                      start: fields.decode(Double.self, forKey: .start),
                                      end: fields.decode(Double.self, forKey: .end)) else {
            throw DecodingError.dataCorruptedError(forKey: .end, in: fields,
                                                   debugDescription: "Invalid skip interval")
        }
        self = interval
    }
}

struct MediaSkipMetadata: Codable, Hashable, Sendable {
    enum Provider: String, Codable, Sendable {
        case aniLibria
    }

    enum Trust: Equatable, Sendable {
        case providerMatched
        case unverified
    }

    let provider: Provider
    let episodeID: String
    let streamURL: String
    let referenceDuration: Double
    let intervals: [MediaSkipInterval]

    init?(provider: Provider, episodeID: String, streamURL: String,
          referenceDuration: Double, intervals: [MediaSkipInterval]) {
        guard !episodeID.isEmpty, episodeID == episodeID.trimmingCharacters(in: .whitespacesAndNewlines),
              httpsURL(streamURL)?.absoluteString == streamURL,
              referenceDuration.isFinite, referenceDuration > 0,
              !intervals.isEmpty, Set(intervals.map(\.kind)).count == intervals.count,
              intervals.allSatisfy({ $0.fits(within: referenceDuration) })
        else { return nil }

        let ordered = intervals.sorted { $0.start < $1.start }
        guard zip(ordered, ordered.dropFirst()).allSatisfy({ $0.end <= $1.start }),
              ordered.last?.kind != .opening || !ordered.contains(where: { $0.kind.isEnding }),
              !(ordered.first?.start == 0 && ordered.last?.end == referenceDuration &&
                zip(ordered, ordered.dropFirst()).allSatisfy({ $0.end == $1.start }))
        else { return nil }
        self.provider = provider
        self.episodeID = episodeID
        self.streamURL = streamURL
        self.referenceDuration = referenceDuration
        self.intervals = ordered
    }

    /// Use the provider URL of the active stream and its actual playback duration.
    /// An exact URL match is required; the duration check allows whole-second API rounding.
    func trust(for streamURL: String, duration: Double) -> Trust {
        guard self.streamURL == streamURL, duration.isFinite, duration > 0,
              abs(duration - referenceDuration) <= 1 else { return .unverified }
        return .providerMatched
    }

    func activeInterval(at seconds: Double, streamURL: String, duration: Double) -> MediaSkipInterval? {
        guard trust(for: streamURL, duration: duration) == .providerMatched else { return nil }
        return intervals.first { $0.fits(within: duration) && $0.contains(seconds) }
    }

    /// Sources can advertise the very same media URL. That is stronger
    /// evidence than matching episode labels or duration across different cuts.
    static func shared(for streamURL: String, among candidates: [Self]) -> Self? {
        let matches = Set(candidates.filter { $0.streamURL == streamURL })
        return matches.count == 1 ? matches.first : nil
    }

    private enum CodingKeys: String, CodingKey { case provider, episodeID, streamURL, referenceDuration, intervals }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard let metadata = try Self(provider: fields.decode(Provider.self, forKey: .provider),
                                      episodeID: fields.decode(String.self, forKey: .episodeID),
                                      streamURL: fields.decode(String.self, forKey: .streamURL),
                                      referenceDuration: fields.decode(Double.self, forKey: .referenceDuration),
                                      intervals: fields.decode([MediaSkipInterval].self, forKey: .intervals)) else {
            throw DecodingError.dataCorruptedError(forKey: .intervals, in: fields,
                                                   debugDescription: "Invalid skip metadata")
        }
        self = metadata
    }
}
