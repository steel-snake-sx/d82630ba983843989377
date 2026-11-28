import XCTest
@testable import NativeLite

final class MediaSkipTests: XCTestCase {
    func testIndependentSkipSettingsAndLegacyAdvanceMigration() {
        let settings = MediaSkipPreferences(openingMode: .countdown, endingMode: .automatic,
                                            openingDelay: 5, endingDelay: 10,
                                            recapMode: .countdown, creditsMode: .off, recapDelay: 10)
        XCTAssertEqual(settings.delay(for: .opening), 5)
        XCTAssertEqual(settings.delay(for: .recap), 10)
        XCTAssertEqual(settings.delay(for: .ending), 0)
        XCTAssertNil(settings.delay(for: .credits))
        XCTAssertEqual(MediaSkipPreferences(openingMode: .countdown).delay(for: .opening), 5)
        XCTAssertEqual(MediaSkipMode.countdown.automaticDelay(0), 0)
        XCTAssertNil(MediaSkipMode.manual.automaticDelay(10))
        XCTAssertEqual(NextEpisodeSettings.mode("", fallback: true), .countdown)
        XCTAssertEqual(NextEpisodeSettings.mode("", fallback: false), .off)
        XCTAssertEqual(NextEpisodeSettings.mode("automatic", fallback: false), .automatic)
    }

