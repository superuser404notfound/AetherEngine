import Foundation
import XCTest
@testable import AetherEngine

final class LivePacketReplayGuardTests: XCTestCase {
    func testVerifiedReturningPictureReplacesUnflaggedTruncatedOutgoingCopy() {
        let damaged = packet(.video, 10, payload: 0xFF)
        let intact = packet(.video, 10)
        let audio = packet(.audio, 10)
        let next = packet(.video, 11)
        let signatures = [damaged, audio, next, intact, next]
        let order = LivePacketReplayGuard.verifiedPacketOrder(signatures)
        XCTAssertEqual(order.map { signatures[$0] }.filter { $0.stream == .video }, [intact, next])
        XCTAssertEqual(order.map { signatures[$0] }.filter { $0.stream == .audio }, [audio])
        let summary = LivePacketReplayGuard.videoBoundarySummary([
            (damaged, false, false, false), (intact, false, false, false)
        ])
        XCTAssertEqual(summary.superseded, 1)
    }

    func testVerifiedBatchDoesNotCollapseDifferentPresentationTimesOrAudioPayloads() {
        let first = packet(.video, 10)
        let otherPTS = LivePacketReplayGuard.Signature(stream: .video, dts: first.dts,
            pts: first.pts + 1, payload: Data([0xFF]))
        let audioA = packet(.audio, 10), audioB = packet(.audio, 10, payload: 0xFF)
        let values = [first, audioA, otherPTS, audioB]
        XCTAssertEqual(LivePacketReplayGuard.verifiedPacketOrder(values), [0, 1, 2, 3])
    }

    func testBoundaryEvidenceRequiresAnIntactRetainedReplacement() {
        let summary = LivePacketReplayGuard.videoBoundarySummary([
            (packet(.video, 10), true, false, false),
            (packet(.video, 10, payload: 0xFF), false, false, false),
            (packet(.video, 11), true, false, false),
            (packet(.video, 11), false, true, false), // a discarded copy cannot repair a picture
            (packet(.audio, 12), true, false, false),
            (packet(.video, 12), false, false, true),
            (packet(.video, 12), false, false, true)
        ])
        XCTAssertEqual(summary.damaged, 2)
        XCTAssertEqual(summary.replaced, 1)
        XCTAssertEqual(summary.unreplaced, 1)
        XCTAssertEqual(summary.retained, 2)
        XCTAssertEqual(summary.keyframes, 1)
    }

    func testUntimedDamageCannotCompleteReplayUsingOneMatchPerTrack() {
        var guard_ = LivePacketReplayGuard()
        for stream in [LivePacketReplayGuard.Stream.video, .audio] {
            guard_.record(packet(stream, 0), sourceSeconds: 0)
        }
        _ = guard_.inspect(packet(.video, 0), sourceSeconds: 0, timeBaseSeconds: 1,
            videoFrontier: 40, audioFrontier: 40)
        guard_.noteDamagedPacket()
        _ = guard_.inspect(packet(.audio, 0), sourceSeconds: 0, timeBaseSeconds: 1,
            videoFrontier: 40, audioFrontier: 40)
        _ = guard_.inspect(packet(.video, 41), sourceSeconds: 41, timeBaseSeconds: 1,
            videoFrontier: 40, audioFrontier: 40)
        let result = guard_.inspect(packet(.audio, 41), sourceSeconds: 41, timeBaseSeconds: 1,
            videoFrontier: 40, audioFrontier: 40)
        XCTAssertEqual(result.event, .mismatch(videoPackets: 1, audioPackets: 1))
        XCTAssertNil(guard_.confirmedPrefix)
    }

    func testDamagedFirstPacketOfEitherTrackWaitsForLaterExactEvidence() {
        for leading in [LivePacketReplayGuard.Stream.video, .audio] {
            let trailing: LivePacketReplayGuard.Stream = leading == .video ? .audio : .video
            var guard_ = LivePacketReplayGuard()
            for tick in 0..<600 {
                for stream in [leading, trailing] {
                    guard_.record(packet(stream, Int64(tick)), sourceSeconds: Double(tick) / 25)
                }
            }
            for tick in 0..<3 {
                _ = guard_.inspect(packet(leading, Int64(tick)), sourceSeconds: Double(tick) / 25,
                    timeBaseSeconds: 0.04, videoFrontier: 599, audioFrontier: 599)
            }
            let first = guard_.inspect(packet(trailing, 0, payload: 0xFF), sourceSeconds: 0,
                timeBaseSeconds: 0.04, videoFrontier: 599, audioFrontier: 599)
            XCTAssertEqual(first.event, .quarantined)
            XCTAssertTrue(first.drop)
            XCTAssertNil(guard_.confirmedPrefix, "one track cannot establish a paired replay")
            for tick in 1...600 {
                for stream in [leading, trailing] {
                    if stream == leading && tick < 3 { continue }
                    let result = guard_.inspect(packet(stream, Int64(tick)), sourceSeconds: Double(tick) / 25,
                        timeBaseSeconds: 0.04, videoFrontier: 599, audioFrontier: 599)
                    XCTAssertEqual(result.drop, tick < 600)
                    if tick == 600 && stream == trailing {
                        guard case .finished = result.event else { return XCTFail("must reach unique media") }
                    }
                }
            }
        }
    }

