import Foundation
import XCTest
@testable import NativeLite

final class StreamProxyTests: XCTestCase {
    func testSuffixRangeAvoidsHEADAndRetriesOnlyAnIncorrectResponse() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SuffixRangeFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        for host in ["valid.example", "fallback.example"] {
            SuffixRangeFixture.clear()
            let url = try XCTUnwrap(URL(string: "https://\(host)/file.mp4"))
            let (bytes, response) = try await StreamProxyServer.fetchUpstream(
                url, method: "GET", rangeHeader: "bytes=-10", sourceHint: "Range fixture", session: session
            )
            XCTAssertEqual(response.statusCode, 206)
            XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Range"), "bytes 90-99/100")
            XCTAssertEqual(response.value(forHTTPHeaderField: "X-Request-Range"),
                           host == "valid.example" ? "bytes=-10" : "bytes=90-99")
            XCTAssertEqual(SuffixRangeFixture.calls, host == "valid.example" ? ["GET bytes=-10"] : ["GET bytes=-10", "GET bytes=90-99"])
            bytes.task.cancel()
        }
    }
    private let url = URL(string: "https://media.example/film.mp4")!

    func testProviderRangeMetadataSurvivesLoopback() throws {
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": "video/mp4", "Content-Range": "bytes 500-799/12000",
            "Content-Length": "300", "Accept-Ranges": "bytes"
        ]))
        let head = String(decoding: StreamProxyServer.forwardedHead(response, mime: "video/mp4", playlist: false), as: UTF8.self)
        XCTAssertTrue(head.hasPrefix("HTTP/1.1 206 Partial Content\r\n"))
        XCTAssertTrue(head.contains("Content-Range: bytes 500-799/12000\r\n"))
        XCTAssertTrue(head.contains("Content-Length: 300\r\n"))
        XCTAssertTrue(head.contains("Accept-Ranges: bytes\r\n"))
    }

    func testUnsatisfiedRangeKeepsRealFileSize() throws {
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 416, httpVersion: nil,
                                                     headerFields: ["Content-Range": "bytes */12000", "Content-Length": "0"]))
        let head = String(decoding: StreamProxyServer.forwardedHead(response, mime: "video/mp4", playlist: false), as: UTF8.self)
        XCTAssertTrue(head.hasPrefix("HTTP/1.1 416 Range Not Satisfiable\r\n"))
        XCTAssertTrue(head.contains("Content-Range: bytes */12000\r\n"))
    }

    func testPlaylistHEADDoesNotClaimTheUnrewrittenLength() throws {
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                     headerFields: ["Content-Length": "150"]))
        let head = String(decoding: StreamProxyServer.forwardedHead(response, mime: "text/plain", playlist: true), as: UTF8.self)
        XCTAssertTrue(head.contains("Content-Type: application/vnd.apple.mpegurl\r\n"))
        XCTAssertFalse(head.contains("Content-Length"))
    }

    func testOpenEndedRangeAtZeroCanUseACompleteIdentityResponse() throws {
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                     headerFields: ["Content-Length": "2260415656"]))
        let open = String(decoding: StreamProxyServer.forwardedHead(response, mime: "video/mp4", playlist: false,
                                                                   requestedRange: "bytes=0-"), as: UTF8.self)
        XCTAssertTrue(open.hasPrefix("HTTP/1.1 206 Partial Content"))
        XCTAssertTrue(open.contains("Content-Range: bytes 0-2260415655/2260415656"))
        let later = String(decoding: StreamProxyServer.forwardedHead(response, mime: "video/mp4", playlist: false,
                                                                    requestedRange: "bytes=16-"), as: UTF8.self)
        XCTAssertTrue(later.hasPrefix("HTTP/1.1 200 OK"))
        XCTAssertFalse(later.contains("Content-Range:"))
    }

    func testSuffixRangeUsesRealEndAndRejectsBytesFromBeginning() {
        XCTAssertEqual(StreamProxyServer.explicitSuffix("bytes=-65536", size: 2_260_415_656),
                       "bytes=2260350120-2260415655")
        XCTAssertNil(StreamProxyServer.explicitSuffix("bytes=-65536", size: -1))
        XCTAssertFalse(StreamProxyServer.satisfiesRange("bytes 0-65536/2260415656", requested: "bytes=-65536"))
        XCTAssertTrue(StreamProxyServer.satisfiesRange("bytes 2260350120-2260415655/2260415656", requested: "bytes=-65536"))
        XCTAssertTrue(StreamProxyServer.satisfiesRange("bytes 999-999/1000", requested: "bytes=999-1005"))
        XCTAssertTrue(StreamProxyServer.satisfiesRange("bytes 999-1022/2000", requested: "bytes=999-"))
    }
}

private final class SuffixRangeFixture: URLProtocol {
    private static let lock = NSLock()
    private static var recorded: [String] = []
    static var calls: [String] { lock.withLock { recorded } }
    static func clear() { lock.withLock { recorded.removeAll() } }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix(".example") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let method = request.httpMethod ?? ""
        let range = request.value(forHTTPHeaderField: "Range") ?? ""
        Self.lock.withLock { Self.recorded.append("\(method) \(range)") }
        let bad = url.host == "fallback.example" && range == "bytes=-10"
        let headers = [
            "Content-Range": bad ? "bytes 0-9/100" : "bytes 90-99/100",
            "Content-Length": "10", "X-Request-Range": range
        ]
        let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(repeating: 0, count: 10))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
