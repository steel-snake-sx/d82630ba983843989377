import UIKit
import XCTest
@testable import NativeLite

final class CatalogArtworkTests: XCTestCase {
    func testTMDBArtworkUsesPosterSizedRenditionAndLeavesOtherHostsAlone() throws {
        let tmdb = try XCTUnwrap(URL(string: "https://image.tmdb.org/t/p/w780/example.jpg"))
        XCTAssertEqual(CatalogArtworkLoader.sizedURL(tmdb, pixels: 192).path, "/t/p/w185/example.jpg")
        let signed = try XCTUnwrap(URL(string: "https://image.tmdb.org/t/p/w780/example.jpg?signed=abc"))
        XCTAssertEqual(CatalogArtworkLoader.sizedURL(signed, pixels: 192), signed)
        let other = try XCTUnwrap(URL(string: "https://example.org/t/p/w780/example.jpg"))
        XCTAssertEqual(CatalogArtworkLoader.sizedURL(other, pixels: 192), other)
    }

    @MainActor func testThumbnailDecodePreservesAspectAndRejectsInvalidData() async throws {
        let bounds = CGSize(width: 400, height: 600)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let data = UIGraphicsImageRenderer(size: bounds, format: format).pngData { context in
            UIColor.purple.setFill()
            context.fill(CGRect(origin: .zero, size: bounds))
        }
        let thumbnail = await CatalogArtworkLoader.decodePersonalArtwork(data, pixels: 192)
        let decoded = try XCTUnwrap(thumbnail?.cgImage)
        XCTAssertEqual(decoded.width, 128)
        XCTAssertEqual(decoded.height, 192)
        let malformed = await CatalogArtworkLoader.decodePersonalArtwork(Data("not an image".utf8), pixels: 192)
        XCTAssertNil(malformed)
    }
}
