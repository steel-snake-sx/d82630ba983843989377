import Compression
import Foundation

/// Offline index of `VeoVeo` movie IDs and Kinopoisk IDs indexed by `imdb_id` and `kinopoisk_id`.
/// Backed by the bundled `veoveo_index.z` (raw deflate TSV: `id\tkp\timdb`).
actor VeoVeoCatalogIndex {
    static let shared = VeoVeoCatalogIndex()

    private struct IndexData {
        var veoByIMDb: [String: Int] = [:]
        var veoByKP: [String: Int] = [:]
        var kpByIMDb: [String: String] = [:]
    }

    private var cached: IndexData?

    func veoVeoID(imdbID: String?, kinopoiskID: String?) -> Int? {
        let index = loadIndex()
        if let kp = kinopoiskID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !kp.isEmpty, let id = index.veoByKP[kp] {
            return id
        }
        if let imdb = imdbID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !imdb.isEmpty, let id = index.veoByIMDb[imdb] {
            return id
        }
        return nil
    }

    func kinopoiskID(imdbID: String?) -> String? {
        guard let imdb = imdbID?.trimmingCharacters(in: .whitespacesAndNewlines), !imdb.isEmpty else {
            return nil
        }
        return loadIndex().kpByIMDb[imdb]
    }

    private func loadIndex() -> IndexData {
        if let cached { return cached }
        var data = IndexData()
        guard let url = Self.resourceURL(),
              let compressed = try? Data(contentsOf: url),
              let raw = Self.inflateRawDeflate(compressed),
              let text = String(data: raw, encoding: .utf8) else {
            cached = data
            return data
        }

        text.enumerateLines { line, _ in
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count >= 3, let veoID = Int(parts[0]), veoID > 0 else { return }
            let kp = String(parts[1])
            let imdb = String(parts[2])
            if !kp.isEmpty {
                data.veoByKP[kp] = veoID
            }
            if !imdb.isEmpty {
                data.veoByIMDb[imdb] = veoID
                if !kp.isEmpty {
                    data.kpByIMDb[imdb] = kp
                }
            }
        }
        cached = data
        return data
    }

    private static func resourceURL() -> URL? {
        for bundle in [Bundle.main, Bundle(for: BundleAnchor.self)] + Bundle.allBundles {
            if let url = bundle.url(forResource: "veoveo_index", withExtension: "z") {
                return url
            }
        }
        return nil
    }

    private static func inflateRawDeflate(_ compressed: Data) -> Data? {
        guard !compressed.isEmpty else { return nil }
        var capacity = max(compressed.count * 4, 4 * 1024 * 1024)
        for _ in 0..<3 {
            var output = Data(count: capacity)
            let decodedSize = output.withUnsafeMutableBytes { dstPtr in
                compressed.withUnsafeBytes { srcPtr in
                    guard let dst = dstPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                          let src = srcPtr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                    return compression_decode_buffer(dst, capacity, src, compressed.count, nil, COMPRESSION_ZLIB)
                }
            }
            if decodedSize > 0 && decodedSize < capacity {
                output.count = decodedSize
                return output
            }
            capacity *= 2
        }
        return nil
    }

    private final class BundleAnchor {}
}