    func testLeadingUnmatchedTrackRemainsBoundedAndCannotCommitWithoutMatching() {
        var guard_ = LivePacketReplayGuard()
        for tick in 0..<40 {
            for stream in [LivePacketReplayGuard.Stream.video, .audio] {
                guard_.record(packet(stream, Int64(tick)), sourceSeconds: Double(tick) / 25)
            }
        }
        _ = guard_.inspect(packet(.video, 0), sourceSeconds: 0,
            timeBaseSeconds: 0.04, videoFrontier: 39, audioFrontier: 39)
        for tick in 0...12 {
            let result = guard_.inspect(packet(.audio, Int64(tick), payload: 0xFF),
                sourceSeconds: Double(tick) / 25, timeBaseSeconds: 0.04,
                videoFrontier: 39, audioFrontier: 39)
            XCTAssertTrue(result.drop)
        }
        var frontier = guard_
        _ = frontier.inspect(packet(.video, 40), sourceSeconds: 1.6,
            timeBaseSeconds: 0.04, videoFrontier: 39, audioFrontier: 39)
        let incomplete = frontier.inspect(packet(.audio, 40), sourceSeconds: 1.6,
            timeBaseSeconds: 0.04, videoFrontier: 39, audioFrontier: 39)
        XCTAssertEqual(incomplete.event, .mismatch(videoPackets: 1, audioPackets: 0))
        let bounded = guard_.inspect(packet(.audio, 13, payload: 0xFF), sourceSeconds: 0.52,
            timeBaseSeconds: 0.04, videoFrontier: 39, audioFrontier: 39)
        XCTAssertEqual(bounded.event, .mismatch(videoPackets: 1, audioPackets: 0))
        XCTAssertNil(guard_.confirmedPrefix)
    }

    func testShortDamagedPacketAfterThreeVideoAndOneAudioMatchesDoesNotReleaseReplay() {
        var guard_ = LivePacketReplayGuard()
        for tick in 0..<600 {
            for stream in [LivePacketReplayGuard.Stream.video, .audio] {
                guard_.record(packet(stream, Int64(tick)), sourceSeconds: Double(tick) / 25)
            }
        }
        for tick in 0..<3 {
            _ = guard_.inspect(packet(.video, Int64(tick)), sourceSeconds: Double(tick) / 25,
                timeBaseSeconds: 0.04, videoFrontier: 599, audioFrontier: 599)
        }
        _ = guard_.inspect(packet(.audio, 0), sourceSeconds: 0,
            timeBaseSeconds: 0.04, videoFrontier: 599, audioFrontier: 599)
        let damaged = guard_.inspect(packet(.video, 3, payload: 0xFF), sourceSeconds: 0.12,
            timeBaseSeconds: 0.04, videoFrontier: 599, audioFrontier: 599)
        XCTAssertTrue(damaged.drop)
        XCTAssertEqual(damaged.event, .quarantined, "the tvOS trace used to flush the whole old interval here")
        for tick in 1..<601 {
            for stream in [LivePacketReplayGuard.Stream.video, .audio] {
                if stream == .video && tick < 4 { continue }
                let result = guard_.inspect(packet(stream, Int64(tick)), sourceSeconds: Double(tick) / 25,
                    timeBaseSeconds: 0.04, videoFrontier: 599, audioFrontier: 599)
                XCTAssertEqual(result.drop, tick < 600)
                if tick == 600 && stream == .audio {
                    guard case .finished = result.event else { return XCTFail("must reach new media") }
                }
            }
        }
        XCTAssertFalse(guard_.isDroppingReplay)
    }