    func testReferenceSegmentsUseTheirOwnRuntimeAndRejectConflicts() throws {
        let data = Data(#"""
        {"found":true,"results":[
          {"skipType":"op","episodeLength":1469.63,"interval":{"startTime":58,"endTime":148}},
          {"skipType":"ed","episodeLength":1474.69,"interval":{"startTime":1349,"endTime":1474}},
          {"skipType":"recap","episodeLength":1474.69,"interval":{"startTime":0,"endTime":22}},
          {"skipType":"mixed-op","episodeLength":1474.69,"interval":{"startTime":55,"endTime":147}},
          {"skipType":"ed","episodeLength":1474.69,"interval":{"startTime":1400,"endTime":1490}}
        ]}
        """#.utf8)
        let segments = try AniSkipSource.decode(data)
        XCTAssertEqual(ReferenceSkipSegment.applicable(segments, duration: 1470).map(\.kind), [.opening])
        XCTAssertEqual(ReferenceSkipSegment.applicable(segments, duration: 1474.5).map(\.kind), [.recap, .ending])
        XCTAssertEqual(ReferenceSkipSegment.applicable(segments, duration: 1473.9).map(\.kind), [.recap])
        XCTAssertTrue(ReferenceSkipSegment.applicable(segments, duration: 1480).isEmpty)

        let otherRecap = try XCTUnwrap(MediaSkipInterval(kind: .recap, start: 0, end: 18))
        let contradictory = segments + [.init(interval: otherRecap, duration: 1474.5)]
        XCTAssertEqual(ReferenceSkipSegment.applicable(contradictory, duration: 1474.5).map(\.kind), [.ending])
        XCTAssertTrue(try AniSkipSource.decode(Data(#"{"found":false}"#.utf8)).isEmpty)
    }

    func testOnlyExtendedAllowsAutomaticReferenceSkip() {
        for accuracy in MediaSkipAccuracy.allCases {
            let preferences = MediaSkipPreferences(openingMode: .automatic, accuracy: accuracy)
            XCTAssertEqual(preferences.usesExternalSegments, accuracy != .strict)
            XCTAssertTrue(accuracy.allowsAutomaticSkip(confirmed: true))
            XCTAssertEqual(accuracy.allowsAutomaticSkip(confirmed: false), accuracy == .extended)
        }
        XCTAssertFalse(MediaSkipPreferences(openingMode: .off, endingMode: .off, accuracy: .extended,
                                            recapMode: .off, creditsMode: .off).usesExternalSegments)
    }

    @MainActor
    func testTimelineRequiresDistinctAlignedFramesAndRejectsDurationOnly() throws {
        let frames = try (0..<4).map { bit in
            try XCTUnwrap(SkipTimelineComparison.Frame(
                pixels: (0..<256).map { ($0 >> bit) & 1 == 1 ? 56 : 188 }, aspect: 16.0 / 9))
        }
        let transcodes = try frames.map { frame in
            try XCTUnwrap(SkipTimelineComparison.Frame(pixels: frame.pixels.map { $0 * 0.99 + 4 }, aspect: frame.aspect))
        }
        XCTAssertTrue(SkipTimelineComparison.agrees(Array(zip(frames, transcodes))))
        XCTAssertFalse(SkipTimelineComparison.agrees(Array(zip(frames, transcodes.reversed()))))
        XCTAssertFalse(SkipTimelineComparison.agrees(Array(repeating: (frames[0], transcodes[0]), count: 4)))
        let blank = try XCTUnwrap(SkipTimelineComparison.Frame(pixels: Array(repeating: 20, count: 256), aspect: 16.0 / 9))
        XCTAssertFalse(blank.matches(blank))

        let opening = try XCTUnwrap(MediaSkipInterval(kind: .opening, start: 20, end: 106))
        let recap = try XCTUnwrap(MediaSkipInterval(kind: .recap, start: 0, end: 20))
        let raw: [ReferenceSkipSegment] = [.init(interval: opening, duration: 1400), .init(interval: recap, matchedRequest: 1_400_000)]
        XCTAssertTrue(ReferenceSkipSegment.verified(raw, duration: 1400).isEmpty)
        let compared = raw + [.init(interval: opening, comparedDuration: 1400)]
        XCTAssertEqual(ReferenceSkipSegment.verified(compared, duration: 1400), [opening])
        XCTAssertTrue(ReferenceSkipSegment.verified(compared, duration: 1403).isEmpty)
    }

    func testSkipDBRejectsAdjustedDifferentEpisodesAndMissingDuration() throws {
        let target = try XCTUnwrap(SkipDBSource.Target(.init(type: "series", itemID: "tt1234567:2:4")))
        let body = #"""
        {"imdb_id":"tt1234567","season":2,"episode":4,"segments":{
          "intro":{"start_ms":15000,"end_ms":84000,"match":"exact","adjusted":false,"offset_ms":0,"confidence":0.9},
          "recap":{"start_ms":0,"end_ms":15000,"match":"exact","adjusted":false,"offset_ms":-2100,"confidence":0.9},
          "outro":{"start_ms":1330000,"end_ms":1400000,"match":"agnostic","adjusted":false,"offset_ms":0,"confidence":0.9}
        }}
        """#
        let segments = try SkipDBSource.decode(Data(body.utf8), target: target, milliseconds: 1_400_000)
        XCTAssertEqual(ReferenceSkipSegment.applicable(segments, duration: 1400).map(\.kind), [.opening])
        XCTAssertTrue(ReferenceSkipSegment.applicable(segments, duration: 1400.01).isEmpty)
        let shifted = body.replacingOccurrences(of: #""adjusted":false,"offset_ms":0"#,
                                                with: #""adjusted":true,"offset_ms":0"#)
        XCTAssertTrue(try SkipDBSource.decode(Data(shifted.utf8), target: target, milliseconds: 1_400_000).isEmpty)
        let wrong = body.replacingOccurrences(of: #""episode":4"#, with: #""episode":1"#)
        XCTAssertTrue(try SkipDBSource.decode(Data(wrong.utf8), target: target, milliseconds: 1_400_000).isEmpty)
        XCTAssertNil(SkipDBSource.Target(.init(type: "series", itemID: "tt1234567:0:1")))
        XCTAssertNil(SkipDBSource.Target(.init(type: "series", itemID: "kitsu:12:4")))
    }

    private let stream = "https://media.example/episode-1/1080.m3u8?token=original"
    private let lowerQuality = "https://media.example/episode-1/720.m3u8"

    func testAniLibriaUsesEpisodeOffsetsForEachExactHLSLink() throws {
        let episode = try decodeEpisode()
        let metadata = try XCTUnwrap(episode.metadata(for: stream))
        XCTAssertEqual(metadata.provider, .aniLibria)
        XCTAssertEqual(metadata.episodeID, "a2e2a80b-b0a6-40d8-934c-888ef60cb413")
        XCTAssertEqual(metadata.intervals.map(\.kind), [.opening, .ending])

        let duration = 1422.416671
        XCTAssertNil(metadata.activeInterval(at: 88.999, streamURL: stream, duration: duration))
        XCTAssertEqual(metadata.activeInterval(at: 89, streamURL: stream, duration: duration)?.end, 179)
        XCTAssertNil(metadata.activeInterval(at: 179, streamURL: stream, duration: duration))
        XCTAssertEqual(metadata.activeInterval(at: 1325, streamURL: stream, duration: duration)?.end, 1415)
        XCTAssertNil(metadata.activeInterval(at: 1415, streamURL: stream, duration: duration))

        let alternative = try XCTUnwrap(episode.metadata(for: lowerQuality))
        XCTAssertEqual(alternative.intervals, metadata.intervals)
        XCTAssertEqual(alternative.trust(for: lowerQuality, duration: duration), .providerMatched)
        XCTAssertEqual(metadata.trust(for: lowerQuality, duration: duration), .unverified)
        XCTAssertNil(metadata.activeInterval(at: 110, streamURL: lowerQuality, duration: duration))

        for other in [stream.replacingOccurrences(of: "original", with: "different"),
                      stream.replacingOccurrences(of: "episode-1", with: "episode-2"),
                      "https://kodik.example/episode-1/1080.m3u8",
                      "https://youtube.example/watch?v=a2e2a80b"] {
            XCTAssertNil(episode.metadata(for: other), other)
            XCTAssertEqual(metadata.trust(for: other, duration: duration), .unverified, other)
        }
    }

    func testMissingOrMalformedProviderMarkersLeaveValidSiblingAvailable() throws {
        for invalidOpening in ["null", #"{"start":0,"stop":0}"#, #"{"start":0,"stop":1422}"#,
                               #"{"start":-1,"stop":3}"#, #"{"start":10,"stop":2}"#, #"{"stop":3}"#,
                               #"{"start":"89","stop":179}"#, #"{"start":true,"stop":179}"#, "[89,179]"] {
            let metadata = try XCTUnwrap(decodeEpisode(opening: invalidOpening).metadata(for: stream), invalidOpening)
            XCTAssertEqual(metadata.intervals.map(\.kind), [.ending], invalidOpening)
        }
        let missingOpening = try XCTUnwrap(decodeEpisode(opening: nil).metadata(for: stream))
        XCTAssertEqual(missingOpening.intervals.map(\.kind), [.ending])

        let onlyOpening = try XCTUnwrap(
            decodeEpisode(opening: #"{"start":0,"stop":89.5}"#,
                          ending: #"{"start":1325,"stop":1423}"#).metadata(for: stream)
        )
        XCTAssertEqual(onlyOpening.activeInterval(at: 0, streamURL: stream, duration: 1422)?.end, 89.5)
        XCTAssertNil(try decodeEpisode(opening: nil, ending: "null").metadata(for: stream))
    }

    func testRejectsConflictingMarkersAndMissingReferenceTimeline() throws {
        for ending in [#"{"start":150,"stop":190}"#, #"{"start":1,"stop":30}"#] {
            XCTAssertNil(try decodeEpisode(ending: ending).metadata(for: stream))
        }
        let invalidDurations: [String?] = [nil, "null", "0", "-1422", #""1422""#, "true"]
        for duration in invalidDurations {
            XCTAssertNil(try decodeEpisode(duration: duration).metadata(for: stream))
        }

        let episodeWithoutMatchingHLS = try decodeEpisode(quality1080: "https://media.example/episode.mp4")
        XCTAssertNil(episodeWithoutMatchingHLS.metadata(for: stream))
        XCTAssertNil(episodeWithoutMatchingHLS.metadata(for: "https://media.example/episode.mp4"))
    }

    func testRuntimeRejectsUnknownOrDifferentDurationAndDoesNotClampDestination() throws {
        let metadata = try XCTUnwrap(decodeEpisode(ending: #"{"start":1325,"stop":1422}"#).metadata(for: stream))
        for duration in [Double.nan, .infinity, -.infinity, 0, -1422, 1419, 1427] {
            XCTAssertEqual(metadata.trust(for: stream, duration: duration), .unverified)
            XCTAssertNil(metadata.activeInterval(at: 110, streamURL: stream, duration: duration))
        }
        XCTAssertNil(metadata.activeInterval(at: .nan, streamURL: stream, duration: 1422))
        XCTAssertNil(metadata.activeInterval(at: .infinity, streamURL: stream, duration: 1422))
        XCTAssertNil(metadata.activeInterval(at: 1325, streamURL: stream, duration: 1421.7))
        XCTAssertEqual(metadata.activeInterval(at: 1325, streamURL: stream, duration: 1422)?.end, 1422)
    }

    func testStrictModelInitializationAndCodableValidation() throws {
        for (start, end) in [(Double.nan, 100), (0, .infinity), (-1, 10), (10, 10), (20, 10)] {
            XCTAssertNil(MediaSkipInterval(kind: .opening, start: start, end: end))
        }
        let opening = try XCTUnwrap(MediaSkipInterval(kind: .opening, start: 0, end: 10))
        let laterOpening = try XCTUnwrap(MediaSkipInterval(kind: .opening, start: 10, end: 15))
        let ending = try XCTUnwrap(MediaSkipInterval(kind: .ending, start: 10, end: 30))
        let decoder = JSONDecoder()

        XCTAssertNil(MediaSkipMetadata(provider: .aniLibria, episodeID: "id", streamURL: stream,
                                       referenceDuration: 40, intervals: [opening, laterOpening]))
        XCTAssertNil(MediaSkipMetadata(provider: .aniLibria, episodeID: "id", streamURL: stream,
                                       referenceDuration: 30, intervals: [opening, ending]))

        let metadata = try XCTUnwrap(MediaSkipMetadata(provider: .aniLibria, episodeID: "id", streamURL: stream,
                                                      referenceDuration: 40, intervals: [ending, opening]))
        XCTAssertEqual(metadata.intervals, [opening, ending])
        let encoded = try JSONEncoder().encode(metadata)
        XCTAssertEqual(try decoder.decode(MediaSkipMetadata.self, from: encoded), metadata)
        XCTAssertThrowsError(try decoder.decode(MediaSkipInterval.self,
                                                from: Data(#"{"kind":"opening","start":10,"end":5}"#.utf8)))

        var malformed = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        malformed["referenceDuration"] = 15
        XCTAssertThrowsError(try decoder.decode(MediaSkipMetadata.self,
                                                from: JSONSerialization.data(withJSONObject: malformed)))
        malformed["referenceDuration"] = 40
        malformed["streamURL"] = "http://media.example/episode.m3u8"
        XCTAssertThrowsError(try decoder.decode(MediaSkipMetadata.self,
                                                from: JSONSerialization.data(withJSONObject: malformed)))
    }

    private func decodeEpisode(opening: String? = #"{"start":89,"stop":179}"#,
                               ending: String? = #"{"start":1325,"stop":1415}"#,
                               duration: String? = "1422",
                               quality1080: String? = nil) throws -> MediaSkipAniLibriaEpisode {
        var fields = [
            #""id":"a2e2a80b-b0a6-40d8-934c-888ef60cb413""#,
            #""hls_1080":"\#(quality1080 ?? stream)""#,
            #""hls_720":"\#(lowerQuality)""#
        ]
        fields += [opening.map { "\"opening\":\($0)" }, ending.map { "\"ending\":\($0)" },
                   duration.map { "\"duration\":\($0)" }].compactMap { $0 }
        return try JSONDecoder().decode(MediaSkipAniLibriaEpisode.self,
                                        from: Data("{\(fields.joined(separator: ","))}".utf8))
    }
}
