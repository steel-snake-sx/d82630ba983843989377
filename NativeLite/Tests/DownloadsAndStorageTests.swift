import Foundation
import XCTest
@testable import NativeLite

final class DownloadsAndStorageTests: XCTestCase {
    func testTitleMatchingForFrierenAndBlackClover() {
        let queriesFrieren = ["Провожающая в последний путь Фрирен", "Sousou no Frieren"]
        // Reordered title with [ТВ-1] suffix on HDRezka
        let rezkaResults = [
            HDRezkaSource.SearchResult(
                id: "62195",
                title: "Фрирен, провожающая в последний путь [ТВ-1]",
                originalTitle: nil,
                year: 2023,
                url: URL(string: "https://rezka.ag/62195.html")!,
                posterURL: nil
            ),
            HDRezkaSource.SearchResult(
                id: "85860",
                title: "Фрирен, провожающая в последний путь [ТВ-2]",
                originalTitle: nil,
                year: 2026,
                url: URL(string: "https://rezka.ag/85860.html")!,
                posterURL: nil
            )
        ]

        let s1 = OnlineResolver.pickRezkaMatch(from: rezkaResults, titles: queriesFrieren, year: 2023, season: 1)
        XCTAssertEqual(s1?.id, "62195")
        let s2 = OnlineResolver.pickRezkaMatch(from: rezkaResults, titles: queriesFrieren, year: 2023, season: 2)
        XCTAssertEqual(s2?.id, "85860")

        // AniLibria false-positive rejection: "Чёрный клевер" must NOT match "Чёрный призыватель"
        let alFalse = AniLibriaSource.SearchRelease(
            id: 9222,
            year: 2022,
            name: .init(main: "Чёрный призыватель", english: "Black Summoner"),
            type: .init(value: "TV"),
            episodes_total: 12,
            is_blocked_by_geo: false,
            is_blocked_by_copyrights: false
        )
        let pickedFalse = AniLibriaSource.pickBestRelease(
            from: [alFalse],
            queries: ["Чёрный клевер", "Black Clover"],
            year: 2017,
            season: 1,
            kind: .series
        )
        XCTAssertNil(pickedFalse)

        // AniLibria Frieren S1 vs S2
        let alS1 = AniLibriaSource.SearchRelease(
            id: 9542,
            year: 2023,
            name: .init(main: "Провожающая в последний путь Фрирен", english: "Sousou no Frieren"),
            type: .init(value: "TV"),
            episodes_total: 28,
            is_blocked_by_geo: false,
            is_blocked_by_copyrights: false
        )
        let alS2 = AniLibriaSource.SearchRelease(
            id: 10085,
            year: 2026,
            name: .init(main: "Провожающая в последний путь Фрирен 2", english: "Sousou no Frieren 2nd Season"),
            type: .init(value: "TV"),
            episodes_total: 10,
            is_blocked_by_geo: false,
            is_blocked_by_copyrights: false
        )
        XCTAssertEqual(
            AniLibriaSource.pickBestRelease(from: [alS1, alS2], queries: queriesFrieren, year: 2023, season: 2, kind: .series)?.id,
            10085
        )
    }

    func testAnimeDetectionIncludesGenresAndIDs() {
        let tmdbAnimeSearch = LibraryItem(
            id: "tmdb:tv:209867",
            title: "Провожающая в последний путь Фрирен",
            overview: "",
            kind: .series,
            anime: nil,
            genres: ["Анимация", "Фэнтези"]
        )
        XCTAssertTrue(OnlineResolver.isAnimeLike(tmdbAnimeSearch))

        let nonAnimeMovie = LibraryItem(
            id: "tmdb:movie:550",
            title: "Бойцовский клуб",
            overview: "",
            kind: .movie,
            anime: nil,
            genres: ["Драма", "Триллер"]
        )
        XCTAssertFalse(OnlineResolver.isAnimeLike(nonAnimeMovie))
    }

    func testDisplayQualityFilterDeduplicatesAndAppliesNearestLower() {
        struct Variant {
            let source: String
            let voice: String
            let quality: String
            let url: String
        }

        let items = [
            Variant(source: "HDRezka", voice: "AniLibria", quality: "2160p", url: "https://ex/2160.m3u8"),
            Variant(source: "HDRezka", voice: "AniLibria", quality: "1080p", url: "https://ex/1080.m3u8"),
            Variant(source: "HDRezka", voice: "AniLibria", quality: "1080p", url: "https://ex/1080.m3u8"), // duplicate
            Variant(source: "HDRezka", voice: "AniLibria", quality: "720p", url: "https://ex/720.m3u8"),
            Variant(source: "HDRezka", voice: "AniLibria", quality: "480p", url: "https://ex/480.m3u8"),
            // Voice 2 only goes up to 480p and 360p -> nearest lower fallback should return 480p
            Variant(source: "AniLibria", voice: "AniLibria", quality: "480p", url: "https://al/480.m3u8"),
            Variant(source: "AniLibria", voice: "AniLibria", quality: "360p", url: "https://al/360.m3u8")
        ]

        let settings = DisplayQualitySettings(showAll: false, selectedHeights: [1080, 720], includeNearestLower: true)
        let filtered = DisplayQualityFilter.apply(
            items,
            settings: settings,
            source: \.source,
            voice: \.voice,
            quality: \.quality,
            url: \.url
        )
        XCTAssertEqual(filtered.count, 3)
        XCTAssertEqual(filtered.map(\.quality), ["1080p", "720p", "480p"])

        let strictSettings = DisplayQualitySettings(showAll: false, selectedHeights: [1080, 720], includeNearestLower: false)
        let strict = DisplayQualityFilter.apply(
            items,
            settings: strictSettings,
            source: \.source,
            voice: \.voice,
            quality: \.quality,
            url: \.url
        )
        XCTAssertEqual(strict.map(\.quality), ["1080p", "720p"])
    }

