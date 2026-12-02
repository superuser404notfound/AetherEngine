import Testing
@testable import AetherEngine

/// Gives every live ingest reader a test builds on its own task tree request, resource, admission
/// and slot-wait limits past the three minute time limit (`HLSLiveIngestReader.deadlinesForTesting`).
/// For suites that hold requests at a gated origin. It is recursive, so a test whose subject is one
/// of those limits belongs in a suite without it.
struct PatientLiveIngestTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    static let deadlines = HLSLiveIngestReader.Deadlines(request: 600, resource: 600, admissionRetry: 600, slotWait: 600)

    func provideScope(for test: Test, testCase: Test.Case?,
                      performing function: @Sendable () async throws -> Void) async throws {
        guard testCase != nil else { return try await function() }
        try await HLSLiveIngestReader.$deadlinesForTesting.withValue(Self.deadlines) { try await function() }
    }
}

extension Trait where Self == PatientLiveIngestTrait {
    static var patientLiveIngest: Self { Self() }
}