    func testDamagedFrontierPacketDoesNotRequireOpeningTheSameReplayAgain() {
        var guard_ = LivePacketReplayGuard()
        for tick in 0..<600 {
            for stream in [LivePacketReplayGuard.Stream.video, .audio] {
                guard_.record(packet(stream, Int64(tick)), sourceSeconds: Double(tick) / 25)
            }
        }
        for tick in 0..<601 {
            for stream in [LivePacketReplayGuard.Stream.video, .audio] {
                let result = guard_.inspect(packet(stream, Int64(tick), payload: tick == 599 ? 0xFF : nil),
                    sourceSeconds: Double(tick) / 25, timeBaseSeconds: 0.04,
                    videoFrontier: 599, audioFrontier: 599)
                XCTAssertEqual(result.drop, tick < 600)
                if tick < 600 { XCTAssertFalse(result.event == .interrupted(videoPackets: 599, audioPackets: 599)) }
            }
        }
        XCTAssertFalse(guard_.isDroppingReplay)
    }
    /// AE#747, cut 2 on an Apple TV: returning audio opened the overlap before the outgoing
    /// connection's flagged picture and its unflagged truncated successor left the parser.
    func testAudioOpenedOverlapRetainsTheOutgoingVideoTailUntilItsReturningCopies() {
        var guard_ = LivePacketReplayGuard()
        for tick in 0..<600 {
            if tick < 598 { guard_.record(packet(.video, Int64(tick)), sourceSeconds: Double(tick) / 25) }
            guard_.record(packet(.audio, Int64(tick)), sourceSeconds: Double(tick) / 25)
        }
        func inspect(_ value: LivePacketReplayGuard.Signature, corrupt: Bool = false) -> LivePacketReplayGuard.Decision {
            guard_.inspect(value, sourceSeconds: Double(value.dts) / 25, timeBaseSeconds: 0.04,
                videoFrontier: 597, audioFrontier: 599, hasAudio: true, isCorrupt: corrupt)
        }
        XCTAssertEqual(inspect(packet(.audio, 300)).event, .began)
        let flagged = inspect(packet(.video, 598), corrupt: true)
        let truncated = inspect(packet(.video, 599, payload: 0xFF))
        XCTAssertFalse(flagged.drop)
        XCTAssertFalse(truncated.drop)
        for tick in 300..<598 {
            XCTAssertTrue(inspect(packet(.video, Int64(tick))).drop)
            XCTAssertTrue(inspect(packet(.audio, Int64(tick + 1))).drop)
        }
        XCTAssertTrue(inspect(packet(.audio, 598)).drop)
        XCTAssertTrue(inspect(packet(.audio, 599)).drop)
        XCTAssertNil(inspect(packet(.audio, 600)).event)
        let returning598 = inspect(packet(.video, 598))
        let returning599 = inspect(packet(.video, 599))
        XCTAssertNil(returning598.event, "the outgoing tail's returning copy must not commit the batch")
        XCTAssertFalse(returning598.drop)
        XCTAssertNil(returning599.event, "a returning copy committed after the batch is bumped downstream")
        XCTAssertFalse(returning599.drop)
        guard case .finished = inspect(packet(.video, 600)).event else { return XCTFail("must reach new media") }

        // The producer discards the flagged copy and keeps the returning picture over the truncated one.
        let batch = [packet(.video, 599, payload: 0xFF), packet(.video, 598), packet(.video, 599), packet(.video, 600)]
        XCTAssertEqual(LivePacketReplayGuard.verifiedPacketOrder(batch).map { batch[$0] },
                       [packet(.video, 598), packet(.video, 599), packet(.video, 600)])
    }

    /// A backward clock step of a whole number of audio frames under a steady tone: the sound after the
    /// step is bit for bit the sound before it, at the same timestamps. The picture is new.
    private func soundRepeatsAfterABackwardStep(picturesRepeatToo: Bool) -> (events: [LivePacketReplayGuard.Event],
                                                                                   stillScanning: Bool) {
        var guard_ = LivePacketReplayGuard()
        // 50 ticks a second. Pictures on even ticks, 24 s of them, and the same tone on every audio packet.
        let tone: UInt8 = 0x33
        for tick in stride(from: Int64(0), to: 1_200, by: 2) {
            guard_.record(packet(.video, tick), sourceSeconds: Double(tick) / 50)
            guard_.record(packet(.audio, tick, payload: tone), sourceSeconds: Double(tick) / 50)
        }
        var videoFrontier: Int64 = 1_198
        var events: [LivePacketReplayGuard.Event] = []
        // The clock steps back 8 s. New pictures land between the old ones' timestamps, unless the source
        // really sends itself again.
        for tick in stride(from: Int64(800), to: 1_400, by: 2) {
            let picture = picturesRepeatToo ? packet(.video, tick) : packet(.video, tick + 1, payload: 0xEE)
            let video = guard_.inspect(picture, sourceSeconds: Double(picture.dts) / 50, timeBaseSeconds: 0.02,
                videoFrontier: videoFrontier, audioFrontier: 1_198, hasAudio: true)
            if let event = video.event { events.append(event) }
            // The reader forwards everything it held and starts the guard's history over.
            if case .mismatch? = video.event { return (events, guard_.isDroppingReplay) }
            // What the reader does with a packet the guard lets through outside a scan.
            if !video.drop, !guard_.isDroppingReplay, video.event == nil {
                guard_.record(picture, sourceSeconds: Double(picture.dts) / 50)
                videoFrontier = picture.dts
            }
            let audio = guard_.inspect(packet(.audio, tick, payload: tone), sourceSeconds: Double(tick) / 50,
                timeBaseSeconds: 0.02, videoFrontier: videoFrontier, audioFrontier: 1_198, hasAudio: true)
            if let event = audio.event { events.append(event) }
            if case .finished? = audio.event { return (events, guard_.isDroppingReplay) }
            if case .mismatch? = audio.event { return (events, guard_.isDroppingReplay) }
        }
        return (events, guard_.isDroppingReplay)
    }

