import XCTest
@testable import NativeLite

final class PublicMediaTests: XCTestCase {
    private let itemID = "archive:prelinger:DuckandC1951"

    func testSearchUsesOneBoundedOfficialRequestAndPlainTitleWords() throws {
        let browse = try XCTUnwrap(PublicMediaSource.catalogRequest(query: "  "))
        let browseURL = try XCTUnwrap(browse.url)
        let params = URLComponents(url: browseURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(browseURL.host, "archive.org")
        XCTAssertEqual(browseURL.path, "/advancedsearch.php")
        XCTAssertEqual(params.first { $0.name == "rows" }?.value, "20")
        XCTAssertEqual(params.first { $0.name == "sort[]" }?.value, "downloads desc")
        XCTAssertEqual(browse.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertTrue(browse.value(forHTTPHeaderField: "User-Agent")?.contains("iLampaLite/") == true)

        let search = try XCTUnwrap(PublicMediaSource.catalogRequest(query: "Duck) OR mediatype:books&sort=bad"))
        let items = URLComponents(url: try XCTUnwrap(search.url), resolvingAgainstBaseURL: false)?.queryItems
        let expression = items?.first { $0.name == "q" }?.value
        XCTAssertEqual(expression, "collection:prelinger AND mediatype:movies AND licenseurl:* AND format:h.264 AND title:(duck or mediatype books sort bad)")
        XCTAssertFalse(items?.contains { $0.name == "sort" || $0.name == "sort[]" } ?? true)
        XCTAssertNil(PublicMediaSource.catalogRequest(query: "*:(?)"))
    }

    func testCatalogOnlyOffersDedicatedIdentifiableFilmsWithAnIndexedMP4Format() throws {
        let data = Data("""
        {"response":{"docs":[
          {"identifier":"DuckandC1951","title":" Duck and Cover ","date":"1951-01-01T00:00:00Z",
           "mediatype":"movies","format":["MPEG2","h.264 IA"],"licenseurl":"http://creativecommons.org/licenses/publicdomain/"},
          {"identifier":"DuckandC1951","title":"Duplicate","mediatype":"movies","format":"h.264",
           "licenseurl":"https://creativecommons.org/licenses/publicdomain"},
          {"identifier":"other","title":"Other license","mediatype":"movies","format":"h.264",
           "licenseurl":"https://creativecommons.org/licenses/by-nc/4.0/"},
          {"identifier":"audio","title":"An audio item","mediatype":"audio","format":"h.264",
           "licenseurl":"http://creativecommons.org/licenses/publicdomain/"},
          {"identifier":"noMP4","title":"No MP4","mediatype":"movies","format":["Ogg Video","MPEG2"],
           "licenseurl":"http://creativecommons.org/licenses/publicdomain/"},
          {"identifier":"../bad","title":"Unsafe URL","mediatype":"movies","format":"h.264",
           "licenseurl":"http://creativecommons.org/licenses/publicdomain/"},
          {"identifier":"noRights","title":"No rights data","mediatype":"movies","format":"h.264"}]}}
        """.utf8)
        let items = try PublicMediaSource.decodeCatalog(data)
        XCTAssertEqual(items.map(\.id), [itemID])
        XCTAssertEqual(items.first?.title, "Duck and Cover")
        XCTAssertEqual(items.first?.year, 1951)
        XCTAssertEqual(items.first?.kind, .movie)
        XCTAssertEqual(items.first?.poster, "https://archive.org/services/img/DuckandC1951")
        XCTAssertTrue(items.first?.sources.isEmpty == true)
        XCTAssertThrowsError(try PublicMediaSource.decodeCatalog(Data(#"{"error":"backend unavailable"}"#.utf8)))
    }

    func testPlaybackChoosesOnlyPublicH264DerivativesAndEncodesOneFileSegment() throws {
        let data = metadata(files: """
        [
          {"name":"other.mp4","format":"h.264","source":"derivative"},
          {"name":"private.mp4","format":"h.264 IA","source":"derivative","private":"true"},
          {"name":"../bad.mp4","format":"h.264 IA","source":"derivative"},
          {"name":"playlist.m3u8","format":"h.264 IA","source":"derivative"},
          {"name":"original.mp4","format":"h.264 IA","source":"original"},
          {"name":"wrong-codec.mp4","format":"MPEG4","source":"derivative"},
          {"name":"Film #1 + 50%.mp4","format":"h.264 IA","source":"derivative","height":"480"}
        ]
        """)
        let link = try XCTUnwrap(PublicMediaSource.decodeCandidate(data, itemID: itemID))
        XCTAssertEqual(link.url, "https://archive.org/download/DuckandC1951/Film%20%231%20%2B%2050%25.mp4")
        XCTAssertEqual(link.quality, "480p")
        XCTAssertNil(link.opensExternally)
        XCTAssertEqual(try PlaybackLocation(link.url).playableURL.host, "archive.org")
        XCTAssertThrowsError(try PublicMediaSource.decodeCandidate(data, itemID: "archive:prelinger:../bad"))
        XCTAssertTrue(PublicMediaSource.handles(itemID))
        XCTAssertFalse(PublicMediaSource.handles("archive:prelinger:%2e%2e"))
        XCTAssertFalse(PublicMediaSource.handles("tmdb:movie:1"))
    }

    func testPlaybackRechecksAccessCollectionAndExactRights() throws {
        let normal = try PublicMediaSource.decodeCandidate(metadata(), itemID: itemID)
        XCTAssertEqual(normal?.url, "https://archive.org/download/DuckandC1951/DuckandC1951.ia.mp4")
        for unavailable in [
            metadata(id: "OtherMovie"),
            metadata(collection: #"["moviesandfilms"]"#),
            metadata(license: "https://creativecommons.org.evil.example/licenses/publicdomain/"),
            metadata(restriction: #","access-restricted-item":true"#),
            metadata(restriction: #","access-restricted-item":"1""#),
            metadata(extra: #","is_dark":true"#),
            metadata(files: #" [{"name":"only.mov","format":"h.264","source":"derivative"}] "#),
            Data(" [] ".utf8)
        ] {
            XCTAssertNil(try PublicMediaSource.decodeCandidate(unavailable, itemID: itemID))
        }
        XCTAssertThrowsError(try PublicMediaSource.decodeCandidate(Data(#"{"error":"offline"}"#.utf8), itemID: itemID))
    }

    func testByteRangeRejectsWebpagesIgnoredRangesAndForeignRedirects() throws {
        let cdn = "https://dn790001.ca.archive.org/0/items/DuckandC1951/DuckandC1951.ia.mp4"
        XCTAssertTrue(PublicMediaSource.validMP4Range(try response(url: cdn)))
        XCTAssertFalse(PublicMediaSource.validMP4Range(try response(url: cdn, type: "text/html")))
        XCTAssertFalse(PublicMediaSource.validMP4Range(try response(url: cdn, status: 200)))
        XCTAssertFalse(PublicMediaSource.validMP4Range(try response(url: cdn, range: "bytes 31-62/53299301")))
        XCTAssertFalse(PublicMediaSource.validMP4Range(try response(url: cdn, length: "10000000")))
        XCTAssertFalse(PublicMediaSource.validMP4Range(try response(url: "https://archive.org.example/looks.mp4")))
        XCTAssertFalse(PublicMediaSource.validMP4Range(try response(url: "https://archive.org/details/DuckandC1951")))
        var mp4 = Data([0, 0, 0, 32])
        mp4.append(contentsOf: "ftypisom".utf8)
        mp4.append(contentsOf: Array(repeating: 0, count: 20))
        XCTAssertTrue(PublicMediaSource.hasMP4Signature(mp4))
        XCTAssertFalse(PublicMediaSource.hasMP4Signature(Data(mp4.dropLast())))
        XCTAssertFalse(PublicMediaSource.hasMP4Signature(Data(String(repeating: "<html>!!", count: 4).utf8)))
    }

    private func metadata(id: String = "DuckandC1951", collection: String = #""prelinger""#,
                          license: String = "http://creativecommons.org/licenses/publicdomain/",
                          restriction: String = "", extra: String = "",
                          files: String = """
                          [{"name":"DuckandC1951.ia.mp4","format":"h.264 IA","source":"derivative","height":"480"}]
                          """) -> Data {
        Data("""
        {"metadata":{"identifier":"\(id)","mediatype":"movies","collection":\(collection),"licenseurl":"\(license)"\(restriction)},
         "files":\(files)\(extra)}
        """.utf8)
    }

    private func response(url: String, status: Int = 206, type: String = "video/mp4",
                          range: String = "bytes 0-31/53299301", length: String = "32") throws -> HTTPURLResponse {
        try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(URL(string: url)), statusCode: status, httpVersion: "HTTP/1.1",
                                      headerFields: ["Content-Type": type, "Content-Range": range, "Content-Length": length]))
    }
}
