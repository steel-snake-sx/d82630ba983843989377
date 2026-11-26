import Foundation
import XCTest
@testable import NativeLite

final class UXLibraryTests: XCTestCase {
    private typealias LibraryItem = NativeLite.LibraryItem

    func testLegacySearchHistoryMigratesWithoutResettingPrivacyOrOtherData() throws {
        let suite = "ux-library-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "save_search_history")
        defaults.set(["Фрирен", "Железный человек"], forKey: "ilampa_recent_searches")
        defaults.set(Data([1]), forKey: "watch-history-v1")

        UXSearchHistory.migrate(defaults: defaults)
        XCTAssertEqual(defaults.object(forKey: UXSearchHistory.enabledKey) as? Bool, false)
        let queries = try XCTUnwrap(defaults.data(forKey: UXSearchHistory.queriesKey))
        XCTAssertEqual(UXSearchHistory.decode(queries, as: String.self), ["Фрирен", "Железный человек"])
        defaults.set(UXSearchHistory.encode([LibraryItem(id: "tt0371746", title: "Железный человек")]),
                     forKey: UXSearchHistory.openedKey)

        defaults.set(true, forKey: UXSearchHistory.enabledKey)
        UXSearchHistory.migrate(defaults: defaults)
        XCTAssertTrue(defaults.bool(forKey: UXSearchHistory.enabledKey))

        UXSearchHistory.clearAll(defaults: defaults)
        UXSearchHistory.migrate(defaults: defaults)
        XCTAssertNil(defaults.data(forKey: UXSearchHistory.queriesKey))
        XCTAssertNil(defaults.data(forKey: UXSearchHistory.openedKey))
        XCTAssertEqual(defaults.data(forKey: "watch-history-v1"), Data([1]))
        XCTAssertTrue(defaults.bool(forKey: UXSearchHistory.enabledKey))
    }

    func testRecentQueriesTrimDeduplicateAndKeepMostRecentFirst() {
        let queries = ["фрирен"] + (0..<13).map { "query \($0)" }
        let result = UXSearchHistory.recording(query: " \nФрирен ", in: queries)
        XCTAssertEqual(result.count, 12)
        XCTAssertEqual(result.first, "Фрирен")
        XCTAssertFalse(result.contains("фрирен"))
        XCTAssertEqual(UXSearchHistory.recording(query: " \t", in: queries), queries)
    }

    func testRecentOpensPreserveIdentitiesWithoutPersistingStreamURLs() {
        let item = LibraryItem(id: "feed:private:title", title: "Example", poster: "https://example.test/signed-poster",
                               sources: [MediaLink(title: "Video", url: "https://example.test/signed-stream")],
                               trailer: "https://example.test/signed-trailer", kind: .movie,
                               backdrop: "https://example.test/signed-backdrop")
        let unrelated = LibraryItem(id: "tt0371746", title: item.title, kind: .movie)
        let opened = UXSearchHistory.recording(opened: item, in: [unrelated, item])
        XCTAssertEqual(opened.map(\.id), [item.id, unrelated.id])
        XCTAssertTrue(opened[0].sources.isEmpty)
        XCTAssertNil(opened[0].poster)
        XCTAssertNil(opened[0].trailer)
        XCTAssertNil(opened[0].backdrop)
    }

    func testArchiveCategoryKeepsBothExistingArchiveCatalogs() throws {
        let openCinema = try XCTUnwrap(OpenCinemaSource.catalog(query: "").first)
        let prelinger = LibraryItem(id: "archive:prelinger:example", title: "Archive title")
        XCTAssertTrue(CatalogCategory.archive.includes(openCinema))
        XCTAssertTrue(CatalogCategory.archive.includes(prelinger))
        XCTAssertFalse(CatalogCategory.archive.includes(LibraryItem(id: "tt1234567", title: "Movie", kind: .movie)))
    }

