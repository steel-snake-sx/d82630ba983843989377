import Foundation
import XCTest
@testable import NativeLite

final class VideoHubCatalogTests: XCTestCase {
    private let fixtureBearer = "synthetic-partner-fixture+/_~.=="

    func testBrowseAndSearchUseOnlyTheOfficialHTTPSOriginAndHeaderAuth() throws {
        let catalog = try VideoHubCatalog(partnerBearer: " \(fixtureBearer) ")
        let cursor = "opaque+/=&limit=1"
        let query = "Чёрный клевер + &cursor=bad?"
        let requests: [(URLRequest, String, [URLQueryItem])] = [
            (try catalog.browseRequest(), "/api/v1/titles", [.init(name: "limit", value: "20")]),
            (try catalog.browseRequest(cursor: cursor, limit: 12), "/api/v1/titles",
             [.init(name: "cursor", value: cursor), .init(name: "limit", value: "12")]),
            (try catalog.searchRequest(" \(query)\n", limit: 5), "/api/v1/titles/search",
             [.init(name: "q", value: query), .init(name: "limit", value: "5")])
        ]
        for (request, path, queryItems) in requests {
            let url = try XCTUnwrap(request.url)
            let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(parts.scheme, "https")
            XCTAssertEqual(parts.host, "public-api.cdnvideohub.com")
            XCTAssertNil(parts.port)
            XCTAssertNil(parts.user)
            XCTAssertEqual(parts.path, path)
            XCTAssertEqual(parts.queryItems, queryItems)
            XCTAssertFalse(parts.percentEncodedQuery?.contains("+") ?? true)
            XCTAssertFalse(url.absoluteString.contains("synthetic-partner-fixture"))
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(fixtureBearer)")
            XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        }
    }

    func testInvalidInputsAreRejectedBeforeSendingAnyRequest() throws {
        for token in ["", "  ", "Bearer fixture", "fixture\r\nX-Extra: test", "fixture\n"] {
            XCTAssertThrowsError(try VideoHubCatalog(partnerBearer: token)) {
                XCTAssertEqual($0 as? VideoHubCatalog.InputError, .invalidBearer)
            }
        }
        let catalog = try VideoHubCatalog(partnerBearer: fixtureBearer)
        XCTAssertThrowsError(try catalog.searchRequest(" \n ")) {
            XCTAssertEqual($0 as? VideoHubCatalog.InputError, .blankQuery)
        }
        XCTAssertThrowsError(try catalog.browseRequest(cursor: " \n ")) {
            XCTAssertEqual($0 as? VideoHubCatalog.InputError, .blankCursor)
        }
        for limit in [0, 101] {
            XCTAssertThrowsError(try catalog.browseRequest(limit: limit)) {
                XCTAssertEqual($0 as? VideoHubCatalog.InputError, .invalidLimit)
            }
        }
    }

    func testBrowseMapsMetadataAndRetainsOnlyAnOpaqueContinuation() throws {
        let data = Data("""
        {"items":[
          {"id":"movie-1","name":" Film ","type":"movie","year":2024,"imdb_rating":7.8,
           "poster_url":"https://images.example/film.jpg","external_ids":{"imdb":"tt123"},
           "url":"https://media.example/video.m3u8","embed_url":"https://example.com/player",
           "trailer":"https://example.com/trailer","sources":[{"title":"HLS","url":"https://media.example/video.m3u8"}]},
          {"id":"movie-1","name":"Duplicate","type":"movie"},
          {"id":"series-1","name":"Series","type":"tv","poster_url":"http://images.example/unsafe.jpg"},
          {"id":"unknown","name":"Unknown type","type":"video"},
          {"id":"blank","name":" ","type":"movie"},
          {"name":"No identifier","type":"movie"}],
         "has_more":true,"next_cursor":"next+opaque/=","total":20}
        """.utf8)
        let page = try VideoHubCatalog.decodePage(data)

        XCTAssertEqual(page.items.map(\.id), ["cdnvideohub:movie-1", "cdnvideohub:series-1"])
        XCTAssertEqual(page.items.map(\.title), ["Film", "Series"])
        XCTAssertEqual(page.items.compactMap(\.kind), [.movie, .series])
        XCTAssertEqual(page.items.first?.year, 2024)
        XCTAssertEqual(page.items.first?.rating, 7.8)
        XCTAssertEqual(page.items.first?.poster, "https://images.example/film.jpg")
        XCTAssertNil(page.items.last?.poster)
        XCTAssertEqual(page.nextCursor, "next+opaque/=")
        XCTAssertTrue(page.items.allSatisfy { $0.sources.isEmpty && $0.trailer == nil })
    }

    func testBrowseRejectsMissingOrRepeatingCursorAndStopsAtEnd() throws {
        func page(_ json: String) throws -> VideoHubCatalog.Page {
            try VideoHubCatalog.decodePage(Data(json.utf8), requestedCursor: "previous")
        }
        XCTAssertNil(try page(#"{"items":[],"has_more":false,"next_cursor":"not-a-continuation"}"#).nextCursor)
        XCTAssertThrowsError(try page(#"{"items":[],"has_more":true}"#))
        XCTAssertThrowsError(try page(#"{"items":[],"has_more":true,"next_cursor":" "}"#))
        XCTAssertThrowsError(try page(#"{"items":[],"has_more":true,"next_cursor":"previous"}"#))
    }

    func testSearchConsumesTheItemsEnvelopeWithoutProvidingPlayback() throws {
        let data = Data("""
        {"items":[{"id":"tv-2","name":"Same title","type":"tv"},
                  {"id":"film-2","name":"Same title","type":"movie","player_url":"https://example.com/player"}]}
        """.utf8)
        let cards = try VideoHubCatalog.decodeSearch(data)
        XCTAssertEqual(cards.map(\.id), ["cdnvideohub:tv-2", "cdnvideohub:film-2"])
        XCTAssertTrue(cards.allSatisfy { $0.sources.isEmpty && $0.trailer == nil })
        XCTAssertTrue(try VideoHubCatalog.decodeSearch(Data(#"{"items":[]}"#.utf8)).isEmpty)
        XCTAssertThrowsError(try VideoHubCatalog.decodeSearch(Data(#"{"error":{"code":"unauthorized"}}"#.utf8)))
    }

    func testRedirectDelegateRejectsSameOriginAndForeignTargets() throws {
        let catalog = try VideoHubCatalog(partnerBearer: fixtureBearer)
        let original = try catalog.browseRequest()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: original) // Never resumed; all responses are synthetic.
        for target in ["https://public-api.cdnvideohub.com/moved", "https://other.example/"] {
            let url = try XCTUnwrap(URL(string: target))
            let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(original.url), statusCode: 302,
                                                         httpVersion: "HTTP/1.1", headerFields: ["Location": target]))
            let cancelled = expectation(description: "Reject \(target)")
            VideoHubCatalog.NoRedirects().urlSession(session, task: task, willPerformHTTPRedirection: response,
                                                     newRequest: URLRequest(url: url)) { next in
                XCTAssertNil(next)
                cancelled.fulfill()
            }
            wait(for: [cancelled], timeout: 1)
        }
    }
}
