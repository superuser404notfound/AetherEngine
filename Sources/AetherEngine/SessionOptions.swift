import Foundation

/// The options of the current session, as `AetherEngine.sessionOptions` publishes them (AE#1398).
///
/// Read-only, and without what opens the source: `httpHeaders` and `externalSubtitles` are empty,
/// `decryption` and `sourceDiagnosticsContext` are nil. So do not load with these values. To change an
/// option, call `reloadAtCurrentPosition(applying:)`, whose closure gets the full set.
public struct SessionOptions: Sendable, Equatable {

    /// What the session was last asked for. While a load or rebuild runs, and after it failed, this is the
    /// proposal.
    public let requested: LoadOptions

    /// What the session last came up on. nil until the first load of the title returned.
    public let applied: LoadOptions?

    /// Whether `requested` has taken effect. It also covers the fields left out here, so it is false
    /// while a rebuild for a new header runs, although `requested` and `applied` then look the same.
    public let isApplied: Bool

    init(requested: LoadOptions, applied: LoadOptions?) {
        self.requested = requested.withoutSourceAccess
        self.applied = applied?.withoutSourceAccess
        isApplied = requested == applied
    }
}

extension LoadOptions {
    /// A copy without credentials, keys, and URLs that can carry a token.
    var withoutSourceAccess: LoadOptions {
        var copy = self
        copy.httpHeaders = [:]
        copy.decryption = nil
        copy.externalSubtitles = []
        copy.sourceDiagnosticsContext = nil
        copy.subtitleSessionCarryover = nil
        copy.inverseTelecineCarryover = nil
        return copy
    }
}
