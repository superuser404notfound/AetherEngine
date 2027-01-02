import XCTest
import AVFoundation
import AetherLibavcodec
@testable import AetherEngine

/// The documentation quotes numbers. "32 entries", "six hours", "a quarter of the tmp volume's free
/// space, capped at 2 GiB", "the historical default of 10". Every one of those is a constant living
/// somewhere in `Sources/`, copied into prose by hand, and nothing has ever held the two together:
/// change the constant and the docs keep asserting the old value in a sentence that still reads
/// perfectly. That is the same failure the API-coverage tests exist for, one level down. A wrong
/// number is worse than a missing one, because a reader budgets against it.
///
/// So each check below pins a documented number to the code that owns it, and names the sentence to
/// fix when it moves. The check is deliberately NOT "the constant is right": that is a product
/// decision and belongs in the test that covers the behaviour. It is "the docs and the code still
/// say the same thing", and the fix for a failure here is usually one word in one Markdown file.
///
/// Adding a number to the docs? Pin it here in the same commit.
@MainActor
final class DocumentedConstantsTests: XCTestCase {
    /// docs/formats.md › Preparing the session: the bitstream settle times and the renderer's detour (AE#1302).
    func testBitstreamPrepareTimesMatchDocumentation() throws {
        let docs = try documentation()
        XCTAssertEqual(BitstreamOutput.remoteIOSettleSeconds, 0.5)
        XCTAssertEqual(BitstreamOutput.rendererSettleSeconds, 2)
        XCTAssertEqual(BitstreamOutput.eightChannelSettleSeconds, 2)
        XCTAssertEqual(BitstreamOutput.rendererDetourSeconds, 4)
        assertDocumented("0.5 s for stereo through Remote IO, 2 s after a detour and for eight channels", docs)
        assertDocumented("(`4000,2000` is the renderer's pair)", docs)
        XCTAssertEqual(BitstreamOutput.clockClip.play, 0.3)
        XCTAssertEqual(BitstreamOutput.clockClip.settle, 0.1)
        XCTAssertEqual(BitstreamOutput.clockClipRetry.play, 1)
        XCTAssertEqual(BitstreamOutput.clockClipRetry.settle, 2)
        assertDocumented("(0.3 s and a 0.1 s pause, then 1 s and 2 s if that did not help)", docs)
        XCTAssertEqual(AetherEngine.mediaServicesReturnCap, .seconds(10))
        assertDocumented("The rebuild that decodes the title waits for that, up to 10 s", docs)
    }

    /// docs/architecture-native.md › The panel's rate before the write (AE#1522).
    func testPreWriteReadingWaitMatchesDocumentation() throws {
        XCTAssertEqual(DisplayCriteriaController.preWriteReadingWaitMs, 50)
        assertDocumented("then it waits for that tick, for at most 50 ms (AE#1522)", try documentation())
    }

    /// docs/architecture-native.md › A panel at a multiple of the title's rate (#449, AE#1523).
    func testPanelMultipleDwellMatchesDocumentation() throws {
        XCTAssertEqual(DisplayCriteriaController.panelMultipleDwellMs, 300)
        assertDocumented("So the gate wants to see it for 300 ms without a break (#449)", try documentation())
    }

    /// docs/architecture-native.md › how long audio ahead of the picture waits for its keyframe (AE#1319).
    func testHeldAudioLimitMatchesDocumentation() throws {
        XCTAssertEqual(HLSSegmentProducer.heldAudioMaxLeadSeconds, 4)
        assertDocumented("the audio is more than 4 s ahead (`heldAudioMaxLeadSeconds`)", try documentation())
    }

    /// docs/architecture.md › Playback status: how long a mid-play failure is confirmed (AE#1426).
    func testFailureConfirmationTimesMatchDocumentation() throws {
        let docs = try documentation()
        XCTAssertEqual(NativeAVPlayerHost.deferredFailureConfirmSeconds, 5)
        XCTAssertEqual(AetherEngine.itemDeathConfirmSeconds, 3)
        assertDocumented("5 s before a remote HLS failure is surfaced, 3 s before a loopback item is reloaded", docs)
    }

    /// docs/architecture-native.md › Segment plan: the limits of a seek without Cues (AE#1320).
    func testMatroskaClusterSeekLimitsMatchDocumentation() throws {
        let docs = try documentation()
        XCTAssertEqual(Demuxer.matroskaClusterWindowSeconds, 8)
        XCTAssertEqual(Demuxer.matroskaIndexReachSeconds, 10)
        XCTAssertEqual(Demuxer.matroskaClusterSearchTimeout, 15)
        XCTAssertEqual(Demuxer.matroskaKeyframeLeadSeconds, [4, 20, 60])
        XCTAssertEqual(Demuxer().matroskaKeyframeReadSeconds, 3)
        assertDocumented("until it stands at most 8 s before the target", docs)
        assertDocumented("If finding it takes more than 3 s, the seek lands about 20 s back", docs)
        assertDocumented("whose GOP is longer than the 60 s it looks back", docs)
        assertDocumented("The search stops after 15 s", docs)
        assertDocumented("An index that reaches to within 10 s of the target", docs)
    }

    /// docs/formats.md › In-band CEA-708 closed captions: the track ids, the fallback and the quiet time.
    func testCEA708CaptionNumbersMatchDocumentation() throws {
        let docs = try documentation()
        XCTAssertEqual(AetherEngine.a53ClosedCaptionTrackID, 99_608)
        XCTAssertEqual(AetherEngine.cea708ClosedCaptionTrackIDBase, 99_700)
        XCTAssertEqual(ClosedCaptionTap.cea708FallbackSeconds, 5)
        XCTAssertEqual(CEA708Decoder.quietFlushSeconds, 0.5)
        XCTAssertEqual(CEA708Decoder.maximumColumns, 42)
        XCTAssertEqual(CEA708Decoder.p16UnicodeEvidence, 2)
        XCTAssertEqual(CEA708Decoder.p16HistoryLength, 16)
        XCTAssertEqual(EmbeddedClosedCaptionPreference.engineDefault, .prefer708)
        assertDocumented("`cea708ClosedCaptionTrackIDBase` (99700) plus its service number (1 to 63)", docs)
        assertDocumented("only when 708 service 1 has written or shown no text for 5 s", docs)
        assertDocumented("nothing followed for 0.5 s", docs)
        assertDocumented("A row holds up to 42 characters whatever the window declares", docs)
        assertDocumented("When 2 of the service's last 16 codes are such codes", docs)
        assertDocumented("| `.prefer708` (default) |", docs)
        assertDocumented("| `embeddedClosedCaptionPreference` | `.prefer708` |", docs)
    }

    /// docs/api.md › `lineArt`: the size table is each rung's multiply-adds against the small upscale alone
    /// (AE#1317). A regenerated network that changes its cost has to change the table too.
    func testLineArtCostTableMatchesDocumentation() throws {
        let docs = try documentation()
        let unit = Double(LineArtSettings(mode: .upscaleOnly, size: .small).multiplyAdds)
        func ratio(_ mode: LineArtSettings.Mode, _ size: LineArtSettings.Size) -> String {
            String(format: "%gx", (Double(LineArtSettings(mode: mode, size: size).multiplyAdds) / unit * 10).rounded() / 10)
        }
        for (size, name) in [(LineArtSettings.Size.small, "small"), (.medium, "medium"), (.large, "large")] {
            XCTAssertEqual(ratio(.restore, size), ratio(.restoreSoft, size))
            XCTAssertEqual(ratio(.denoise, size), ratio(.upscaleOnly, size))
            assertDocumented("| `.\(name)` | \(ratio(.restore, size)) | \(ratio(.upscaleOnly, size)) |", docs)
        }
    }

    /// docs/api.md › `ewaLanczos` states the kernels' limits and libplacebo's values.
    func testEWALanczosLimitsMatchDocumentation() throws {
        let docs = try documentation()
        XCTAssertEqual(EWATaps.maxPeriod, 4)
        XCTAssertEqual(EWATaps.snapBorder, 8)
        XCTAssertEqual(EWATaps.cutoff, 1e-3)
        XCTAssertEqual(EWATaps.sigmoidCenter, 0.75)
        XCTAssertEqual(EWATaps.sigmoidSlope, 6.5)
        XCTAssertEqual(EWATaps.tableCount, 1024)
        XCTAssertEqual(EWATaps.snapAspect, 0.003)
        // docs/api.md and architecture-software.md: "at most 1024 wide and 576 tall" is SD (AE#1229).
        XCTAssertEqual(UpscaleRouteDecision.sdMaxWidth, 1024)
        XCTAssertEqual(UpscaleRouteDecision.sdMaxHeight, 576)
        assertDocumented("A ratio that repeats every 4 outputs or fewer", docs)
        assertDocumented("at most 8 samples smaller on an axis, both sizes even, the aspect within 0.3%", docs)
        assertDocumented("cut where it falls below 1e-3", docs)
        assertDocumented("center 0.75 and slope 6.5 as libplacebo", docs)
        assertDocumented("a table of 1024 entries over the squared distance", docs)
        #if !targetEnvironment(simulator)
        XCTAssertLessThanOrEqual(EWAShaderSource.generalMemory(chroma: true), 12_288)
        assertDocumented("runs the any-ratio kernel, which takes at most 12 KB", docs)
        #endif
    }

    func testDemuxNSErrorCaseCodesMatchDocumentation() throws {
        XCTAssertEqual((DemuxerError.openFailed(code: -1) as NSError).code, 0)
        XCTAssertEqual((DemuxerError.streamInfoFailed(code: -1) as NSError).code, 1)
        XCTAssertEqual((DemuxerError.readFailed(code: -1) as NSError).code, 2)
        assertDocumented("0 (open), 1 (stream information), and 2 (read)", try documentation())
    }

    func testSourceConnectionBoundsMatchDocumentation() throws {
        let docs = try sourceFile("docs/architecture-native.md")
        XCTAssertEqual(AVIOReader.seekHeadScanThresholdBytes, 16 * 1024)
        XCTAssertEqual(SourcePrewarmFetcher.earlySeekHeadThresholdBytes, 64 * 1024)
        XCTAssertEqual(SourcePrewarmStore.inFlightAdoptionMinimumBytes, 256 * 1024)
        assertDocumented("16 KB on a cold open or 64 KB during prewarm", docs)
        assertDocumented("once 256 KB have arrived", docs)
        XCTAssertEqual(MarchRateTracker.bootstrapRestartCostEstimateSeconds, 1.5)
        assertDocumented("with a 1.5 s minimum", docs)
    }