    func testSoundThatRepeatsUnderNewPicturesEndsTheScanAsAMismatch() {
        let result = soundRepeatsAfterABackwardStep(picturesRepeatToo: false)
        XCTAssertEqual(result.events.first, .began)
        guard case .mismatch(videoPackets: 0, _)? = result.events.last else {
            return XCTFail("new pictures past the outgoing tail must end the scan, got \(result.events)")
        }
        XCTAssertFalse(result.stillScanning, "the reader holds every packet for as long as the scan is open")
    }

    func testSoundAndPicturesThatBothRepeatAreStillAReplay() {
        let result = soundRepeatsAfterABackwardStep(picturesRepeatToo: true)
        guard case .finished(let video, let audio, _)? = result.events.last else {
            return XCTFail("a source that sends itself again must be removed, got \(result.events)")
        }
        XCTAssertEqual(video, 200)
        XCTAssertEqual(audio, 200)
    }

    func testFreshProducerContinuationRecognizesShortCachedOverlap() {
        var original = LivePacketReplayGuard()
        for tick in 0..<40 {
            original.record(packet(.video, Int64(tick)), sourceSeconds: Double(tick))
            original.record(packet(.audio, Int64(tick)), sourceSeconds: Double(tick))
        }
        var continuation = original.sourceContinuation()
        original.reset() // the retired producer can free its own state independently
        for tick in 37..<39 {
            for stream in [LivePacketReplayGuard.Stream.video, .audio] {
                let decision = continuation.inspect(packet(stream, Int64(tick)), sourceSeconds: Double(tick),
                    timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: 39, hasAudio: true)
                XCTAssertTrue(decision.drop, "cached media must not be appended again after a fresh connection")
            }
        }
        XCTAssertNotNil(continuation.confirmedPrefix)
        let divergence = continuation.inspect(packet(.video, 39, payload: 0xFF), sourceSeconds: 39,
            timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: 39, hasAudio: true)
        XCTAssertEqual(divergence.event, .interrupted(videoPackets: 2, audioPackets: 2))
    }

    func testContinuationResetAllowsIntentionalSeekAndDifferentContent() {
        var original = LivePacketReplayGuard()
        for tick in 0..<40 { original.record(packet(.video, Int64(tick)), sourceSeconds: Double(tick)) }
        var continuation = original.sourceContinuation()
        let newContent = continuation.inspect(packet(.video, 20, payload: 0xFF), sourceSeconds: 20,
            timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: .min)
        XCTAssertTrue(newContent.drop, "a timestamp-only match is provisional")
        let divergent = continuation.inspect(packet(.video, 21, payload: 0xFF), sourceSeconds: 21,
            timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: .min)
        XCTAssertEqual(divergent.event, .mismatch(videoPackets: 0, audioPackets: 0))
        XCTAssertNil(continuation.confirmedPrefix)
        continuation.reset()
        let seekReplay = continuation.inspect(packet(.video, 20), sourceSeconds: 20,
            timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: .min)
        XCTAssertFalse(seekReplay.drop)
        XCTAssertNil(seekReplay.event)
    }

    private func packet(_ stream: LivePacketReplayGuard.Stream, _ tick: Int64,
                        payload: UInt8? = nil) -> LivePacketReplayGuard.Signature {
        .init(stream: stream, dts: tick, pts: tick,
              payload: Data([payload ?? UInt8(truncatingIfNeeded: tick), 0xA5]))
    }

    func testExactVideoAndAudioReplayResumesAtFirstNewPackets() {
        var guard_ = LivePacketReplayGuard()
        for tick in 0..<40 {
            guard_.record(packet(.video, Int64(tick)), sourceSeconds: Double(tick))
            guard_.record(packet(.audio, Int64(tick)), sourceSeconds: Double(tick))
        }

        for tick in 20..<40 {
            let video = guard_.inspect(packet(.video, Int64(tick)), sourceSeconds: Double(tick),
                                       timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: 39)
            XCTAssertTrue(video.drop)
            if tick == 20 { XCTAssertEqual(video.event, .began) }
            let audio = guard_.inspect(packet(.audio, Int64(tick)), sourceSeconds: Double(tick),
                                       timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: 39)
            XCTAssertTrue(audio.drop)
        }

        let newVideo = guard_.inspect(packet(.video, 40), sourceSeconds: 40,
                                      timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: 39)
        XCTAssertFalse(newVideo.drop)
        XCTAssertNil(newVideo.event)
        let newAudio = guard_.inspect(packet(.audio, 40), sourceSeconds: 40,
                                      timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: 39)
        XCTAssertFalse(newAudio.drop)
        XCTAssertEqual(newAudio.event, .finished(videoPackets: 20, audioPackets: 20,
                                                 videoSeconds: 19))
        XCTAssertFalse(guard_.isDroppingReplay)
    }

