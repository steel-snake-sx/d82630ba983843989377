import Foundation

enum MediaSkipMode: String, CaseIterable {
    static let key = "player-media-skip-v1"
    case off, manual, automatic

    var label: String {
        switch self {
        case .off: "Выключен"
        case .manual: "Кнопка"
        case .automatic: "Автоматически"
        }
    }
}

struct MediaSkipInterval: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        case opening, ending

        var action: String {
            switch self {
            case .opening: "Пропустить заставку"
            case .ending: "Пропустить титры"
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
              (1...2).contains(intervals.count),
              intervals.allSatisfy({ $0.fits(within: referenceDuration) })
        else { return nil }

        let ordered = intervals.sorted { $0.start < $1.start }
        if ordered.count == 2 {
            let opening = ordered[0]
            let ending = ordered[1]
            guard opening.kind == .opening, ending.kind == .ending, opening.end <= ending.start,
                  !(opening.start == 0 && opening.end == ending.start && ending.end == referenceDuration)
            else { return nil }
        }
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
