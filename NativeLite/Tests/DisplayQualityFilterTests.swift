import XCTest
@testable import NativeLite

final class DisplayQualityFilterTests: XCTestCase {
    private struct Stream: Equatable {
        let source: String
        let voice: String
        let quality: String?
        let url: String

        init(_ source: String, _ quality: String?, _ url: String, voice: String = "Дубляж") {
            self.source = source
            self.voice = voice
            self.quality = quality
            self.url = "https://example.test/\(url)"
        }
    }

    func testPreferredQualityDoesNotFilterOrReorderStreams() {
        let streams = [Stream("HDRezka", "720p", "a"), Stream("Kodik", "480p", "b"),
                       Stream("HDRezka", "1080p", "c")]
        let settings = DisplayQualitySettings()

        XCTAssertEqual(visible(streams, settings), streams)
        XCTAssertLessThan(settings.qualityRank("1080p", source: "HDRezka"),
                          settings.qualityRank("720p", source: "HDRezka"))
    }

    func testOnlySelectedResolutionIsVisibleAcrossSourcesAndVoices() {
        let fullHD = Stream("HDRezka", "Full HD", "fhd")
        let hd = Stream("Kodik", "720p", "hd")
        let fourK = Stream("HDRezka", "4K", "4k")
        let sd = Stream("Filmix", "480p", "sd")
        let otherVoice = Stream("HDRezka", "720p", "original", voice: "Оригинал")
        let adaptive = Stream("Kodik", "HLS", "auto")
        let streams = [fourK, fullHD, hd, sd, otherVoice, adaptive]
        var settings = DisplayQualitySettings(selection: .only([]))

        toggle(.resolution(1080), in: &settings)
        XCTAssertEqual(visible(streams, settings), [fullHD])
        toggle(.resolution(720), in: &settings)
        XCTAssertEqual(visible(streams, settings), [fullHD, hd, otherVoice])
        toggle(.resolution(480), in: &settings)
        XCTAssertEqual(visible(streams, settings), [fullHD, hd, sd, otherVoice])
        toggle(.resolution(1080), in: &settings)
        XCTAssertEqual(visible(streams, settings), [hd, sd, otherVoice])
    }

    func testFallbackIsNearestLowerOnlyWhenTheSourceAndVoiceHaveNoExactMatch() {
        let exact = Stream("HDRezka", "1080p", "a")
        let hidden = Stream(" hdrezka ", "720p", "b", voice: " дубляж ")
        let otherVoice = Stream("HDRezka", "720p", "c", voice: "Оригинал")
        let kodik = Stream("Kodik (Anixart)", "720p", "d")
        let lower = Stream("Kodik (Anixart)", "360p", "e")
        let higher = Stream("Kodik (Anixart)", "1440p", "f")
        let onlyHigher = Stream("Filmix", "2160p", "g")
        let adaptive = Stream("Kodik (Anixart)", "HLS", "h")
        let streams = [exact, hidden, otherVoice, kodik, lower, higher, onlyHigher, adaptive]
        var settings = DisplayQualitySettings(selection: .only([.resolution(1080), .resolution(480)]), includeNearestLower: true)
        settings.includeUnknown = false

        XCTAssertEqual(visible(streams, settings), [exact, otherVoice, kodik])

        settings.updateRule(for: "Kodik API") { $0.fallback = .strict }
        XCTAssertEqual(visible(streams, settings), [exact, otherVoice])

        settings.includeNearestLower = false
        settings.updateRule(for: "Anixart") { $0.fallback = .allow }
        XCTAssertEqual(visible(streams, settings), [exact, kodik])
        XCTAssertFalse(settings.permitsExplicit(kodik.quality, source: kodik.source))

        settings.includeUnknown = true
        XCTAssertEqual(visible(streams, settings), [exact, kodik, adaptive])
    }

