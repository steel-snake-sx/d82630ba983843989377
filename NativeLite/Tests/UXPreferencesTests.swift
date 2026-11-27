import Foundation
import XCTest
@testable import NativeLite

final class UXPreferencesTests: XCTestCase {
    private struct Variant: Equatable {
        var source: String
        var voice = "Дубляж"
        var quality: String?
        var url: String { "https://example.org/\(source)/\(quality ?? "auto")" }
    }

    func testSoft1080pRanksWithoutHidingKodik720p() {
        let settings = DisplayQualitySettings()
        let variants = [Variant(source: "HDRezka", quality: "1080p Ultra"), Variant(source: "Kodik", quality: "720p")]
        XCTAssertEqual(visible(variants, settings), variants)
        XCTAssertEqual(settings.qualityRank("1080p Ultra", source: "HDRezka"), 0)
        XCTAssertGreaterThan(settings.qualityRank("720p", source: "Kodik"), 0)
    }

    func testStrictFilterWithIndependentKodikFallbackAndSourceOverride() {
        var settings = DisplayQualitySettings(selection: .only([.ultra1080]))
        settings.includeUnknown = false
        let ultra = Variant(source: "HDRezka", quality: "1080p Ultra")
        let kodik = Variant(source: "Kodik (Anixart)", quality: "720p")
        let filmix = Variant(source: "Filmix", quality: "480p")
        let adaptive = Variant(source: "Kodik (Anixart)", quality: nil)
        let variants = [ultra, kodik, filmix, adaptive]
        XCTAssertEqual(visible(variants, settings), [ultra])

        settings.updateRule(for: "Kodik") { $0.fallback = .allow }
        XCTAssertEqual(visible(variants, settings), [ultra, kodik])
        XCTAssertFalse(settings.permitsExplicit(kodik.quality, source: kodik.source))
        XCTAssertEqual(settings.selection, .only([.ultra1080]))

        settings.updateRule(for: "Kodik") {
            $0.fallback = .strict
            $0.selection = .only([.resolution(720)])
            $0.preferredHeight = 720
        }
        XCTAssertTrue(settings.permitsExplicit(kodik.quality, source: kodik.source))
        XCTAssertEqual(visible(variants, settings), [ultra, kodik])
        XCTAssertEqual(settings.qualityRank("720p", source: kodik.source), 0)
        XCTAssertEqual(settings.effectivePreferred(for: "HDRezka"), 1080)

        settings.includeUnknown = true
        XCTAssertEqual(visible(variants, settings), [ultra, kodik, adaptive])
    }