    func testDownloadedEpisodesSearchExactNumberAndLocalizedName() {
        let item = download(season: 3, episode: 1049, episodeTitle: "Великий финал")
        XCTAssertTrue(UXOfflineEpisodeFilter.matches(item, query: " 1049 "))
        XCTAssertTrue(UXOfflineEpisodeFilter.matches(item, query: "ФИНАЛ"))
        XCTAssertFalse(UXOfflineEpisodeFilter.matches(item, query: "104"))
        XCTAssertFalse(UXOfflineEpisodeFilter.matches(item, query: String(repeating: "9", count: 50)))
        let range = UXOfflineEpisodeFilter.rangeIndex(episode: item.episode)
        XCTAssertEqual(UXOfflineEpisodeFilter.rangeLabel(index: range), "1001–1100")
        XCTAssertEqual(UXOfflineEpisodeFilter.rangeIndex(episode: 100), 0)
        XCTAssertEqual(UXOfflineEpisodeFilter.rangeIndex(episode: 101), 1)
    }

    func testOfflineProgressUsesCanonicalCatalogIdentityAndEpisode() {
        let item = download(season: 3, episode: 7)
        let sameTitle = LibraryItem(id: "unrelated", title: item.title, kind: .series)
        let wrongTitleRecord = record(sameTitle, episodeID: "offline-3-7")
        let wrongSeasonRecord = record(item.toLibraryItem(), episodeID: "offline-1-7")
        let match = record(item.toLibraryItem(), episodeID: "offline-3-7")
        XCTAssertNil(UXOfflineHistory.record(for: item, in: [wrongTitleRecord, wrongSeasonRecord]))
        XCTAssertEqual(UXOfflineHistory.record(for: item, in: [wrongTitleRecord, wrongSeasonRecord, match])?.id, match.id)

        let film = download(season: nil, episode: nil)
        let sharedMovieRecord = record(film.toLibraryItem(), episodeID: nil)
        XCTAssertEqual(UXOfflineHistory.record(for: film, in: [sharedMovieRecord])?.id, sharedMovieRecord.id)
    }

    func testSharedEpisodeProgressPrefersStoredIDAndDoesNotGuessAmbiguousLegacyLineup() {
        var item = download(season: 3, episode: 7)
        let label = "Сезон 3 · Серия 7"
        let onlineA = record(item.toLibraryItem(), episodeID: "stremio:series:3:7", label: label + " · Stremio")
        let onlineB = record(item.toLibraryItem(), episodeID: "anilibria:42:7", label: label + " · AniLibria")
        let legacy = record(item.toLibraryItem(), episodeID: "offline-3-7", label: label)
        XCTAssertEqual(UXOfflineHistory.record(for: item, in: [onlineA])?.id, onlineA.id)
        XCTAssertEqual(UXOfflineHistory.record(for: item, in: [onlineA, onlineB, legacy])?.id, legacy.id)
        item.historyEpisodeID = onlineB.episodeID
        XCTAssertEqual(UXOfflineHistory.record(for: item, in: [onlineA, onlineB, legacy])?.id, onlineB.id)
    }

    private func record(_ item: LibraryItem, episodeID: String?, label: String? = nil) -> WatchRecord {
        WatchRecord(item: item, episodeID: episodeID, episodeLabel: label, seconds: 40, duration: 200, updatedAt: .now)
    }

    private func download(season: Int?, episode: Int?, episodeTitle: String? = nil) -> DownloadItem {
        DownloadItem(id: UUID(), mediaID: "tt1234567", title: "Example", originalTitle: nil, posterURL: nil,
                     kind: episode == nil ? .movie : .series, season: season, episode: episode, episodeTitle: episodeTitle,
                     sourceName: "Source", voice: "Dub", quality: "720p", remoteURL: "", localRelativePath: nil,
                     status: .completed, progress: 1, bytesDownloaded: 42, totalBytes: 42, speedBytesPerSec: 0,
                     errorMessage: nil, createdAt: .now, subtitles: [], hdRezkaDownload: nil, resolveFromSeason: nil,
                     retryAttempt: nil, retryAfter: nil, refreshedURL: nil, fullTransfer: nil, usesLocalStaging: nil)
    }
}