    func testClockResetWithNewContentRollsBackItsProvisionalCandidate() {
        var guard_ = LivePacketReplayGuard()
        for tick in 0..<40 {
            guard_.record(packet(.video, Int64(tick)), sourceSeconds: Double(tick))
        }
        let result = guard_.inspect(packet(.video, 20, payload: 0xFF), sourceSeconds: 20,
                                    timeBaseSeconds: 1, videoFrontier: 39,
                                    audioFrontier: Int64.min)
        XCTAssertTrue(result.drop)
        XCTAssertEqual(result.event, .quarantined)
        XCTAssertNil(guard_.confirmedPrefix)
        let next = guard_.inspect(packet(.video, 21, payload: 0xFF), sourceSeconds: 21,
                                  timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: .min)
        XCTAssertEqual(next.event, .mismatch(videoPackets: 0, audioPackets: 0))
        XCTAssertFalse(guard_.isDroppingReplay, "the producer must forward the entire candidate")
    }

    func testAudioCanReachTheOverlapBeforeVideo() {
        var guard_ = LivePacketReplayGuard()
        for tick in 0..<40 {
            guard_.record(packet(.video, Int64(tick)), sourceSeconds: Double(tick))
            guard_.record(packet(.audio, Int64(tick)), sourceSeconds: Double(tick))
        }
        let firstAudio = guard_.inspect(packet(.audio, 20), sourceSeconds: 20,
                                        timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: 39)
        XCTAssertTrue(firstAudio.drop)
        XCTAssertEqual(firstAudio.event, .began)
        XCTAssertTrue(guard_.inspect(packet(.video, 20), sourceSeconds: 20,
                                     timeBaseSeconds: 1, videoFrontier: 39,
                                     audioFrontier: 39).drop)
    }

    func testFirstDifferentPacketInsideReplayIsForwarded() {
        var guard_ = LivePacketReplayGuard()
        for tick in 0..<40 {
            guard_.record(packet(.video, Int64(tick)), sourceSeconds: Double(tick))
        }
        XCTAssertTrue(guard_.inspect(packet(.video, 20), sourceSeconds: 20,
                                     timeBaseSeconds: 1, videoFrontier: 39,
                                     audioFrontier: Int64.min).drop)
        let different = guard_.inspect(packet(.video, 21, payload: 0xFF), sourceSeconds: 21,
                                       timeBaseSeconds: 1, videoFrontier: 39,
                                       audioFrontier: Int64.min)
        XCTAssertFalse(different.drop)
        XCTAssertEqual(different.event, .mismatch(videoPackets: 1, audioPackets: 0))
    }

    func testOldHistoryCannotSuppressNewContent() {
        var guard_ = LivePacketReplayGuard()
        for tick in 0..<100 {
            guard_.record(packet(.video, Int64(tick)), sourceSeconds: Double(tick))
        }
        let old = guard_.inspect(packet(.video, 20), sourceSeconds: 20,
                                 timeBaseSeconds: 1, videoFrontier: 99,
                                 audioFrontier: Int64.min)
        XCTAssertFalse(old.drop)
    }

    func testLongPairedOverlapRequiresFreshSourceWhenEitherTrackDiverges() {
        for changedStream in [LivePacketReplayGuard.Stream.video, .audio] {
            var guard_ = LivePacketReplayGuard()
            for tick in 0..<40 {
                for stream in [LivePacketReplayGuard.Stream.video, .audio] {
                    guard_.record(packet(stream, Int64(tick)), sourceSeconds: Double(tick))
                }
            }
            for tick in 20..<24 {
                for stream in [LivePacketReplayGuard.Stream.audio, .video] {
                    XCTAssertTrue(guard_.inspect(packet(stream, Int64(tick)),
                        sourceSeconds: Double(tick), timeBaseSeconds: 1,
                        videoFrontier: 39, audioFrontier: 39).drop)
                }
            }
            let changed = guard_.inspect(packet(changedStream, 24, payload: 0xFF),
                sourceSeconds: 24, timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: 39)
            XCTAssertFalse(changed.drop, "different media is not classified as a duplicate")
            XCTAssertEqual(changed.event, .interrupted(videoPackets: 4, audioPackets: 4))
            XCTAssertNotNil(guard_.confirmedPrefix, "producer must stop rather than remux the prefix")
        }
    }

