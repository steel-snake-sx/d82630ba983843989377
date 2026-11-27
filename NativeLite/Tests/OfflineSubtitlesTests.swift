import Foundation
import XCTest
@testable import NativeLite

final class OfflineSubtitlesTests: XCTestCase {
    func testRequestsSkipInvalidURLsAndCapDistinctTracks() {
        let candidates: [ExternalSubtitle] = [
            .init(label: "local", url: "file:///tmp/track.srt"),
            .init(label: "insecure", url: "http://subtitles.example/track.srt"),
            .init(label: "embedded credentials", url: "https://user:secret@subtitles.example/track.srt"),
            .init(label: "  ", url: "https://subtitles.example/missing-label"),
            .init(label: " first ", url: "https://subtitles.example/first?signature=a%2Bb#part"),
            .init(label: "duplicate", url: "https://subtitles.example/first?signature=a%2Bb")
        ] + (0..<20).map { .init(label: "\($0)", url: "https://subtitles.example/\($0)") }

        let requests = OfflineSubtitles.requests(for: candidates) { URLRequest(url: $0) }
        XCTAssertEqual(requests.count, OfflineSubtitles.maximumTrackCount)
        XCTAssertEqual(requests.map(\.slot), Array(0..<OfflineSubtitles.maximumTrackCount))
        XCTAssertEqual(requests.first?.label, "first")
        XCTAssertEqual(requests.first?.request.url?.absoluteString, "https://subtitles.example/first?signature=a%2Bb")
        XCTAssertEqual(requests.last?.label, "10")
    }

    @MainActor
    func testDirectAndHLSCompleteWithOnlyValidatedLocalTracksAndReload() async throws {
        let directory = newTemporaryDirectory()
        let mediaID = "offline-subtitles-\(UUID().uuidString)"
        let mediaDirectory = StoragePaths.downloadsDirectory.appendingPathComponent(mediaID, isDirectory: true)
        let index = directory.appendingPathComponent("index.json")
        let session = fixtureSession()
        defer {
            session.invalidateAndCancel()
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: mediaDirectory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let direct = item(mediaID: mediaID, media: "video.mp4", subtitles: [
            subtitle("SRT", path: "track.srt"),
            subtitle("Oversized without a length", path: "unbounded"),
            subtitle("HTTP failure", path: "failed"),
            subtitle("Invalid text", path: "invalid"),
            subtitle("Oversized length header", path: "large"),
            subtitle("ASS", path: "extensionless")
        ])
        let hls = item(mediaID: mediaID, media: "video.m3u8", subtitles: [subtitle("VTT", path: "track.vtt")])
        let video = try seedDirectVideo(direct, in: mediaDirectory)
        try JSONEncoder().encode([direct, hls]).write(to: index)

        let manager = DownloadManager(indexFileURL: index, hlsSession: session, verifyMedia: { _, _ in 1 })
        try await waitUntil { manager.activeCount == 0 }
        let completedDirect = try XCTUnwrap(manager.items.first { $0.id == direct.id })
        let completedHLS = try XCTUnwrap(manager.items.first { $0.id == hls.id })
        XCTAssertEqual(completedDirect.status, .completed)
        XCTAssertEqual(completedHLS.status, .completed)
        XCTAssertNil(completedDirect.errorMessage)
        XCTAssertEqual(completedDirect.localPlaybackURL, video)
        XCTAssertNotNil(completedHLS.localPlaybackURL)
        XCTAssertEqual(completedDirect.localPlaybackSubtitles.map(\.label), ["SRT", "ASS"])
        XCTAssertEqual(completedHLS.localPlaybackSubtitles.map(\.label), ["VTT"])
        let tracks = completedDirect.localPlaybackSubtitles + completedHLS.localPlaybackSubtitles
        XCTAssertEqual(tracks.compactMap { URL(string: $0.url)?.pathExtension }, ["srt", "ass", "vtt"])
        for (track, text) in zip(tracks, [SubtitleFixtureProtocol.srt, SubtitleFixtureProtocol.ass, SubtitleFixtureProtocol.vtt]) {
            let url = try XCTUnwrap(URL(string: track.url))
            XCTAssertTrue(url.isFileURL)
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
            XCTAssertEqual(try ExternalSubtitleTimeline(data: Data(contentsOf: url)).text(at: 0.5), track.label)
        }

        let restored = DownloadManager(indexFileURL: index, hlsSession: session)
        XCTAssertEqual(restored.items.first { $0.id == direct.id }?.localPlaybackSubtitles, completedDirect.localPlaybackSubtitles)
        restored.cancelAndDelete(id: direct.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: video.path))
        XCTAssertTrue(completedDirect.localPlaybackSubtitles.isEmpty)
        XCTAssertEqual(completedHLS.localPlaybackSubtitles.count, 1)
        restored.cancelAndDelete(id: hls.id)
        XCTAssertTrue(completedHLS.localPlaybackSubtitles.isEmpty)
    }

