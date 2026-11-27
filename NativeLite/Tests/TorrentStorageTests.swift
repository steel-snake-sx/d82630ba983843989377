import XCTest
@testable import NativeLite

final class TorrentStorageTests: XCTestCase {
    func testPeerWaitUsesMonotonicDeadlineAndRoundsRemainingUp() {
        let start = ContinuousClock.now
        let wait = TorrentPeerWait(seconds: 15, now: start)
        XCTAssertEqual(wait.remaining(at: start), 15)
        XCTAssertEqual(wait.remaining(at: start.advanced(by: .milliseconds(14_999))), 1)
        XCTAssertEqual(wait.remaining(at: wait.deadline), 0)
        XCTAssertEqual(TorrentPeerWait(seconds: 0, now: start).remaining(at: start), 60)
    }
    func testMagnetNormalizationPreservesEncodedTrackerTokens() throws {
        let hash = String(repeating: "A", count: 40)
        let tracker = "http%3A%2F%2Ftracker.example%2Fannounce%3Fpass%3DFixture%252BToken"
        let input = try XCTUnwrap(URL(string: "MAGNET:?xt=URN%3ABTIH%3A\(hash)&tr=\(tracker)#not-a-query-item"))
        XCTAssertEqual(TorrentMetainfo.magnetURI(input), "magnet:?xt=urn:btih:\(hash.lowercased())&tr=\(tracker)")
        let nested = "\(tracker)%2523Private"
        let raw = "magnet:?xt=urn:btih:\(hash)&tr=\(nested)#&tr=https%3A%2F%2Fdo-not-use.example"
        guard case .torrent(let parsed) = try PlaybackLocation(raw) else { return XCTFail("Expected magnet") }
        XCTAssertEqual(TorrentMetainfo.magnetURI(parsed), "magnet:?xt=urn:btih:\(hash.lowercased())&tr=\(nested)")
    }

    func testImportedFileIsBoundedAndDoesNotBroadenFeedPlaybackSchemes() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("fixture.TORRENT")
        XCTAssertTrue(TorrentMetainfo.isLocalTorrent(file))
        XCTAssertFalse(TorrentMetainfo.isLocalTorrent(root.appendingPathComponent("fixture.mp4")))
        XCTAssertFalse(TorrentMetainfo.isLocalTorrent(URL(string: "https://example.test/fixture.torrent")!))
        XCTAssertThrowsError(try PlaybackLocation(file.absoluteString))

        let payload = Data(repeating: 42, count: TorrentMetainfo.limit)
        try payload.write(to: file)
        XCTAssertEqual(try TorrentMetainfo.readRegularFile(file), payload)
        let writer = try FileHandle(forWritingTo: file)
        try writer.truncate(atOffset: UInt64(TorrentMetainfo.limit + 1))
        try writer.close()
        XCTAssertThrowsError(try TorrentMetainfo.readRegularFile(file)) { error in
            XCTAssertEqual(error as? TorrentMetainfo.Failure, .tooLarge)
        }
        try Data().write(to: file)
        XCTAssertThrowsError(try TorrentMetainfo.readRegularFile(file))
        XCTAssertThrowsError(try TorrentMetainfo.readRegularFile(root))
        let link = root.appendingPathComponent("link.torrent")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try TorrentMetainfo.readRegularFile(link))
    }

    func testCleanupRetiresClosedAndAbandonedCachesButKeepsLiveAndUnrelatedFiles() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let space = TorrentScratchSpace()
        let manager = FileManager.default
        let live = try space.make(in: root)
        let namespace = live.deletingLastPathComponent()
        let stale = namespace.appendingPathComponent("Torrent-\(UUID().uuidString)", isDirectory: true)
        let legacy = root.appendingPathComponent("Torrent-\(UUID().uuidString)", isDirectory: true)
        let unrelated = namespace.appendingPathComponent("Torrent-user-data", isDirectory: true)
        let old = Date().addingTimeInterval(-TorrentScratchSpace.maximumAge - 60)
        for path in [stale, legacy, unrelated] {
            try manager.createDirectory(at: path, withIntermediateDirectories: false)
        }
        for path in [live, stale, legacy, unrelated] {
            try manager.setAttributes([.modificationDate: old], ofItemAtPath: path.path)
        }

        let fresh = try space.make(in: root)
        XCTAssertTrue(manager.fileExists(atPath: live.path))
        XCTAssertFalse(manager.fileExists(atPath: stale.path))
        XCTAssertFalse(manager.fileExists(atPath: legacy.path))
        XCTAssertTrue(manager.fileExists(atPath: unrelated.path))

        space.remove(live)
        space.remove(fresh)
        space.remove(fresh)
        XCTAssertFalse(manager.fileExists(atPath: live.path))
        XCTAssertFalse(manager.fileExists(atPath: fresh.path))
        XCTAssertTrue(manager.fileExists(atPath: unrelated.path))
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }
}
