import Foundation
import AetherLibavcodec
import AetherLibavutil

/// The load's decision about the transcode route (`LoadOptions.transcodesVideoForAirPlayReceiver`):
/// whether a source an AirPlay video receiver cannot be handed as it is gets decoded on this device,
/// encoded by the hardware encoder and served on the native route, so the receiver shows it.
///
/// Pure, so the matrix is unit-testable on a Mac, which never has a wireless AirPlay route.
enum AirPlayTranscodeDecision: Equatable {
    case taken(VideoTranscodeCodec)
    case notTaken(Reason)

    enum Reason: String, Equatable {
        case preferenceOff
        /// The native route hands the receiver a stream it decodes; nothing to do.
        case receiverPlaysSource
        case live
        case forwardOnlySource
        case hostAskedForSoftware
        /// The software host is there for something only it does (dual-layer Dolby Vision, the upscale
        /// or the picture processing stage); the receiver rules of those routes apply.
        case softwareOnlyStage
        /// IPT-PQ-c2 has no base layer a software decoder can show, so there is no picture to encode.
        case noDecodablePicture
        case noHardwareEncoder
        /// This receiver took neither codec the route encodes to.
        case receiverRefusedEveryCodec
    }

    var codec: VideoTranscodeCodec? {
        if case .taken(let codec) = self { return codec }
        return nil
    }

    /// What a receiver has refused of the transcode route, as the decision reads it.
    struct ReceiverRefusals: Equatable, Sendable {
        var hevc = false
        var h264 = false
    }

    /// What a receiver refused and when. A refusal is a guess: a receiver that was only slow once (a
    /// cold link, a 4K master) looks the same as one without the decoder. So the first refusal of a
    /// codec lapses after `firstRefusalLifetime` and the codec is offered again; a receiver that
    /// refuses it a second time keeps the refusal for the process. A session that starts on a codec
    /// takes that codec's refusal away.
    struct RefusalBook: Equatable, Sendable {
        struct Entry: Equatable, Sendable {
            var count: Int
            /// Seconds on the caller's monotonic clock.
            var lastRefusedAt: Double
        }

        /// How long a first refusal stands.
        static let firstRefusalLifetime: Double = 600

        private(set) var entries: [VideoTranscodeCodec: Entry] = [:]

        mutating func refuse(_ codec: VideoTranscodeCodec, at now: Double) {
            entries[codec] = Entry(count: (entries[codec]?.count ?? 0) + 1, lastRefusedAt: now)
        }

        mutating func started(_ codec: VideoTranscodeCodec) {
            entries[codec] = nil
        }

        func refuses(_ codec: VideoTranscodeCodec, at now: Double) -> Bool {
            guard let entry = entries[codec] else { return false }
            return entry.count >= 2 || now - entry.lastRefusedAt < Self.firstRefusalLifetime
        }

        func refusals(at now: Double) -> ReceiverRefusals {
            ReceiverRefusals(hevc: refuses(.hevc, at: now), h264: refuses(.h264, at: now))
        }
    }

    /// The source side of the decision: everything but the receiver.
    struct Source: Equatable {
        var codecID: AVCodecID
        var width: Int32
        var height: Int32
        var isTenBit: Bool
        var isHDR: Bool
        /// The routing sent the source to the software host.
        var routedSoftware: Bool
        var isLive: Bool
        var isSeekable: Bool
        var hostAskedForSoftware: Bool
        var softwareOnlyStage: Bool
        var softwareCannotRepresent: Bool

        init(codecID: AVCodecID, width: Int32, height: Int32, isTenBit: Bool, isHDR: Bool,
             routedSoftware: Bool, isLive: Bool = false, isSeekable: Bool = true,
             hostAskedForSoftware: Bool = false, softwareOnlyStage: Bool = false,
             softwareCannotRepresent: Bool = false) {
            self.codecID = codecID
            self.width = width
            self.height = height
            self.isTenBit = isTenBit
            self.isHDR = isHDR
            self.routedSoftware = routedSoftware
            self.isLive = isLive
            self.isSeekable = isSeekable
            self.hostAskedForSoftware = hostAskedForSoftware
            self.softwareOnlyStage = softwareOnlyStage
            self.softwareCannotRepresent = softwareCannotRepresent
        }

        init(codecpar: UnsafePointer<AVCodecParameters>, routedSoftware: Bool, isLive: Bool, isSeekable: Bool,
             hostAskedForSoftware: Bool, softwareOnlyStage: Bool, softwareCannotRepresent: Bool) {
            let par = codecpar.pointee
            let depth = av_pix_fmt_desc_get(AVPixelFormat(rawValue: par.format)).map { Int($0.pointee.comp.0.depth) } ?? 8
            self.init(
                codecID: par.codec_id, width: par.width, height: par.height, isTenBit: depth > 8,
                isHDR: par.color_trc == AVCOL_TRC_SMPTE2084 || par.color_trc == AVCOL_TRC_ARIB_STD_B67,
                routedSoftware: routedSoftware, isLive: isLive, isSeekable: isSeekable,
                hostAskedForSoftware: hostAskedForSoftware, softwareOnlyStage: softwareOnlyStage,
                softwareCannotRepresent: softwareCannotRepresent)
        }
    }

    /// The watchdog's verdict on a transcode session a receiver was handed.
    enum ReceiverStart: Equatable {
        case started
        case refused
        case keepWatching
    }