    func testExplicitSourceResolutionsOverrideGlobalSelectionWithoutWideningAnEmptyRule() {
        let kodik = Stream("Kodik (Anixart)", "720p", "a")
        let kodikLower = Stream("Kodik (Anixart)", "480p", "b")
        let rezka = Stream("HDRezka", "1080p", "c")
        let rezkaUnknown = Stream("HDRezka", nil, "d")
        let filmix = Stream("Filmix", "720p", "e")
        let streams = [kodik, kodikLower, rezka, rezkaUnknown, filmix]
        var settings = DisplayQualitySettings(selection: .only([.resolution(1080)]))
        settings.includeUnknown = false
        settings.updateRule(for: "Kodik") { $0.selection = .only([.resolution(720)]) }
        settings.updateRule(for: "HDRezka") {
            $0.selection = .only([])
            $0.fallback = .allow
        }

        XCTAssertEqual(visible(streams, settings), [kodik])
        settings.select(.all())
        settings.includeUnknown = true
        XCTAssertEqual(visible(streams, settings), [kodik, rezkaUnknown, filmix])
    }

    func testNamed1080RenditionsAreRecognizedAndIndependentlySelectable() {
        let inferred = MediaLink(title: "HDRezka · Дубляж · 1080P  ULTRA", url: "https://example.test/video")
        let explicit = MediaLink(title: inferred.title, url: inferred.url, quality: "1080p")
        let superLink = MediaLink(title: "HDRezka · Дубляж · 1080 Super", url: inferred.url)
        XCTAssertEqual(StreamQuality.declaredLabel(for: inferred), "1080p Ultra")
        XCTAssertEqual(StreamQuality.declaredLabel(for: explicit), "1080p")
        XCTAssertEqual(StreamQuality.declaredLabel(for: superLink), "1080p Super")
        let ultra = Stream("HDRezka", StreamQuality.declaredLabel(for: inferred), "video")
        let superHD = Stream("HDRezka", StreamQuality.declaredLabel(for: superLink), "video")
        let regular = Stream("HDRezka", StreamQuality.declaredLabel(for: explicit), "video")
        let alias = Stream("HDRezka", "Full HD", "video")
        let streams = [ultra, superHD, regular, alias, ultra]
        var settings = DisplayQualitySettings()

        XCTAssertEqual(visible(streams, settings), [ultra, superHD, regular])
        toggle(.ultra1080, in: &settings)
        XCTAssertEqual(visible(streams, settings), [superHD, regular])
        toggle(.super1080, in: &settings)
        XCTAssertEqual(visible(streams, settings), [regular])
        settings.select(.only([.ultra1080]))
        XCTAssertEqual(visible(streams, settings), [ultra])
        settings.select(.only([.super1080]))
        XCTAssertEqual(visible(streams, settings), [superHD])
        XCTAssertNotEqual(DisplayQualityFilter.renditionKey("1080p Ultra"), DisplayQualityFilter.renditionKey("1080p"))
        XCTAssertNotEqual(DisplayQualityFilter.renditionKey("1080p Super"), DisplayQualityFilter.renditionKey("1080p Ultra"))
        XCTAssertEqual(DisplayQualityFilter.renditionKey("1080 Super"), DisplayQualityFilter.renditionKey("1080p Super"))
        XCTAssertNotEqual(DisplayQualityFilter.renditionKey("1080i"), DisplayQualityFilter.renditionKey("1080p"))
    }

    func testFallbackDoesNotRestoreUncheckedNamedRenditions() {
        let streams = [Stream("HDRezka", "1080p Ultra", "ultra"), Stream("HDRezka", "1080p Super", "super"),
                       Stream("HDRezka", "720p", "regular")]
        let settings = DisplayQualitySettings(selection: .only([.resolution(2160)]), includeNearestLower: true)

        XCTAssertEqual(visible(streams, settings), [streams[2]])
    }

    func testResolutionParsingDoesNotMistakeIncidentalNumbersForFixedQuality() {
        XCTAssertEqual(DisplayQualityFilter.height(from: "8K"), 4320)
        XCTAssertEqual(DisplayQualityFilter.height(from: "576p HEVC"), 576)
        XCTAssertEqual(DisplayQualityFilter.height(from: "720p (4K remaster)"), 720)
        XCTAssertNil(DisplayQualityFilter.height(from: "HDRIP x1080"))
        XCTAssertNil(DisplayQualityFilter.height(from: "HLS 72000 kb/s"))
        XCTAssertNil(StreamQuality.declared(in: "HDTVRip x264"))
    }

