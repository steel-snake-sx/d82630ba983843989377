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

    func testSourceRowsKeepStableIDsBetweenPendingAndResolvedResults() {
        let source = DetailVariantSource.addon(manifestDigest: "endpoint", name: "example.com")
        let resolved = DetailVariantSource.addon(manifestDigest: "endpoint", name: "Example Addon")
        let regular = variant(source: resolved, voice: "Original", quality: "1080p", url: "1")
        let ultra = variant(source: resolved, voice: "Original", quality: "1080p Ultra", url: "2")
        let torrent = DetailVariant(source: .online(name: "JacRed (Торренты)"),
                                    link: MediaLink(title: "Torrent", url: "https://example.com/media.torrent"))
        var settings = DisplayQualitySettings()
        settings.sourceSort = .quality
        settings.preferredHeight = 1080

        let pending = DetailSourcePresentation([], pending: [source.group, torrent.group], settings: settings, unfiltered: false)
        XCTAssertEqual(pending.waiting.map(\.id), [source.group.key])
        XCTAssertTrue(pending.waitingForTorrents)

        let ready = DetailSourcePresentation([regular, regular, ultra, torrent], pending: [source.group],
                                             settings: settings, unfiltered: false)
        XCTAssertEqual(ready.preferred.map(\.id), pending.waiting.map(\.id))
        XCTAssertEqual(ready.preferred.first?.group.label, "Example Addon")
        XCTAssertEqual(ready.preferred.first?.busy, true)
        XCTAssertEqual(ready.visible, [regular, ultra])
        XCTAssertEqual(ready.torrentCount, 1)

        settings.select(.only([.resolution(720)]))
        settings.includeNearestLower = false
        let filtered = DetailSourcePresentation([regular, ultra], pending: [], settings: settings, unfiltered: false)
        XCTAssertTrue(filtered.visible.isEmpty)
        XCTAssertEqual(filtered.alternate.map(\.id), pending.waiting.map(\.id))
        XCTAssertEqual(filtered.alternate.first?.available, true)
    }

    func testStandaloneFrierenUsesSeasonTwoWithoutChangingProviderAndHistoryKeys() throws {
        let title = LibraryItem(id: "mal:anime:59978", title: "Провожающая в последний путь Фрирен 2", kind: .series)
        let track = EpisodeNavigation.Track.aniLibria(release: 10085)
        let rows = (1...2).map {
            EpisodeNavigation.Episode(id: .init(track: track, value: "frieren-ep-\($0)"),
                                      season: "1", number: "\($0)", title: nil)
        }
        let lineup = EpisodeNavigation(rows, item: title)
        let season = try XCTUnwrap(lineup.seasons(for: track).first)
        let current = try XCTUnwrap(season.episodes.first)
        XCTAssertEqual(season.label, "Сезон 2")
        XCTAssertEqual(current.historyLabel, "Сезон 2 · Серия 1 · AniLibria · релиз 10085")
        XCTAssertEqual(current.providerSeason, "1")
        XCTAssertEqual(lineup.initialSelection(historyID: rows[0].id.historyID).episode, current.id)
        XCTAssertEqual(lineup.neighbors(of: current.id).next, rows[1].id)

        let legacy = WatchRecord(item: title, episodeID: rows[0].id.historyID, episodeLabel: rows[0].historyLabel,
                                 seconds: 500, duration: 1_500, updatedAt: .now)
        XCTAssertEqual(legacy.displayEpisodeLabel, current.historyLabel)
        let firstSeason = LibraryItem(id: "mal:anime:52991", title: "Провожающая в последний путь Фрирен", kind: .series)
        let combined = WatchRecord.record(in: [legacy], item: firstSeason, episodeID: current.id.historyID,
                                          episodeLabel: "Сезон 1 · Серия 1", seconds: 60, duration: 1_500)
        XCTAssertEqual(combined.count, 2)
        XCTAssertEqual(combined.last?.seconds, 500)
    }

    func testNamedRenditionsCanBeHiddenIndependentlyInSourcePresentation() throws {
        let regular = variant(source: .online(name: "HDRezka"), voice: "Studio", quality: "1080p", url: "1")
        let ultra = variant(source: .online(name: "HDRezka"), voice: "Studio", quality: "1080p Ultra", url: "1")
        let superHD = variant(source: .online(name: "HDRezka"), voice: "Studio", quality: "1080p Super", url: "1")
        let variants = [regular, ultra, superHD]
        var settings = DisplayQualitySettings()
        settings.select(.all(excluding: [.ultra1080]))
        let bytes = try JSONEncoder().encode(settings)
        var reloaded = try JSONDecoder().decode(DisplayQualitySettings.self, from: bytes)
        XCTAssertEqual(DetailSourcePresentation(variants, pending: [], settings: reloaded, unfiltered: false).visible, [regular, superHD])
        reloaded.select(.all(excluding: [.ultra1080, .super1080]))
        XCTAssertEqual(DetailSourcePresentation(variants, pending: [], settings: reloaded, unfiltered: false).visible, [regular])
        XCTAssertEqual(DetailSourcePresentation(variants, pending: [], settings: reloaded, unfiltered: true).visible, variants)
    }

    private func alternateAddon() -> DetailVariant {
        variant(source: .addon(manifestDigest: "fixture", name: "Kodik"), voice: "AniDUB", quality: "1080p Ultra", url: "2")
    }

    private func variant(source: DetailVariantSource, voice: String, quality: String, url: String) -> DetailVariant {
        .init(source: source, link: MediaLink(title: "Версия", url: "https://example.com/\(url).mp4", voice: voice, quality: quality))
    }
}
