import CryptoKit
import Foundation

/// A repeatable provider/variant choice. Separate from WatchTarget (progress)
/// and from the temporary URL of any particular episode.
struct PlaybackVariantPreference: Codable, Hashable, Sendable {
    enum Source: Codable, Hashable, Sendable {
        case catalog
        case track(EpisodeNavigation.Track)
        case addon(manifestDigest: String)
        case publicMedia
        case online(name: String)
    }

    let source: Source
    private let variantDigest: String

    init?(source: Source, link: MediaLink, continuityID: String? = nil) {
        guard link.opensExternally != true, case .stream? = try? PlaybackLocation(link.url) else { return nil }
        let group = Self.nonempty(continuityID)
        let title = Self.nonempty(link.title)
        let voice = Self.nonempty(link.voice)
        let quality = StreamQuality.declaredLabel(for: link)
        // Neither an anonymous link nor a generic source label proves that
        // an unlabelled cut/dub is the same across episodes.
        guard group != nil || (title != nil && (voice != nil || quality != nil)) else { return nil }
        let fields = [group == nil ? "title" : "group", group ?? title, voice, quality]
        let key = fields.map { $0.map { "\($0.utf8.count):\($0)" } ?? "-" }.joined(separator: "|")
        self.source = source
        variantDigest = Self.digest(key)
    }

    static func nonempty(_ value: String?) -> String? {
        guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    static func digest(_ value: String) -> String {
        // Endpoints can contain configuration credentials. Never serialize
        // their raw URL or an addon's potentially sensitive stream labels.
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", Int($0)) }.joined()
    }

    func uniqueMatch<Variant: Hashable>(in variants: [Variant],
                                       identifiedBy preference: (Variant) -> Self?) -> Variant? {
        var seen = Set<Variant>()
        var match: Variant?
        for variant in variants where preference(variant) == self && seen.insert(variant).inserted {
            guard match == nil else { return nil }
            match = variant
        }
        return match
    }
}