    @MainActor
    func testDeletingDuringSubtitleTransferCancelsAndRemovesTheDirectVideo() async throws {
        let directory = newTemporaryDirectory()
        let mediaID = "offline-subtitles-\(UUID().uuidString)"
        let mediaDirectory = StoragePaths.downloadsDirectory.appendingPathComponent(mediaID, isDirectory: true)
        let index = directory.appendingPathComponent("index.json")
        let session = fixtureSession()
        defer {
            session.invalidateAndCancel()
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: mediaDirectory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let direct = item(mediaID: mediaID, media: "video.mp4", subtitles: [
            subtitle("Ready", path: "track.srt"),
            subtitle("Slow", path: "slow")
        ])
        let video = try seedDirectVideo(direct, in: mediaDirectory)
        try JSONEncoder().encode([direct]).write(to: index)
        let manager = DownloadManager(indexFileURL: index, hlsSession: session, verifyMedia: { _, _ in 1 })
        try await waitUntil { await self.hasSlowTask(in: session) }
        manager.cancelAndDelete(id: direct.id)
        try await waitUntil { await !self.hasSlowTask(in: session) }
        XCTAssertTrue(manager.items.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: video.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: mediaDirectory.appendingPathComponent(direct.id.uuidString).path))
        XCTAssertTrue(try JSONDecoder().decode([DownloadItem].self, from: Data(contentsOf: index)).isEmpty)
    }

    func testLegacyIndexAndUnsafeOrMissingFilesDoNotExposeSubtitleURLs() throws {
        let fm = FileManager.default
        let root = newTemporaryDirectory()
        let outside = newTemporaryDirectory()
        defer {
            try? fm.removeItem(at: root)
            try? fm.removeItem(at: outside)
        }
        var download = item(mediaID: "tmdb:fixture", media: "video.mp4", subtitles: [
            subtitle("Remote", path: "track.srt"),
            .init(label: "Local injection", url: "file:///private/test.srt")
        ])
        download.status = .completed
        let encoded = try JSONEncoder().encode(download)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("savedSubtitleTracks"))
        let decoded = try JSONDecoder().decode(DownloadItem.self, from: encoded)
        XCTAssertEqual(decoded.subtitles, download.subtitles)
        XCTAssertTrue(decoded.localPlaybackSubtitles.isEmpty)

        let media = root.appendingPathComponent(download.storageMediaDirectoryName, isDirectory: true)
        let bundle = media.appendingPathComponent(download.id.uuidString, isDirectory: true)
        try fm.createDirectory(at: bundle, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        let unrelated = outside.appendingPathComponent("subtitle-1.srt")
        let data = Data(SubtitleFixtureProtocol.srt.utf8)
        try data.write(to: unrelated)
        try data.write(to: bundle.appendingPathComponent("subtitle-0.srt"))
        try fm.createSymbolicLink(at: bundle.appendingPathComponent("subtitle-1.srt"), withDestinationURL: unrelated)
        try fm.createDirectory(at: bundle.appendingPathComponent("subtitle-2.srt"), withIntermediateDirectories: false)
        try Data(repeating: 0, count: OfflineSubtitles.maximumTrackBytes + 1).write(to: bundle.appendingPathComponent("subtitle-3.srt"))
        download.savedSubtitleTracks = [
            .init(label: "../Label is not a path", slot: 0, format: .srt),
            .init(label: "Symbolic link", slot: 1, format: .srt),
            .init(label: "Directory", slot: 2, format: .srt),
            .init(label: "Too large", slot: 3, format: .srt),
            .init(label: "Missing", slot: 4, format: .srt),
            .init(label: "Invalid slot", slot: -1, format: .srt)
        ]
        let result = OfflineSubtitles.playbackTracks(for: download, in: root)
        XCTAssertEqual(result.map(\.label), ["../Label is not a path"])
        XCTAssertEqual(URL(string: try XCTUnwrap(result.first?.url))?.lastPathComponent, "subtitle-0.srt")
        download.status = .paused
        XCTAssertTrue(OfflineSubtitles.playbackTracks(for: download, in: root).isEmpty)
        download.status = .completed

        try fm.removeItem(at: bundle)
        try data.write(to: outside.appendingPathComponent("subtitle-0.srt"))
        try fm.createSymbolicLink(at: bundle, withDestinationURL: outside)
        XCTAssertTrue(OfflineSubtitles.playbackTracks(for: download, in: root).isEmpty)
        try fm.removeItem(at: media)
        try fm.createDirectory(at: outside.appendingPathComponent(download.id.uuidString), withIntermediateDirectories: false)
        try data.write(to: outside.appendingPathComponent(download.id.uuidString).appendingPathComponent("subtitle-0.srt"))
        try fm.createSymbolicLink(at: media, withDestinationURL: outside)
        XCTAssertTrue(OfflineSubtitles.playbackTracks(for: download, in: root).isEmpty)
    }

