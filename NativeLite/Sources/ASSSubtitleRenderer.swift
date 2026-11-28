import CoreGraphics
import Foundation
import libass
import SwiftUI

/// Composites libass glyph masks in display coordinates without touching the
/// video decoder. The raster cache is per track and is capped independently
/// of video resolution; most playback ticks have no changes to rasterize.
@MainActor
final class ASSSubtitleRenderer {
    struct Frame {
        let image: CGImage
        let rect: CGRect
    }

    private let library: OpaquePointer
    private let renderer: OpaquePointer
    private let track: UnsafeMutablePointer<ASS_Track>
    private var rasterSize = CGSize.zero
    private var cachedFrame: Frame?
    private var lastTime: Int64?

    static func recognizes(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
            .lowercased().hasPrefix("[script info]")
    }

    init(text: String) throws {
        guard let library = ass_library_init() else { throw MediaLocationError.invalidCatalog }
        ass_set_extract_fonts(library, 1)
        var bytes = Array(text.utf8CString)
        let length = bytes.count - 1
        guard let track = bytes.withUnsafeMutableBufferPointer({ ass_read_memory(library, $0.baseAddress, length, nil) }) else {
            ass_library_done(library)
            throw MediaLocationError.invalidCatalog
        }
        guard (1...10_000).contains(track.pointee.n_events), let renderer = ass_renderer_init(library) else {
            ass_free_track(track)
            ass_library_done(library)
            throw MediaLocationError.invalidCatalog
        }
        ass_set_fonts(renderer, nil, "Arial", Int32(ASS_FONTPROVIDER_AUTODETECT.rawValue), nil, 0)
        ass_set_cache_limits(renderer, 0, 16)
        self.library = library
        self.renderer = renderer
        self.track = track
    }

    deinit {
        ass_renderer_done(renderer)
        ass_free_track(track)
        ass_library_done(library)
    }

    func frame(at time: Double, size: CGSize) -> Frame? {
        guard time.isFinite, time >= 0, time < 1_000_000, size.width > 1, size.height > 1 else { return nil }
        let scale = min(2, 1_024 / max(size.width, size.height))
        let width = max(1, Int((size.width * scale).rounded()))
        let height = max(1, Int((size.height * scale).rounded()))
        let raster = CGSize(width: width, height: height)
        let resized = raster != rasterSize
        if resized {
            ass_set_frame_size(renderer, Int32(width), Int32(height))
            ass_set_storage_size(renderer, Int32(width), Int32(height))
            rasterSize = raster
        }
        let milliseconds = Int64((time * 1000).rounded())
        if resized || lastTime != milliseconds {
            var change: Int32 = 0
            let images = ass_render_frame(renderer, track, milliseconds, &change)
            if resized || lastTime == nil || change != 0 {
                cachedFrame = Self.composite(images, width: width, height: height)
            }
            lastTime = milliseconds
        }
        return cachedFrame
    }

    private static func composite(_ first: UnsafeMutablePointer<ASS_Image>?, width: Int, height: Int) -> Frame? {
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        var bounds = CGRect.null
        var layers: [(ASS_Image, CGRect)] = []
        var next = first
        while let layer = next?.pointee {
            next = layer.next
            let rect = canvas.intersection(CGRect(x: Int(layer.dst_x), y: Int(layer.dst_y),
                                                  width: Int(layer.w), height: Int(layer.h)))
            guard !rect.isEmpty, layer.bitmap != nil, layer.stride >= layer.w else { continue }
            bounds = bounds.union(rect)
            layers.append((layer, rect))
        }
        guard !bounds.isEmpty else { return nil }

        let rowBytes = Int(bounds.width) * 4
        var rgba = Data(count: rowBytes * Int(bounds.height))
        rgba.withUnsafeMutableBytes { bytes in
            guard let pixels = bytes.bindMemory(to: UInt8.self).baseAddress else { return }
            for (layer, rect) in layers {
                blend(layer, at: rect, into: pixels, bounds: bounds, rowBytes: rowBytes)
            }
        }
        guard let provider = CGDataProvider(data: rgba as CFData),
              let image = CGImage(width: Int(bounds.width), height: Int(bounds.height), bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: rowBytes, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: .init(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        let normalized = CGRect(x: bounds.minX / canvas.width, y: bounds.minY / canvas.height,
                                width: bounds.width / canvas.width, height: bounds.height / canvas.height)
        return Frame(image: image, rect: normalized)
    }

    private static func blend(_ layer: ASS_Image, at rect: CGRect, into pixels: UnsafeMutablePointer<UInt8>,
                              bounds: CGRect, rowBytes: Int) {
        guard let mask = layer.bitmap else { return }
        let red = Int(layer.color >> 24)
        let green = Int(layer.color >> 16 & 255)
        let blue = Int(layer.color >> 8 & 255)
        let opacity = 255 - Int(layer.color & 255)
        let maskStart = (Int(rect.minY) - Int(layer.dst_y)) * Int(layer.stride) + Int(rect.minX) - Int(layer.dst_x)
        let pixelStart = Int(rect.minY - bounds.minY) * rowBytes + Int(rect.minX - bounds.minX) * 4
        for row in 0..<Int(rect.height) {
            let source = mask + maskStart + row * Int(layer.stride)
            let dest = pixels + pixelStart + row * rowBytes
            for column in 0..<Int(rect.width) {
                let alpha = Int(source[column]) * opacity / 255
                if alpha == 0 { continue }
                let rest = 255 - alpha
                let pixel = dest + column * 4
                pixel[0] = UInt8((red * alpha + Int(pixel[0]) * rest) / 255)
                pixel[1] = UInt8((green * alpha + Int(pixel[1]) * rest) / 255)
                pixel[2] = UInt8((blue * alpha + Int(pixel[2]) * rest) / 255)
                pixel[3] = UInt8(alpha + Int(pixel[3]) * rest / 255)
            }
        }
    }
}

struct ASSSubtitleOverlay: View {
    let renderer: ASSSubtitleRenderer
    let time: Double

    var body: some View {
        GeometryReader { geometry in
            if let frame = renderer.frame(at: time, size: geometry.size) {
                Image(decorative: frame.image, scale: 1)
                    .resizable()
                    .frame(width: frame.rect.width * geometry.size.width, height: frame.rect.height * geometry.size.height)
                    .position(x: frame.rect.midX * geometry.size.width, y: frame.rect.midY * geometry.size.height)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
