import Testing
@testable import AetherEngine

/// Gives every live ingest reader a test builds on its own task tree request, resource, admission
/// and slot-wait limits past the three minute time limit (`HLSLiveIngestReader.deadlinesForTesting`).
/// For suites that hold requests at a gated origin. It is recursive, so a test whose subject is one
/// of those limits belongs in a suite without it. The playlist-stall rule stays as shipped, since
/// some tests end their load through it; `.patientPlaylistStall` lifts it for one test.
struct PatientLiveIngestTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?,
                      performing function: @Sendable () async throws -> Void) async throws {
        guard testCase != nil else { return try await function() }
        // Read, change, write back, so `.patientPlaylistStall` keeps its part in either nesting order.
        var deadlines = HLSLiveIngestReader.deadlinesForTesting ?? .shipped
        deadlines.request = 600
        deadlines.resource = 600
        deadlines.admissionRetry = 600
        deadlines.slotWait = 600
        try await HLSLiveIngestReader.$deadlinesForTesting.withValue(deadlines) { try await function() }
    }
}

/// Lifts the playlist-stall rule (`HLSLiveIngestReader.Deadlines.stalledRefreshes`) for a test whose
/// live playlist never grows. Shipped, seven refreshes without a new segment end the ingest, about
/// 18 s into such a test with 6 s segments. A one-thread CI runner leaves a test task unscheduled
/// that long, and the test then waited for a reader that had already ended as `ingestStalled`.
struct PatientPlaylistStallTrait: TestTrait, TestScoping {
    func provideScope(for test: Test, testCase: Test.Case?,
                      performing function: @Sendable () async throws -> Void) async throws {
        guard testCase != nil else { return try await function() }
        var deadlines = HLSLiveIngestReader.deadlinesForTesting ?? .shipped
        deadlines.stalledRefreshes = 1_000
        try await HLSLiveIngestReader.$deadlinesForTesting.withValue(deadlines) { try await function() }
    }
}

extension Trait where Self == PatientLiveIngestTrait {
    static var patientLiveIngest: Self { Self() }
}

extension Trait where Self == PatientPlaylistStallTrait {
    static var patientPlaylistStall: Self { Self() }
}