    /// docs/api.md states what a warm with a start position reads.
    func testStartPositionWarmSizesMatchDocumentation() throws {
        XCTAssertEqual(SourcePrewarmFetcher.defaultByteBudget, 8 * 1024 * 1024)
        XCTAssertEqual(SourcePrewarmStartPoint.maxLeadBytes, 4 * 1024 * 1024)
        XCTAssertEqual(SourcePrewarmPlan.maxTrailingSpanBytes, 1024 * 1024)
        XCTAssertEqual(InFlightWarmedStart.minimumBytes, 256 * 1024)
        let api = try sourceFile("docs/api.md")
        assertDocumented("a warm with the default budget reads about 16 MB", api)
        assertDocumented("can add up to 4 MB for the audio in front of the picture", api)
        assertDocumented("a Matroska with Cues within the last 1 MB", api)
        assertDocumented("takes what is there (from 256 KB up)", api)
    }

    func testFragmentHeaderFetchBoundsMatchDocumentation() throws {
        let docs = try documentation()
        XCTAssertEqual(AVIOReader.fragmentHeaderConnections, 8)
        XCTAssertEqual(FragmentHeaderShare.retentionSeconds, 60)
        assertDocumented("side by side, up to eight at a time within the origin's request budget", docs)
        assertDocumented("to the other readers of the same source for 60 s", docs)
    }

    func testDetourBlockBudgetMatchesDocumentation() throws {
        let docs = try documentation()
        XCTAssertEqual(AVIOReader.detourFetchBudgetSeconds, 4)
        XCTAssertEqual(AVIOReader.hostDetourBlockBudgetFloorSeconds, 0.05)
        assertDocumented("It waits at most 4 s. Then the reader gives up on it", docs)
        assertDocumented("Values below 0.05 s are read as 0.05 s.", docs)
    }

    /// docs/architecture-native.md › Source connections: when a slow connection is left behind (AE#1504).
    func testSlowConnectionLimitsMatchDocumentation() throws {
        let docs = try documentation()
        XCTAssertEqual(AVIOReader.connStallTimeoutDefault, 20)
        XCTAssertEqual(AVIOReader.trickleFloorBytesDefault, 2 * 1024 * 1024)
        assertDocumented("Less than 2 MiB in 20 s (about 0.8 Mbit/s)", docs)
        assertDocumented("Less than that average over 20 s from its first byte, or over a range", docs)
        XCTAssertEqual(AVIOReader.connStallTimeoutDefault * AVIOReader.rangeRateSampleFraction, 1, accuracy: 0.001)
        assertDocumented("A range is measured without its first second", docs)
        XCTAssertEqual(AVIOReader.repeatReplacementFraction, 0.25)
        assertDocumented("less than a quarter of the best rate since the last replacement", docs)
        XCTAssertEqual(AVIOReader.stallRunwaySeconds, 1)
        XCTAssertEqual(AVIOReader.winLowWater, 8 * 1024 * 1024)
        assertDocumented("the window holds a second of playback again (8 MB at most)", docs)
    }

    func testUntaggedStandardDefinitionBoundsMatchDocumentation() throws {
        XCTAssertTrue(ColorDescription.isStandardDefinition(width: 1279, height: 576))
        XCTAssertFalse(ColorDescription.isStandardDefinition(width: 1280, height: 576))
        XCTAssertFalse(ColorDescription.isStandardDefinition(width: 720, height: 577))
        XCTAssertEqual(ColorDescription.standardDefinitionGuess(for: .unspecified, width: 720, height: 576)?.primaries,
                       AVCOL_PRI_BT470BG)
        XCTAssertEqual(ColorDescription.standardDefinitionGuess(for: .unspecified, width: 720, height: 486)?.primaries,
                       AVCOL_PRI_SMPTE170M)
        XCTAssertEqual(ColorDescription.standardDefinitionGuess(for: .unspecified, width: 720, height: 540)?.primaries,
                       AVCOL_PRI_BT709)
        let docs = try documentation()
        assertDocumented("A stream under 1280 wide and at most 576 high that declares neither primaries nor matrix", docs)
        assertDocumented("EBU primaries at 576 lines, SMPTE-C at 480 and 486 lines, and BT.709 primaries at any other size", docs)
    }

    /// docs/formats.md states when a jump in stream-copied audio counts as a hole, and how far ahead of a
    /// damaged stretch the skip is taken.
    func testDamagedStretchThresholdsMatchDocumentation() throws {
        let docs = try documentation()
        XCTAssertEqual(HLSSegmentProducer.audioHoleThresholdSeconds, 0.25)
        XCTAssertEqual(AetherEngine.DamagedStretch.leadSeconds, 0.25)
        assertDocumented("jumps by more than a quarter of a second", docs)
        assertDocumented("comes within a quarter second before it", docs)
        XCTAssertEqual(AetherEngine.DamagedStretch.rearmSeconds, 1)
        assertDocumented("arms again once the playhead is back more than a second before it", docs)
        XCTAssertEqual(HLSSegmentProducer.videoSettleSeconds, 1)
        assertDocumented("overlaps at least half of it", docs)
    }

    /// docs/formats.md quotes the smallest decoder skip the channel bridge fills (AE#1268).
    func testDecoderSkipMinimumMatchesDocumentation() throws {
        let docs = try documentation()
        XCTAssertEqual(AudioBridge.decoderSkipMinimumSeconds, 0.005)
        assertDocumented("It now fills a jump of 5 ms or more (`AudioBridge.decoderSkipMinimumSeconds`)", docs)
    }

    func testResidentRunParkDepthMatchesDocumentation() throws {
        XCTAssertEqual(HLSSegmentProducer.residentRunMinimumDepth, 8)
        assertDocumented("The pump parks only when the run reaches at least 8 segments past its head",
                         try documentation())
    }

    func testLiftedHeaderEventCeilingMatchesDocumentation() throws {
        XCTAssertEqual(ASSHeaderEvents.maxPayloadBytesPerTrack, 4 * 1024 * 1024)
        assertDocumented("At most 4 MB of event text per track is lifted", try documentation())
    }

    func testLazyFragmentProbeCheckMatchesDocumentation() throws {
        XCTAssertEqual(FragmentedMP4RandomAccess.checkedEntries, 4)
        assertDocumented("the probe reads up to four of the `moof`s the entries name", try documentation())
    }

    func testLiveReplayQuarantineBoundsMatchDocumentation() throws {
        XCTAssertEqual(LivePacketReplayGuard.maximumPendingBytes, 96 * 1_024 * 1_024)
        XCTAssertEqual(LivePacketReplayGuard.maximumPendingPackets, 10_000)
        assertDocumented("Quarantine is bounded to 96 MiB and 10,000 packets", try documentation())
    }

    func testAnnouncedRestartExpiryMatchesDocumentation() throws {
        XCTAssertEqual(LiveReplayPacketReader.announcementHoldsForSeconds, 60)
        XCTAssertEqual(LiveReplayPacketReader.announcementHoldsForBytes, 32 * 1_024 * 1_024)
        assertDocumented("after 60 s of source clock and more than 32 MiB of packets", try documentation())
        assertDocumented("after 60 s of source clock and 32 MiB of packets without one", try documentation())
    }

    func testEndedSwitchFlagGraceMatchesDocumentation() throws {
        XCTAssertEqual(DisplayCriteriaController.endedSwitchFlagGraceMs, 1000)
        assertDocumented("until one second after the recorded end", try documentation())
    }

    /// docs/api.md › `.ended` is terminal: the margin a seek on the AVPlayer has to clear (AE#1353).
    func testLeftEndMarginMatchesDocumentation() throws {
        XCTAssertEqual(NativeAVPlayerHost.leftEndMarginSeconds, 2.0)
        assertDocumented("more than 2 s from where it ended", try documentation())
    }

    func testSoftwarePositioningBudgetMatchesDocumentation() throws {
        XCTAssertEqual(SoftwarePlaybackHost.seekBudgetSeconds, 30)
        assertDocumented("**30 s positioning\nbudget**", try documentation())
    }

    func testItemDiagnosticBoundsMatchDocumentation() throws {
        let docs = try documentation()
        XCTAssertEqual(ItemDiagnosticReadPool.maximumConcurrentReads, 2)
        XCTAssertEqual(AVPlayerItemDiagnostics.maximumPendingRetirements, 1)
        XCTAssertEqual(AVPlayerItemDiagnostics.accessLogLimit, 5)
        assertDocumented("**two concurrent diagnostic reads**", docs)
        assertDocumented("**one pending retirement\nread**", docs)
        assertDocumented("five entries per item", docs)
    }

    func testNominalRateCompositionShiftMatchesDocumentation() throws {
        XCTAssertEqual(H264CompositionOffsetRepair.maximumNominalShiftPictures, 16)
        assertDocumented("clamped to **16 pictures**", try documentation())
    }

    func testCompositionSampleExtensionMatchesDocumentation() throws {
        XCTAssertEqual(H264CompositionOffsetRepair.extendedSampleTarget, 48)
        assertDocumented("up to\n**48 pictures**", try documentation())
    }

    func testLandingEnvelopeHoldMatchesDocumentation() throws {
        XCTAssertEqual(H264CompositionOffsetRepair.landingEnvelopePictures, 8)
        assertDocumented("first **8 pictures**", try documentation())
    }

    func testPartialCompositionHoldBoundsMatchDocumentation() throws {
        let docs = try documentation()
        XCTAssertEqual(H264PartialCompositionRepair.maximumReorderDepth, 16)
        XCTAssertEqual(H264PartialCompositionRepair.maximumHeldPackets, 1024)
        XCTAssertEqual(H264PartialCompositionRepair.maximumHeldBytes, 32 << 20)
        XCTAssertEqual(H264PartialCompositionRepair.maximumProofPictures, 64)
        assertDocumented("to **16 pictures**", docs)
        assertDocumented("**1024 interleaved packets and\n32 MiB**", docs)
        assertDocumented("within **64 pictures**", docs)
    }

    func testDualLayerRouteBudgetMatchesDocumentation() throws {
        let fel = try felDocument()
        XCTAssertEqual(DualLayerRouteDecision.maximumPixelsPerSecond, 311_040_000)
        XCTAssertEqual(DualLayerRouteDecision.assumedFrameRate, 24)
        XCTAssertEqual(DualLayerRouteDecision.assumedEnhancementLayerAreaFraction, 0.25)
        assertDocumented("311.04 Mpx/s", fel)
        assertDocumented("UHD\n3840x2160 at 30 fps plus a 1920x1080 enhancement layer at 30 fps", fel)
        assertDocumented("an unknown frame rate is budgeted as 24", fel)
        assertDocumented("A 24p UHD FEL master needs 80% of the budget", fel)
    }