    func testHLSOfflinePlaylistParsingAndRewriting() throws {
        let baseURL = URL(string: "https://cdn.example/video/1080/")!
        let master = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=1200000,RESOLUTION=1280x720
        720/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=2800000,RESOLUTION=1920x1080
        1080/index.m3u8
        """
        let masterBase = URL(string: "https://cdn.example/video/master.m3u8")!
        let variants = HLSOfflinePlaylist.parseMasterVariants(master, baseURL: masterBase)
        XCTAssertEqual(variants.count, 2)
        XCTAssertEqual(
            HLSOfflinePlaylist.pickMasterVariant(variants, preferredQuality: "720p")?.url.absoluteString,
            "https://cdn.example/video/720/index.m3u8"
        )
        XCTAssertNil(HLSOfflinePlaylist.pickMasterVariant(variants, preferredQuality: "2160p"))
        XCTAssertNil(HLSOfflinePlaylist.pickMasterVariant(variants, preferredQuality: "1080p Ultra"))
        XCTAssertEqual(DisplayQualityFilter.renditionKey("FHD"), DisplayQualityFilter.renditionKey("1080p"))
        XCTAssertNotEqual(DisplayQualityFilter.renditionKey("1080p Ultra"), DisplayQualityFilter.renditionKey("1080p"))

        let media = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-KEY:METHOD=AES-128,URI="enc.key"
        #EXTINF:6.0,
        seg0.ts
        #EXTINF:6.0,
        seg1.ts
        #EXT-X-ENDLIST
        """
        let parsed = HLSOfflinePlaylist.parseMediaPlaylist(media, baseURL: baseURL)
        XCTAssertEqual(parsed.keyURLs.count, 1)
        XCTAssertEqual(parsed.segmentURLs.count, 2)

        let rewritten = HLSOfflinePlaylist.rewriteLocalPlaylist(
            media,
            baseURL: baseURL,
            replacements: [
                URL(string: "https://cdn.example/video/1080/enc.key")!: "key_0.bin",
                URL(string: "https://cdn.example/video/1080/seg0.ts")!: "seg_00000.ts",
                URL(string: "https://cdn.example/video/1080/seg1.ts")!: "seg_00001.ts"
            ]
        )
        XCTAssertTrue(rewritten.contains(#"URI="key_0.bin""#))
        XCTAssertTrue(rewritten.contains("seg_00000.ts"))
        XCTAssertTrue(rewritten.contains("seg_00001.ts"))
    }

    @MainActor
    func testDownloadManagerQueueLifecycleAndPersistence() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("dl-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let indexURL = tmpDir.appendingPathComponent("index.json")
        let manager = DownloadManager(indexFileURL: indexURL, useBackgroundSession: false)
        let req = DownloadRequest(
            mediaID: "tmdb:tv:209867",
            title: "Фрирен",
            originalTitle: "Sousou no Frieren",
            posterURL: nil,
            kind: .series,
            season: 1,
            episode: 1,
            episodeTitle: "Конец приключения",
            sourceName: "AniLibria",
            voice: "AniLibria",
            quality: "1080p",
            remoteURL: "https://invalid.example.invalid/ep1.mp4",
            subtitles: []
        )
        let res = manager.enqueue([req])
        XCTAssertEqual(res.added, 1)
        XCTAssertEqual(manager.items.count, 1)

        // Duplicate exact item is skipped
        let dup = manager.enqueue([req])
        XCTAssertEqual(dup.added, 0)

        let id = try XCTUnwrap(manager.items.first?.id)
        manager.pause(id: id)
        XCTAssertEqual(manager.items.first?.status, .paused)

        // Verify persisted on disk
        let reloaded = DownloadManager(indexFileURL: indexURL, useBackgroundSession: false)
        XCTAssertEqual(reloaded.items.count, 1)
        XCTAssertEqual(reloaded.items.first?.voice, "AniLibria")
        XCTAssertEqual(reloaded.items.first?.quality, "1080p")

        manager.cancelAndDelete(id: id)
        XCTAssertTrue(manager.items.isEmpty)
    }

    func testStorageDirectorySizeCalculation() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("storage-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let payload = Data(repeating: 0xAB, count: 4096)
        try payload.write(to: tmpDir.appendingPathComponent("sample.bin"))
        let size = StorageManager.directorySize(at: tmpDir)
        XCTAssertGreaterThanOrEqual(size, 4096)
    }
}