    func testBatchDownloadNeverPreselectsOrRetainsAHiddenStream() {
        let hidden = variant(.online(name: "HDRezka"), "2160p", "hidden")
        let otherVoice = variant(hidden.source, "1080p", "other", voice: "Оригинал")
        let allowed = variant(hidden.source, "1080p Ultra", "ultra")
        let kodik = variant(.online(name: "Kodik (Anixart)"), "720p", "kodik")
        let adaptive = variant(.online(name: "CDN VideoHub"), "HLS", "adaptive")
        let external = DetailVariant(source: .online(name: "Filmix"),
                                     link: MediaLink(title: "1080p", url: "https://example.test/external", opensExternally: true))
        let download = DownloadVariantSelection(initial: hidden, currentEpisode: nil, seasonEpisodes: [], seasonLabel: nil)
        let sources = [otherVoice, allowed, kodik, adaptive, external]
        var settings = DisplayQualitySettings(selection: .only([.resolution(1080), .ultra1080]))
        settings.includeUnknown = false
        settings.updateRule(for: "Kodik") { $0.fallback = .allow }

        let available = download.availableVariants(sources, settings: settings)
        XCTAssertEqual(available, [otherVoice, allowed, kodik])
        XCTAssertEqual(download.selectedVariant(in: available), allowed)
        XCTAssertEqual(download.selectedVariant(in: available, choice: hidden), allowed)
        XCTAssertEqual(download.selectedVariant(in: available, choice: kodik), kodik)
        toggle(.ultra1080, in: &settings)
        let withoutUltra = download.availableVariants(sources, settings: settings)
        XCTAssertEqual(withoutUltra, [otherVoice, kodik])
        XCTAssertNotEqual(download.selectedVariant(in: withoutUltra, choice: allowed), allowed)
        let none = download.availableVariants([external, adaptive], settings: settings)
        XCTAssertTrue(none.isEmpty)
        XCTAssertNil(download.selectedVariant(in: none, choice: hidden))
    }

    func testBatchKeepsFallbackAndDeduplicationIndependentForAddonsNamedAlike() {
        let first = DetailVariantSource.addon(manifestDigest: "first", name: "Addon")
        let second = DetailVariantSource.addon(manifestDigest: "second", name: "Addon")
        let third = DetailVariantSource.addon(manifestDigest: "third", name: "Addon")
        let exact = variant(first, "1080p", "a")
        let fallback = variant(second, "720p", "b")
        let sameURL = variant(third, "1080p", "a")
        let download = DownloadVariantSelection(initial: exact, currentEpisode: nil, seasonEpisodes: [], seasonLabel: nil)
        let settings = DisplayQualitySettings(selection: .only([.resolution(1080)]), includeNearestLower: true)

        XCTAssertEqual(download.availableVariants([fallback, sameURL], settings: settings), [exact, fallback, sameURL])
    }

    func testBatchKeepsDistinctStreamVersionsWithTheSameMediaURL() {
        let initial = variant(.online(name: "HDRezka"), "1080p", "shared")
        var link = initial.link
        link.continuityID = "alternate-version"
        let alternate = DetailVariant(source: initial.source, link: link)
        let download = DownloadVariantSelection(initial: initial, currentEpisode: nil, seasonEpisodes: [], seasonLabel: nil)
        let settings = DisplayQualitySettings(selection: .only([.resolution(1080)]))

        XCTAssertEqual(download.availableVariants([initial, alternate], settings: settings), [initial, alternate])
    }

    private func toggle(_ option: StreamQuality.Option, in settings: inout DisplayQualitySettings) {
        var selection = settings.selection
        selection.toggle(option)
        settings.select(selection)
    }

    private func visible(_ streams: [Stream], _ settings: DisplayQualitySettings) -> [Stream] {
        DisplayQualityFilter.apply(streams, settings: settings, source: \.source, voice: \.voice, quality: \.quality, url: \.url)
    }

    private func variant(_ source: DetailVariantSource, _ quality: String, _ url: String, voice: String = "Дубляж") -> DetailVariant {
        DetailVariant(source: source, link: MediaLink(title: quality, url: "https://example.test/\(url).mp4",
                                                      voice: voice, quality: quality))
    }
}
