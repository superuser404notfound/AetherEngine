import Foundation
import Testing
@testable import AetherEngine

/// Holds the software ring reader when advancing would evict unplayed media ahead of the active
/// playback cursor, never at a fixed wall-clock distance that would break large DVR rings (such as
/// a recording still in progress) or miss eviction in short cushion-only or byte-capped rings.
@Suite("Live read pacer", .timeLimit(.minutes(3)))
struct LiveReadPacerTests {
    // MARK: - Policy: time window & byte cap

    @Test("an in-progress multi-hour recording is not held at 60 s")
    func test_shouldHold_largeDVRRing_allowsReadingHoursAhead() {
        let fourHours: Double = 4 * 3600
        let eightGiB = 8 << 30
        // 2 hours pulled ahead at link speed, well inside the 4 h / 8 GiB ring.
        #expect(!LiveReadPacer.shouldHold(
            aheadSeconds: 2 * 3600,
            windowSeconds: fourHours,
            diskBytesFromCursor: 4 << 30,
            byteCap: eightGiB,
            chunkTargetBytes: 4 << 20
        ))
        // Still allowed 10 minutes ahead (well past the old 60 s wall-clock cap).
        #expect(!LiveReadPacer.shouldHold(
            aheadSeconds: 600,
            windowSeconds: fourHours,
            diskBytesFromCursor: 512 << 20,
            byteCap: eightGiB,
            chunkTargetBytes: 4 << 20
        ))
        // Held only when approaching the actual 4 h window minus headroom.
        #expect(LiveReadPacer.shouldHold(
            aheadSeconds: fourHours - LiveReadPacer.defaultTimeHeadroomSeconds,
            windowSeconds: fourHours,
            diskBytesFromCursor: 4 << 30,
            byteCap: eightGiB,
            chunkTargetBytes: 4 << 20
        ))
    }

    @Test("short and cushion-only rings hold before evicting unplayed media",
          arguments: [41.0, 30.0, 17.0, 12.0, 6.0, 2.0])
    func test_shouldHold_shortRing_holdsBelowEffectiveWindow(windowSeconds: Double) {
        let headroom = LiveReadPacer.timeHeadroomSeconds(forWindow: windowSeconds)
        #expect(headroom > 0 && headroom < windowSeconds)
        #expect(!LiveReadPacer.shouldHold(
            aheadSeconds: windowSeconds - headroom - 0.5,
            windowSeconds: windowSeconds,
            diskBytesFromCursor: 0,
            byteCap: 64 << 20,
            chunkTargetBytes: 4 << 20
        ))
        #expect(LiveReadPacer.shouldHold(
            aheadSeconds: windowSeconds - headroom,
            windowSeconds: windowSeconds,
            diskBytesFromCursor: 0,
            byteCap: 64 << 20,
            chunkTargetBytes: 4 << 20
        ))
    }

    @Test("a byte-capped ring holds before bytes evict unplayed media even inside the time window")
    func test_shouldHold_byteCappedRing_holdsBeforeByteEviction() {
        let cap = 64 << 20
        let chunk = 4 << 20
        let headroom = LiveReadPacer.byteHeadroom(forCap: cap, chunkTargetBytes: chunk)
        #expect(headroom >= chunk && headroom <= cap / 2)
        // Only 30 s ahead in a 4 h time window, but unplayed bytes approach the 64 MiB cap.
        #expect(!LiveReadPacer.shouldHold(
            aheadSeconds: 30,
            windowSeconds: 4 * 3600,
            diskBytesFromCursor: cap - headroom - 1,
            byteCap: cap,
            chunkTargetBytes: chunk
        ))
        #expect(LiveReadPacer.shouldHold(
            aheadSeconds: 30,
            windowSeconds: 4 * 3600,
            diskBytesFromCursor: cap - headroom,
            byteCap: cap,
            chunkTargetBytes: chunk
        ))
    }

    @Test("multi-gigabyte ring caps byte headroom at two chunks so timeshift stays well below AVIOReader's 64 MiB window")
    func test_byteHeadroom_largeRing_cappedAtTwoChunks() {
        let twoGiB = 2 << 30
        let fourMiB = 4 << 20
        let eightMiB = 8 << 20

        let defaultRingHeadroom = LiveReadPacer.byteHeadroom(forCap: twoGiB, chunkTargetBytes: fourMiB)
        #expect(defaultRingHeadroom <= eightMiB)
        #expect(defaultRingHeadroom == eightMiB)

        // Playing near the oldest end of a full 2 GiB ring with 16 MiB free must not hold.
        #expect(!LiveReadPacer.shouldHold(
            aheadSeconds: 30,
            windowSeconds: 4 * 3600,
            diskBytesFromCursor: twoGiB - (16 << 20),
            byteCap: twoGiB,
            chunkTargetBytes: fourMiB
        ))
        // Holds only once within the 8 MiB (2-chunk) headroom of the 2 GiB cap.
        #expect(LiveReadPacer.shouldHold(
            aheadSeconds: 30,
            windowSeconds: 4 * 3600,
            diskBytesFromCursor: twoGiB - eightMiB,
            byteCap: twoGiB,
            chunkTargetBytes: fourMiB
        ))

        // Edge cases: zero chunk target, small cap using byteCap / 16, chunk >= cap / 2, overflow safety.
        #expect(LiveReadPacer.byteHeadroom(forCap: twoGiB, chunkTargetBytes: 0) == eightMiB)
        #expect(LiveReadPacer.byteHeadroom(forCap: 1 << 20, chunkTargetBytes: 64 << 10) == (64 << 10))
        #expect(LiveReadPacer.byteHeadroom(forCap: 128 << 10, chunkTargetBytes: 128 << 10) == (64 << 10))
        #expect(LiveReadPacer.byteHeadroom(forCap: .max, chunkTargetBytes: .max) == Int.max / 2)
        #expect(LiveReadPacer.byteHeadroom(forCap: 0, chunkTargetBytes: fourMiB) == 0)
    }

    @Test("non-finite or non-positive inputs never trigger a spurious hold")
    func test_shouldHold_degenerateInputs_doNotHold() {
        for bad in [Double.nan, .infinity, -.infinity, -5.0] {
            #expect(!LiveReadPacer.shouldHold(
                aheadSeconds: bad,
                windowSeconds: 30,
                diskBytesFromCursor: 0,
                byteCap: 64 << 20,
                chunkTargetBytes: 4 << 20
            ))
            #expect(!LiveReadPacer.shouldHold(
                aheadSeconds: 10,
                windowSeconds: bad,
                diskBytesFromCursor: 0,
                byteCap: 0,
                chunkTargetBytes: 4 << 20
            ))
        }
        #expect(!LiveReadPacer.shouldHold(
            aheadSeconds: nil,
            windowSeconds: 0,
            diskBytesFromCursor: 0,
            byteCap: 0,
            chunkTargetBytes: 0
        ))
    }

    // MARK: - PacketRingBuffer.isNearEviction

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func test_isNearEviction_emptyClosedOrOutOfRangeCursor_isFalse() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ring = try PacketRingBuffer(windowSeconds: 30, scratch: dir)
        #expect(!ring.isNearEviction(cursorSeq: 0))
        try ring.append(pts: 0, isKeyframe: true, isVideo: true, bytes: Data(repeating: 1, count: 64))
        #expect(!ring.isNearEviction(cursorSeq: -1))
        #expect(!ring.isNearEviction(cursorSeq: 1))
        ring.close()
        #expect(!ring.isNearEviction(cursorSeq: 0))
    }

    @Test func test_isNearEviction_largeDVRRingPastSixtySeconds_isFalse() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ring = try PacketRingBuffer(windowSeconds: 4 * 3600, scratch: dir, byteBudget: 64 << 20)
        defer { ring.close() }
        let payload = Data(repeating: 0xAA, count: 256)
        // 180 s ahead of cursor 0, 3x the old 60 s fixed cap.
        for s in 0...180 {
            try ring.append(pts: Double(s), isKeyframe: s.isMultiple(of: 2), isVideo: true, bytes: payload)
        }
        #expect(!ring.isNearEviction(cursorSeq: 0))
    }

    @Test func test_isNearEviction_cushionRingAndDeepen() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let window = SoftwareLiveHoldback.initialCushionRingWindowSeconds(cushion: 2.5) // 41 s
        let ring = try PacketRingBuffer(windowSeconds: window, scratch: dir, byteBudget: 64 << 20)
        defer { ring.close() }
        let payload = Data(repeating: 0xBB, count: 128)
        for s in 0...35 {
            try ring.append(pts: Double(s), isKeyframe: s.isMultiple(of: 2), isVideo: true, bytes: payload)
        }
        #expect(!ring.isNearEviction(cursorSeq: 0))
        for s in 36...38 {
            try ring.append(pts: Double(s), isKeyframe: s.isMultiple(of: 2), isVideo: true, bytes: payload)
        }
        // 38 s ahead in a 41 s cushion ring (headroom = 4 s -> threshold 37 s).
        #expect(ring.isNearEviction(cursorSeq: 0))
        // Advancing the cursor frees headroom.
        #expect(!ring.isNearEviction(cursorSeq: 10))
        // Deepening the ring widens the threshold immediately.
        ring.deepen(toWindowSeconds: 90)
        #expect(!ring.isNearEviction(cursorSeq: 0))
    }

    @Test func test_isNearEviction_byteCappedRingIgnoresPlayedHistory() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let budget = 1 << 20 // 1 MiB
        let ring = try PacketRingBuffer(windowSeconds: 3600, scratch: dir, byteBudget: budget,
                                        chunkTargetBytes: 64 << 10)
        defer { ring.close() }
        let packet = Data(repeating: 0xCC, count: 32 << 10) // 32 KiB
        // Fill 960 KiB (30 * 32 KiB = 1 MiB - 64 KiB headroom); cursor 0 is near eviction by bytes
        // even though duration is < 60 s.
        for i in 0..<30 {
            try ring.append(pts: Double(i) * 0.5, isKeyframe: i.isMultiple(of: 2), isVideo: true, bytes: packet)
        }
        #expect(ring.isNearEviction(cursorSeq: 0))
        // Played history behind cursor 25 is evictable for free; only unplayed bytes ahead of cursor count.
        #expect(!ring.isNearEviction(cursorSeq: 25))
    }

    @Test func test_isNearEviction_nonKeyframeCursorCountsActiveGOPKeyframeChunk() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let budget = 1 << 20 // 1 MiB; headroom = 64 KiB -> threshold = 960 KiB (15 * 64 KiB chunks)
        let ring = try PacketRingBuffer(windowSeconds: 3600, scratch: dir, byteBudget: budget,
                                        chunkTargetBytes: 64 << 10)
        defer { ring.close() }
        let chunkPacket = Data(repeating: 0xCD, count: 64 << 10)
        // seq 0: keyframe in chunk 0; seq 1: non-keyframe in chunk 1 (same GOP as seq 0);
        // seq 2: keyframe in chunk 2; seq 3..14: non-keyframes in chunks 3..14.
        for i in 0..<15 {
            try ring.append(pts: Double(i) * 0.5, isKeyframe: i == 0 || i == 2, isVideo: true, bytes: chunkPacket)
        }
        // Cursor 1 sits in chunk 1, but chunk 0 holds its GOP keyframe and cannot be evicted without
        // evicting cursor 1, so bytes from chunk 0 (960 KiB) hit the threshold.
        #expect(ring.isNearEviction(cursorSeq: 0))
        #expect(ring.isNearEviction(cursorSeq: 1))
        // Once cursor enters the next GOP at seq 2 (chunk 2), chunks 0..1 are evictable for free (832 KiB < 960 KiB).
        #expect(!ring.isNearEviction(cursorSeq: 2))
        #expect(!ring.isNearEviction(cursorSeq: 3))

        // Fallback when cursor precedes every retained keyframe: anchor falls back to head (chunk 0).
        let noKfDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: noKfDir) }
        let noKfRing = try PacketRingBuffer(windowSeconds: 3600, scratch: noKfDir, byteBudget: budget,
                                            chunkTargetBytes: 64 << 10)
        defer { noKfRing.close() }
        for i in 0..<15 {
            try noKfRing.append(pts: Double(i) * 0.5, isKeyframe: false, isVideo: true, bytes: chunkPacket)
        }
        #expect(noKfRing.isNearEviction(cursorSeq: 1))
    }

    @Test("single oversized GOP exceeding byte threshold does not hold once cursor nears the end")
    func test_isNearEviction_singleOversizedGOPNearEnd_doesNotHold() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // 1 MiB budget, 64 KiB chunks -> threshold 960 KiB (15 chunks).
        let budget = 1 << 20
        let ring = try PacketRingBuffer(windowSeconds: 3600, scratch: dir, byteBudget: budget,
                                        chunkTargetBytes: 64 << 10)
        defer { ring.close() }
        let chunkPacket = Data(repeating: 0xEF, count: 64 << 10)
        // One keyframe at seq 0 followed by 15 non-keyframes (16 * 64 KiB = 1 MiB > 960 KiB threshold),
        // spanning 7.5 s (0.5 s per packet).
        for i in 0..<16 {
            try ring.append(pts: Double(i) * 0.5, isKeyframe: i == 0, isVideo: true, bytes: chunkPacket)
        }
        // Cursor at seq 0 has 7.5 s ahead (>= 4 s audio target lead) and exceeds byte threshold -> holds.
        #expect(ring.isNearEviction(cursorSeq: 0))
        // Cursor at seq 14 has only 0.5 s ahead (< 4 s target lead) inside the same oversized GOP:
        // holding would starve the audio look-ahead pump to one packet and suppress underrun pauses.
        #expect(!ring.isNearEviction(cursorSeq: 14))
        #expect(!ring.isNearEviction(cursorSeq: 15))

        // Direct policy check: default ring requires 4 s ahead; strict ring uses the 2 s lower bound.
        #expect(!LiveReadPacer.shouldHold(
            aheadSeconds: 3.9,
            windowSeconds: 3600,
            diskBytesFromCursor: 64 << 20,
            byteCap: 64 << 20,
            chunkTargetBytes: 4 << 20,
            strictRetention: false
        ))
        #expect(LiveReadPacer.shouldHold(
            aheadSeconds: 4.0,
            windowSeconds: 3600,
            diskBytesFromCursor: 64 << 20,
            byteCap: 64 << 20,
            chunkTargetBytes: 4 << 20,
            strictRetention: false
        ))
        #expect(!LiveReadPacer.shouldHold(
            aheadSeconds: 1.9,
            windowSeconds: 12,
            diskBytesFromCursor: 1 << 20,
            byteCap: 1 << 20,
            chunkTargetBytes: 64 << 10,
            strictRetention: true
        ))
        #expect(LiveReadPacer.shouldHold(
            aheadSeconds: 2.0,
            windowSeconds: 12,
            diskBytesFromCursor: 1 << 20,
            byteCap: 1 << 20,
            chunkTargetBytes: 64 << 10,
            strictRetention: true
        ))
    }

    @Test func test_isNearEviction_strictRing_startupDeniedAndAuthorizedLeaseStates() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let strict = try PacketRingBuffer(
            windowSeconds: 300,
            scratch: dir,
            byteBudget: 64 << 20,
            retention: .init(startupMaximumBytes: 1 << 20, playbackCushionBytes: 1 << 20, playbackCushionSeconds: 12)
        )
        defer { strict.close() }

        let packet = Data(repeating: 0xDD, count: 64 << 10) // 64 KiB
        // Before first setLimits, capped at startupMaximumBytes (1 MiB) -> 15 packets (960 KiB) nears cap.
        for i in 0..<15 {
            try strict.append(pts: Double(i) * 0.2, isKeyframe: i.isMultiple(of: 2), isVideo: true, bytes: packet)
        }
        #expect(strict.isNearEviction(cursorSeq: 0))
        #expect(!strict.isNearEviction(cursorSeq: 12))

        // Authorized lease widens both byte cap and time window -> cursor 0 is no longer near eviction.
        strict.setLimits(.init(windowSeconds: 300, maximumBytes: 16 << 20, minimumFreeBytes: 0,
                               capacityValidUntil: ProcessInfo.processInfo.systemUptime + 60),
                         availableBytes: 1 << 30)
        #expect(!strict.isNearEviction(cursorSeq: 0))

        // Denied lease clamps window back to playbackCushionSeconds (12 s) and bytes to playbackCushionBytes (1 MiB).
        strict.setLimits(.init(windowSeconds: 300, maximumBytes: 16 << 20, minimumFreeBytes: 128 << 20,
                               capacityValidUntil: ProcessInfo.processInfo.systemUptime + 60),
                         availableBytes: 0)
        #expect(strict.isNearEviction(cursorSeq: 0))
    }

    @Test func test_isNearEviction_strictRingDeniedLease_timeWindowProtectsCursor() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let strict = try PacketRingBuffer(
            windowSeconds: 300,
            scratch: dir,
            byteBudget: 64 << 20,
            retention: .init(startupMaximumBytes: 16 << 20, playbackCushionBytes: 16 << 20, playbackCushionSeconds: 12)
        )
        defer { strict.close() }
        strict.setLimits(.init(windowSeconds: 300, maximumBytes: 16 << 20, minimumFreeBytes: 128 << 20,
                               capacityValidUntil: ProcessInfo.processInfo.systemUptime + 60),
                         availableBytes: 0)
        let small = Data(repeating: 0xEE, count: 64)
        for s in 0...9 {
            try strict.append(pts: Double(s), isKeyframe: s.isMultiple(of: 2), isVideo: true, bytes: small)
        }
        // 9 s ahead with playbackCushionSeconds = 12 (margin 3 s -> threshold 9 s), bytes tiny.
        #expect(strict.isNearEviction(cursorSeq: 0))
        // Advancing cursor drops unread below threshold.
        #expect(!strict.isNearEviction(cursorSeq: 3))
    }

    // MARK: - Rebuffer deadlock prevention

    @Test("rebuffer resumes immediately when ring is held at headroom even below lead or cushion")
    func test_clockAction_ringAtHeadroom_resumesAndDoesNotRePause() {
        // Strict denied lease with playbackCushionSeconds = 2 s holds at 1.5 s (< 2.0 s resume lead).
        #expect(AudioLookaheadPolicy.clockAction(
            rebuffering: true,
            lastFedAudioPTS: 1.5,
            clockSeconds: 0.0,
            atRingEnd: true,
            sourceEnded: false,
            bufferedAheadSeconds: 1.5,
            resumeCushionSeconds: 1.5,
            ringAtHeadroom: true
        ) == .resume)

        // AE#1267: 41.2 s unit on a 41 s ring held at 37 s (< 39 s cushion).
        #expect(AudioLookaheadPolicy.clockAction(
            rebuffering: true,
            lastFedAudioPTS: 3.0,
            clockSeconds: 0.0,
            atRingEnd: false,
            sourceEnded: false,
            bufferedAheadSeconds: 37.0,
            resumeCushionSeconds: 39.0,
            ringAtHeadroom: true
        ) == .resume)

        // Control: without ringAtHeadroom, the same state stays paused.
        #expect(AudioLookaheadPolicy.clockAction(
            rebuffering: true,
            lastFedAudioPTS: 1.5,
            clockSeconds: 0.0,
            atRingEnd: true,
            sourceEnded: false,
            bufferedAheadSeconds: 1.5,
            resumeCushionSeconds: 1.5,
            ringAtHeadroom: false
        ) == .none)

        // While held at headroom, do not immediately re-enter pauseForRebuffer (avoids oscillation).
        #expect(AudioLookaheadPolicy.clockAction(
            rebuffering: false,
            lastFedAudioPTS: 0.05,
            clockSeconds: 0.0,
            atRingEnd: true,
            sourceEnded: false,
            ringAtHeadroom: true
        ) == .none)

        // Control: when not at headroom, a dry ring with low lead still pauses for rebuffer.
        #expect(AudioLookaheadPolicy.clockAction(
            rebuffering: false,
            lastFedAudioPTS: 0.05,
            clockSeconds: 0.0,
            atRingEnd: true,
            sourceEnded: false,
            ringAtHeadroom: false
        ) == .pauseForRebuffer)
    }

    @Test("effectiveWindowSeconds reports playbackCushionSeconds on denied or expired strict lease while retainedWindowSeconds stays nil")
    func test_effectiveWindowSeconds_strictLeaseStates() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let strict = try PacketRingBuffer(
            windowSeconds: 300,
            scratch: dir,
            byteBudget: 64 << 20,
            retention: .init(startupMaximumBytes: 16 << 20, playbackCushionBytes: 16 << 20, playbackCushionSeconds: 12)
        )
        defer { strict.close() }
        try strict.append(pts: 0, isKeyframe: true, isVideo: true, bytes: Data([1, 2, 3]))
        #expect(strict.effectiveWindowSeconds == 300)
        #expect(strict.retainedWindowSeconds == 300)

        // Denied lease: effectiveWindowSeconds falls back to playbackCushionSeconds; retainedWindowSeconds stays nil.
        strict.setLimits(.init(windowSeconds: 300, maximumBytes: 16 << 20, minimumFreeBytes: 128 << 20,
                               capacityValidUntil: ProcessInfo.processInfo.systemUptime + 60),
                         availableBytes: 0)
        #expect(strict.effectiveWindowSeconds == 12)
        #expect(strict.retainedWindowSeconds == nil)

        // Expired lease: same contract.
        strict.setLimits(.init(windowSeconds: 300, maximumBytes: 16 << 20, minimumFreeBytes: 0,
                               capacityValidUntil: -1),
                         availableBytes: 1 << 30)
        #expect(strict.effectiveWindowSeconds == 12)
        #expect(strict.retainedWindowSeconds == nil)

        // Authorized lease: restores full window.
        strict.setLimits(.init(windowSeconds: 180, maximumBytes: 16 << 20, minimumFreeBytes: 0,
                               capacityValidUntil: ProcessInfo.processInfo.systemUptime + 60),
                         availableBytes: 1 << 30)
        #expect(strict.effectiveWindowSeconds == 180)
        #expect(strict.retainedWindowSeconds == 180)
    }

    @Test("strict-retention chunk target stays below playbackCushionBytes when startupMaximumBytes is larger")
    func test_strictRetention_chunkTargetBoundedByPlaybackCushionBytes() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // startupMaximumBytes (16 MiB) >> playbackCushionBytes (1 MiB): chunk size must stay <= 64 KiB (1 MiB / 16).
        let strict = try PacketRingBuffer(
            windowSeconds: 300,
            scratch: dir,
            byteBudget: 64 << 20,
            retention: .init(startupMaximumBytes: 16 << 20, playbackCushionBytes: 1 << 20, playbackCushionSeconds: 12)
        )
        defer { strict.close() }
        // Denied lease clamps byte cap to playbackCushionBytes (1 MiB).
        strict.setLimits(.init(windowSeconds: 300, maximumBytes: 16 << 20, minimumFreeBytes: 128 << 20,
                               capacityValidUntil: ProcessInfo.processInfo.systemUptime + 60),
                         availableBytes: 0)
        let packet = Data(repeating: 0x11, count: 64 << 10) // 64 KiB
        // With chunkTargetBytes == 64 KiB, byteHeadroom == 64 KiB, threshold == 960 KiB (15 packets).
        // Before the fix, chunkTargetBytes was 1 MiB (16 MiB / 16), so byteHeadroom clamped to 512 KiB
        // and threshold collapsed to 512 KiB (only 8 packets).
        for i in 0..<12 {
            try strict.append(pts: Double(i) * 0.2, isKeyframe: i.isMultiple(of: 2), isVideo: true, bytes: packet)
        }
        #expect(!strict.isNearEviction(cursorSeq: 0))
        for i in 12..<15 {
            try strict.append(pts: Double(i) * 0.2, isKeyframe: i.isMultiple(of: 2), isVideo: true, bytes: packet)
        }
        #expect(strict.isNearEviction(cursorSeq: 0))
    }

    @Test("strict-retention keeps the 64 KiB chunk floor when playbackCushionBytes is zero or tiny")
    func test_strictRetention_zeroOrTinyPlaybackCushion_keepsChunkFloor() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let strict = try PacketRingBuffer(
            windowSeconds: 300,
            scratch: dir,
            byteBudget: 64 << 20,
            retention: .init(startupMaximumBytes: 16 << 20, playbackCushionBytes: 0, playbackCushionSeconds: 12)
        )
        defer { strict.close() }
        let small = Data(repeating: 0x22, count: 1024)
        for i in 0..<10 {
            try strict.append(pts: Double(i) * 0.5, isKeyframe: i.isMultiple(of: 2), isVideo: true, bytes: small)
        }
        let chunkFiles = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix("chunk-") }
        // With the 64 KiB floor, 10 KiB of packets stays in one chunk file instead of 10 files.
        #expect(chunkFiles.count == 1)
    }

    private final class NoSink: LiveRecordingSink, @unchecked Sendable {
        func accept(packetBytes: UnsafeRawBufferPointer, sourceStreamIndex: Int32, pts: Int64, dts: Int64,
                    duration: Int64, isKeyframe: Bool) {}
    }

    @Test("shared ring headroom predicate is off during backgroundAudioOnly so reader and clockAction agree")
    @MainActor
    func test_isRingAtBufferHeadroom_offDuringBackgroundAudioOnly() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ring = try PacketRingBuffer(windowSeconds: 4, scratch: dir, byteBudget: 64 << 20)
        defer { ring.close() }
        let payload = Data([1, 2, 3])
        // Window 4 s -> headroom 1 s -> threshold 3 s. Fill to 3.2 s so ring is near eviction for cursor 0.
        try ring.append(pts: 0.0, isKeyframe: true, isVideo: true, bytes: payload)
        try ring.append(pts: 3.2, isKeyframe: false, isVideo: true, bytes: payload)
        #expect(ring.isNearEviction(cursorSeq: 0))

        let host = SoftwarePlaybackHost()
        defer { host.stop() }
        host.isPlaying = true
        // Before live join finishes: off so connect bursts drain freely.
        #expect(!host.isRingAtBufferHeadroom(ring))

        host.markLiveJoinCompletedForTesting()
        // Before the clock runs: a late audio track still has to be read.
        #expect(!host.isRingAtBufferHeadroom(ring))
        host.armClockForTesting()
        // Paused: off so timeshift keeps advancing the live edge.
        host.isPlaying = false
        #expect(!host.isRingAtBufferHeadroom(ring))

        // Playing in foreground after join: headroom hold is active.
        host.isPlaying = true
        #expect(host.isRingAtBufferHeadroom(ring))
        #expect(AudioLookaheadPolicy.clockAction(
            rebuffering: false,
            lastFedAudioPTS: 0.05,
            clockSeconds: 0.0,
            atRingEnd: true,
            sourceEnded: false,
            ringAtHeadroom: host.isRingAtBufferHeadroom(ring)
        ) == .none)

        // A running recording takes its packets from the reader, so nothing holds it.
        host.recordingTap.setSink(NoSink())
        #expect(!host.isRingAtBufferHeadroom(ring))
        host.recordingTap.setSink(nil)
        #expect(host.isRingAtBufferHeadroom(ring))

        // Background audio-only: shared predicate must return false so the reader does not hold
        // and ringAtHeadroom does not suppress underrun pauses into silent clock advance.
        host.enterBackgroundAudioOnly()
        #expect(host.backgroundAudioOnly)
        #expect(!host.isRingAtBufferHeadroom(ring))
        #expect(AudioLookaheadPolicy.clockAction(
            rebuffering: false,
            lastFedAudioPTS: 0.05,
            clockSeconds: 0.0,
            atRingEnd: true,
            sourceEnded: false,
            ringAtHeadroom: host.isRingAtBufferHeadroom(ring)
        ) == .pauseForRebuffer)

        // Returning to foreground re-enables the hold.
        host.exitBackgroundAudioOnly()
        #expect(!host.backgroundAudioOnly)
        #expect(host.isRingAtBufferHeadroom(ring))
    }

    @Test("enterBackgroundAudioOnly broadcasts the ring condition directly to wake parked waiters")
    @MainActor
    func test_enterBackgroundAudioOnly_broadcastsRingCondition() async throws {
        final class WaitProbe: @unchecked Sendable {
            private let lock = NSLock()
            private var _parked = false
            private var _woke = false
            private var _cancelled = false
            var parked: Bool { lock.withLock { _parked } }
            var woke: Bool { lock.withLock { _woke } }
            var cancelled: Bool { lock.withLock { _cancelled } }
            func markParked() { lock.withLock { _parked = true } }
            func markWoke() { lock.withLock { _woke = true } }
            func cancel() { lock.withLock { _cancelled = true } }
        }
        let host = SoftwarePlaybackHost()
        let condition = host.ringConditionForTesting
        let probe = WaitProbe()
        defer {
            probe.cancel()
            host.stop()
            condition.withLock { condition.broadcast() }
        }
        Thread.detachNewThread {
            condition.lock()
            probe.markParked()
            while !host.backgroundAudioOnly && !probe.cancelled {
                condition.wait()
            }
            probe.markWoke()
            condition.unlock()
        }
        try await waitFor { probe.parked }
        condition.withLock {}
        #expect(!probe.woke)
        host.enterBackgroundAudioOnly()
        try await waitFor { probe.woke }
        #expect(probe.woke)
    }
}
