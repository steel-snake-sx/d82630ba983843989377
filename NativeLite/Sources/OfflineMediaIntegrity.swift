import AVFoundation
import KSPlayer

enum OfflineMediaIntegrity {
    static func durationMatches(_ actual: Double, expected: Double?) -> Bool {
        guard actual.isFinite, actual > 0 else { return false }
        guard let expected, expected.isFinite, expected > 0 else { return true }
        return abs(actual - expected) <= max(2, expected * 0.08)
    }

    static func hlsDuration(_ playlist: String, baseURL: URL, allowMaster: Bool = true) throws -> Double {
        let folder = baseURL.deletingLastPathComponent().standardizedFileURL
        if allowMaster, playlist.contains("#EXT-X-STREAM-INF:") {
            let variants = HLSOfflinePlaylist.parseMasterVariants(playlist, baseURL: baseURL)
            let audioTracks = HLSOfflinePlaylist.parseMasterAudioTracks(playlist, baseURL: baseURL)
            guard !variants.isEmpty else { throw OfflineDownloadFailure.invalidResponse("Локальный HLS") }
            var videoDuration: Double?
            for variant in variants {
                let target = variant.url
                guard target.isFileURL, target.deletingLastPathComponent().standardizedFileURL.path == folder.path,
                      ((try? target.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])).map {
                          $0.isRegularFile == true && ($0.fileSize ?? 0) > 0
                      } ?? false) else {
                    throw OfflineDownloadFailure.invalidResponse("Локальный HLS")
                }
                let childText = try String(contentsOf: target, encoding: .utf8)
                let dur = try hlsDuration(childText, baseURL: target, allowMaster: false)
                if videoDuration == nil { videoDuration = dur }
                if let audioGroup = variant.audioGroupID {
                    for track in audioTracks where track.groupID == audioGroup {
                        let audioURL = track.url
                        guard audioURL.isFileURL, audioURL.deletingLastPathComponent().standardizedFileURL.path == folder.path,
                              ((try? audioURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])).map {
                                  $0.isRegularFile == true && ($0.fileSize ?? 0) > 0
                              } ?? false) else {
                            throw OfflineDownloadFailure.invalidResponse("Локальный HLS")
                        }
                        let audioText = try String(contentsOf: audioURL, encoding: .utf8)
                        _ = try hlsDuration(audioText, baseURL: audioURL, allowMaster: false)
                    }
                }
            }
            guard let videoDuration else { throw OfflineDownloadFailure.invalidResponse("Локальный HLS") }
            return videoDuration
        }
        let parsed = HLSOfflinePlaylist.parseMediaPlaylist(playlist, baseURL: baseURL)
        let total = try advertisedHLSDuration(playlist, baseURL: baseURL)
        guard (parsed.segmentURLs + parsed.keyURLs + parsed.mapURLs).allSatisfy({
            $0.isFileURL && $0.deletingLastPathComponent().standardizedFileURL.path == folder.path
                && ((try? $0.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])).map {
                    $0.isRegularFile == true && ($0.fileSize ?? 0) > 0
                } ?? false)
        }) else { throw OfflineDownloadFailure.invalidResponse("Локальный HLS") }
        return total
    }

    static func advertisedHLSDuration(_ playlist: String, baseURL: URL) throws -> Double {
        let parsed = HLSOfflinePlaylist.parseMediaPlaylist(playlist, baseURL: baseURL)
        let lines = playlist.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let durations = lines.filter { $0.hasPrefix("#EXTINF:") }.compactMap {
            $0.dropFirst("#EXTINF:".count).split(separator: ",", maxSplits: 1).first.flatMap { Double($0) }
        }
        guard lines.first == "#EXTM3U", lines.contains("#EXT-X-ENDLIST"), !parsed.segmentURLs.isEmpty,
              durations.count == parsed.segmentURLs.count, durations.allSatisfy({ $0.isFinite && $0 > 0 }) else {
            throw OfflineDownloadFailure.invalidResponse("Длительность HLS")
        }
        let total = durations.reduce(0, +)
        guard total.isFinite else { throw OfflineDownloadFailure.invalidResponse("Длительность HLS") }
        return total
    }

    @MainActor
    static func validate(_ url: URL, expected: Double?) async throws -> Double {
        let failure = OfflineDownloadFailure.invalidResponse("Проверка офлайн-видео")
        guard url.isFileURL else { throw failure }
        let ext = url.pathExtension.lowercased()
        let localExpected: Double?
        if ext == "m3u8" {
            let duration = try await Task.detached(priority: .utility) {
                try hlsDuration(String(contentsOf: url, encoding: .utf8), baseURL: url)
            }.value
            guard durationMatches(duration, expected: expected) else { throw failure }
            localExpected = duration
        } else {
            localExpected = expected
        }

        struct DurationMismatchError: Error {}
        if ["mp4", "m4v", "mov"].contains(ext) {
            do {
                let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                let duration = try await asset.load(.duration).seconds
                if duration.isFinite, duration > 0, !durationMatches(duration, expected: expected) {
                    throw DurationMismatchError()
                }
                guard durationMatches(duration, expected: expected) else { throw failure }
                let generator = AVAssetImageGenerator(asset: asset)
                generator.maximumSize = CGSize(width: 160, height: 160)
                generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
                generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
                for time in [min(0.2, duration / 4), tail(of: duration)] {
                    try Task.checkCancellation()
                    let (_, actual) = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600))
                    guard actual.seconds.isFinite, abs(actual.seconds - time) <= 0.6 else { throw failure }
                }
                return duration
            } catch is DurationMismatchError {
                throw failure
            } catch {
                try Task.checkCancellation()
                // These containers can also carry codecs only FFmpeg supports.
            }
        }
        return try await verifyFFmpeg(url, expected: localExpected)
    }

    private static func tail(of duration: Double) -> Double {
        max(duration / 2, duration - 0.8)
    }

    @MainActor private static func verifyFFmpeg(_ url: URL, expected: Double?) async throws -> Double {
        let failure = OfflineDownloadFailure.invalidResponse("Проверка офлайн-видео")
        let options = KSOptions()
        options.hardwareDecode = false
        options.isAccurateSeek = true
        options.formatContextOptions["protocol_whitelist"] = "file,crypto,data"
        let player = KSMEPlayer(url: url, options: options)
        player.isMuted = true
        defer { player.shutdown() }
        player.prepareToPlay()
        player.play()

        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        var duration = 0.0
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if player.duration > 0, await player.thumbnailImageAtCurrentTime() != nil {
                duration = player.duration
                break
            }
            try await Task.sleep(for: .milliseconds(125))
        }
        guard durationMatches(duration, expected: expected), player.seekable else { throw failure }
        let nearEnd = tail(of: duration)
        player.seek(time: nearEnd) { _ in }
        let seekDeadline = ContinuousClock.now.advanced(by: .seconds(8))
        while ContinuousClock.now < seekDeadline {
            try Task.checkCancellation()
            if player.currentPlaybackTime >= nearEnd - 0.15,
               await player.thumbnailImageAtCurrentTime() != nil { return duration }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw failure
    }
}