    func testOldSettingsAndExplicitAutoRoundTrip() throws {
        let old = Data(#"{"showAll":false,"selectedHeights":[720],"includeNearestLower":false}"#.utf8)
        var settings = try JSONDecoder().decode(DisplayQualitySettings.self, from: old)
        XCTAssertEqual(settings.selection, .only([.resolution(720)]))
        XCTAssertFalse(settings.includeNearestLower)
        XCTAssertEqual(settings.preferredHeight, 1080)
        settings.preferredHeight = nil
        settings.sourceOrder.swapAt(0, 1)
        settings.updateRule(for: "HDRezka") { $0.selection = .only([]) }
        let reloaded = try JSONDecoder().decode(DisplayQualitySettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(reloaded, settings)
        XCTAssertNil(reloaded.preferredHeight)
        XCTAssertEqual(reloaded.sourceRank("CDN VideoHub"), 0)
        XCTAssertFalse(reloaded.permitsExplicit("720p", source: "HDRezka"))
    }

    func testLegacyFullHDSelectionAllowsBothPreviouslyGroupedRenditions() throws {
        let data = Data(#"{"showAll":false,"selectedHeights":[1080],"includeNearestLower":false,"includeUnknown":false}"#.utf8)
        let settings = try JSONDecoder().decode(DisplayQualitySettings.self, from: data)
        XCTAssertEqual(settings.selection, .only([.resolution(1080), .ultra1080, .super1080]))
        XCTAssertFalse(settings.permitsExplicit("720p", source: "HDRezka"))
    }

    func testLegacyHiddenUltraMigratesAcrossInheritedAndExplicitSourceRules() throws {
        let data = Data("""
        {"showAll":true,"selectedHeights":[1080,720],"hide1080pUltra":true,"includeNearestLower":true,"includeUnknown":true,
         "sourceRules":{"hdrezka":{"selectedHeights":[1080],"fallback":"strict"},
                        "kodik":{"selectedHeights":[],"preferredHeight":0,"fallback":"allow"}}}
        """.utf8)
        let settings = try JSONDecoder().decode(DisplayQualitySettings.self, from: data)
        XCTAssertEqual(settings.selection, .all(excluding: [.ultra1080]))
        XCTAssertEqual(settings.selection(for: "HDRezka"), .only([.resolution(1080), .super1080]))
        XCTAssertEqual(settings.selection(for: "Kodik API"), .only([]))
        XCTAssertFalse(settings.permitsExplicit("1080 Ultra", source: "HDRezka"))
        XCTAssertFalse(settings.permitsExplicit("1080p Ultra", source: "Filmix"))
        XCTAssertTrue(settings.permitsExplicit("1080 Super", source: "HDRezka"))
        XCTAssertTrue(settings.permitsExplicit("900p", source: "Filmix"))
        XCTAssertTrue(settings.permitsExplicit("HLS", source: "Kodik API"))
        XCTAssertFalse(settings.allowsLower(for: "HDRezka"))
        XCTAssertTrue(settings.allowsLower(for: "Kodik API"))
        XCTAssertNil(settings.effectivePreferred(for: "Kodik API"))
        XCTAssertEqual(try JSONDecoder().decode(DisplayQualitySettings.self, from: JSONEncoder().encode(settings)), settings)
    }

    func testStartingAFixedSelectionClearsInheritedFallbacksButKeepsSourceOverrides() throws {
        let data = Data("""
        {"showAll":true,"includeNearestLower":true,"includeUnknown":true,
         "sourceRules":{"kodik":{"fallback":"allow"},"filmix":{"selectedHeights":[480],"fallback":"strict"}}}
        """.utf8)
        var settings = try JSONDecoder().decode(DisplayQualitySettings.self, from: data)
        let fullHD = Variant(source: "HDRezka", quality: "1080p")
        let inheritedLower = Variant(source: "AniLibria", quality: "720p")
        let inheritedUnknown = Variant(source: "Collaps", quality: "HLS")
        let allowedLower = Variant(source: "Kodik", quality: "720p")
        let sourceOverride = Variant(source: "Filmix", quality: "480p")
        let variants = [fullHD, inheritedLower, inheritedUnknown, allowedLower, sourceOverride]
        XCTAssertEqual(visible(variants, settings), variants)

        settings.select(.only([.resolution(1080)]))
        XCTAssertEqual(visible(variants, settings), [fullHD, allowedLower, sourceOverride])
        XCTAssertEqual(settings.rule(for: "Kodik").fallback, .allow)
        XCTAssertEqual(settings.rule(for: "Filmix").fallback, .strict)

        settings.includeNearestLower = true
        settings.includeUnknown = true
        settings.select(.only([.resolution(1080), .resolution(480)]))
        XCTAssertEqual(visible(variants, settings), variants)
    }

    func testSavingNewSelectionsPreservesTheOldSettingsForDowngrade() throws {
        let suite = "quality-preferences-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacyKey = "display-quality-filter-v1"
        let old = Data(#"{"showAll":false,"selectedHeights":[720],"hide1080pUltra":true,"sourceRules":{"hdrezka":{"selectedHeights":[1080],"fallback":"strict"}}}"#.utf8)
        defaults.set(old, forKey: legacyKey)

        var settings = DisplayQualitySettings.load(from: defaults)
        XCTAssertEqual(settings.selection, .only([.resolution(720)]))
        XCTAssertEqual(settings.selection(for: "HDRezka"), .only([.resolution(1080), .super1080]))
        XCTAssertEqual(DisplayQualitySettings.decode(Data(), from: defaults), settings)
        XCTAssertNil(defaults.data(forKey: DisplayQualitySettings.storageKey))

        settings.select(.only([.super1080]))
        settings.updateRule(for: "HDRezka") { $0.selection = .only([.ultra1080]) }
        settings.save(to: defaults)

        XCTAssertEqual(defaults.data(forKey: legacyKey), old)
        XCTAssertEqual(DisplayQualitySettings.load(from: defaults), settings)
        defaults.set(Data(#"{"showAll":true}"#.utf8), forKey: legacyKey)
        XCTAssertEqual(DisplayQualitySettings.load(from: defaults), settings)
    }

    func testCustomCatalogRejectsEmbeddedCredentialsAndRoutesTMDBToBuiltIn() {
        XCTAssertNil(CustomCatalogConfiguration.validated(name: "", address: "https://x.test/feed?token=secret", token: ""))
        XCTAssertNil(CustomCatalogConfiguration.validated(name: "", address: "https://user:pass@x.test/feed", token: ""))
        XCTAssertNil(CustomCatalogConfiguration.validated(name: "", address: "https://api.themoviedb.org/3", token: ""))
        XCTAssertNil(CustomCatalogConfiguration.validated(name: "", address: "https://x.test/feed", token: "ab\ncd"))
        let entry = CustomCatalogConfiguration.validated(name: "Мой каталог", address: "https://x.test/feed", token: "secret")
        XCTAssertEqual(entry?.address, "https://x.test/feed")
        XCTAssertEqual(entry?.name, "Мой каталог")
        XCTAssertEqual(entry?.token, "secret")
    }

    private func visible(_ variants: [Variant], _ settings: DisplayQualitySettings) -> [Variant] {
        DisplayQualityFilter.apply(variants, settings: settings, source: \.source, voice: \.voice, quality: \.quality, url: \.url)
    }
}
