import Foundation
import XCTest
@testable import NativeLite

final class TorrentHTTPServerTests: XCTestCase {
    private final class FileFixture: TorrentChunkSource, @unchecked Sendable {
        let contents: Data
        let onRead: (() -> Void)?
        let onClose: (() -> Void)?

        init(contents: Data = Data(), onRead: (() -> Void)? = nil, onClose: (() -> Void)? = nil) {
            self.contents = contents
            self.onRead = onRead
            self.onClose = onClose
        }

        func readChunk(offset: Int64, length: Int32, transfer: UUID) async -> TorrentChunk {
            onRead?()
            guard !contents.isEmpty else { return .pending }
            let start = Int(offset)
            return .data(contents.subdata(in: start..<min(contents.count, start + Int(length))))
        }

        func endRead(_ transfer: UUID) { onClose?() }
    }

    func testParallelDisjointRangesThroughTheRealLoopbackServer() async throws {
        let data = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 / 7) })
        let server = TorrentHTTPServer(loader: FileFixture(contents: data), fileSize: Int64(data.count), fileExtension: "mkv")
        let url = try await server.start()
        defer { server.stop() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        func range(_ header: String) async throws -> (Data, HTTPURLResponse) {
            var request = URLRequest(url: url, timeoutInterval: 8)
            request.setValue(header, forHTTPHeaderField: "Range")
            let (bytes, response) = try await session.data(for: request)
            return (bytes, try XCTUnwrap(response as? HTTPURLResponse))
        }

        async let beginning = range("bytes=15-999")
        async let end = range("bytes=-38")
        let (head, tail) = try await (beginning, end)
        XCTAssertEqual(head.1.statusCode, 206)
        XCTAssertEqual(head.1.value(forHTTPHeaderField: "Content-Range"), "bytes 15-999/200000")
        XCTAssertEqual(head.0, data.subdata(in: 15..<1_000))
        XCTAssertEqual(tail.1.statusCode, 206)
        XCTAssertEqual(tail.0, Data(data.suffix(38)))
        let (empty, unsatisfied) = try await range("bytes=200000-")
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(unsatisfied.statusCode, 416)
    }

    func testStopCancelsAnAdmittedReadWaitingForPieces() async throws {
        let reading = expectation(description: "Range reached loader")
        reading.assertForOverFulfill = false
        let released = expectation(description: "Range removed after cancellation")
        let fixture = FileFixture(onRead: { reading.fulfill() }, onClose: { released.fulfill() })
        let server = TorrentHTTPServer(loader: fixture, fileSize: 32_768, fileExtension: "mkv")
        let url = try await server.start()
        defer { server.stop() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let consumer = Task { try await session.data(for: URLRequest(url: url, timeoutInterval: 8)) }
        await fulfillment(of: [reading], timeout: 5)
        server.stop()
        server.stop()
        await fulfillment(of: [released], timeout: 5)
        do {
            _ = try await consumer.value
            XCTFail("Stopped range was reported as successfully completed")
        } catch {
            XCTAssertTrue(error is URLError)
        }
    }
}