    private func newTemporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func fixtureSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SubtitleFixtureProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func item(mediaID: String, media: String, subtitles: [ExternalSubtitle]) -> DownloadItem {
        DownloadItem(id: UUID(), mediaID: mediaID, title: "Fixture", originalTitle: nil, posterURL: nil, kind: .series,
                     season: nil, episode: nil, episodeTitle: nil, sourceName: "Fixture", voice: "Fixture", quality: "720p",
                     remoteURL: "https://subtitles.example/\(media)", localRelativePath: nil, status: .queued,
                     progress: 0, bytesDownloaded: 0, totalBytes: nil, speedBytesPerSec: 0, errorMessage: nil,
                     createdAt: Date(), subtitles: subtitles, expectedDuration: 1)
    }

    private func subtitle(_ label: String, path: String) -> ExternalSubtitle {
        ExternalSubtitle(label: label, url: "https://subtitles.example/\(path)")
    }

    private func seedDirectVideo(_ item: DownloadItem, in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("\(item.id.uuidString).mp4")
        try Data([0, 1, 2, 3]).write(to: file)
        return file
    }

    private func hasSlowTask(in session: URLSession) async -> Bool {
        await withCheckedContinuation { continuation in
            session.getAllTasks { tasks in
                continuation.resume(returning: tasks.contains { $0.originalRequest?.url?.path == "/slow" })
            }
        }
    }

    @MainActor private func waitUntil(_ condition: () async -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(8)
        while !(await condition()) {
            guard ContinuousClock.now < end else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}

private final class SubtitleFixtureProtocol: URLProtocol {
    static let srt = "1\n00:00:00,000 --> 00:00:01,000\nSRT\n"
    static let vtt = "WEBVTT\n\n00:00.000 --> 00:01.000\nVTT\n"
    static let ass = "[Script Info]\n[Events]\nFormat: Start, End, Text\nDialogue: 0:00:00.00,0:00:01.00,ASS\n"
    private static let oversizedSubtitle: Data = {
        let cue = Data((SubtitleFixtureProtocol.srt + "\n").utf8)
        return cue + Data(repeating: 0x78, count: OfflineSubtitles.maximumTrackBytes + 1 - cue.count)
    }()

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "subtitles.example" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let data: Data
        let status: Int
        let contentLength: Int?
        switch url.path {
        case "/unbounded", "/large":
            // End the mock response so AsyncBytes can deliver the final over-limit byte.
            data = Self.oversizedSubtitle
            status = 200
            contentLength = url.path == "/large" ? data.count : nil
        case "/slow":
            data = Data()
            status = 200
            contentLength = nil
        default:
            switch url.path {
            case "/track.srt", "/failed": data = Data(Self.srt.utf8)
            case "/extensionless": data = Data(Self.ass.utf8)
            case "/track.vtt": data = Data(Self.vtt.utf8)
            case "/video.m3u8":
                data = Data("#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nsegment.ts\n#EXT-X-ENDLIST\n".utf8)
            case "/segment.ts": data = Data(repeating: 0x47, count: 188)
            default: data = Data("<html>failure</html>".utf8)
            }
            status = url.path == "/failed" ? 404 : 200
            contentLength = data.count
        }
        let headers = contentLength.map { ["Content-Length": "\($0)"] } ?? [:]
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
        if url.path != "/slow" { client?.urlProtocolDidFinishLoading(self) }
    }

    override func stopLoading() {}
}
