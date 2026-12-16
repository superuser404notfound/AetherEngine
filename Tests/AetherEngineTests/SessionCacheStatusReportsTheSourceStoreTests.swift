import Testing
import Foundation
@testable import AetherEngine

@Suite("Session cache status reports the source byte store", .timeLimit(.minutes(3)))
struct SessionCacheStatusReportsTheSourceStoreTests {
    @Test("the store's figures ride on the status; without a store they stay 0 and nothing else moves")
    func storeFiguresRideOnTheStatus() {
        let base = SessionCacheStatus(
            route: .none, capability: .inactive, requestedBudgetBytes: 7, volumeSafetyLimitBytes: 8,
            baseEffectiveBudgetBytes: 9, playbackSafeFloorBytes: 10, effectiveBudgetBytes: 11,
            currentResidentBytes: 12, currentForwardBytes: 13, forwardWindowSegments: 14,
            backwardWindowSegments: 15, producerParked: true, evictionCount: 16,
            hardWindowFloorExceeded: true, cleanupReason: nil, cleanupResult: .notRun, lastFailure: nil,
            hardLimitBytes: 17, stagingBytes: 18, freeDiskReserveBytes: 19, rejectedDiskWrites: 20,
            diskAdmissionWaiting: true)
        #expect(base.withSourceStore(nil) == base)
        #expect(base.sourceStoreResidentBytes == 0 && base.sourceStoreHitBytes == 0)
        #expect(SessionCacheStatus.inactive.sourceStoreNetworkBytes == 0)

        let store = SourceByteStore.Status(
            residentBytes: 100, allocatedBytes: 0, peakAllocatedBytes: 0, hitBytes: 200, networkBytes: 300,
            evictedBlocks: 0, claims: 0, feeds: 0, isEnabled: true)
        let with = base.withSourceStore(store)
        #expect(with.sourceStoreResidentBytes == 100)
        #expect(with.sourceStoreHitBytes == 200)
        #expect(with.sourceStoreNetworkBytes == 300)
        #expect(with.sourceStoreDiskBytes == 0)
        var spilled = store
        spilled.diskBytes = 40
        let split = base.withSourceStore(spilled)
        #expect(split.sourceStoreResidentBytes == 60, "memory only: the store's resident count includes disk")
        #expect(split.sourceStoreDiskBytes == 40)
        let back = SessionCacheStatus(
            route: with.route, capability: with.capability, requestedBudgetBytes: with.requestedBudgetBytes,
            volumeSafetyLimitBytes: with.volumeSafetyLimitBytes, baseEffectiveBudgetBytes: with.baseEffectiveBudgetBytes,
            playbackSafeFloorBytes: with.playbackSafeFloorBytes, effectiveBudgetBytes: with.effectiveBudgetBytes,
            currentResidentBytes: with.currentResidentBytes, currentForwardBytes: with.currentForwardBytes,
            forwardWindowSegments: with.forwardWindowSegments, backwardWindowSegments: with.backwardWindowSegments,
            producerParked: with.producerParked, evictionCount: with.evictionCount,
            hardWindowFloorExceeded: with.hardWindowFloorExceeded, cleanupReason: with.cleanupReason,
            cleanupResult: with.cleanupResult, lastFailure: with.lastFailure, hardLimitBytes: with.hardLimitBytes,
            stagingBytes: with.stagingBytes, freeDiskReserveBytes: with.freeDiskReserveBytes,
            rejectedDiskWrites: with.rejectedDiskWrites, diskAdmissionWaiting: with.diskAdmissionWaiting)
        #expect(back == base, "every other field is carried over unchanged")
    }
}