    /// Whether a receiver took the codec, from the playhead read at each poll. Unlike a refused playlist
    /// (`AirPlayPlaylistDecision.receiverStart`) a receiver that cannot decode the video fetches its
    /// segments all the same, so only the clock counts, and the deadline has to cover the playlist
    /// ladder that runs first.
    ///
    /// What counts is the clock running, not where it stands: playback is the sum of the small steps
    /// between polls. A step backwards, or one larger than playback makes between two polls, is a seek.
    /// It says nothing about the receiver, which starts over at the new place, so the progress so far
    /// is dropped and the deadline runs again from there. (Measured against the position at load, a
    /// viewer who resumed at 40:00 and went back to the start read as a receiver that never played.)
    struct StartWatch: Equatable {
        /// The largest step between two polls that is still playback: the poll interval at the top
        /// playback rate, with room for a late poll.
        static let largestPlaybackStep: Double = 1.5

        private var lastPosition: Double
        private var windowStartedAt: Double
        private(set) var progressed: Double = 0

        init(position: Double, at now: Double) {
            lastPosition = position
            windowStartedAt = now
        }

        mutating func observe(position: Double, at now: Double, deadline: Double) -> ReceiverStart {
            let step = position - lastPosition
            lastPosition = position
            if step < 0 || step > Self.largestPlaybackStep {
                progressed = 0
                windowStartedAt = now
                return .keepWatching
            }
            progressed += step
            if progressed >= AirPlayPlaylistDecision.startedClockAdvance { return .started }
            return now - windowStartedAt >= deadline ? .refused : .keepWatching
        }
    }

    /// Whether the receiver would get no picture from the source as the routing left it. That is every
    /// source on the software host, whose layer stays on the device, and AV1 on the native route: that
    /// route is chosen by what this device decodes, an Apple TV has no AV1 decoder (AE#1144), and
    /// nothing reports what another receiver decodes, so the receiver cannot be handed it. Where no transcode is
    /// to be had, `keepsPictureOnDevice` says what happens.
    static func receiverNeedsTranscode(codecID: AVCodecID, routedSoftware: Bool) -> Bool {
        routedSoftware || codecID == AV_CODEC_ID_AV1
    }

    /// Whether a source on the native route goes to the software host because the transcode it needed is
    /// not to be had (AE#1543): the picture then stays on this device and the sound goes to the receiver,
    /// as for VP9, and `airPlayPictureStaysLocal` tells the host. On the native route the receiver would be
    /// handed the AV1 as it is and show nothing, with nothing reporting it. Live and forward-only AV1 still
    /// takes the native route.
    func keepsPictureOnDevice(codecID: AVCodecID) -> Bool {
        guard codecID == AV_CODEC_ID_AV1, case .notTaken(let reason) = self else { return false }
        switch reason {
        // The software host shows AV1 10.0, whose RPU the engine puts on the frame; only the encoder cannot.
        case .receiverRefusedEveryCodec, .noHardwareEncoder, .noDecodablePicture: return true
        default: return false
        }
    }

    /// The two answers about the software host the decision takes, with the upscaler left out while no
    /// receiver holds the route: a load with one refuses the upscaler, so its plan says nothing about where
    /// the source goes then. An upscaled AV1 title is one the transcode route takes, an H.264 one is not.
    static func softwareRouting(
        routedSoftware: Bool, upscaled: Bool, onlyForUpscale: Bool, receiverHoldsRoute: Bool
    ) -> (routedSoftware: Bool, upscalerStage: Bool) {
        receiverHoldsRoute ? (routedSoftware, upscaled) : (routedSoftware && !onlyForUpscale, false)
    }

    /// The decision with a video receiver on the wireless route. `hardwareEncoder` answers for one
    /// codec at the source's size and bit depth.
    static func decide(
        enabled: Bool,
        source: Source,
        refusals: ReceiverRefusals,
        hardwareEncoder: (VideoTranscodeCodec) -> Bool
    ) -> AirPlayTranscodeDecision {
        guard enabled else { return .notTaken(.preferenceOff) }
        guard receiverNeedsTranscode(codecID: source.codecID, routedSoftware: source.routedSoftware) else {
            return .notTaken(.receiverPlaysSource)
        }
        guard !source.isLive else { return .notTaken(.live) }
        guard source.isSeekable else { return .notTaken(.forwardOnlySource) }
        guard !source.hostAskedForSoftware else { return .notTaken(.hostAskedForSoftware) }
        guard !source.softwareOnlyStage else { return .notTaken(.softwareOnlyStage) }
        guard !source.softwareCannotRepresent else { return .notTaken(.noDecodablePicture) }
        // HEVC first: it is what every AirPlay 2 video receiver decodes, it carries HDR, and its
        // encoder is the faster of the two. H.264 is the rung below for a receiver that refused it,
        // and only for SDR: H.264 has no HDR signalling a receiver honours.
        if !refusals.hevc, hardwareEncoder(.hevc) { return .taken(.hevc) }
        if source.isHDR {
            return .notTaken(refusals.hevc ? .receiverRefusedEveryCodec : .noHardwareEncoder)
        }
        if !refusals.h264, hardwareEncoder(.h264) { return .taken(.h264) }
        return .notTaken(refusals.hevc || refusals.h264 ? .receiverRefusedEveryCodec : .noHardwareEncoder)
    }

    var logLine: String? {
        switch self {
        case .taken(let codec):
            return "[AirPlay] transcode route taken: the receiver cannot be handed this source, encoding it to "
                + "\(codec.rawValue) on the hardware encoder so it gets the picture"
        case .notTaken(.preferenceOff), .notTaken(.receiverPlaysSource):
            return nil
        case .notTaken(let reason):
            return "[AirPlay] transcode route not taken (\(reason.rawValue)); "
                + "a receiver gets no picture of what it cannot be handed"
        }
    }
}