    func testOneMatchingTrackCannotConfirmAProgrammeBoundary() {
        var guard_ = LivePacketReplayGuard()
        for tick in 0..<40 {
            for stream in [LivePacketReplayGuard.Stream.video, .audio] {
                guard_.record(packet(stream, Int64(tick)), sourceSeconds: Double(tick))
            }
        }
        for tick in 20..<24 {
            _ = guard_.inspect(packet(.video, Int64(tick)), sourceSeconds: Double(tick),
                timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: 39)
        }
        _ = guard_.inspect(packet(.audio, 20), sourceSeconds: 20,
            timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: 39)
        XCTAssertNil(guard_.confirmedPrefix)
        let changed = guard_.inspect(packet(.audio, 21, payload: 0xFF), sourceSeconds: 21,
            timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: 39)
        XCTAssertEqual(changed.event, .mismatch(videoPackets: 4, audioPackets: 1))
        XCTAssertFalse(guard_.isDroppingReplay)
    }

    func testNestedRollbackDoesNotEraseAlreadyConfirmedOverlap() {
        var guard_ = LivePacketReplayGuard()
        for tick in 0..<40 {
            guard_.record(packet(.video, Int64(tick)), sourceSeconds: Double(tick))
        }
        for tick in [20, 21, 22, 23, 20] {
            _ = guard_.inspect(packet(.video, Int64(tick)), sourceSeconds: Double(tick),
                timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: Int64.min)
        }
        XCTAssertNotNil(guard_.confirmedPrefix)
        let changed = guard_.inspect(packet(.video, 21, payload: 0xFF), sourceSeconds: 21,
            timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: Int64.min)
        XCTAssertEqual(changed.event, .interrupted(videoPackets: 5, audioPackets: 0))
        guard_.reset()
        XCTAssertNil(guard_.confirmedPrefix)
        XCTAssertFalse(guard_.isDroppingReplay)
    }

    func testSubthresholdPairedMatchesRemainAmbiguous() {
        var guard_ = LivePacketReplayGuard()
        for tick in 0..<40 {
            for stream in [LivePacketReplayGuard.Stream.video, .audio] {
                guard_.record(packet(stream, Int64(tick)), sourceSeconds: Double(tick))
            }
        }
        for tick in 20..<22 {
            for stream in [LivePacketReplayGuard.Stream.video, .audio] {
                _ = guard_.inspect(packet(stream, Int64(tick)), sourceSeconds: Double(tick),
                    timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: 39)
            }
        }
        XCTAssertNil(guard_.confirmedPrefix)
        let changed = guard_.inspect(packet(.video, 22, payload: 0xFF), sourceSeconds: 22,
            timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: 39)
        XCTAssertEqual(changed.event, .mismatch(videoPackets: 2, audioPackets: 2))
    }

    func testSustainedThirtyFPSAndAACOverlapCannotRollbackAfterDivergence() {
        var guard_ = LivePacketReplayGuard()
        for frame in 0..<1_350 {
            guard_.record(packet(.video, Int64(frame * 3_000)), sourceSeconds: Double(frame) / 30)
        }
        for frame in 0..<2_110 {
            guard_.record(packet(.audio, Int64(frame * 1_024)),
                          sourceSeconds: Double(frame * 1_024) / 48_000)
        }
        var replay: [(LivePacketReplayGuard.Signature, Double, Double)] = []
        for frame in 300..<(300 + 738) {
            replay.append((packet(.video, Int64(frame * 3_000)), Double(frame) / 30, 1 / 90_000))
        }
        for frame in 469..<(469 + 1_147) {
            replay.append((packet(.audio, Int64(frame * 1_024)),
                           Double(frame * 1_024) / 48_000, 1 / 48_000))
        }
        replay.sort { $0.1 < $1.1 }
        for (signature, seconds, timeBase) in replay {
            XCTAssertTrue(guard_.inspect(signature, sourceSeconds: seconds,
                timeBaseSeconds: timeBase, videoFrontier: 1_349 * 3_000,
                audioFrontier: 2_109 * 1_024).drop)
        }
        // One changed AAC packet can be a damaged PES boundary. Sustained different audio
        // beyond the bounded quarantine still requires fresh negotiation.
        let changed = guard_.inspect(packet(.audio, 1_650 * 1_024, payload: 0xFF),
            sourceSeconds: Double(1_650 * 1_024) / 48_000, timeBaseSeconds: 1 / 48_000,
            videoFrontier: 1_349 * 3_000, audioFrontier: 2_109 * 1_024)
        XCTAssertEqual(changed.event, .interrupted(videoPackets: 738, audioPackets: 1_147))
        XCTAssertFalse(changed.drop)
        XCTAssertNotNil(guard_.confirmedPrefix)
    }