    #if DualLayerDolbyVision
    func testDualLayerPipelineBoundsMatchDocumentation() throws {
        let docs = try documentation()
        let fel = try felDocument()
        XCTAssertEqual(DualLayerVideoDecoder.maxLayerSkewFrames, 3)
        XCTAssertEqual(DualLayerVideoDecoder.maxEnhancementLayerQueueFrames, 10)
        XCTAssertEqual(FrameSideDataRing.capacity, 32)
        XCTAssertEqual(FrameSideDataRing.jitterToleranceTicks, 300)
        XCTAssertEqual(DoviFelComposer.maxFramesInFlight, 2)
        XCTAssertEqual(SampleBufferRenderer.felVideoLookaheadFrames, 9)
        XCTAssertEqual(DoviFelComposer.outputPoolAllocationThreshold, 14)
        XCTAssertEqual(DoviFelComposer.outputPoolReserve, 3)
        XCTAssertEqual(DualLayerVideoDecoder.maxBorrowedParamsRun, 3)
        XCTAssertEqual(SampleBufferRenderer.hardwareDecoderReorderDepth, 4)
        XCTAssertEqual(DualLayerVideoDecoder.settledKeyMemory, 64)
        XCTAssertEqual(DualLayerVideoDecoder.summaryIntervalSeconds, 1.0)
        // About 36 ms: ten attempts with a sleep between each pair.
        XCTAssertEqual(Double(DoviFelComposer.outputPoolAttempts - 1) * DoviFelComposer.outputPoolRetryInterval,
                       0.036, accuracy: 1e-9)

        assertDocumented("once K = 3 newer base-layer", fel)
        assertDocumented("(`maxLayerSkewFrames`) is the maximum layer", fel)
        assertDocumented("skew, 3, and is the whole rule", fel)

        // The deadline release (§5.5) and its log lines (§5.11).
        XCTAssertEqual(DualLayerVideoDecoder.deadlineMarginFloor, 0.1)
        XCTAssertEqual(DualLayerVideoDecoder.enhancementGraceFloor, 0.015)
        XCTAssertEqual(DualLayerVideoDecoder.enhancementGraceCap, 0.05)
        XCTAssertEqual(DualLayerVideoDecoder.heldClockWallBound, 2)
        XCTAssertEqual(DualLayerVideoDecoder.maxDeadlineHoldFrames, 6)
        XCTAssertEqual(DoviFelComposer.maxFramesInFlight + DualLayerVideoDecoder.maxLayerSkewFrames + 2, 7)
        XCTAssertEqual(DualLayerVideoDecoder.minSweepDelay, 0.002)
        XCTAssertEqual(DualLayerVideoDecoder.maxSweepDelay, 0.25)
        XCTAssertEqual(DualLayerVideoDecoder.totalsLogIntervalSeconds, 10)
        assertDocumented("least 100 ms.", fel)
        assertDocumented("clamped to 15 to 50 ms", fel)
        assertDocumented("it waits 2 s at most", fel)
        assertDocumented("`maxDeadlineHoldFrames` = 6 newer arrivals", fel)
        assertDocumented("`maxFramesInFlight + maxLayerSkew + 2` = 7 pending frames", fel)
        assertDocumented("every 2 to 250 ms", fel)
        assertDocumented("at most every 10 s", fel)
        assertDocumented("`maxDeadlineHoldFrames` = 6 with a render clock", fel)
        assertDocumented("waiting enhancement frames capped at 10", fel)
        assertDocumented("At most 10 enhancement frames wait", fel)
        assertDocumented("fixed capacity 32", fel)
        assertDocumented("within ±300 ticks", fel)
        assertDocumented("wait for one of 2 in-flight slots", fel)
        assertDocumented("look-ahead (9)", fel)
        assertDocumented("the in-flight slots (2) + 1, so 14", fel)
        assertDocumented("a reserve of 3 more", fel)
        assertDocumented("allocation threshold 14 + reserve 3", fel)
        assertDocumented("`maxBorrowedParamsRun` (3)", fel)
        assertDocumented("the renderer's 4-frame reorder buffer", fel)
        assertDocumented("last 64\n  settled base-layer keys", fel)
        assertDocumented("for at most about 36 ms", fel)
        assertDocumented("Counters feed a 1 Hz summary", fel)
        _ = docs
    }

    /// The memory the deadline rule's queue can hold (dolby-vision-fel.md §5.10). Base-layer frames are
    /// 10-bit 4:2:0 in 16-bit containers, which is 3 bytes a pixel: the composer accepts only
    /// `420YpCbCr10BiPlanarVideoRange`. A 4K frame is about 25 MB, so six of them are about 150 MB.
    func testDeadlineQueueMemoryMatchesDocumentation() throws {
        let frameBytes = Double(3840 * 2160 * 3)
        XCTAssertEqual(Double(DualLayerVideoDecoder.maxDeadlineHoldFrames) * frameBytes / 1_000_000, 150, accuracy: 1)
        XCTAssertEqual(Double(DualLayerVideoDecoder.maxLayerSkewFrames) * frameBytes / 1_000_000, 75, accuracy: 1)
        assertDocumented("about 150 MB at 4K with the clock, 75 MB at K = 3", try felDocument())
    }

    /// The compose stall numbers (dolby-vision-fel.md §5.6) and the output buffers they reserve.
    func testComposeStallBoundsMatchDocumentation() throws {
        XCTAssertEqual(DualLayerVideoDecoder.composeStallSlices, 4)
        XCTAssertEqual(DualLayerVideoDecoder.defaultComposeStallTimeout, 2)
        XCTAssertEqual(DualLayerVideoDecoder.maxComposeStallBypassFrames, 600)
        XCTAssertEqual(DualLayerVideoDecoder.maxComposeStallEpisodes, 3)
        XCTAssertEqual(DualLayerVideoDecoder.composeHealthyFramesToResetStalls, 240)
        let fel = try felDocument()
        assertDocumented("`composeStallSlices` (4) slices of `composeStallTimeout / 4` (2 s by default)", fel)
        assertDocumented("`maxComposeStallBypassFrames` (600,", fel)
        assertDocumented("`maxComposeStallEpisodes` (3)", fel)
        assertDocumented("`composeHealthyFramesToResetStalls` (240,", fel)
        // 14 + 3 buffers of a 4K 10-bit frame, 3 bytes a pixel.
        XCTAssertEqual(Double(14 + 3) * Double(3840 * 2160 * 3) / 1_000_000, 423, accuracy: 1)
        assertDocumented("allocation threshold 14 + reserve 3 → 423 MB", fel)
    }
    #endif

