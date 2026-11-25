import XCTest
@testable import NativeLite

final class EpisodeNavigationTests: XCTestCase {
    private typealias Episode = EpisodeNavigation.Episode
    private typealias Track = EpisodeNavigation.Track

    func testStremioSortsNumericSeasonsAndEpisodesAndStepsAcrossSeasonBoundary() {
        let special = row("tt123:0:1", season: "0", number: "1")
        let two = row("tt123:1:2", season: "1", number: "2")
        let ten = row("tt123:1:10", season: "1", number: "10")
        let later = row("opaque-video-id", season: "2", number: "1")
        let navigation = EpisodeNavigation([later, ten, special, two])

        XCTAssertEqual(navigation.seasons(for: .stremio).map(\.id.number), [0, 1, 2])
        XCTAssertEqual(navigation.seasons(for: .stremio)[1].episodes.map(\.id), [two.id, ten.id])
        XCTAssertEqual(navigation.neighbors(of: ten.id).previous, two.id)
        XCTAssertEqual(navigation.neighbors(of: ten.id).next, later.id)
        XCTAssertEqual(navigation.neighbors(of: later.id).previous, ten.id)
        XCTAssertNil(navigation.neighbors(of: special.id).previous)
        XCTAssertNil(navigation.neighbors(of: later.id).next)
        XCTAssertEqual(later.id.value(in: .stremio), "opaque-video-id")
    }

    func testRestoringHistoryUsesExactProviderIDNotMatchingNumber() {
        let stremio = row("same", season: "1", number: "2")
        let aniTrack = Track.aniLibria(release: 7)
        let aniLibria = row("same", track: aniTrack, season: "1", number: "2")
        let navigation = EpisodeNavigation([stremio, aniLibria])

        XCTAssertNil(navigation.initialSelection(historyID: nil).track)
        XCTAssertNil(navigation.initialSelection(historyID: "stremio:missing").episode)
        XCTAssertEqual(navigation.initialSelection(historyID: "stremio:same").episode, stremio.id)
        let restored = navigation.initialSelection(historyID: "anilibria:7:same")
        XCTAssertEqual(restored.track, aniTrack)
        XCTAssertEqual(restored.season?.number, 1)
        XCTAssertEqual(restored.episode, aniLibria.id)
        XCTAssertNil(aniLibria.id.value(in: .stremio))
        XCTAssertNil(navigation.neighbors(of: stremio.id).next)
        XCTAssertNil(navigation.neighbors(of: aniLibria.id).previous)
    }

    func testAniLibriaOrdersFractionalOrdinalsWithoutJoiningReleases() {
        let track = Track.aniLibria(release: 7)
        let first = row("first", track: track, number: "1")
        let interlude = row("interlude", track: track, number: "1.02")
        let later = row("later", track: track, number: "1.1")
        let otherRelease = row("later", track: .aniLibria(release: 8), number: "2")
        let navigation = EpisodeNavigation([later, otherRelease, interlude, first])

        XCTAssertEqual(navigation.selection(for: track).season?.track, track)
        XCTAssertEqual(navigation.neighbors(of: first.id).next, interlude.id)
        XCTAssertEqual(navigation.neighbors(of: interlude.id).next, later.id)
        XCTAssertNil(navigation.neighbors(of: later.id).next)
        XCTAssertNil(navigation.neighbors(of: otherRelease.id).previous)
    }

    func testPersonalEpisodeRequestsStayOnSameProviderAndConnection() throws {
        let connection = UUID()
        let providers: [PersonalProvider] = [.jellyfin, .plex, .emby]
        let tracks = providers.map { Track.personal(provider: $0, connection: connection) }
            + [.personal(provider: .jellyfin, connection: UUID())]
        let episodes = tracks.flatMap { track in
            [row("server-1", track: track, season: "1", number: "5"),
             row("server-2", track: track, season: "2", number: "1")]
        }
        let navigation = EpisodeNavigation(episodes)

        for track in tracks {
            let first = try XCTUnwrap(episodes.first { $0.id.track == track })
            let second = try XCTUnwrap(navigation.neighbors(of: first.id).next)
            XCTAssertEqual(first.id.historyID, "personal:server-1")
            XCTAssertEqual(second.value(in: track), "server-2")
            XCTAssertNil(navigation.neighbors(of: second).next)
            for other in tracks where other != track {
                XCTAssertNil(second.value(in: other))
            }
        }
        // Even if a lineup accidentally contains multiple libraries, do not
        // guess which one an unscoped legacy episode ID was referring to.
        XCTAssertNil(navigation.initialSelection(historyID: "personal:server-1").episode)
    }

    func testUnnumberedRowsRemainSelectableWithoutCollapsingDifferentIDs() {
        let first = row("unknown-first", title: "")
        let second = row("unknown-second")
        let known = row("known", season: "2", number: "1")
        let navigation = EpisodeNavigation([first, second, known, first])
        let seasons = navigation.seasons(for: .stremio)

        XCTAssertEqual(seasons.map(\.id.number), [2, nil])
        XCTAssertEqual(seasons.last?.episodes.map(\.id), [first.id, second.id])
        XCTAssertEqual(Set(seasons.last?.choices.map(\.label) ?? []).count, 2)
        XCTAssertEqual(navigation.neighbors(of: first.id).previous, known.id)
        XCTAssertEqual(navigation.neighbors(of: first.id).next, second.id)
        XCTAssertNil(navigation.neighbors(of: second.id).next)
    }

    func testKodikKeepsRawSeasonKeysAndStableIDs() {
        let track = Track.kodik(releaseID: "serial:fixture")
        let numeric = row("kodik:episode:serial%3Afixture:01:2", track: track, season: "01", number: "2")
        let special = row("kodik:episode:serial%3Afixture:ova:bonus", track: track, season: "ova", number: "bonus")
        let navigation = EpisodeNavigation([special, numeric])
        let seasons = navigation.seasons(for: track)

        XCTAssertEqual(seasons.map(\.id.key), ["01", "ova"])
        XCTAssertEqual(seasons.map(\.id.number), [1, nil])
        XCTAssertEqual(seasons.map(\.label), ["Сезон 01", "Сезон ova"])
        XCTAssertEqual(navigation.neighbors(of: numeric.id).next, special.id)
        XCTAssertEqual(special.id.historyID, special.id.value)
        XCTAssertEqual(navigation.initialSelection(historyID: special.id.value).episode, special.id)
    }

    private func row(_ id: String, track: Track = .stremio, season: String? = nil,
                     number: String? = nil, title: String? = nil) -> Episode {
        Episode(id: .init(track: track, value: id), season: season, number: number, title: title)
    }
}