    func testConfiguredAudioWithoutAcceptedHistoryCannotVerifyAReplay() {
        var guard_ = LivePacketReplayGuard()
        for tick in 0..<40 {
            guard_.record(packet(.video, Int64(tick)), sourceSeconds: Double(tick))
        }
        for tick in 20..<24 {
            _ = guard_.inspect(packet(.video, Int64(tick)), sourceSeconds: Double(tick),
                timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: Int64.min, hasAudio: true)
        }
        XCTAssertNil(guard_.confirmedPrefix, "configured audio has supplied no evidence yet")
        let firstAudio = guard_.inspect(packet(.audio, 24), sourceSeconds: 24,
            timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: Int64.min, hasAudio: true)
        XCTAssertEqual(firstAudio.event, .mismatch(videoPackets: 4, audioPackets: 0))
        XCTAssertFalse(firstAudio.drop, "the new audio remains on the ordinary programme-boundary path")
        XCTAssertFalse(guard_.isDroppingReplay)
    }

    // Either side of each bound of the guard, and the look-alikes it must leave alone.

    /// The trigger is the rebase's own backward threshold (1.5 s). A smaller step back is left
    /// to the timestamp repair, so the guard must not open on it even for an exact match.
    func testBackwardStepEitherSideOfTheTrigger() {
        XCTAssertEqual(HLSSegmentProducer.discontinuityBackwardThresholdSeconds, 1.5)
        let frontier: Int64 = 100
        for (step, opens) in [(Int64(2), false), (3, true), (4, true)] {  // 0.5 s ticks: 1.0, 1.5, 2.0 s
            var guard_ = LivePacketReplayGuard()
            for tick in 80...frontier {
                guard_.record(packet(.video, tick), sourceSeconds: Double(tick) * 0.5)
            }
            let returning = frontier - step
            let result = guard_.inspect(packet(.video, returning), sourceSeconds: Double(returning) * 0.5,
                timeBaseSeconds: 0.5, videoFrontier: frontier, audioFrontier: Int64.min)
            XCTAssertEqual(result.drop, opens, "a step back of \(Double(step) * 0.5) s")
            XCTAssertEqual(result.event, opens ? .began : nil)
            XCTAssertEqual(guard_.isDroppingReplay, opens)
        }
    }

    /// History reaches 45 s of source time behind the newest packet and no further.
    func testHistoryEitherSideOfItsWindow() {
        for (age, remembered) in [(Int64(44), true), (45, true), (46, false)] {
            var guard_ = LivePacketReplayGuard()
            for tick in Int64(0)...100 {
                guard_.record(packet(.video, tick), sourceSeconds: Double(tick))
            }
            let returning = 100 - age
            let result = guard_.inspect(packet(.video, returning), sourceSeconds: Double(returning),
                timeBaseSeconds: 1, videoFrontier: 100, audioFrontier: Int64.min)
            XCTAssertEqual(result.drop, remembered, "a packet \(age) s behind the newest")
            XCTAssertEqual(guard_.isDroppingReplay, remembered)
        }
    }

    /// Inside a confirmed overlap a changed packet up to 0.5 s after the last exact match is a
    /// damaged boundary and stays quarantined; a later one is different content.
    func testChangedPacketEitherSideOfTheQuarantineBound() {
        for (gap, quarantined) in [(Int64(2), true), (3, false)] {  // 0.25 s ticks: 0.5 s and 0.75 s
            var guard_ = LivePacketReplayGuard()
            for tick in Int64(0)..<160 {
                guard_.record(packet(.video, tick), sourceSeconds: Double(tick) * 0.25)
            }
            for tick in Int64(80)...90 {
                XCTAssertTrue(guard_.inspect(packet(.video, tick), sourceSeconds: Double(tick) * 0.25,
                    timeBaseSeconds: 0.25, videoFrontier: 159, audioFrontier: Int64.min).drop)
            }
            let changed = guard_.inspect(packet(.video, 90 + gap, payload: 0xFF),
                sourceSeconds: Double(90 + gap) * 0.25, timeBaseSeconds: 0.25,
                videoFrontier: 159, audioFrontier: Int64.min)
            XCTAssertEqual(changed.drop, quarantined, "changed \(Double(gap) * 0.25) s after the last match")
            XCTAssertEqual(changed.event,
                           quarantined ? .quarantined : .interrupted(videoPackets: 11, audioPackets: 0))
        }
    }

    /// A still picture or silence repeats its bytes at NEW timestamps. That is not a replay.
    func testRepeatedPayloadAtNewTimestampsIsNotAReplay() {
        var guard_ = LivePacketReplayGuard()
        for tick in Int64(0)..<40 {
            guard_.record(packet(.video, tick, payload: 0x11), sourceSeconds: Double(tick))
            guard_.record(packet(.audio, tick, payload: 0x22), sourceSeconds: Double(tick))
        }
        for stream in [LivePacketReplayGuard.Stream.video, .audio] {
            let next = guard_.inspect(packet(stream, 40, payload: stream == .video ? 0x11 : 0x22),
                sourceSeconds: 40, timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: 39)
            XCTAssertFalse(next.drop)
            XCTAssertNil(next.event)
        }
        XCTAssertFalse(guard_.isDroppingReplay)
    }

