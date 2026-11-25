import XCTest
@testable import NativeLite

final class PlayerContinuityTests: XCTestCase {
    private let addon: PlaybackVariantPreference.Source = .addon(manifestDigest: "endpoint-one")

    func testContinuityUsesScopedNamedVariantRatherThanURLOrIndex() throws {
        let original = try XCTUnwrap(PlaybackVariantPreference(source: addon, link: link("ep1")))
        XCTAssertEqual(original, PlaybackVariantPreference(source: addon, link: link("ep2")))
        XCTAssertEqual(original, PlaybackVariantPreference(source: addon, link: link("ep2", quality: " UHD ")))
        XCTAssertNotEqual(original, PlaybackVariantPreference(source: addon, link: link("ep2", voice: "Another")))
        XCTAssertNotEqual(original, PlaybackVariantPreference(source: addon, link: link("ep2", quality: "1080p")))
        XCTAssertNotEqual(original, PlaybackVariantPreference(source: addon, link: link("ep2", quality: "2160p HDR")))
        XCTAssertNotEqual(original, PlaybackVariantPreference(source: addon, link: link("ep2", title: "Different source label")))
        XCTAssertNotEqual(original, PlaybackVariantPreference(source: .addon(manifestDigest: "endpoint-two"),
                                                             link: link("ep2")))
    }

    func testStableProviderGroupCanMatchEpisodeSpecificDescriptionsButNotOtherDubsOrQuality() throws {
        let original = try XCTUnwrap(PlaybackVariantPreference(source: addon, link: link("ep1", title: "Episode 01"),
                                                              continuityID: "release-family"))
        let following = link("ep2", title: "Episode 02")
        XCTAssertEqual(original, PlaybackVariantPreference(source: addon, link: following, continuityID: "release-family"))
        XCTAssertNotEqual(original, PlaybackVariantPreference(source: addon, link: following, continuityID: "other-family"))
        XCTAssertNotEqual(original, PlaybackVariantPreference(source: addon, link: following))
        XCTAssertNotEqual(original, PlaybackVariantPreference(source: addon, link: link("ep2", voice: "Another"),
                                                             continuityID: "release-family"))
        XCTAssertNotEqual(original, PlaybackVariantPreference(source: addon, link: link("ep2", quality: "1080p"),
                                                             continuityID: "release-family"))
    }

    func testNoAutomaticChoiceForDifferentDuplicatesUnlabelledExternalOrTorrent() throws {
        let original = try XCTUnwrap(PlaybackVariantPreference(source: addon, link: link("ep1")))
        let candidate = link("ep2")
        var external = candidate
        external.opensExternally = true
        let magnet = MediaLink(title: candidate.title, url: "magnet:?xt=urn:btih:" + String(repeating: "f", count: 40),
                               voice: candidate.voice, quality: candidate.quality)
        XCTAssertNil(PlaybackVariantPreference(source: addon, link: external, continuityID: "exact"))
        XCTAssertNil(PlaybackVariantPreference(source: addon, link: magnet, continuityID: "exact"))
        XCTAssertNil(PlaybackVariantPreference(source: addon, link: link("ep2", voice: nil, quality: nil)))

        let identify: (MediaLink) -> PlaybackVariantPreference? = { PlaybackVariantPreference(source: self.addon, link: $0) }
        XCTAssertEqual(original.uniqueMatch(in: [candidate, external, candidate], identifiedBy: identify), candidate)
        XCTAssertNil(original.uniqueMatch(in: [candidate, link("different-cut")], identifiedBy: identify))
        XCTAssertNil(original.uniqueMatch(in: [external, magnet], identifiedBy: identify))
    }

