import AVFoundation
import CoreVideo
import UIKit
import XCTest
@testable import NativeLite

final class PlayerGeometryMediaTests: XCTestCase {
    @MainActor
    func testRealMP4PresentationKeepsPortraitStandardAndWideAspectRatios() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (index, size) in [
            CGSize(width: 90, height: 160), CGSize(width: 160, height: 120),
            CGSize(width: 160, height: 90), CGSize(width: 192, height: 80)
        ].enumerated() {
            let url = folder.appendingPathComponent("video-\(index).mp4")
            try await Self.writeMP4(to: url, width: Int(size.width), height: Int(size.height))
            try await checkPlayer(url: url, size: size)
        }
    }

    @MainActor
    private func checkPlayer(url: URL, size: CGSize) async throws {
        let play = PlayerPlaybackSession(item: PlayerLaunchItem(url: url, title: "Пропорции", subtitle: nil, position: 0, context: nil))
        play.start()
        defer { play.close() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !play.isReady, play.failure == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertTrue(play.isReady, "Could not prepare \(size)")
        let layer = try XCTUnwrap(play.videoView?.layer as? AVPlayerLayer
            ?? play.videoView?.layer.sublayers?.compactMap { $0 as? AVPlayerLayer }.first)
        XCTAssertEqual(layer.player?.currentItem?.presentationSize, size)
        XCTAssertEqual(layer.videoGravity, .resizeAspect)
        play.setFill(true)
        XCTAssertEqual(layer.videoGravity, .resizeAspectFill)
        play.setFill(false)
        XCTAssertEqual(layer.videoGravity, .resizeAspect)
    }

    private static func writeMP4(to url: URL, width: Int, height: Int) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        let adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height
        ])
        guard writer.canAdd(input) else { throw URLError(.cannotCreateFile) }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? URLError(.cannotCreateFile) }
        writer.startSession(atSourceTime: .zero)
        let pool = try XCTUnwrap(adapter.pixelBufferPool)
        var pixel: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixel) == kCVReturnSuccess,
              let pixel else { throw URLError(.cannotCreateFile) }
        CVPixelBufferLockBaseAddress(pixel, [])
        if let address = CVPixelBufferGetBaseAddress(pixel) {
            memset(address, 100, CVPixelBufferGetDataSize(pixel))
        }
        CVPixelBufferUnlockBaseAddress(pixel, [])
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        for frame in 0..<8 {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing, ContinuousClock.now < deadline else {
                    writer.cancelWriting()
                    throw URLError(.timedOut)
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard adapter.append(pixel, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 8)) else {
                throw writer.error ?? URLError(.cannotWriteToFile)
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? URLError(.cannotWriteToFile) }
    }
}
