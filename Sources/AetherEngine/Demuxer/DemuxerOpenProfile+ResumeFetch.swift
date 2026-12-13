import Foundation

extension DemuxerOpenProfile {
    /// How much a resumed start asks of the source's head. A header and the stream probe fit in
    /// it many times over on most files.
    ///
    /// It pays when the head has arrived in full by the time of the seek and nothing has read the
    /// stream since. The reader refills from its read loop, so a read after the head has landed
    /// (an open that reads past four megabytes, or is still reading when they arrive) asks for the
    /// range that follows, and that request is then the one the seek cancels: the bound has cost
    /// a round trip and saved no connection. A head still arriving at the seek is cancelled like
    /// any transfer, which is neither a gain nor a loss.
    ///
    /// Mutable for tests; zero turns the bound off. Nothing in the engine changes it at runtime.
    nonisolated(unsafe) static var resumedFirstFetchBytes: Int64 = 4 * 1024 * 1024

    /// A copy of `self` whose first request is for the head alone when playback is going to begin
    /// somewhere else.
    ///
    /// *Why:* the first request asks for the first 32 MB of the file. A resumed start reads the
    /// header from it and then seeks to the resume point, which cancels that transfer mid-body,
    /// and a cancelled HTTP/1.1 transfer takes its connection with it: the seek opens a new one
    /// and pays its handshake before the first segment (200 to 350 ms on a link 45 ms from its
    /// CDN), while megabytes of the film's first seconds are still arriving to be thrown away.
    /// Bounded to the head, the request ends, and the seek goes out on the connection it leaves.
    ///
    /// Not for a start from the beginning (the stream is wanted from byte zero), a live source, or
    /// a held connection, which is open-ended by construction.
    func withFirstFetchBoundedForResume(at startPosition: Double?, held: Bool, live: Bool) -> DemuxerOpenProfile {
        guard let startPosition, startPosition > 0, !held, !live, boundedInitialFetch == nil,
              Self.resumedFirstFetchBytes > 0 else { return self }
        var copy = self
        copy.boundedInitialFetch = Self.resumedFirstFetchBytes
        return copy
    }
}