    func testWatchHistoryRestoresPreferenceWithoutURLsOrProviderLabelsAndReadsOldRecords() throws {
        let credential = "private-addon-credential"
        let candidate = link("ep1", voice: "private-voice")
        let source: PlaybackVariantPreference.Source = .addon(
            manifestDigest: PlaybackVariantPreference.digest("https://addon.example/\(credential)/manifest.json")
        )
        let preference = try XCTUnwrap(PlaybackVariantPreference(source: source, link: candidate))
        let item = NativeLite.LibraryItem(id: "title", title: "Example", sources: [candidate])
        let context = WatchContext(item: item, episodeID: "stremio:ep1", episodeLabel: "Серия 1", variant: preference)
        let history = WatchRecord.record(in: [], context: context, seconds: 18, duration: 40)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let data = try encoder.encode(history)
        let encoded = String(decoding: data, as: UTF8.self)
        for secret in [credential, "stream-secret", "private-voice"] {
            XCTAssertFalse(encoded.contains(secret))
        }
        XCTAssertEqual(try decoder.decode([WatchRecord].self, from: data).first?.variant, preference)
        XCTAssertEqual(try decoder.decode([WatchRecord].self, from: data).first?.target, context.target)

        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        payload[0].removeValue(forKey: "variant")
        let old = try decoder.decode([WatchRecord].self, from: JSONSerialization.data(withJSONObject: payload))
        XCTAssertNil(old.first?.variant)
        XCTAssertEqual(old.first?.seconds, 18)
        payload[0]["variant"] = ["future-format": 1]
        let unknown = try decoder.decode([WatchRecord].self, from: JSONSerialization.data(withJSONObject: payload))
        XCTAssertNil(unknown.first?.variant)
        XCTAssertEqual(unknown.first?.seconds, 18)
    }

    func testOpenCinemaEpisodeIDsStayInTheirOwnProviderTrack() {
        let episodes: [EpisodeNavigation.Episode] = [
            .init(id: .init(track: .stremio, value: "caminandes-1"), season: "1", number: "1", title: nil),
            .init(id: .init(track: .openCinema, value: "caminandes-1"), season: "1", number: "1", title: nil),
            .init(id: .init(track: .openCinema, value: "caminandes-2"), season: "1", number: "2", title: nil)
        ]
        let navigation = EpisodeNavigation(episodes)
        let restored = navigation.initialSelection(historyID: "opencinema:caminandes-1")
        XCTAssertEqual(restored.episode, episodes[1].id)
        XCTAssertEqual(navigation.neighbors(of: episodes[1].id).next, episodes[2].id)
        XCTAssertNil(navigation.neighbors(of: episodes[0].id).next)
    }

    func testOpenCinemaContinuesWithTheChosenQuality() throws {
        let series = "open-cinema:caminandes"
        let ids = OpenCinemaSource.episodes(for: series).map(\.id)
        let first = try XCTUnwrap(ids.first)
        let second = try XCTUnwrap(ids.dropFirst().first)
        let previousLinks = OpenCinemaSource.streams(for: series, episodeID: first)
        let nextLinks = OpenCinemaSource.streams(for: series, episodeID: second)
        let identify: (MediaLink) -> PlaybackVariantPreference? = {
            PlaybackVariantPreference(source: .track(.openCinema), link: $0)
        }
        XCTAssertGreaterThan(previousLinks.count, 1)
        for link in previousLinks {
            let preference = try XCTUnwrap(identify(link))
            let next = try XCTUnwrap(preference.uniqueMatch(in: nextLinks, identifiedBy: identify))
            XCTAssertNotEqual(next.url, link.url)
            XCTAssertEqual(next.quality, link.quality)
        }
    }

    func testPresentedDimensionsAreIndependentFromAdvertisedMaximum() {
        XCTAssertEqual(StreamQuality.presentedResolution(width: 1280, height: 720)?.dimensions, "1280×720")
        XCTAssertEqual(StreamQuality.presentedResolution(width: 720, height: 1280)?.dimensions, "720×1280")
        XCTAssertNil(StreamQuality.presentedResolution(width: 0, height: 720))
        XCTAssertNil(StreamQuality.presentedResolution(width: 1280, height: .nan))
        XCTAssertNil(StreamQuality.presentedResolution(width: .infinity, height: 720))
        XCTAssertEqual(StreamQuality.hlsMaximum(from: """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080
        high.m3u8
        """), 1080)
    }

    private func link(_ episode: String, title: String = "Direct version",
                      voice: String? = "Studio", quality: String? = "2160p") -> MediaLink {
        MediaLink(title: title, url: "https://media.example/\(episode).m3u8?token=stream-secret",
                  voice: voice, quality: quality)
    }
}
