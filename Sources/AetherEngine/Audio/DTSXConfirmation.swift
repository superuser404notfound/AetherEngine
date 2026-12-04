import Foundation

// #744 follow-up: `TrackInfo.isDTSX` from the DTS:X decoder's verdict. The probe labels DTS:X from the
// frames it read, so a DTS-HD MA track it calls plain can turn out to be DTS:X once the object-audio
// route decodes it. The verdict is about the track, so it outlives the session that produced it the
// same way a confirmed JOC flag does.
extension AetherEngine {

    /// Every republish of `audioTracks` runs through here (see `applyConfirmedAtmos`).
    func applyConfirmedTrackFlags() {
        applyConfirmedAtmos()
        let confirmed = dtsxLedger.confirmed(source: trackLedgerSource, title: ledgerDiscTitleID)
        guard !confirmed.isEmpty else { return }
        let flagged = Self.applyingConfirmedDTSX(to: audioTracks, confirmed: confirmed)
        if flagged != audioTracks { audioTracks = flagged }
    }

    /// Called once the native session has published its pick, so `streamIndex` is in the numbering
    /// `audioTracks` uses. A new item starts a new ledger; a reload of the same one keeps it.
    func recordConfirmedDTSX(streamIndex: Int32) {
        guard let source = trackLedgerSource else { return }
        guard dtsxLedger.insert(streamIndex, source: source, title: ledgerDiscTitleID) else { return }
        EngineLog.emit("[AetherEngine] #744: stream \(streamIndex) confirmed DTS:X by its first decoded frame", category: .engine)
        applyConfirmedTrackFlags()
    }

    /// Pure half of `applyConfirmedTrackFlags`. Additive, like the Atmos ledger: nothing is cleared.
    nonisolated static func applyingConfirmedDTSX(to tracks: [TrackInfo], confirmed: Set<Int32>) -> [TrackInfo] {
        guard !confirmed.isEmpty else { return tracks }
        return tracks.map { track in
            guard let index = Int32(exactly: track.id), confirmed.contains(index), !track.isDTSX else {
                return track
            }
            var flipped = track
            flipped.isDTSX = true
            return flipped
        }
    }
}

/// Stream indices confirmed for one source, one set per disc title (AE#1170 follow-up). Indices are per
/// title, so a flag never crosses to another title, and a title switched back to keeps what it had.
struct ConfirmedTrackLedger: Equatable {
    private(set) var source: String?
    private var byTitle: [Int: Set<Int32>] = [:]
    /// The key of a source without disc titles. Title ids are never negative.
    private static let noTitle = -1

    /// A new source starts empty; the same source keeps every title's entries.
    mutating func adopt(source: String) {
        guard self.source != source else { return }
        self.source = source
        byTitle = [:]
    }

    /// False when the index was already confirmed for that title.
    @discardableResult
    mutating func insert(_ index: Int32, source: String, title: Int?) -> Bool {
        adopt(source: source)
        return byTitle[title ?? Self.noTitle, default: []].insert(index).inserted
    }

    func confirmed(source: String?, title: Int?) -> Set<Int32> {
        guard let source, source == self.source else { return [] }
        return byTitle[title ?? Self.noTitle] ?? []
    }
}
