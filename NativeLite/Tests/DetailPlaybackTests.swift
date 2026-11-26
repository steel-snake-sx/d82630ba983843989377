import XCTest
@testable import NativeLite

final class DetailPlaybackTests: XCTestCase {
    func testLongSeasonSearchUsesRealOrdinalsAndShowsNearbyEpisodes() throws {
        let track = EpisodeNavigation.Track.catalog(label: "Серии")
        let rows = (1...1_100).map { index in
            EpisodeNavigation.Episode(
                id: .init(track: track, value: "1:\(index)"), season: "1", number: "\(index)",
                title: index == 1049 ? "Последний поворот" : nil
            )
        }
        let lineup = EpisodeNavigation(rows)
        let season = try XCTUnwrap(lineup.seasons(for: track).first)
        let found = try XCTUnwrap(season.episodes.first { $0.matches(search: "1049") })
        XCTAssertEqual(season.episodes.filter { $0.matches(search: "1049") }.map(\.id), [found.id])
        XCTAssertEqual(season.episodes.filter { $0.matches(search: "поворот") }.map(\.id), [found.id])
        XCTAssertEqual(season.nearby(found.id).compactMap(\.number), ["1047", "1048", "1049", "1050", "1051"])
        XCTAssertEqual(season.nearby(rows.last?.id).compactMap(\.number), ["1096", "1097", "1098", "1099", "1100"])
    }

    func testBatchDownloadLocksNamedRenditionVoiceAndExactSource() {
        let initial = variant(source: .online(name: "Kodik"), voice: "AniDUB", quality: "1080p Ultra", url: "1")
        let regular = variant(source: .online(name: "Kodik"), voice: "AniDUB", quality: "1080p", url: "2")
        let alternativeDub = variant(source: .online(name: "Kodik"), voice: "Other", quality: "1080p Ultra", url: "2")
        let alternativeSource = variant(source: .online(name: "HDRezka"), voice: "AniDUB", quality: "1080p Ultra", url: "2")
        let exact = variant(source: .online(name: "Kodik"), voice: "AniDUB", quality: "1080p Ultra", url: "2")
        let ambiguous = variant(source: .online(name: "Kodik"), voice: "AniDUB", quality: "1080p Ultra", url: "3")

        XCTAssertNil(initial.exactDownloadMatch(in: [alternateAddon(), regular, alternativeDub, alternativeSource]))
        XCTAssertEqual(initial.exactDownloadMatch(in: [regular, alternativeDub, alternativeSource, exact]), exact)
        XCTAssertNil(initial.exactDownloadMatch(in: [regular, exact, ambiguous]))
    }

    func testLinkedAndOnlineAliasesShareOneDisplayProviderWithoutLosingOtherAddons() {
        let linked = variant(source: .track(.aniLibria(release: 6)), voice: "AniLibria", quality: "1080p", url: "1")
        let online = variant(source: .online(name: "AniLibria"), voice: "AniLibria", quality: "1080p", url: "1")
        let addon = variant(source: .addon(manifestDigest: "second", name: "AniLibria"), voice: "AniLibria", quality: "1080p", url: "1")
        XCTAssertEqual(linked.group, online.group)
        XCTAssertNotEqual(linked.source.identity, online.source.identity)
        XCTAssertNotEqual(linked.group, addon.group)
        XCTAssertEqual(DetailVariant.uniqueDisplayedStreams([linked, online, addon]), [linked, addon])
    }

    private func alternateAddon() -> DetailVariant {
        variant(source: .addon(manifestDigest: "fixture", name: "Kodik"), voice: "AniDUB", quality: "1080p Ultra", url: "2")
    }

    private func variant(source: DetailVariantSource, voice: String, quality: String, url: String) -> DetailVariant {
        .init(source: source, link: MediaLink(title: "Версия", url: "https://example.com/\(url).mp4", voice: voice, quality: quality))
    }
}
