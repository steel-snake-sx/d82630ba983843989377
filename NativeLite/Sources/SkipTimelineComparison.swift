import AVFoundation
import CoreVideo
import Foundation

/// Samples decoded video, independently of resolution, container, codec and
/// audio. All samples are read on secondary, muted items after first display.
/// A missing or ambiguous anchor leaves the corresponding interval unverified.
@MainActor
enum SkipTimelineComparison {
    struct Frame: Sendable {
        private static let side = 16
        let pixels: [Double]
        let aspect: Double

        init?(buffer: CVPixelBuffer) {
            guard CVPixelBufferIsPlanar(buffer),
                  CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
            let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
            let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
            guard width >= 64, height >= 64 else { return nil }
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let steps = Self.side * 3
            var grid: [Double] = []
            for row in 0..<Self.side {
                for column in 0..<Self.side {
                    var sum = 0
                    for y in 0..<3 {
                        let offset = ((row * 3 + y) * height / steps + height / (2 * steps)) * stride
                        for x in 0..<3 {
                            sum += Int(bytes[offset + (column * 3 + x) * width / steps + width / (2 * steps)])
                        }
                    }
                    grid.append(Double(sum) / 9)
                }
            }
            self.init(pixels: grid, aspect: Double(width) / Double(height))
        }

        init?(pixels: [Double], aspect: Double) {
            guard pixels.count == Self.side * Self.side, aspect.isFinite, aspect > 0,
                  pixels.allSatisfy({ (0...255).contains($0) }) else { return nil }
            self.pixels = pixels
            self.aspect = aspect
        }

        func matches(_ other: Self) -> Bool {
            guard abs(aspect / other.aspect - 1) < 0.035 else { return false }
            let count = Double(pixels.count)
            let a = pixels.reduce(0, +) / count
            let b = other.pixels.reduce(0, +) / count
            var varianceA = 0.0
            var varianceB = 0.0
            var covariance = 0.0
            var difference = 0.0
            for (left, right) in zip(pixels, other.pixels) {
                varianceA += (left - a) * (left - a)
                varianceB += (right - b) * (right - b)
                covariance += (left - a) * (right - b)
                difference += abs(left - right)
            }
            guard min(varianceA, varianceB) / count >= 14 * 14, difference / count < 14 else { return false }
            return covariance / sqrt(varianceA * varianceB) > 0.96
        }
    }

    static func agrees(_ anchors: [(reference: Frame, stream: Frame)]) -> Bool {
        guard anchors.count >= 4, anchors.allSatisfy({ $0.reference.matches($0.stream) }) else { return false }
        var distinct: [Frame] = []
        for anchor in anchors where !distinct.contains(where: { $0.matches(anchor.reference) }) {
            distinct.append(anchor.reference)
        }
        return distinct.count >= 3
    }

    static func verify(reference: AVURLAsset, stream: AVURLAsset, metadata: MediaSkipMetadata,
                       duration: Double) async -> [MediaSkipInterval] {
        guard duration.isFinite, abs(metadata.referenceDuration - duration) <= 2 else { return [] }
        return await withTaskGroup(of: [MediaSkipInterval].self) { group in
            group.addTask { await compare(reference: reference, stream: stream, metadata: metadata, duration: duration) }
            group.addTask {
                try? await Task.sleep(for: .seconds(24))
                return []
            }
            let result = await group.next() ?? []
            group.cancelAll()
            return result
        }
    }

    private static func compare(reference: AVURLAsset, stream: AVURLAsset, metadata: MediaSkipMetadata,
                                duration: Double) async -> [MediaSkipInterval] {
        guard !Task.isCancelled else { return [] }
        let a = Sampler(reference)
        let b = Sampler(stream)
        defer { a.close(); b.close() }
        async let aDuration = a.duration()
        async let bDuration = b.duration()
        let (referenceDuration, streamDuration) = await (aDuration, bDuration)
        guard let referenceDuration, let streamDuration,
              abs(metadata.referenceDuration - referenceDuration) <= 1,
              abs(duration - streamDuration) <= 0.5,
              abs(referenceDuration - streamDuration) <= 2 else { return [] }
        let limit = min(referenceDuration, streamDuration, metadata.referenceDuration)
        var confirmed: [MediaSkipInterval] = []
        for interval in metadata.intervals where interval.fits(within: duration) && interval.end - interval.start >= 12 {
            let positions = [interval.start - 3, interval.start + 2, (interval.start + interval.end) / 2,
                             interval.end - 2, interval.end + 3].filter { $0 >= 0 && $0 < limit - 0.25 }
            var anchors: [(reference: Frame, stream: Frame)] = []
            for position in positions {
                async let left = a.frame(at: position)
                async let right = b.frame(at: position)
                let (referenceFrame, streamFrame) = await (left, right)
                guard let referenceFrame, let streamFrame, referenceFrame.matches(streamFrame) else { break }
                anchors.append((referenceFrame, streamFrame))
            }
            if anchors.count == positions.count && agrees(anchors) { confirmed.append(interval) }
            if Task.isCancelled { return [] }
        }
        return confirmed
    }

    @MainActor
    private final class Sampler {
        let player: AVPlayer
        let item: AVPlayerItem
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])

        init(_ asset: AVURLAsset) {
            item = AVPlayerItem(asset: asset)
            item.preferredPeakBitRate = 1_500_000
            item.preferredForwardBufferDuration = 1
            item.add(output)
            player = AVPlayer(playerItem: item)
            player.isMuted = true
        }

        func close() {
            player.pause()
            item.cancelPendingSeeks()
            item.remove(output)
            player.replaceCurrentItem(with: nil)
        }

        func duration() async -> Double? {
            while item.status == .unknown {
                do { try await Task.sleep(for: .milliseconds(40)) } catch { return nil }
            }
            let value = item.duration.seconds
            return item.status == .readyToPlay && value.isFinite && value > 0 ? value : nil
        }

        func frame(at seconds: Double) async -> Frame? {
            guard item.status == .readyToPlay, !Task.isCancelled else { return nil }
            let target = CMTime(seconds: seconds, preferredTimescale: 600)
            let finished = await withTaskCancellationHandler {
                guard !Task.isCancelled else { return false }
                return await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            } onCancel: {
                Task { @MainActor in self.item.cancelPendingSeeks() }
            }
            guard finished, !Task.isCancelled else { return nil }
            player.playImmediately(atRate: 1)
            defer { player.pause() }
            for _ in 0..<40 {
                var actual = CMTime.invalid
                if let buffer = output.copyPixelBuffer(forItemTime: target, itemTimeForDisplay: &actual),
                   actual.isNumeric, abs(actual.seconds - seconds) <= 0.1 {
                    return Frame(buffer: buffer)
                }
                do { try await Task.sleep(for: .milliseconds(30)) } catch { return nil }
            }
            return nil
        }
    }
}
