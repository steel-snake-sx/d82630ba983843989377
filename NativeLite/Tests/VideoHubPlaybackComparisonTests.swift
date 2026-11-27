import AVFoundation
import SwiftUI
import UIKit
import XCTest
@testable import NativeLite

/// The same test also runs against build 61's original SwiftUI player. It
/// measures the direct 1080p rendition; there is no simulated VPN or proxy.
final class VideoHubPlaybackComparisonTests: XCTestCase {
    @MainActor
    func testRecordedMP4ThroughTheFullSwiftUIPlayer() async throws {
        try await checkRecordedMP4(throughLoopback: false)
    }

    @MainActor
    func testRecordedMP4ThroughStreamingLoopbackProxy() async throws {
        try await checkRecordedMP4(throughLoopback: true)
    }

    @MainActor
    private func checkRecordedMP4(throughLoopback: Bool) async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let source = CDNVideoHubPlayerSource(session: session)
        let resolveStarted = ProcessInfo.processInfo.systemUptime
        let result = try await source.playlist(imdbID: "tt22084616")
        let playlistResolved = ProcessInfo.processInfo.systemUptime
        let voice = try XCTUnwrap(result?.items.first { $0.voiceStudio == "RedHeadSound" })
        let streams = await source.resolveStreams(for: [voice])
        let streamResolved = ProcessInfo.processInfo.systemUptime
        let stream = try XCTUnwrap(streams.first { $0.quality == "1080p" })
        let url = try XCTUnwrap(URL(string: stream.url))
        let proxy: StreamProxyServer? = if throughLoopback {
            try await StreamProxyServer.start(streamURL: url, sourceHint: "CDN VideoHub", session: session,
                                              container: stream.playbackContainer)
        } else { nil }
        defer { proxy?.stop() }
        if let proxy {
            var probe = URLRequest(url: proxy.localMasterURL, timeoutInterval: 12)
            probe.setValue("bytes=0-1", forHTTPHeaderField: "Range")
            let (data, response) = try await session.data(for: probe)
            let headers = try XCTUnwrap(response as? HTTPURLResponse)
            XCTAssertEqual(headers.statusCode, 206)
            XCTAssertEqual(data.count, 2)
            XCTAssertTrue(headers.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes 0-1/") == true)
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let initialWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        var position = 0.0
        let player = YouTubePlayerView(
            item: PlayerLaunchItem(url: proxy?.localMasterURL ?? url, title: "Человек-паук: Новый день", subtitle: nil, position: 25,
                                    context: nil, currentVoice: stream.voice, currentQuality: "1080p",
                                    originalURL: url, currentSource: "CDN VideoHub", container: stream.playbackContainer),
            session: session, switchEpisode: { _ in },
            reportProgress: { seconds, _ in position = seconds }
        )
        window.rootViewController = UIHostingController(rootView: player)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            initialWindow?.makeKeyAndVisible()
        }
        let started = ProcessInfo.processInfo.systemUptime
        let previousDiagnostics = Set(DebugDiagnosticsStore.shared.entries.map(\.id))
        window.makeKeyAndVisible()

        var ready: TimeInterval?
        var clockAdvanced: TimeInterval?
        var readyLayer: AVPlayerLayer?
        while ProcessInfo.processInfo.systemUptime - started < 45 {
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            if let layer = Self.videoLayer(in: window.layer), layer.isReadyForDisplay {
                if ready == nil { ready = elapsed }
                readyLayer = layer
            }
            if clockAdvanced == nil, position >= 27 { clockAdvanced = elapsed }
            if let clockAdvanced, ready != nil, elapsed >= clockAdvanced + 10 { break }
            try await Task.sleep(for: .milliseconds(150))
        }

        let media = readyLayer?.player?.currentItem
        let log = media?.accessLog()?.events.last
        if readyLayer == nil || clockAdvanced == nil {
            let playbackDiagnostics = DebugDiagnosticsStore.shared.entries.filter {
                $0.category == "Плеер" && !previousDiagnostics.contains($0.id)
            }
            for message in playbackDiagnostics.suffix(12) { print("VIDEOHUB-TRACE \(message.message)") }
        }
        print("VIDEOHUB-COMPARE transport=\(throughLoopback ? "loopback" : "direct") " +
              "playlist=\(playlistResolved - resolveStarted)s rendition=\(streamResolved - playlistResolved)s " +
              "avDisplay=\(ready ?? -1)s resumed=\(clockAdvanced ?? -1)s " +
              "position=\(position)s pixels=\(media?.presentationSize.width ?? 0)×\(media?.presentationSize.height ?? 0) " +
              "bytes=\(log?.numberOfBytesTransferred ?? -1) observed=\(log?.observedBitrate ?? -1) " +
              "dropped=\(log?.numberOfDroppedVideoFrames ?? -1) stalls=\(log?.numberOfStalls ?? -1)")
        XCTAssertNotNil(readyLayer, "The AVPlayer layer never indicated display readiness")
        XCTAssertNotNil(clockAdvanced, "Playback did not advance after resuming")
        XCTAssertEqual(media?.presentationSize, CGSize(width: 1920, height: 1080))
    }

    private static func videoLayer(in layer: CALayer) -> AVPlayerLayer? {
        if let video = layer as? AVPlayerLayer { return video }
        for child in layer.sublayers ?? [] {
            if let video = videoLayer(in: child) { return video }
        }
        return nil
    }
}
