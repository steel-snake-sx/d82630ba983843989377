import AVFoundation
import SwiftUI
import UIKit
import XCTest
@testable import NativeLite

final class PlayerGeometryMediaTests: XCTestCase {
    @MainActor
    func testRealMP4PresentationKeepsPortraitStandardAndWideAspectRatios() async throws {
        let bundle = Bundle(for: Self.self)
        // Pre-encoded H.264 Baseline frames keep simulator encoder timing out of the playback check.
        for size in [
            CGSize(width: 90, height: 160), CGSize(width: 160, height: 120),
            CGSize(width: 160, height: 90), CGSize(width: 192, height: 80)
        ] {
            let name = "\(Int(size.width))x\(Int(size.height))"
            let url = try XCTUnwrap(bundle.url(forResource: name, withExtension: "mp4", subdirectory: "GeometryFixtures"))
            try await checkPlayer(url: url, size: size)
        }
    }

    @MainActor
    private func checkPlayer(url: URL, size: CGSize) async throws {
        let play = PlayerPlaybackSession(item: PlayerLaunchItem(url: url, title: "Пропорции", subtitle: nil, position: 0, context: nil))
        play.start()
        defer { play.close() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: PlayerVideoSurface(video: play.videoView)
            .frame(width: 320, height: 180))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
        }
        let layer = try XCTUnwrap(play.videoView?.layer as? AVPlayerLayer
            ?? play.videoView?.layer.sublayers?.compactMap { $0 as? AVPlayerLayer }.first)
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !(play.isReady && layer.isReadyForDisplay), play.failure == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        let failure = play.failure.map { String(describing: $0) } ?? "no playback error"
        XCTAssertTrue(play.isReady, "Could not prepare \(size): \(failure)")
        XCTAssertTrue(layer.isReadyForDisplay, "No visible frame for \(size)")
        XCTAssertEqual(layer.player?.currentItem?.presentationSize, size)
        XCTAssertEqual(layer.videoGravity, .resizeAspect)
        let viewport = CGRect(x: 0, y: 0, width: 320, height: 180)
        let fitted = AVMakeRect(aspectRatio: size, insideRect: viewport)
        XCTAssertEqual(layer.videoRect.width, fitted.width, accuracy: 1)
        XCTAssertEqual(layer.videoRect.height, fitted.height, accuracy: 1)
        XCTAssertEqual(layer.videoRect.midX, viewport.midX, accuracy: 1)
        XCTAssertEqual(layer.videoRect.midY, viewport.midY, accuracy: 1)
        play.setFill(true)
        XCTAssertEqual(layer.videoGravity, .resizeAspectFill)
        play.setFill(false)
        XCTAssertEqual(layer.videoGravity, .resizeAspect)
    }
}