    /// A clock that restarts onto timestamps this session never carried is a new timeline, even
    /// when the bytes are ones it has seen (a still picture across the restart).
    func testStepBackOntoTimestampsNeverSeenIsNotAReplay() {
        var guard_ = LivePacketReplayGuard()
        for tick in Int64(100)..<140 {
            guard_.record(packet(.video, tick, payload: 0x11), sourceSeconds: Double(tick))
            guard_.record(packet(.audio, tick, payload: 0x22), sourceSeconds: Double(tick))
        }
        for stream in [LivePacketReplayGuard.Stream.video, .audio] {
            let restarted = guard_.inspect(packet(stream, 20, payload: stream == .video ? 0x11 : 0x22),
                sourceSeconds: 20, timeBaseSeconds: 1, videoFrontier: 139, audioFrontier: 139)
            XCTAssertFalse(restarted.drop)
            XCTAssertNil(restarted.event)
        }
        XCTAssertFalse(guard_.isDroppingReplay)
    }

    /// The same timestamps with other bytes on both tracks (a clock that restarted onto values
    /// already used) is rolled back whole: nothing of the new content is dropped.
    func testReusedTimestampsWithOtherBytesOnBothTracksAreNotAReplay() {
        var guard_ = LivePacketReplayGuard()
        for tick in Int64(0)..<40 {
            for stream in [LivePacketReplayGuard.Stream.video, .audio] {
                guard_.record(packet(stream, tick), sourceSeconds: Double(tick))
            }
        }
        var events: [LivePacketReplayGuard.Event] = []
        for tick in Int64(20)..<23 {
            for stream in [LivePacketReplayGuard.Stream.video, .audio] {
                let result = guard_.inspect(packet(stream, tick, payload: 0xFF), sourceSeconds: Double(tick),
                    timeBaseSeconds: 1, videoFrontier: 39, audioFrontier: 39)
                if let event = result.event { events.append(event) }
            }
        }
        XCTAssertTrue(events.contains(.mismatch(videoPackets: 0, audioPackets: 0)))
        XCTAssertNil(guard_.confirmedPrefix)
    }

    /// A damaged picture at the end of a program is not held into the next one on a lower clock.
    func testDamagedEndOfAProgramIsNotHeldIntoTheNext() {
        var guardState = LivePacketReplayGuard()
        var video = Int64.min, audio = Int64.min
        func signature(_ stream: LivePacketReplayGuard.Stream, _ seconds: Double, _ media: UInt8) -> LivePacketReplayGuard.Signature {
            let ticks = Int64((seconds * 90_000).rounded())
            return [media, UInt8(truncatingIfNeeded: ticks / 900), UInt8(truncatingIfNeeded: ticks / 230_400)].withUnsafeBytes {
                LivePacketReplayGuard.Signature(stream: stream, dts: ticks, pts: ticks, payload: $0)
            }
        }
        func feed(_ stream: LivePacketReplayGuard.Stream, _ seconds: Double, _ media: UInt8, damaged: Bool = false) -> LivePacketReplayGuard.Decision {
            let packet = signature(stream, seconds, media)
            let decision = guardState.inspect(packet, sourceSeconds: seconds, timeBaseSeconds: 1.0 / 90_000, videoFrontier: video,
                                              audioFrontier: audio, hasAudio: true, isCorrupt: damaged)
            if !decision.drop, !decision.holdDamagedBoundary, !guardState.isDroppingReplay {
                guardState.record(packet, sourceSeconds: seconds)
                if stream == .video { video = packet.dts } else { audio = packet.dts }
            }
            return decision
        }
        for index in 0..<250 {
            _ = feed(.video, 300 + Double(index) * 0.04, 1)
            _ = feed(.audio, 300 + Double(index) * 0.04, 1)
        }
        XCTAssertTrue(feed(.video, 310, 1, damaged: true).holdDamagedBoundary)
        XCTAssertTrue(feed(.video, 310.04, 1).holdDamagedBoundary)
        // The next program starts at 1.4 s, and its connection resumes 4 s back after 10 s.
        for index in 0..<250 {
            _ = feed(.video, 1.4 + Double(index) * 0.04, 2)
            _ = feed(.audio, 1.4 + Double(index) * 0.04, 2)
        }
        XCTAssertFalse(guardState.isHoldingDamagedBoundary)
        for index in 150..<260 {
            _ = feed(.video, 1.4 + Double(index) * 0.04, 2)
            _ = feed(.audio, 1.4 + Double(index) * 0.04, 2)
        }
        XCTAssertFalse(guardState.isDroppingReplay)
    }
}