    private func felDocument() throws -> String {
        let url = Self.repoRoot.appendingPathComponent("docs/dolby-vision-fel.md")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            throw XCTSkip("running outside a source checkout; no docs to check against")
        }
        return text
    }

    /// docs/formats.md quotes the DASH subsegment cache's sizes and the fetch log (AE#1212).
    func testDASHSubsegmentCacheMatchesDocumentation() throws {
        let docs = try documentation()
        XCTAssertEqual(DASHVirtualMP4Reader.SubsegmentCache.maxBlock, 4 * 1024 * 1024)
        XCTAssertEqual(DASHVirtualMP4Reader.SubsegmentCache.byteBudget, 2 * DASHVirtualMP4Reader.SubsegmentCache.maxBlock)
        XCTAssertEqual(DASHVirtualMP4Reader.SubsegmentCache.tracedFetches, 12)
        XCTAssertEqual(HTTPDiscIOReader.fetchRangeContinuations, 8)
        assertDocumented("(a subsegment over 4 MiB is cut into 4 MiB slices)", docs)
        assertDocumented("at most two 4 MiB blocks plus the one in flight, so 12 MiB per file", docs)
        assertDocumented("The first 12 fetches of each reader are logged", docs)
        assertDocumented("up to 8 times per fetch", docs)
    }

    /// docs/formats.md quotes the lead a software-path live join keeps behind the newest media.
    func testSoftwareLiveJoinLeadMatchesDocumentation() throws {
        XCTAssertEqual(SoftwareLiveJoinPolicy.leadSeconds, 4)
        XCTAssertEqual(SoftwareLiveJoinPolicy.minimumSettleSeconds, 0.3)
        XCTAssertEqual(SoftwareLiveJoinPolicy.maximumSettleSeconds, 1.5)
        XCTAssertEqual(SoftwareLiveJoinPolicy.calmWindowSeconds, 0.25)
        XCTAssertEqual(SoftwareLiveJoinPolicy.maximumLateAudioSeconds, 1)
        XCTAssertEqual(SoftwareLiveJoinPolicy.maximumAlignmentSkipSeconds, 6)
        assertDocumented("more than `maximumLateAudioSeconds` (1 s) in front of the keyframe", try documentation())
        assertDocumented("A distance over `maximumAlignmentSkipSeconds` (6 s)", try documentation())
        assertDocumented("`SoftwareLiveJoinPolicy.leadSeconds` (4 s) behind the newest media", try documentation())
        assertDocumented("for at least 0.3 s, then until a quarter-second window grows no faster than playback, at most 1.5 s",
                         try documentation())
    }

    /// docs/api.md and docs/architecture-native.md quote the connect-backlog hold of a `.fastZap` live join.
    func testConnectBacklogHoldMatchesDocumentation() throws {
        XCTAssertEqual(LiveEdgePolicy.connectBacklogRateRatio, 1.5)
        XCTAssertEqual(LiveEdgePolicy.connectBacklogMaximumHoldSeconds, 1.5)
        XCTAssertEqual(LiveEdgePolicy.connectBacklogCalmWindowSeconds, 0.25)
        XCTAssertEqual(LiveEdgePolicy.connectBacklogCalmWindowSeconds, SoftwareLiveJoinPolicy.calmWindowSeconds,
                       "the docs say the software host judges its burst calm over the same span")
        XCTAssertEqual(LiveEdgePolicy.connectBacklogPaceWindowSeconds, 1.0)
        XCTAssertEqual(LiveEdgePolicy.leastServedMillisecondsPerSecond, 999)
        XCTAssertEqual(HLSVideoEngine.fastZapLiveCutTargetSeconds, 0.5,
                       "an entry prints at most 0.5 ms short, so a second of ordinary cuts prints at least 999 ms")
        XCTAssertEqual(VideoSegmentProvider.graceReadHeadPollSeconds, 0.05)
        let docs = try documentation()
        assertDocumented("read faster than 1.5 x real time, for at most 1.5 s", docs)
        assertDocumented("the newest reading at least 0.25 s old", docs)
        assertDocumented("averaged over the read head's last 1 s", docs)
        assertDocumented("plus the 0.25 s it takes to see the read rate calm", docs)
        assertDocumented("once the source has been read for a full second", docs)
        assertDocumented("only once the read head has been reading for a full second", docs)
        assertDocumented("at least 999 ms for a second of media from ordinary cuts", docs)
        assertDocumented("a wrong guess can cost up to the 1.5 s bound", docs)
        assertDocumented("looks again every 50 ms", docs)
        assertDocumented("or 1.5 s after the first moment it could have served", docs)
    }

    /// docs/formats.md quotes the segmented holdback of a live HLS ingest on the software path (AE#813).
    func testSoftwareLiveHoldbackMatchesDocumentation() throws {
        XCTAssertEqual(SoftwareLiveHoldback(deliveryUnitSeconds: 2).joinLeadSeconds, 4)
        XCTAssertEqual(SoftwareLiveHoldback(deliveryUnitSeconds: 10).joinLeadSeconds, 16)
        XCTAssertEqual(SoftwareLiveHoldback.maximumLeadSeconds, 45)
        XCTAssertEqual(SoftwareLiveHoldback.resumeSlackSeconds, 2)
        assertDocumented("`1.5 x segment + 1 s` behind the newest media (4 s on 2 s segments, 16 s on 10 s segments, at most 45 s)",
                         try documentation())
    }

    /// docs/formats.md quotes how a raw live source that arrives in bursts is held.
    func testBurstingRawLiveSourceMatchesDocumentation() throws {
        XCTAssertEqual(LiveBurstCadenceMeter.minimumGapSeconds, 2)
        let h = SoftwareLiveHoldback(deliveryUnitSeconds: 10, edgeCushionSeconds: 2.5)
        XCTAssertEqual(h.joinLeadSeconds, 16)
        XCTAssertEqual(h.resumeCushionSeconds, 12)
        XCTAssertEqual(h.resumeCatchUpSpanSeconds, 28)
        XCTAssertEqual(SoftwareLiveHoldback.initialCushionRingWindowSeconds(cushion: 2.5), 41)
        XCTAssertEqual(SoftwareLiveJoinPolicy.flowingGrowthRatio, 0.5)
        XCTAssertEqual(SoftwareLiveHoldback.assumedBurstUnitSeconds, 10)
        XCTAssertEqual(SoftwareLiveHoldback(deliveryUnitSeconds: SoftwareLiveHoldback.assumedBurstUnitSeconds).joinLeadSeconds, 16)
        XCTAssertEqual(LiveEdgePolicy.burstHoldBackSeconds(unitSeconds: 10, targetDuration: 3), 16)
        XCTAssertEqual(LiveBurstCadenceMeter.continuousProofSeconds, 12)
        let docs = try documentation()
        assertDocumented("The longest recent gap of 2 s or more becomes the source's delivery unit", docs)
        assertDocumented("a 16 s join lead, a rebuffer that resumes at 12 s ahead, and no catch-up unless the picture falls more than 28 s behind", docs)
        assertDocumented("(`SoftwareLiveJoinPolicy.flowingGrowthRatio`, 0.5)", docs)
        assertDocumented("taken as bursting with a 10 s unit (`SoftwareLiveHoldback.assumedBurstUnitSeconds`)", docs)
        assertDocumented("the loopback serves a 16 s HOLD-BACK (`LiveEdgePolicy.burstHoldBackSeconds`: `1.5 x unit + 1 s`, at least one unit plus one TARGETDURATION plus 2 s", docs)
        assertDocumented("A source that delivers 12 s without a gap, at about real time, is remembered as continuous.", docs)
        XCTAssertEqual(LiveBurstCadenceMeter.maximumGapSeconds, 30)
        assertDocumented("A silence over 30 s (`LiveBurstCadenceMeter.maximumGapSeconds`) is an outage", docs)
        assertDocumented("(41 s for a 2.5 s cushion)", docs)
    }

    /// docs/formats.md quotes the two bounds of the dual-reader merge (a demuxed audio rendition
    /// across an SSAI seam).
    func testDualSourceSeamBoundsMatchDocumentation() throws {
        XCTAssertEqual(DualSourceSeamEpochs.forwardJumpMicros, 60_000_000)
        XCTAssertEqual(DualSourceSeamEpochs.maxLagMicros, 10_000_000)
        let docs = try documentation()
        assertDocumented("two clocks more than 60 s apart", docs)
        assertDocumented("stops holding the other back after 10 s of its media", docs)
    }

    /// docs/api.md › Stereo layout: the prefix sampled from a key packet.
    func testFramePackingSampleLimitMatchesDocumentation() throws {
        XCTAssertEqual(FramePackingSEI.sampleByteLimit, 32 * 1024)
        assertDocumented("at most 32 KiB of the first key packet", try documentation())
    }

    /// docs/architecture-software.md quotes how many key frames the HDR10 static metadata scan reads (AE#957).
    func testHDR10KeyFrameScanMatchesDocumentation() throws {
        XCTAssertEqual(HDR10StaticMetadataSEI.keyFramesToScan, 3)
        assertDocumented("then from the first 3 key frames", try documentation())
    }

    /// docs/cli.md quotes the bench gate's floor (AE#957).
    func testBenchRegressionFloorMatchesDocumentation() throws {
        XCTAssertEqual(PerFrameBenchmarkReport.regressionFloorMicroseconds, 50)
        assertDocumented("by more than the tolerance and by more than 50 us", try documentation())
    }

    /// docs/architecture-software.md and docs/cli.md quote the tone curve's knee, the probe's default target
    /// and the bench's curve (AE#957).
    func testToneMapNumbersMatchDocumentation() throws {
        let docs = try documentation()
        let curve = try XCTUnwrap(BT2390ToneCurve(sourcePeakNits: 1000, targetPeakNits: 600))
        let knee = BT2390ToneCurve.nits(pq: curve.kneeStart * curve.sourcePeakPQ)
        XCTAssertEqual(knee.rounded(), 464)
        assertDocumented("A 1000 nit source to a 600 nit target starts rolling off at 464 nit", docs)
        XCTAssertEqual(HDR10ProbeSettings.defaultTargetPeakNits, 600)
        assertDocumented("`AETHER_HDR10_PROBE_TARGET` nit (600 by default)", docs)
        XCTAssertEqual(PerFrameBenchmark.toneMapCurve, curve)
        assertDocumented("a 1000 nit master to a 600 nit target", docs)
    }

    // MARK: - Documentation corpus

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    // MARK: - Inverse telecine (#853)

    /// docs/formats.md states the film decision, the block the repeat is judged on, the sample's budgets
    /// and the SD bound.
    func testInverseTelecineSampleMatchesDocumentation() throws {
        let docs = try documentation()
        XCTAssertEqual(TelecineCadenceAnalyzer.decidedWindow, 60)
        XCTAssertEqual(TelecineCadenceAnalyzer.filmProgressiveShare, 0.90)
        assertDocumented("over the last 60 decided frames, at least 90% read progressive after matching", docs)
        XCTAssertEqual(TelecineCadenceAnalyzer.filmCadenceShare, 0.15)
        XCTAssertEqual(TelecineCadenceAnalyzer.minimumCadenceHits, 4)
        assertDocumented("keeps one phase in at least 15% of the cycle pairs (four at least)", docs)
        XCTAssertEqual(TelecineCadenceAnalyzer.videoMovingCycles, 20)
        XCTAssertEqual(TelecineCadenceAnalyzer.videoCadenceHits, 1)
        assertDocumented("decides video early after 20 cycles in which every frame moved, with at most one such repeat", docs)
        XCTAssertEqual(TelecineCadenceSampler.blockSide, 16)
        assertDocumented("judged by the worst 16x16 block", docs)
        XCTAssertEqual(TelecineCadenceProbe.startFrameCeiling, 300)
        XCTAssertEqual(TelecineCadenceProbe.packetBudget, 3000)
        XCTAssertEqual(TelecineCadenceProbe.wallClockBudget, 2.0)
        assertDocumented("The sample stops at 300 frames, 3000 packets or 2 s", docs)
        XCTAssertEqual(TelecineCadenceAnalyzer.steadyCadenceShare, 0.90)
        XCTAssertEqual(TelecineCadenceAnalyzer.steadyCadenceHits, 9)
        assertDocumented("in at least 90% of the cycle pairs (nine at least) is film whatever `idet` says", docs)
        XCTAssertEqual(TelecineCadenceAnalyzer.videoMinimumMovingCycles, 5)
        assertDocumented("fewer than 5 cycles with motion decide nothing", docs)
        func gate(height: Int32) -> TelecineCadenceProbe.Gate {
            TelecineCadenceProbe.gate(mode: .auto, isLive: false, isSeekable: true, codecID: AV_CODEC_ID_MPEG2VIDEO,
                                      fieldOrder: AV_FIELD_TT, frameRate: 30000.0 / 1001.0, codedHeight: height,
                                      interlacedH264TakesSoftware: true, gpuRunsCadence: false)
        }
        XCTAssertEqual(gate(height: 576), .sample)
        XCTAssertNotEqual(gate(height: 577), .sample)
        assertDocumented("Above 576 lines only when the GPU runs the cadence filters", docs)
    }

    func testRebufferProgressNumbersMatchDocumentation() throws {
        let docs = try documentation()
        XCTAssertEqual(AudioLookaheadPolicy.rebufferResumeLeadSeconds, 2.0)
        XCTAssertEqual(RebufferProgress.publishStepSeconds, 0.1)
        XCTAssertEqual(NativeAVPlayerHost.maximumLiveRebufferTargetMargin, 1.0)
        assertDocumented("| Software host | The audio lead, or the media buffered ahead when the cushion is further from its threshold. | 2 s of audio lead", docs)
        assertDocumented("`fraction` changes in steps of at least 0.1 s of buffer", docs)
        assertDocumented("a target closer than 1 s to it is lowered to 1 s under it", docs)
        assertDocumented("Readings are throttled to 0.1 s of change.", docs)
    }

    /// docs/architecture-software.md quotes the lead at which a running clock ends a live hold (AE#1121).
    func testLiveHoldUnderrunPointMatchesDocumentation() throws {
        XCTAssertEqual(AudioLookaheadPolicy.underrunPauseLeadSeconds, 0.15)
        let docs = try documentation()
        assertDocumented("the audio lead falls under `underrunPauseLeadSeconds` (0.15 s)", docs)
        assertDocumented("ends as soon as the lead is back at the underrun point (0.15 s)", docs)
        XCTAssertEqual(AudioLookaheadPolicy.missingAudioSeconds, 1)
        assertDocumented("at least `missingAudioSeconds` (1 s) of video has been read since audio was last fed", docs)
    }

    func testLiveStartLeadMatchesDocumentation() throws {
        XCTAssertEqual(AudioLookaheadPolicy.startPictureSeconds, 0.04)
        XCTAssertEqual(AudioLookaheadPolicy.startHoldWindowSeconds, 1)
        XCTAssertEqual(AudioLookaheadPolicy.steadyAfterHoldSeconds, 30)
        XCTAssertEqual(AudioLookaheadPolicy.liveStartLead(9), 2)
        let docs = try documentation()
        assertDocumented("shows the first picture (`startPictureSeconds`, 0.04 s of clock)", docs)
        assertDocumented("`startHoldWindowSeconds` (1 s) after the first picture", docs)
        assertDocumented("within `steadyAfterHoldSeconds` (30 s) of the end of the one before it", docs)
    }

    private func documentation() throws -> String {
        let root = Self.repoRoot
        guard let readme = try? String(contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8),
              let entries = try? FileManager.default.contentsOfDirectory(
                  atPath: root.appendingPathComponent("docs").path)
        else { throw XCTSkip("running outside a source checkout; no docs to check against") }
        let markdown = entries.filter { $0.hasSuffix(".md") }.sorted().compactMap {
            try? String(contentsOf: root.appendingPathComponent("docs/\($0)"), encoding: .utf8)
        }
        return ([readme] + markdown).joined(separator: "\n")
    }

    /// Asserts the docs still contain the sentence fragment that states this number.
    private func assertDocumented(_ phrase: String, _ docs: String,
                                  file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(docs.contains(phrase), """
            The documentation no longer contains "\(phrase)".
            Either the wording moved (update this pin) or the statement was dropped (put it back).
            """, file: file, line: line)
    }

    // MARK: - The reroute verdict memory (#199)

    /// docs/api.md and README both state the shape of the memory a same-URL live retune rides on.
    /// A shorter TTL or a smaller table silently makes that paragraph's "cheap" claim wrong.
    func testRerouteVerdictMemoryMatchesItsDocumentedShape() throws {
        let docs = try documentation()
        let now = Date()
        let url = URL(string: "https://origin.example/live/ch1.m3u8")!

        var memory = RerouteVerdictMemory()
        memory.record(url, now: now)

        XCTAssertTrue(memory.remembers(url, now: now.addingTimeInterval(6 * 3600 - 60)),
                      "documented as six hours; a verdict one minute short of that must still hold")
        XCTAssertFalse(memory.remembers(url, now: now.addingTimeInterval(6 * 3600 + 60)),
                       "documented as six hours; past it the origin gets another chance")
        assertDocumented("for six hours, 32 entries", docs)

        // Capacity, from the outside: 32 fresh entries evict the oldest one.
        var full = RerouteVerdictMemory()
        for i in 0..<33 {
            full.record(URL(string: "https://origin.example/ch\(i).m3u8")!,
                        now: now.addingTimeInterval(Double(i)))
        }
        XCTAssertFalse(full.remembers(URL(string: "https://origin.example/ch0.m3u8")!, now: now),
                       "documented as 32 entries; the 33rd must evict the oldest")
        XCTAssertTrue(full.remembers(URL(string: "https://origin.example/ch32.m3u8")!, now: now))
    }

    // MARK: - Forward buffer window

    /// README and docs/api.md both quote the default and the clamp of `forwardBufferSegments`.
    func testForwardWindowDefaultAndClampAreWhatTheDocsSay() throws {
        let docs = try documentation()
        XCTAssertEqual(HLSVideoEngine.clampedForwardWindow(nil), 10, "documented default")
        XCTAssertEqual(HLSVideoEngine.clampedForwardWindow(1), 4, "documented floor")
        XCTAssertEqual(HLSVideoEngine.clampedForwardWindow(Int.max), 2700, "documented ceiling")
        assertDocumented("Clamped to 4...2700", docs)
        assertDocumented("nil (10, about 40 s)", docs)
    }

    // MARK: - VOD start and seek levers

    /// docs/api.md (Buffering and caching, notes 5 and 6; Source and network) and
    /// docs/architecture-native.md quote these.
    func testVODStartAndSeekLeversAreWhatTheDocsSay() throws {
        let docs = try documentation()
        XCTAssertEqual(VODSegmentCut.standard.targetSeconds, 4, "documented default cut")
        XCTAssertEqual(VODSegmentCut.allowedSeconds, 1...4, "documented range")
        assertDocumented("Clamped to 1...4 s", docs)

        XCTAssertEqual(NativeAVPlayerHost.minimumLiveJoinBufferAhead, 1.5, "documented buffer depth")
        XCTAssertEqual(VODPromptStart.minimumFillRate, 1.5, "documented fill rate")
        XCTAssertEqual(VODPromptStart.minimumMeasuredSeconds, 1, "documented stretch the rate is read over")
        XCTAssertEqual(VODPromptStart.landingToleranceSeconds, 0.75, "documented end of a landing")
        assertDocumented("once 1.5 s is buffered ahead and the buffer has filled at 1.5 times the playing rate", docs)
        assertDocumented("more than 0.75 s away from it", docs)

        XCTAssertEqual(AVIOReader.tailPrefetchRange, (64 * 1024)...(4 * 1024 * 1024), "documented range")
        assertDocumented("Clamped to 64 KB...4 MB", docs)

        XCTAssertEqual(DemuxerOpenProfile.resumedHeadFetchBytes, 4 * 1024 * 1024, "documented head")
        assertDocumented("asks for the first 4 MB only", docs)
    }

    // MARK: - Retention budget

    /// The Seek section of docs/features.md and the `forwardBufferSegments` entry both rest on the 2 GiB cap.
    func testRetentionBudgetCapIsTwoGiB() throws {
        let docs = try documentation()
        XCTAssertEqual(HLSVideoEngine.sessionRetentionBudgetBytes(volumeAvailableBytes: nil),
                       2 << 30, "documented as a 2 GiB cap")
        XCTAssertEqual(HLSVideoEngine.sessionRetentionBudgetBytes(volumeAvailableBytes: 8 << 30),
                       2 << 30, "a quarter of 8 GiB is the cap itself")
        XCTAssertEqual(HLSVideoEngine.sessionRetentionBudgetBytes(volumeAvailableBytes: 4 << 30),
                       1 << 30, "documented as a quarter of the volume's free space below the cap")
        assertDocumented("2 GiB cap", docs)
    }

    // MARK: - Probe budgets

    func testWholeProbeDefaultsMatchDocumentation() throws {
        let docs = try documentation()
        let limits = ProbeLimits()
        XCTAssertEqual(limits.maxInputBytes, 8 * 1024 * 1024)
        XCTAssertEqual(limits.maxPackets, 128)
        XCTAssertEqual(limits.maxPacketBytes, 2 * 1024 * 1024)
        XCTAssertEqual(limits.timeBudget, 5)
        assertDocumented("`maxInputBytes` (8 MiB), `maxPackets` (128)", docs)
        assertDocumented("`maxPacketBytes` (2 MiB), `timeBudget` (5 s)", docs)
    }

    /// docs/api.md states the defaults a host overrides with `probesize` / `maxAnalyzeDuration`.
    func testProbeBudgetDefaultsAreWhatTheDocsSay() throws {
        let docs = try documentation()
        XCTAssertEqual(DemuxerOpenProfile.playback.probesize, 50 * 1024 * 1024, "documented as 50 MiB")
        XCTAssertEqual(DemuxerOpenProfile.playback.maxAnalyzeDuration, 60 * 1_000_000, "documented as 60 s")
        assertDocumented("defaults 50 MiB / 60 s on VOD, 50 MiB / 15 s on live", docs)

        XCTAssertEqual(DemuxerOpenProfile.livePlayback.probesize, 50 * 1024 * 1024, "documented as 50 MiB")
        XCTAssertEqual(DemuxerOpenProfile.livePlayback.maxAnalyzeDuration, 15 * 1_000_000, "documented as 15 s")
        XCTAssertEqual(DemuxerOpenProfile.livePlayback.fpsProbeSize, 6, "documented as 6-frame")
        assertDocumented("Live loads default to 50 MiB / 15 s with a 6-frame `fps_probe_size` cap", docs)

        XCTAssertEqual(DemuxerOpenProfile.liveHLSAudioIngest.probesize, 8 * 1024 * 1024, "documented as 8 MiB")
        XCTAssertEqual(DemuxerOpenProfile.liveHLSAudioIngest.maxAnalyzeDuration, 5 * 1_000_000, "documented as 5 s")
        XCTAssertEqual(DemuxerOpenProfile.liveHLSAudioIngest.fpsProbeSize, 6, "documented as 6-frame")
        assertDocumented("Audio-only live HLS and companion audio renditions default to 8 MiB / 5 s", docs)
        assertDocumented("with the same 6-frame cap", docs)
        assertDocumented("(50 MiB / 15 s on live, 50 MiB / 60 s on VOD)", docs)
    }

    /// docs/architecture-native.md and docs/api.md state Stage 1's 200 ms brief play-gate grace and
    /// that only `.engine` credits elapsed load time against it.
    func testBriefStartGraceMatchesDocumentation() throws {
        XCTAssertEqual(DisplayCriteriaController.StartGrace.brief.budgetMs, 200, "documented as 200 ms")
        let archNative = try sourceFile("docs/architecture-native.md")
        let apiDoc = try sourceFile("docs/api.md")
        assertDocumented("Stage 1's brief (200 ms) start grace", archNative)
        assertDocumented("credits elapsed load time since its synchronous criteria write against the 200 ms brief play-gate grace", apiDoc)
    }

    /// docs/architecture-native.md states the VOD stall hold's cap, and docs/formats.md the live
    /// ingest's retry budgets, including the longer one for a network lost mid-stream.
    func testStallHoldAndIngestRetryBudgetsMatchDocumentation() throws {
        XCTAssertEqual(AetherEngine.stallHoldCapSeconds, 30, "documented as 30 s")
        XCTAssertEqual(HLSLiveIngestReader.refreshRetryBudget, 60, "documented as 60 s")
        XCTAssertEqual(HLSLiveIngestReader.unreachableRetryBudget, 12, "documented as 12 s")
        XCTAssertEqual(HLSLiveIngestReader.midStreamNetworkLossRetryBudget, 28, "documented as 28 s")
        assertDocumented("One window of 30 s from the stall (`stallHoldCapSeconds`)",
                         try sourceFile("docs/architecture-native.md"))
        let formats = try sourceFile("docs/formats.md")
        assertDocumented("| A refusal (429, 503, 509) | 60 s (`refreshRetryBudget`) |", formats)
        assertDocumented("before the first segment was delivered | 12 s (`unreachableRetryBudget`) |", formats)
        assertDocumented("after the first segment was delivered | 28 s (`midStreamNetworkLossRetryBudget`) |", formats)
    }

    /// docs/architecture-native.md states where the cue prewarm seeks, when an index read at open skips
    /// it, and how long a progressive reader sleeps when nothing woke it.
    func testCuePrewarmAndProgressiveWaitMatchDocumentation() throws {
        XCTAssertEqual(HLSVideoEngine.cuePrewarmTargetSeconds, 0.001, "documented as 1 ms")
        XCTAssertEqual(ProgressiveSegmentReader.fallbackWaitSeconds, 0.25, "documented as 250 ms")
        let tb = AVRational(num: 1, den: 1000)
        let segmentMs = Int64(HLSVideoEngine.targetSegmentDuration * 1000)
        let index = stride(from: Int64(0), through: 100 * segmentMs, by: Int(segmentMs)).map { $0 }
        let last = Double(index.last!) / 1000
        XCTAssertTrue(HLSVideoEngine.keyframeIndexIsCompleteAtOpen(
            keyframes: index, videoTimeBase: tb,
            sourceDurationSeconds: last + 2 * HLSVideoEngine.targetSegmentDuration),
            "documented as within two segments of the end")
        XCTAssertFalse(HLSVideoEngine.keyframeIndexIsCompleteAtOpen(
            keyframes: index, videoTimeBase: tb,
            sourceDurationSeconds: last + 2 * HLSVideoEngine.targetSegmentDuration + 1))
        let archNative = try sourceFile("docs/architecture-native.md")
        assertDocumented("(`cuePrewarmTargetSeconds`, 1 ms)", archNative)
        assertDocumented("within two segments of the end at open (`keyframeIndexIsCompleteAtOpen`)", archNative)
        assertDocumented("with a 250 ms fallback (`ProgressiveSegmentReader.fallbackWaitSeconds`)", archNative)
        XCTAssertEqual(HLSVideoEngine.playedTracksStartToleranceSeconds, 0.5, "documented as 0.5 s")
        assertDocumented("within 0.5 s of the video (`playedTracksStartToleranceSeconds`)", archNative)
    }

    /// docs/architecture-native.md states the stall watchdog's 6 s grace window (#65, AE#422).
    func testStallReengageGraceMatchesDocumentation() throws {
        XCTAssertEqual(AetherEngine.stallReengageGraceSeconds, 6.0, "documented as 6 s")
        assertDocumented("After 6 s with no media fetch (`stallReengageGraceSeconds`)",
                         try sourceFile("docs/architecture-native.md"))
    }

    /// docs/architecture-native.md and docs/api.md state the per-tune HLS ingest transport, prefetch
    /// window, origin admission slot wait / contention budget, and MPEG-TS prefix packet strides.
    func testLiveIngestAndMPEGTSPrefixConstantsMatchDocumentation() throws {
        XCTAssertEqual(AVIOReader.mpegtsPacketStride, 188)
        XCTAssertEqual(AVIOReader.m2tsPacketStride, 192)
        XCTAssertEqual(AVIOReader.mpegtsSyncByte, 0x47)
        XCTAssertEqual(AVIOReader.mpegtsMinimumSyncMarkers, 3)
        XCTAssertEqual(HLSLiveIngestReader.maxConcurrentSegmentFetches, 4)
        XCTAssertEqual(HLSLiveIngestReader.sharedSessionConnectionsPerHost, 64)
        XCTAssertEqual(HLSLiveIngestReader.budgetSlotWaitSeconds, 10)
        XCTAssertEqual(HLSLiveIngestReader.refreshRetryBudget, 60)

        let docs = try documentation()
        assertDocumented("one ephemeral `URLSession` per tune (64 connections per host, private in-memory cookie store), shared by its companion audio reader and live reopen", docs)
        assertDocumented("up to 4 segments in flight", docs)
        assertDocumented("10 s per-attempt admission wait", docs)
        assertDocumented("within the 60 s contention budget", docs)
        assertDocumented("An explicit cap that stays full ends the session with a timeout (`URLError.timedOut`) after about 70 s", docs)
        assertDocumented("A learned cap goes over its limit once, after the first 10 s wait", docs)
        assertDocumented("three aligned 188-byte TS or 192-byte M2TS packets", docs)
    }

    /// docs/formats.md states when the MPEG-TS header wait for a PMT that never arrives is released.
    func testMissingPMTReleaseWindowMatchesDocumentation() throws {
        XCTAssertEqual(TransportStreamHeaderWait.releaseAfterNanoseconds, 2_500_000_000, "documented as 2.5 s")
        XCTAssertEqual(TransportStreamHeaderWait.maxCountedGapNanoseconds, 500_000_000, "documented as 0.5 s")
        let docs = try documentation()
        assertDocumented("once the stream analysis has received data for 2.5 s", docs)
        assertDocumented("A stall counts as at most 0.5 s of that window", docs)
    }

    // MARK: - Startup ladder

    /// docs/api.md prints the ladder as a table AND states the total under it, which is the number a
    /// host's progress bar divides by. Adding a checkpoint without touching that sentence is exactly
    /// the change this catches.
    func testStartupLadderTotalMatchesTheDocumentedNumber() throws {
        let docs = try documentation()
        XCTAssertEqual(StartupCheckpoint.allCases.count, 9, "documented as nine checkpoints")
        XCTAssertEqual(StartupCheckpoint.total, 8, "documented: .dispatched is the origin, so total is eight")
        XCTAssertEqual(StartupCheckpoint.presenting.rawValue, StartupCheckpoint.total,
                       "the ladder must end exactly at total, or a bar never reaches 100%")
        assertDocumented("`total` is eight", docs)
    }

    // MARK: - Audio tap format

    /// README and docs/api.md both promise mono Float32 48 kHz to anything consuming the tap
    /// (SpeechAnalyzer, ShazamKit), and those consumers are configured against that promise.
    func testAudioTapFormatIsMonoFloat32At48k() throws {
        let docs = try documentation()
        let format = AetherEngine.audioTapFormat
        XCTAssertEqual(format.sampleRate, 48_000)
        XCTAssertEqual(format.channelCount, 1)
        XCTAssertEqual(format.commonFormat, .pcmFormatFloat32)
        assertDocumented("mono Float32 48 kHz", docs)
    }

    // MARK: - Subtitle windows

    /// docs/formats.md explains the subtitle pipeline in terms of these four windows, and the
    /// relationships between them carry the explanation: the prefetch margin exists BECAUSE it sits
    /// beyond the drain lead, and the OCR prefetch beyond the OCR window, for the same reason. A
    /// number that moves without its sentence turns a correct explanation into a plausible one.
    func testSubtitleWindowsAreWhatTheDocsSay() throws {
        let docs = try documentation()
        XCTAssertEqual(AetherEngine.subtitleDrainLeadSeconds, 60, "documented as the 60 s lead window")
        XCTAssertEqual(AetherEngine.subtitleForwardPrefetchLeadMarginSeconds, 15, "documented as a 15 s margin")
        XCTAssertEqual(AetherEngine.subtitleOCRLeadSeconds, 240, "documented as the OCR worker's 240 s window")
        XCTAssertEqual(AetherEngine.subtitleOCRPrefetchLeadSeconds, 270, "documented as raised to 270 s while OCR is armed")

        XCTAssertGreaterThan(AetherEngine.subtitleForwardPrefetchLeadMarginSeconds, 0,
                             "the margin IS the fix for #362: at parity the set at the edge has its clear stored nowhere")
        XCTAssertGreaterThan(AetherEngine.subtitleOCRPrefetchLeadSeconds, AetherEngine.subtitleOCRLeadSeconds,
                             "the prefetch has to clear the OCR window, or the store does not hold what the worker reads")
        assertDocumented("60 s lead window", docs)
        assertDocumented("15 s margin", docs)
        assertDocumented("clears the OCR worker's own 240 s window by 30 s", docs)
    }

    // MARK: - Audio bridge shape

    /// docs/formats.md states the caps and the rates a host picks `audioBridgeMode` on, and the
    /// 7.1-to-5.1 fold is a known limitation an adopter reads before choosing `.lossless`.
    func testAudioBridgeCapsAndRatesAreWhatTheDocsSay() throws {
        let docs = try documentation()
        XCTAssertEqual(AudioBridge.maxEncodedChannels(for: AV_CODEC_ID_EAC3), 6,
                       "documented as capping 7.1 sources to 5.1")
        XCTAssertEqual(AudioBridge.maxEncodedChannels(for: AV_CODEC_ID_FLAC), 8,
                       "documented as FLAC up to 7.1")
        XCTAssertEqual(WidePCMLayout.beds.map(\.channelCount), [12, 16], "documented as 7.1.4 / 9.1.6 PCM")
        XCTAssertEqual(WidePCMLayout.maxChannels, 16)
        XCTAssertEqual(AudioBridge.maxEncodedChannels(for: AudioBridge.pcmOutputCodecID), WidePCMLayout.maxChannels)
        assertDocumented("7.1.4 / 9.1.6 PCM", docs)
        XCTAssertEqual(AudioBridge.encoderBitRate(for: AV_CODEC_ID_EAC3, channels: 2), 256_000,
                       "the stereo rate the #165 cascade still reaches on a build without FLAC")
        XCTAssertEqual(AudioBridge.encoderBitRate(for: AV_CODEC_ID_EAC3, channels: 6), 768_000,
                       "documented as 768 kbps 5.1")
        XCTAssertEqual(AudioBridge.encoderBitRate(for: AV_CODEC_ID_FLAC, channels: 8), 0,
                       "FLAC is VBR; a rate here would cap a lossless path")
        assertDocumented("128 kbps per channel (768 kbps 5.1)", docs)
        assertDocumented("caps 7.1 sources to 5.1", docs)
        assertDocumented("Two channels or fewer have no surround to carry", docs)
    }

    // MARK: - The Atmos rendition's CHANNELS value

    /// docs/formats.md and docs/source-map.md both print the CHANNELS value a stream-copied
    /// E-AC-3 JOC rendition is advertised with, and the object count in it is the part a reader
    /// checks against Dolby's delivery kit. If the engine ever sources it from the `dec3` box's
    /// `complexity_index_type_a` instead of stating it, both sentences stop being true at once.
    func testAtmosRenditionChannelsValueIsWhatTheDocsSay() throws {
        let docs = try documentation()
        XCTAssertEqual(VideoSegmentProvider.atmosChannelsAttribute, "16/JOC",
                       "documented as the object count, a slash, then JOC")
        assertDocumented(#"`CHANNELS="16/JOC"`"#, docs)
    }

    // MARK: - External subtitle ids

    /// A host tells its own tracks from the engine's by this base, and docs/api.md prints the number.
    /// docs/api.md and formats.md quote the APAC rate, the limiter and the bed log cadence (#731).
    func testTrueHDAtmosNumbersAreWhatTheDocsSay() throws {
        guard #available(macOS 26.0, iOS 26.0, tvOS 26.0, visionOS 26.0, *) else { return }
        let docs = try documentation()
        #if TrueHDObjectAudio || DTSXObjectAudio
        XCTAssertEqual(SpatialAudioBridge.bitRatePerChannel, 320_000)
        assertDocumented("320 kbps per bed channel", docs)
        XCTAssertEqual(BedLevelMeter.firstWindowSeconds, 5)
        XCTAssertEqual(BedLevelMeter.windowSeconds, 30)
        assertDocumented("after the first 5 s of audio (and again after every seek), then every 30 s", docs)
        XCTAssertEqual(SpatialAudioBridge.silentFeedPacketThreshold, 1200)
        assertDocumented("returns nothing for 1200 packets in a row, a second of TrueHD", docs)
        XCTAssertEqual(ObjectMetadataHold.maxHeldFrames, 4_800)
        assertDocumented("(it waits at most 100 ms)", docs)
        #endif
        XCTAssertEqual(PeakLimiter.threshold, 0.98)
        assertDocumented("nothing leaves above −0.18 dBFS", docs)
        XCTAssertEqual(PeakLimiter.releaseSeconds, 0.25)
        assertDocumented("a 250 ms release", docs)
        XCTAssertEqual(APACSampleEntry.codecsString(channelCount: 12), "apac.31.03")
        XCTAssertEqual(APACSampleEntry.codecsString(channelCount: 16), "apac.31.04")
    }

    func testExternalSubtitleTrackIDBaseIsDocumented() throws {
        let docs = try documentation()
        XCTAssertEqual(AetherEngine.externalSubtitleTrackIDBase, 100_000)
        assertDocumented("`100_000`", docs)
    }

    // MARK: - Rate pitch correction (#434)

    /// Not a number, the same failure one step over: `setRate` documented the software path as playing
    /// speed without pitch correction, and it never did. Both surfaces were running AVFoundation's
    /// TimeDomain default, so the sentence read perfectly and described nothing in the build. A reporter
    /// came within one step of gating a group-playback speed feature on decode route because of it.
    /// The algorithm is pinned now, and this holds the three places that say so to what the code does.
    func testRateChangesArePitchPreservingOnBothPaths() throws {
        XCTAssertEqual(AudioRatePolicy.pitchAlgorithm, .timeDomain,
                       "documented as TimeDomain; Varispeed is the one that lets pitch ride the rate")

        // The software path, which is the surface the documentation was wrong about.
        XCTAssertEqual(AudioOutput().renderer.audioTimePitchAlgorithm, AudioRatePolicy.pitchAlgorithm,
                       "the SW renderer is what the synchronizer's timebase rate runs through")

        // The native path, both hosts of it, via the call they share.
        let item = AVPlayerItem(url: URL(fileURLWithPath: "/dev/null"))
        AudioRatePolicy.apply(to: item)
        XCTAssertEqual(item.audioTimePitchAlgorithm, AudioRatePolicy.pitchAlgorithm)

        assertDocumented("Pitch-preserving on both decode routes", try documentation())

        // The docstring an adopter reads in Xcode is where this drifted, so it gets pinned too.
        let engineSource = try sourceFile("Sources/AetherEngine/AetherEngine.swift")
        XCTAssertTrue(engineSource.contains("Both paths are pitch-preserving"),
                      "setRate's own documentation must keep saying which paths correct pitch")
    }

    func testVarispeedNumbersAreDocumented() throws {
        let docs = try documentation()
        XCTAssertEqual(AetherEngine.varispeedRange, 0.25 ... 4)
        assertDocumented("clamped to `varispeedRange`, 0.25 to 4", docs)
        XCTAssertEqual(AudioOutput.varispeedLead, 0.1)
        assertDocumented("A change is heard about 100 ms later", docs)
    }

    func testClockAnchorSettleTimeIsAsDocumented() throws {
        XCTAssertEqual(AudioOutput.anchorSettles, 1.0)
        assertDocumented("for the first second (`AudioOutput.anchorSettles`)", try documentation())
    }

    /// docs/architecture-software.md › the clock under a paused seek in front of a late first picture.
    func testLateVideoStartMatchesDocumentation() throws {
        XCTAssertEqual(PausedFirstFrame.lateVideoStartSeconds, 1.0)
        assertDocumented("more than a second later (`PausedFirstFrame.lateVideoStartSeconds`)", try documentation())
    }

    // MARK: - The version the engine reports about itself (AetherPlayer#7)

    /// `AetherEngine.version` is the number a host puts in its About panel and in the header of the
    /// log a reporter attaches, so a stale one does not read as stale: it reads as a fact about the
    /// build under discussion, and an analysis then runs against the wrong engine. Nothing in the
    /// compiler knows that 7.2.0 stopped being true.
    ///
    /// A release already rewrites three statements of the same number, so the constant is pinned to
    /// all three. A forgotten bump is a red test here rather than a log line that lies.
    func testReportedVersionMatchesEveryPublishedStatementOfIt() throws {
        let docs = try documentation()
        assertDocumented(#"from: "\#(AetherEngine.version)""#, docs)

        // Every install snippet, not just one: the README and docs/installation.md both carry them,
        // and a sweep that bumps one file and misses the other must not stay green.
        let installSnippet = try NSRegularExpression(
            pattern: #"(?:superuser404notfound/AetherEngine(?:\.git)?"\s*,\s*from:\s*|upToNextMinor\(\s*from:\s*)"([^"]+)""#)
        let snippets = installSnippet.matches(in: docs, range: NSRange(docs.startIndex..., in: docs))
            .compactMap { Range($0.range(at: 1), in: docs).map { String(docs[$0]) } }
        XCTAssertFalse(snippets.isEmpty, "no install snippet found in README.md or docs/")
        for stated in snippets where stated != AetherEngine.version {
            XCTFail("an install snippet says \(stated), the engine reports \(AetherEngine.version)")
        }

        let examples = try sourceFile("Examples/README.md")
        XCTAssertTrue(examples.contains("starting from `\(AetherEngine.version)`"), """
            Examples/README.md no longer says "starting from `\(AetherEngine.version)`".
            The dependency step an adopter follows has to name the version the engine reports.
            """)

        let newestRelease = try sourceFile("CHANGELOG.md")
            .split(separator: "\n")
            .first { $0.hasPrefix("## [") && !$0.hasPrefix("## [Unreleased]") }
            .map { $0.drop { $0 != "[" }.dropFirst().prefix { $0 != "]" } }
            .map(String.init)
        XCTAssertEqual(newestRelease, AetherEngine.version, """
            AetherEngine.version says \(AetherEngine.version), the newest CHANGELOG entry says \
            \(newestRelease ?? "nothing"). Both move in the release prep commit, together with the \
            README install snippets.
            """)
    }

    /// The Swift and Xcode rows in README and docs/installation.md are the toolchain CI builds and tests with, not a taste
    /// (audit OPS-103): every macOS job on main runs on the `xcode-27` image and none selects another Xcode.
    /// Moving CI to another image without the rows, or the rows without CI, fails here. The one other
    /// choice is the maintainer's Mac for a same-repo PR, which still falls back to `xcode-27`; main always
    /// runs on the image, so the rows stay what main is tested with.
    func testToolchainRowsAreTheOnesCITestsWith() throws {
        let ci = try sourceFile(".github/workflows/ci.yml")
        let sameRepoPROnMac = "${{ (github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name == github.repository && github.event.pull_request.user.login != 'dependabot[bot]') && 'aether-local' || 'xcode-27' }}"
        let macOSJobs = ci.components(separatedBy: "runs-on: ").dropFirst()
            .map { entry in entry.prefix { !$0.isNewline } }
            .filter { !$0.hasPrefix("ubuntu") }
        XCTAssertFalse(macOSJobs.isEmpty, "ci.yml has no macOS job")
        XCTAssertTrue(macOSJobs.allSatisfy { $0 == "xcode-27" || $0 == sameRepoPROnMac },
                      "macOS jobs run on \(macOSJobs)")
        XCTAssertFalse(ci.contains("xcode-version:"), "a job selects its own Xcode instead of the image's")
        let docs = try documentation()
        assertDocumented("| Xcode | 27.0 |", docs)
        assertDocumented("| Swift | 6.4 |", docs)
    }

    /// The docs corpus is README + docs/; a claim living in a source docstring is read straight.
    private func sourceFile(_ relativePath: String) throws -> String {
        guard let text = try? String(contentsOf: Self.repoRoot.appendingPathComponent(relativePath),
                                     encoding: .utf8)
        else { throw XCTSkip("running outside a source checkout; no sources to check against") }
        return text
    }

    // MARK: - Keyframe-snapped seeks (docs/api.md, seek(to:))

    func testKeyframeSnapReachMatchesDocumentation() throws {
        XCTAssertEqual(SWKeyframeSnap.reachSeconds, 10)
        assertDocumented("lands on the keyframe nearest the target, within 10 s", try documentation())
    }

    // MARK: - Picture-order pairing (docs/dolby-vision-fel.md §5.3)

    #if DualLayerDolbyVision
    func testPictureOrderPairingBoundMatchesDocumentation() throws {
        XCTAssertEqual(DualLayerPictureAlignment.maxSlotDistance, 16)
        assertDocumented("more than 16 slots off its unit", try felDocument())
    }
    #endif

    // MARK: - Curve fold keyframe check (docs/dolby-vision-fel.md §7)

    #if DolbyVisionFelCurves
    func testFelCurveRefitDriftMatchesDocumentation() throws {
        XCTAssertEqual(FelCurveLookahead.refitDrift, 8)
        assertDocumented("Above 8 VDR codes (two 10-bit codes) the scene continues from the new curve", try felDocument())
    }
    #endif

    // MARK: - AVPlayer-output route (docs/dolby-vision-fel.md §5.2.4)

    #if DualLayerDolbyVision
    func testOutputRouteConstantsMatchDocumentation() throws {
        let fel = try felDocument()
        XCTAssertEqual(DualLayerRouteDecision.maxForwardBufferSegments, 10)
        XCTAssertEqual(DualLayerOutputRoute.pullAheadSeconds, 0.15)
        XCTAssertEqual(VideoPacketHistory.defaultCapacityBytes, 1 << 30)
        XCTAssertEqual(DualLayerOutputRoute.defaultStopWaitSeconds, 2.0)
        assertDocumented("capped at 10 segments (the default) on this route", fel)
        assertDocumented("Frames are taken 0.15 s ahead of the item clock", fel)
        assertDocumented("1 GiB at most", fel)
        assertDocumented("which waits at most 2 s for a pull or feed tick", fel)
    }
    #endif

    // MARK: - Split-layer join repair (docs/dolby-vision-fel.md)

    func testFramePipelineDepthAndSettleMatchDocumentation() throws {
        XCTAssertEqual(PipelinedFrameStage.defaultDepth, 2)
        XCTAssertEqual(PipelinedFrameStage.settleTimeout, 0.5)
        let docs = try documentation()
        assertDocumented("It keeps up to two frames on the GPU at once", docs)
        assertDocumented("`settle()` gives up after 0.5 s", docs)
    }

    func testAV1ConversionSlotsAndTimingLineMatchDocumentation() throws {
        XCTAssertEqual(GPUFrameConverter.slotCount, PipelinedFrameStage.defaultDepth)
        XCTAssertEqual(GPUFrameConverter.statsInterval, 240)
        let docs = try documentation()
        assertDocumented("up to two frames convert while dav1d decodes the next", docs)
        assertDocumented("Every 240 frames the converter logs `[GPUFrameConverter] last 240 frames", docs)
    }

    func testHeldPictureFrameWaitMatchesDocumentation() throws {
        XCTAssertEqual(AetherEngine.defaultHeldPictureFrameWaitSeconds, 0.5)
        assertDocumented("waits up to 0.5 s for that frame", try documentation())
    }

    /// docs/api.md › The frame on screen: the native readback's wait (AE#1318).
    func testFrameCaptureNativeWaitMatchesDocumentation() throws {
        XCTAssertEqual(AetherEngine.frameCaptureNativeWait, .milliseconds(500))
        XCTAssertEqual(AetherEngine.frameCaptureDecodeBudgetSeconds, 10)
        let docs = try documentation()
        assertDocumented("About 20 ms paused, about 300 ms playing, at most 500 ms.", docs)
        assertDocumented("A decode route gives up after 10 s.", docs)
    }

    func testLayerJoinRepairRunMatchesDocumentation() throws {
        XCTAssertEqual(DolbyVisionLayerJoin<Int>.agreeingRunForRepair, 16)
        assertDocumented("once sixteen units agreed", try felDocument())
    }

    /// docs/api.md › `sharesSourceBytes` quotes the store's block size, budgets and claim rules.
    func testSourceByteStoreNumbersMatchDocumentation() throws {
        XCTAssertEqual(SourceByteStore.blockSize, 4 * 1024 * 1024)
        XCTAssertEqual(SourceByteStore.mobileMemoryBudgetBytes, 64 * 1024 * 1024)
        XCTAssertEqual(SourceByteStore.macOSMemoryBudgetBytes, 256 * 1024 * 1024)
        XCTAssertEqual(SourceByteStore.skipRunBytes, 8 * 1024 * 1024)
        XCTAssertEqual(SourceByteStore.pumpAnchorBytes, 24 * 1024 * 1024)
        XCTAssertEqual(SourceByteStore.pumpAheadBytes, 32 * 1024 * 1024)
        XCTAssertEqual(SourceByteStore.sideFollowSeconds, 10)
        let docs = try documentation()
        assertDocumented("one in-memory store of source bytes in 4 MiB blocks", docs)
        assertDocumented("(64 MiB on iOS, tvOS and visionOS, 256 MiB on macOS)", docs)
        assertDocumented("as long as the claim gets there within 10 s", docs)
        assertDocumented("once the next 8 MiB are already held", docs)
        assertDocumented("the 24 MiB behind and 32 MiB ahead of the playback reader", docs)
    }

    /// docs/api.md › Measuring the area during the load quotes the survey's plan and thresholds (AE#1260).
    func testPictureAreaSurveyNumbersMatchDocumentation() throws {
        XCTAssertEqual(PictureAreaSurvey.maximumSamples, 31)
        XCTAssertEqual(PictureAreaSurvey.span, 0.05...0.95)
        XCTAssertEqual(PictureAreaSurvey.edgeShares.sorted(), [0.02, 0.035, 0.965, 0.98])
        XCTAssertEqual(PictureAreaSurvey.samplesBeforeEdges, 15)
        XCTAssertEqual(PictureAreaSurvey.minimumEdgeSeconds, 120)
        XCTAssertEqual(PictureAreaSurvey.minimumSamples, 12)
        XCTAssertEqual(PictureAreaSurvey.minimumDefiningFrames, 6)
        XCTAssertEqual(PictureAreaSurvey.maximumEvidenceGap, 0.15)
        let docs = try documentation()
        assertDocumented("Up to 31 keyframes from 5 % to 95 % of the runtime", docs)
        assertDocumented("Four more keyframes, at 2 %, 3.5 %, 96.5 % and 98 %", docs)
        assertDocumented("They are taken after the first 15", docs)
        assertDocumented("a sample less than 120 s from either end is left out", docs)
        assertDocumented("At least 12 samples between 5 % and 95 % answered, at least 6 of them", docs)
        assertDocumented("no stretch longer than 15 % of the runtime without evidence", docs)
    }

    // MARK: - Projection (docs/api.md, Projection)

    func testFrontHalfBoundToleranceMatchesDocumentation() throws {
        XCTAssertEqual(VideoProjection.frontHalfBoundTolerance, 0.01)
        assertDocumented("Up to 1% of the width either way still reads `.halfEquirectangular`", try documentation())
    }

    // MARK: - Live stall catch-up (docs/api.md, Catching up after a stall)

    func testLiveStallCatchUpLeadMatchesDocumentation() throws {
        XCTAssertEqual(LiveReloadPolicy.stallCatchUpLeadSeconds, 0.5)
        XCTAssertEqual(LiveReloadPolicy.stallCatchUpHardLimitTargetDurations, 4)
        assertDocumented("lets playback advance for half a second while the producer processes a burst",
                         try documentation())
        assertDocumented("or after up to four when the backlog is already in the segment cache", try documentation())
    }

    // MARK: - Live timeline fold (docs/architecture-software.md)

    func testLiveTimelineFoldNumbersMatchDocumentation() throws {
        XCTAssertEqual(LiveTimelineFold.thresholdSeconds, 10)
        XCTAssertEqual(LiveTimelineFold.shortForwardSeconds, 2)
        XCTAssertEqual(LiveTimelineFold.lossEvidenceSeconds, 1)
        XCTAssertEqual(LiveTimelineFold.alignedLossEvidenceSeconds, 2)
        XCTAssertEqual(LiveTimelineFold.denseIntervalSeconds, 1)
        XCTAssertEqual(LiveTimelineFold.sharedClockSeconds, 3)
        XCTAssertEqual(LiveTimelineFold.shortBackwardSeconds, 1.5)
        XCTAssertEqual(LiveTimelineFold.damageWindowSeconds, 1)
        let docs = try documentation()
        assertDocumented("reads within 3 s of the other stream's newest timestamp", docs)
        assertDocumented("So does a backward step of 1.5 s or more", docs)
        assertDocumented("a damaged video packet was read within 1 s before it", docs)
        assertDocumented("On a live source a forward jump of 2 s or more folds too", docs)
        assertDocumented("plays on for 1 s past the point the jump left from", docs)
        assertDocumented("(2 s when the two clocks started apart", docs)
        assertDocumented("lies 10 s or more outside the first stream's raw range since its last seam", docs)
        assertDocumented("within 10 s of that range", docs)
        assertDocumented("A short jump that returns within 10 s", docs)
        assertDocumented("A stream whose packets lie 1 s or more apart", docs)
    }

    // MARK: - Live audio switch without a ring (docs/api.md)

    func testLiveSoundBacklogNumbersMatchDocumentation() throws {
        XCTAssertEqual(LiveSoundBacklog.windowSeconds, 16)
        XCTAssertEqual(LiveSoundBacklog.switchLeadSeconds, 0.25)
        XCTAssertEqual(AetherEngine.liveAudioSwitchClockWaitSeconds, 10)
        let docs = try documentation()
        assertDocumented("It keeps the last 16 s of each track in memory", docs)
        assertDocumented("feeds the new track's kept packets from 0.25 s past the clock", docs)
        assertDocumented("waits up to 10 s for it, on either software live route", docs)
    }

    // MARK: - Seek before a late audio track (docs/api.md)

    func testLateAudioStartGapMatchesDocumentation() throws {
        XCTAssertEqual(HLSSegmentProducer.LateAudioStart.minimumGapSeconds, 0.75)
        assertDocumented("first frame lies more than 0.75 s after the picture it was produced with", try documentation())
    }

    // MARK: - Objects that decode to silence (docs/formats.md)

    func testJOCProbeChannelCountMatchesDocumentation() throws {
        XCTAssertEqual(EAC3JOCObjectsProbe.decodedChannelCount, 8)
        assertDocumented("Both decodes write 8 channels (7.1)", try documentation())
    }

    // MARK: - Ring-headroom hold (docs/architecture-software.md)

    func testLiveReadPacerNumbersMatchDocumentation() throws {
        XCTAssertEqual(LiveReadPacer.defaultTimeHeadroomSeconds, 4)
        XCTAssertEqual(LiveReadPacer.defaultMaxByteHeadroom, 8 << 20)
        XCTAssertEqual(PacketRingBuffer.defaultChunkTargetBytes, 4 << 20)
        XCTAssertEqual(LiveReadPacer.byteHeadroom(forCap: 2 << 30,
                                                  chunkTargetBytes: PacketRingBuffer.defaultChunkTargetBytes), 8 << 20)
        XCTAssertEqual(AudioLookaheadPolicy.targetLeadSeconds, 4)
        XCTAssertEqual(AudioLookaheadPolicy.rebufferResumeLeadSeconds, 2)
        XCTAssertEqual(LiveReadPacer.byteHoldMinimumLeadSeconds(forWindow: 300, strictRetention: false),
                       AudioLookaheadPolicy.targetLeadSeconds)
        XCTAssertEqual(LiveReadPacer.byteHoldMinimumLeadSeconds(forWindow: 12, strictRetention: true),
                       AudioLookaheadPolicy.rebufferResumeLeadSeconds)
        XCTAssertEqual(AVIOReader.liveWinHighWaterDefault, 64 * 1024 * 1024)
        XCTAssertEqual(SoftwareLiveJoinPolicy.maximumSettleSeconds, 1.5)
        let archSoftware = try sourceFile("docs/architecture-software.md")
        assertDocumented("minus up to 4 s of headroom", archSoftware)
        assertDocumented("minus up to 2 chunks, 8 MB at the default 4 MB chunk target", archSoftware)
        assertDocumented("once at least `AudioLookaheadPolicy.targetLeadSeconds` (4 s) of unplayed media stands ahead of the cursor (2 s on a strict-retention ring, matching `rebufferResumeLeadSeconds`", archSoftware)
        assertDocumented("64 MB `liveWinHighWaterDefault` backstop", archSoftware)
        assertDocumented("up to 4 s plus one GOP", archSoftware)
        assertDocumented("64 MB `liveWinHighWaterDefault` window", archSoftware)
        assertDocumented("`maximumSettleSeconds` (1.5 s)", archSoftware)
    }
}
