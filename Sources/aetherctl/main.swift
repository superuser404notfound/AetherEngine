// aetherctl: standalone reproduction harness for AetherEngine on macOS.
//
// Twenty-four subcommands, most operating on a media source URL (file://
// or http(s)://), a few on built-in synthetic fixtures. The full list
// with flags and examples lives in docs/cli.md; the three original modes:
//
//   probe <url>     - Open the demuxer, print container + stream
//                     metadata, exit. No HLS server, no decoders.
//
//   serve <url>     - Spin up HLSVideoEngine + loopback HLS-fMP4
//                     server, park the process so curl /
//                     mediastreamvalidator / mp4dump / ffprobe can
//                     poke at the manifests + segments. Same shape
//                     the tvOS app's native render path consumes.
//
//   validate <url>  - Same as `serve` for a few seconds, then run
//                     Apple's `mediastreamvalidator` against the
//                     loopback manifest and print the report. Tears
//                     down on completion.
//
// Backwards compatibility: `aetherctl <url>` with no subcommand is
// treated as `serve <url>`, since that was the only mode the CLI
// used to support.

import Foundation
import Darwin
@_spi(Diagnostics) import AetherEngine

// MARK: - RSS / footprint samplers (keeper for regression tracking)

/// Physical footprint in bytes (task_vm_info). Jetsam-relevant on tvOS; excludes kernel-shared pages unlike resident_size. Returns -1 on failure.
func physFootprintBytes() -> Int64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(
        MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
    )
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Int64(info.phys_footprint) : -1
}

/// Resident memory in bytes (mach_task_basic_info). Includes kernel-shared pages; noisier than phys_footprint. Matches `ps RSS`.
func residentBytes() -> Int64 {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(
        MemoryLayout<mach_task_basic_info>.size
    ) / 4
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Int64(info.resident_size) : -1
}

// Disable stdout buffering so pipe/redirect pipelines see engine prints in real time (Swift print() block-buffers when stdout is not a tty).
setbuf(stdout, nil)

// MARK: - Usage

func printUsage() {
    print("""
    aetherctl: standalone AetherEngine repro harness

    Usage:
      aetherctl probe [--title N | --playlist NAME] [--untagged-color hdr10|hlg] [--detect-hdr10plus] [--detect-hdr-vivid] [--detect-dv-el] [--detect-atmos] <url>
      aetherctl serve [--no-dv] [--force-dv] [--dv-base-layer] [--hdr10plus-dv] [--untagged-color hdr10|hlg] [--start-position S] [--iframes] [--atmos-bed 7.1.4 [--bed-format apac|lpcm|auto]] [--audio-index N] [--stereo auto|mono|sbs|ou] [--picture-area x,y,w,h | --detect-picture-area [--picture-area-budget S]] <url>
      aetherctl validate [--no-dv] [--force-dv] [--dv-base-layer] [--hdr10plus-dv] <url>
      aetherctl swdecode [--frames N] <url>
      aetherctl bench [--iterations N] [--json out.json] [--baseline base.json] [--tolerance PCT]
      aetherctl bench --compare <base.json> <new.json> [--tolerance PCT]
      aetherctl play [--fel [--fel-output]] [--upscale [--line-art]] [--upscale-fullhd] [--ewa-lanczos SPEC] [--tone-map NITS] [--surface | --window] [--cycle-el SECONDS] [--dv-pin SPEC] [--seconds N] [--live] [--no-sw-escalation] [--standard-join] [--live-start-immediately] [--live-rebuffer-resume SECONDS] [--live-cushion SECONDS] [--live-join-at-start] [--dvr-window N] [--subs <codec-or-lang>]
                 [--assert-dv] [--dv-base-layer | --dv-base-layer-p7] [--hdr10plus-dv]
                 [--start-position S] [--switch-audio <index>[@ms]] [--live-reopen-param NAME]
                 [--teletext-page N] [--switch-teletext-page <page|auto>[@ms]] [--cc 608|708|both]
                 [--subtitle-offset-reach SECONDS] [--subtitle-delay-reach SECONDS] [--subtitle-advance-reach SECONDS]
                 [--audio-delay <ms>] [--switch-audio-delay <ms>[@ms]]... [--paused] [--timeline-origin S]
                 [--decryption-key [KID:]KEY]...
                 [--audio-shaping <spec>] [--switch-audio-shaping <spec>[@ms]]...
                 [--reload-applying <key>=<value>]... [--reload-applying-at <ms>]
                 [--drop-audio]
                 [--sequential-origin] [--declared-duration S]
             [--max-concurrent-requests N] [--atmos-bed 7.1.4 [--bed-format apac|lpcm|auto] [--no-dtsx-objects]]
                     [--audio-stats] [--frame-tap] [--host-calls play,extractor,setrate,pausestart,reloadlive,seekback,seekfar,pauseseek,pausereload,playreload,extplayreload,reloadnext,subsatload,stopreopen@N[:off]] <url>
                     (full load+play session smoke test; --fel opts into the Profile 7
                      FEL dual-layer route (off by default, as in the engine, and only in
                      a build with the DualLayerDolbyVision trait); --upscale opts into
                      upscaling sub-1080p SDR video to the display (#846),
                      --line-art with the line-art scaler for animation, which
                      also takes 1080p and 10-bit SDR (AE#1039);
                      --upscale-fullhd runs Lanczos-3 on SDR 1080p, and
                      --ewa-lanczos ewa_lanczos[,antiring=X][,sigmoid] runs
                      Lanczos plans (1080p, and 720p under --upscale) as
                      libplacebo's EWA Lanczos;
                      --tone-map NITS opts into the picture processing,
                      tone mapping HDR10 brighter than NITS to it (#957);
                      --surface (or --window) presents
                      into a window; --cycle-el S flips the FEL residual every S
                      seconds, which needs --fel and a surface; --subs activates the first
                      matching embedded subtitle track and logs overlay cues;
                      --frame-tap installs the video frame tap and prints its
                      frames per second, mean colour and lag;
                      --audio-stats taps decoded PCM and prints per-second audio lead
                      plus PTS-continuity gaps; seekback rewinds 20 s at t=15 and
                      returns to the live edge at t=30; seekfar (or seekfar@N)
                      seeks past the produced window at t=15 (or t=N), so the landing
                      needs a producer restart; --switch-audio replays a host
                      applying a language preference just after play, default +20 ms;
                      --teletext-page fixes the caption page at load, while
                      --switch-teletext-page changes it on the playing channel;
                      --cc picks the closed-caption format read from the video
                      (708 with 608 as fallback, 608 only, or both as two tracks)
                      --drop-audio forces the audio pipeline to fail (AE#462), so
                      the video-only drop and its published audioDelivery can be
                      observed without a source this build cannot decode
                      (default +20 s, i.e. after --subs has a track showing);
                      --reload-applying corrects a LoadOption on the playing
                      session through #460's session-preserving reload, repeatable;
                      keys header.<Name>, audio-bridge, preferred-audio,
                      decode-path, dolby-vision, untagged-color, prefer-dual-layer-dv, cc, is-live
                      (is-live is there to show the refusal: a field that names the
                      session is refused, not silently ignored), default +20 s;
                      --sequential-origin declares a fake-range origin (one unranged
                      GET, no ranged probes) and needs --declared-duration on VOD
                      since the tail estimate is skipped)
      aetherctl segverify [--from N] [--count K] [--no-dv] [--force-dv] [--dv-base-layer] [--hdr10plus-dv] [--dump <dir>] <url>
                          (#92: SW-decode each segment in isolation; framesDecoded==0 => not independent)
      aetherctl disc-inspect <disc.iso>
      aetherctl dovitest [--out PATH.hevc] <file>
      aetherctl feltest [--frames N] <file>   (DualLayerDolbyVision trait)
      aetherctl dmpass [--frames N] [--out PATH.jsonl] <file>   (display-metadata passthrough check; DualLayerDolbyVision trait)
      aetherctl dvsurvey [--frames N] [--list K] <file>
      aetherctl eltype [--parallel N]      (label<TAB>url lines on stdin)
      aetherctl elsurvey [--parallel N] [--points N]   (label<TAB>url lines on stdin; DualLayerDolbyVision trait)
      aetherctl elframe --at SECONDS --out DIR <url>   (DualLayerDolbyVision trait)
      aetherctl felcurves <url> <out.rpu>              (FEL folded into per-scene P8.1 curves; DolbyVisionFelCurves trait)
      aetherctl felcheck [--every N] [--step N] [--json FILE] <url>
                                                       (fold vs mapping vs base layer, Delta E ITP per frame against the
                                                        composed FEL picture; DolbyVisionFelCurves + DualLayerDolbyVision)
      aetherctl extract [--at <sec>] [--preview|--snapshot] [--width <px>] [--loops <n>] <url>
      aetherctl audio [--seconds N] <url>
      aetherctl audiotap [--duration S] [--out PATH.wav] [--remote | --software] [--dialogue] <url>
                         (#95: decode the loopback audio track to mono 48k WAV, print continuity stats;
                          --software runs a real session through the SW sink, exit 3 if it yields no audible PCM)
      aetherctl gapless [--path auto|software] [--lead S] [--capture S] [--out PATH.wav] <url1> <url2>
      aetherctl gapless --analyze <file.wav>
                        (AE#1288: play the last --lead seconds of url1 (default 3; a lead past its
                         length plays it from the start) with url2 preloaded, record the rendered PCM
                         through a process tap and print the join, its silent samples and any jump in
                         the signal; pairs from Scripts/gapless-fixtures.sh. --analyze runs the same
                         check on a WAV, such as the two halves decoded and joined offline)
      aetherctl customio [--memory] [--forward-only] [--audio-only] [--reload] [--switch-audio] [--select-subs] [--extract] [--audio-index N] [--reload-decode-path automatic|software] <file>
      aetherctl customio --live [--rate-kbps N] [--seconds N] [--dvr-window N] [--report-size] [--no-wrap] [--malloc-census] [--foundation-reader] [--host-carry none|removeFirst|subdata] [--reload-at S] [--cancel-latches] [--reload-decode-path automatic|software] [--reader-axis absolute|join|mismatched] [--join-offset-mb N] [--vod-sequential SECONDS] [--seek-during-load S] [--play-during-load] <file.ts>
                         (AE#445: a host-owned live spool behind MediaSource.custom, paced at the mux rate,
                          never EOF, unknown size; prints physFP and its slope against that rate.
                          AE#1117: --vod-sequential loads it as a closed recording with sequentialOrigin
                          and that declared duration; pair it with --no-wrap. --seek-during-load
                          issues a seek before the load returns, so the engine stashes and replays it;
                          --play-during-load presses play() every 20 ms until the load returns)
      aetherctl live [--seconds N] [--seed <path>] [--dvr-window N] [--serve-only] [--measure-rss] [--report-cache-bytes] [--rewind-test] [--reload-test] [--sw] [--drop-after N] [--discontinuity-at N] [--realtime] [--realtime-rate X] [--standard-join] [--live-cushion N] [--startup-grace S] [--single-segment-min S] [--preroll N] [--rewind-hold N] [--gen-highbitrate-seed]
                     [--freeze-after N] [--unfreeze-after N] [--rewind-before-freeze N] [--force-recovery-reload-at N] [--live-only] [--no-blocking-reload] [--force-master]
      aetherctl dvr [--path native|sw|both] [--seconds N] [--dvr-window N]
      aetherctl dualsubs <file> --primary <streamIndex> --secondary <streamIndex> [--seek <seconds>]
      aetherctl hlsfixture (<input.ts> | --segments-dir <dir>) [--port N] [--segment-seconds N] [--target-duration N] [--window N]
                           [--master] [--discontinuity-at N] [--slow-refresh]
                           [--drop-segment N] [--encrypted] [--fmp4] [--self-test]
      aetherctl hlslive --segments a.ts,b.ts,c.ts [--seconds N] [--segment-seconds N] [--disc i,j]
                        (SSAI ad-pod replay through the live direct-play path)
      aetherctl seektest [--seeks N] [--gap-ms N] [--settle N] [--throttle-kbps N] <url>
                         (#35/#37/#38: rapid-seek burst, wedge report, seek-event ledger)
      aetherctl pktdump [--at S] [--count N] [--profile playback|restartReopen|stillExtraction] <url>
                        (raw demuxer packet timing, before dts repair and muxing)
      aetherctl bgaudio [--fg N] [--bg N] [--lose-session] <url>
                        (SW-path background audio headless on macOS; DEBUG builds only.
                         --lose-session invalidates the VT session mid-foreground and
                         on entering background, as an iOS screen lock does, AE#739)
      aetherctl smbtest [--reads N] <smb-url>
                        (SMB byte source: throughput pass + random-seek consistency; macOS)
      aetherctl <url>             (alias for `serve`)

    Flags (serve / validate only):
      --no-dv        Pin HLSVideoEngine to dvModeAvailable=false, i.e.
                     pretend the display can't render Dolby Vision.
                     Mirrors what AetherEngine.loadNative passes on a
                     non-DV TV / on macOS (where displayCapabilities
                     reports supportsDolbyVision=false unless the
                     session asserts it, see `play --assert-dv`).
      --force-dv     AE#455: serve a DV Profile 8.1 source as Profile 5
                     (dvh1 + dvcC profile=5, CODECS=dvh1.05.LL) so
                     AVPlayer composes the RPU itself. Only has an
                     effect together with --no-dv; a display that does
                     Dolby Vision keeps the P8.1 route.
      --untagged-color hdr10|hlg
                     LoadOptions.untaggedVideoColor (AE#1103), for
                     probe and serve: show a 10-bit stream with no
                     colour description at all as HDR10 or HLG. A
                     stream that declares anything keeps it.
      --dv-base-layer
                     LoadOptions.dolbyVisionHandling = .baseLayerOnly:
                     present the HDR10 / HLG base layer of a Dolby
                     Vision source and leave the DV out of the container
                     (plain hvc1 / av01, dvcC stripped, no
                     SUPPLEMENTAL-CODECS), on any display. Covers HEVC
                     P7 / P8.1 / P8.4, AV1 P10.1 / P10.4, and a P5
                     record over a BT.2020 YCbCr VUI (a relabelled P7 /
                     P8 remux); a genuine P5 has no base layer and keeps
                     its route. Also accepted by `play`.
      --hdr10plus-dv LoadOptions.convertsHDR10PlusToDolbyVision: on a
                     display with Dolby Vision, serve an HEVC PQ source
                     carrying HDR10+ as Dolby Vision Profile 8.1, one
                     RPU per picture generated from its HDR10+ (libdovi,
                     dovi_tool's mapping). serve / validate / segverify
                     build the engine directly and convert whatever the
                     source carries (no HDR10+ falls back to its static
                     metadata); `play` goes through the load, which first
                     proves the HDR10+. Also accepted by `segverify`.

    Flags (play only):
      --dv-base-layer-p7
                     LoadOptions.dolbyVisionHandling =
                     .baseLayerOnlyForProfile7 (AE#1157): the base layer
                     for a Profile 7 source, every other profile as
                     without the flag. Not with --dv-base-layer.
      --assert-dv    AE#493: set LoadOptions.panelPresentsDolbyVision,
                     the host's assertion that this display presents
                     Dolby Vision. macOS has no per-mode capability API
                     (AVPlayer.availableHDRModes is unavailable there)
                     and HDR eligibility answers HDR10 and HLG but not
                     DV, so a DV source otherwise plays as its HDR10
                     base layer with effective-format=hdr10. The flag
                     moves that label and the tvOS criteria request; it
                     no longer moves the packaging of a P5 / P8.1 / P8.4
                     source, which since 6.72.0 / 6.73.0 carries its
                     dvcC and SUPPLEMENTAL-CODECS on every display (the
                     served master, media playlist, init.mp4 and
                     segments are byte-identical either way). P7 and AV1
                     DV are still gated on it. A wrong claim costs one
                     in-place media-playlist fallback (-11868 / -11848),
                     not the item.

    Flags (play only, AE#551):
      --prewarm      Warm the source before loading it, the way a host
                     warms the next episode. Takes the engine's default
                     budget (8 MB).
      --prewarm-bytes N
                     Warm N bytes instead. Measure this against a REAL
                     origin: on loopback the round trip it removes costs
                     nothing, which is the trap #281 was built out of.
      --prewarm-start
                     Also warm the bytes at --start-position, the way a
                     host warms a film the viewer will resume.

    Flags (serve / seektest):
      --throttle-kbps N
                     TEST-ONLY slow-CDN simulation: cap source-IO
                     delivery to N kbit/s. Set below the stream bitrate
                     to starve the producer below real-time and provoke
                     AVPlayer rebuffers (e.g. the #92 open-GOP repro).

    Flags (swdecode only):
      --frames N     Max packets to read / frames to wait for.
                     Default 100.

    Flags (extract only):
      --at <sec>     Seek position in seconds (default 60.0).
      --preview      Frame-accurate decode downscaled to --width.
      --snapshot     Frame-accurate decode at full resolution instead
                     of nearest-keyframe thumbnail.
      --width <px>   Max output width for thumbnail/preview mode (default 320).
      --loops <n>    Repeat extraction N times, cycling through 8
                     positions. Useful with `leaks --atExit`.

    Subcommands:
      probe     Open the demuxer, dump format + streams + duration, exit.
                No HLS server is started. Fastest way to answer
                "what's in this file?".

      serve     Spin up the engine and park the loopback HLS-fMP4
                server. Prints the local URL it served. Use curl /
                mediastreamvalidator / mp4dump / ffprobe from another
                terminal:

                  curl -i  http://127.0.0.1:<port>/<token>/master.m3u8
                  curl -o  /tmp/init.mp4  http://127.0.0.1:<port>/<token>/init.mp4
                  curl -o  /tmp/seg0.mp4  http://127.0.0.1:<port>/<token>/seg0.mp4
                  mediastreamvalidator http://127.0.0.1:<port>/<token>/master.m3u8
                  mp4dump --verbosity 1 /tmp/init.mp4
                  ffprobe -v debug /tmp/seg0.mp4
                  open 'http://127.0.0.1:<port>/<token>/master.m3u8'

                The server answers only paths that start with its
                per-session token; copy <port>/<token> from the printed URL.

                Ctrl-C to tear down.

      validate  Spin up the engine, run Apple's `mediastreamvalidator`
                against the loopback manifest, print the report, tear
                down. Requires Xcode (xcrun) on the PATH.

      dovitest  Walk the source's HEVC video stream, convert each
                packet's Dolby Vision RPU from Profile 7 to Profile
                8.1 (and drop the enhancement layer) via
                DoviRpuConverter, and write the result to
                aetherctl-dovitest.hevc (Annex-B) in a private
                per-user temporary directory (printed, reused and
                overwritten by the next run), or to --out PATH. Feed
                that to `dovi_tool extract-rpu` + `info` to validate
                the rewritten RPU against ground truth.

      dvsurvey  Survey every frame's Dolby Vision display metadata (L1
                frame statistics, L2 creative trims) with libdovi and
                report the distribution. Names the frame whose L1 is
                furthest from the title's median -- the strongest
                "poison" for the on-device consumption test -- and
                prints the --dv-pin spec that pins it. Pinning
                changes only the attached metadata, never the decoded
                pixels, so a visible pulse on the TV is proof the
                attachment is being consumed. --list K also dumps the
                first K frames. Exit 4 if the title's L1 range is too
                flat for the test to be visible.

      swdecode  Open SoftwareVideoDecoder for the source's video
                stream, feed packets, report counters + first-frame
                metadata. Tests the SW-pipeline path without needing
                a display layer. Use for AV1, VP9, MPEG-4 Part 2,
                MPEG-2, VC-1 sources.

      disc-inspect
                Walk a local disc image (.iso) at the filesystem
                layer, FFmpeg-free, and report what DiscReader makes
                of it: ISO9660/UDF signatures, UDF root + BDMV tree,
                parsed .mpls playlists, selected main title, and the
                resolved m2ts extents. Prints where recognition bails
                when it returns nil. Exit 0 if recognized, else 1.

      extract   Extract a still frame from a source. Thumbnail mode
                (default) seeks to the nearest keyframe and downscales
                to --width. Preview mode (--preview) decodes frame-accurately
                at --width; snapshot mode (--snapshot) uses full resolution. Use --loops N
                with `leaks --atExit` to detect memory leaks.
                Writes the first frame to aetherctl-extract-<mode>.png
                in a private per-user temporary directory, printed.

      audio     Load a source through the engine's audio-only path
                (LoadOptions.audioOnly=true), play for ~10 seconds,
                print the synchronizer clock once a second, and report
                OK if the clock advanced or FAIL if it stayed silent.
                Smoke-tests the FFmpeg decode -> AVSampleBufferAudioRenderer
                pipeline end-to-end on macOS without a display layer.
                --gain DB sets LoadOptions.normalizationGainDB and prints
                the engine's normalization report before stopping.

      live      Start a synthetic endless MPEG-TS source (LiveFixture,
                loopback HTTP, no Content-Length, monotonic PTS / PCR
                across loop boundaries), load it with
                LoadOptions(isLive: true), play for --seconds (default
                20), and report whether isLive is true, state is
                .playing, and currentTime advanced past ~15s. --seed
                overrides the seed .ts (default
                Fixtures/user/h264-ts-sample.ts). --dvr-window N sets
                LoadOptions.dvrWindowSeconds (the sliding-live window size);
                omit it for a live-only run bounded by the 60 s floor.
                --measure-rss prints phys_footprint + resident_size every
                30 s (spike measurement harness, kept for regression
                tracking). --report-cache-bytes prints the segment cache's
                on-disk footprint every 60 s to verify the live window keeps
                disk bounded. --sliding is accepted but ignored (sliding is
                now the unconditional behaviour for a live session).
    """)
}

// MARK: - Object audio

/// `--atmos-bed 7.1.4`: TrueHD Atmos or DTS:X rendered into that bed and delivered as APAC
/// (`LoadOptions.objectAudioRendering`, #731), with `--bed-format lpcm` as 24-bit PCM, with `auto` as the
/// route picks (`.render`). Without it
/// the channel bridge plays them.
private func objectAudioRendering(_ flag: String?, format: String? = nil) -> ObjectAudioRendering {
    guard let flag else { return .off }
    guard let layout = SpatialSpeakerLayout(rawValue: flag) else {
        print("ERROR: --atmos-bed expects one of \(SpatialSpeakerLayout.allCases.map(\.rawValue)), got '\(flag)'")
        exit(64)
    }
    #if !(TrueHDObjectAudio || DTSXObjectAudio)
    print("[aetherctl] note: --atmos-bed renders nothing without the TrueHDObjectAudio / DTSXObjectAudio traits")
    #endif
    switch format {
    case nil, "apac": return .apac(layout)
    case "lpcm": return .lpcm(layout)
    case "auto": return .render(layout)
    default:
        print("ERROR: --bed-format expects apac, lpcm or auto, got '\(format!)'")
        exit(64)
    }
}

// MARK: - URL parsing

private func parseSourceURL(_ raw: String) -> URL {
    if let parsed = URL(string: raw), parsed.scheme != nil {
        return parsed
    }
    return URL(fileURLWithPath: raw)
}

// MARK: - Shared async-bridge box

final class UncheckedBox<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

// MARK: - Dispatch

let args = CommandLine.arguments
guard args.count >= 2 else {
    printUsage()
    exit(64)
}

let first = args[1]

if first == "--help" || first == "-h" || first == "help" {
    printUsage()
    exit(0)
}


if first == "dvr" {
    var rest = Array(args.dropFirst(2))
    let path    = takeStringFlag("--path",       from: &rest) ?? "both"
    let seconds = takeDoubleFlag("--seconds",    in: 0...maxRunSeconds, from: &rest) ?? 120.0
    let dvrWin  = takeDoubleFlag("--dvr-window", from: &rest) ?? 60.0
    guard ["native", "sw", "both"].contains(path) else {
        print("ERROR: --path must be native, sw, or both (got '\(path)')")
        exit(64)
    }
    rejectStrayFlags(rest, subcommand: "dvr")
    exit(runDVR(path: path, seconds: seconds, dvrWindow: dvrWin))
}

// #92 verifier: SW-decode each segment in isolation; framesDecoded==0 => not independently decodable.
if first == "segverify" {
    var rest = Array(args.dropFirst(2))
    let fromIdx = takeIntFlag("--from", in: 0...1_000_000, from: &rest) ?? 0
    let count   = takeIntFlag("--count", in: 0...1_000_000, from: &rest) ?? 12
    let noDV    = takeFlag("--no-dv", from: &rest)
    let forceDV = takeFlag("--force-dv", from: &rest)
    let dvBaseLayer = takeFlag("--dv-base-layer", from: &rest)
    let hdr10PlusDV = takeFlag("--hdr10plus-dv", from: &rest)
    let dumpDir = takeStringFlag("--dump", from: &rest)
    guard let urlArg = rest.first(where: { !$0.hasPrefix("--") }) else {
        print("ERROR: segverify requires a <url> argument")
        exit(64)
    }
    rest.removeAll { $0 == urlArg }
    rejectStrayFlags(rest, subcommand: "segverify")
    exit(runSegVerify(url: parseSourceURL(urlArg), from: fromIdx, count: count, dvModeAvailable: !noDV,
                      forceDVWithoutDisplay: forceDV,
                      dolbyVisionHandling: dvBaseLayer ? .baseLayerOnly : .automatic,
                      convertsHDR10PlusToDolbyVision: hdr10PlusDV,
                      dumpDir: dumpDir))
}

// Rapid-seek burst repro (issue #35).
if first == "seektest" {
    var rest = Array(args.dropFirst(2))
    let seeks   = takeIntFlag("--seeks", in: 0...1_000_000, from: &rest) ?? 40
    let gapMs   = takeIntFlag("--gap-ms", from: &rest) ?? 60
    let settle  = takeDoubleFlag("--settle", from: &rest) ?? 5.0
    let throttleKbps = takeIntFlag("--throttle-kbps", from: &rest)
    guard let urlArg = rest.first(where: { !$0.hasPrefix("--") }) else {
        print("ERROR: seektest requires a <url> argument")
        exit(64)
    }
    rest.removeAll { $0 == urlArg }
    rejectStrayFlags(rest, subcommand: "seektest")
    if let throttleKbps {
        AetherEngine.setSourceThrottleKbpsForTesting(throttleKbps)
        print("[aetherctl] source throttle: \(throttleKbps) kbit/s (slow-CDN simulation)")
    }
    exit(runSeekTest(url: parseSourceURL(urlArg), seeks: seeks, gapMs: gapMs, settleSeconds: settle))
}

// SW-path background-audio keepalive harness (iOS background audio on the software decode path).
if first == "bgaudio" {
    var rest = Array(args.dropFirst(2))
    let fg = takeDoubleFlag("--fg", in: 0...maxRunSeconds, from: &rest) ?? 3.0
    let bg = takeDoubleFlag("--bg", in: 0...maxRunSeconds, from: &rest) ?? 6.0
    let loseSession = takeFlag("--lose-session", from: &rest)
    guard let urlArg = rest.first(where: { !$0.hasPrefix("--") }) else {
        print("ERROR: bgaudio requires a <url> argument")
        print("Usage: aetherctl bgaudio [--fg N] [--bg N] [--lose-session] <url>")
        exit(64)
    }
    rest.removeAll { $0 == urlArg }
    rejectStrayFlags(rest, subcommand: "bgaudio")
    exit(runBackgroundAudio(url: parseSourceURL(urlArg), fgSeconds: fg, bgSeconds: bg,
                            loseSession: loseSession))
}

if first == "smbtest" {
    var rest = Array(args.dropFirst(2))
    let reads = takeIntFlag("--reads", in: 0...1_000_000, from: &rest) ?? 64
    guard let urlArg = rest.first(where: { !$0.hasPrefix("--") }) else {
        print("ERROR: smbtest requires a <smb-url> argument")
        exit(64)
    }
    rest.removeAll { $0 == urlArg }
    rejectStrayFlags(rest, subcommand: "smbtest")
    exit(runSMBTest([urlArg, "--reads", "\(reads)"]))
}

// Dual subtitle channel harness (issue #47).
if first == "dualsubs" {
    var rest = Array(args.dropFirst(2))
    let primaryIndex   = takeIntFlag("--primary",   from: &rest)
    let secondaryIndex = takeIntFlag("--secondary", from: &rest)
    let seekTo         = takeDoubleFlag("--seek",   from: &rest)
    guard let urlArg = rest.first(where: { !$0.hasPrefix("--") }) else {
        print("ERROR: dualsubs requires a <file> argument")
        print("Usage: aetherctl dualsubs <file> --primary <streamIndex> --secondary <streamIndex> [--seek <seconds>]")
        exit(64)
    }
    rest.removeAll { $0 == urlArg }
    guard let primary = primaryIndex else {
        print("ERROR: dualsubs requires --primary <streamIndex>")
        print("Usage: aetherctl dualsubs <file> --primary <streamIndex> --secondary <streamIndex> [--seek <seconds>]")
        exit(64)
    }
    guard let secondary = secondaryIndex else {
        print("ERROR: dualsubs requires --secondary <streamIndex>")
        print("Usage: aetherctl dualsubs <file> --primary <streamIndex> --secondary <streamIndex> [--seek <seconds>]")
        exit(64)
    }
    rejectStrayFlags(rest, subcommand: "dualsubs")
    exit(runDualSubs(path: urlArg, primaryIndex: primary, secondaryIndex: secondary, seekTo: seekTo))
}

// Disc filesystem inspector (DVD-Video / Blu-ray ISO recognition triage).
if first == "disc-inspect" {
    var rest = Array(args.dropFirst(2))
    let dump = takeFlag("--dump", from: &rest)
    guard let urlArg = rest.first(where: { !$0.hasPrefix("--") }) else {
        print("ERROR: disc-inspect requires a <file> argument")
        print("Usage: aetherctl disc-inspect [--dump] <disc.iso>")
        exit(64)
    }
    rest.removeAll { $0 == urlArg }
    rejectStrayFlags(rest, subcommand: "disc-inspect")
    exit(runDiscInspect(url: parseSourceURL(urlArg), dump: dump))
}

// DV P7 -> 8.1 converter validation harness.
if first == "dovitest" {
    var rest = Array(args.dropFirst(2))
    let outPath = takeStringFlag("--out", from: &rest)
    guard let urlArg = rest.first(where: { !$0.hasPrefix("--") }) else {
        print("ERROR: dovitest requires a <file> argument")
        print("Usage: aetherctl dovitest [--out PATH.hevc] <file>")
        exit(64)
    }
    rest.removeAll { $0 == urlArg }
    rejectStrayFlags(rest, subcommand: "dovitest")
    exit(runDoviTest(url: parseSourceURL(urlArg), outputPath: outPath))
}

// Per-frame display-metadata passthrough check on the FEL route: source RPU vs the RPU attached to the frame.
if first == "dmpass" {
    var rest = Array(args.dropFirst(2))
    let frames = takeIntFlag("--frames", from: &rest) ?? 300
    let outPath = takeStringFlag("--out", from: &rest)
    guard let urlArg = rest.first(where: { !$0.hasPrefix("--") }) else {
        print("ERROR: dmpass requires a <file> argument")
        print("Usage: aetherctl dmpass [--frames N] [--out PATH.jsonl] <file>")
        exit(64)
    }
    rest.removeAll { $0 == urlArg }
    rejectStrayFlags(rest, subcommand: "dmpass")
    #if DualLayerDolbyVision
    exit(runDmPass(url: parseSourceURL(urlArg), maxFrames: frames, out: outPath))
    #else
    print("ERROR: dmpass needs the DualLayerDolbyVision trait (swift build --traits DualLayerDolbyVision)")
    exit(64)
    #endif
}

// Dolby Vision Profile 7 FEL dual-layer Metal reconstruction test.
if first == "feltest" {
    var rest = Array(args.dropFirst(2))
    let frames = takeIntFlag("--frames", from: &rest) ?? 100
    guard let urlArg = rest.first(where: { !$0.hasPrefix("--") }) else {
        print("ERROR: feltest requires a <file> argument")
        print("Usage: aetherctl feltest [--frames N] <file>")
        exit(64)
    }
    rest.removeAll { $0 == urlArg }
    rejectStrayFlags(rest, subcommand: "feltest")
    #if DualLayerDolbyVision
    exit(runFelTest(url: parseSourceURL(urlArg), maxFrames: frames))
    #else
    print("ERROR: feltest needs the DualLayerDolbyVision trait (swift build --traits DualLayerDolbyVision)")
    exit(64)
    #endif
}

// Compositor scrub previews (Dolby Vision Profile 5 / 10.0), resident and from the source.
if first == "scrubpreview" {
    var rest = Array(args.dropFirst(2))
    let at = takeStringFlag("--at", from: &rest) ?? "2,5,30,50,65"
    let warm = takeDoubleFlag("--warm", from: &rest) ?? 4
    let keep = takeStringFlag("--keep", from: &rest)
    let stills = takeFlag("--stills", from: &rest)
    let maxRequests = takeIntFlag("--max-concurrent-requests", from: &rest)
    let forward = takeIntFlag("--forward-buffer-segments", from: &rest)
    // #853: the stills come off the plain deinterlacer either way; this sets what the playing session runs
    // beside them, so a run can compare the two.
    let stillsInverseTelecine = takeStringFlag("--inverse-telecine", from: &rest)
        .map { spec -> InverseTelecineMode in
            guard let mode = InverseTelecineMode(rawValue: spec) else {
                print("ERROR: --inverse-telecine takes auto|off|force, got '\(spec)'")
                exit(64)
            }
            return mode
        } ?? .auto
    if let kbps = takeIntFlag("--throttle-kbps", from: &rest) {
        AetherEngine.setSourceThrottleKbpsForTesting(kbps)
        print("[aetherctl] source throttle: \(kbps) kbit/s")
    }
    guard let urlArg = rest.first(where: { !$0.hasPrefix("--") }) else {
        print("Usage: aetherctl scrubpreview [--at s1,s2,...] [--warm S] [--keep DIR] [--throttle-kbps N] "
              + "[--stills [--max-concurrent-requests N] [--forward-buffer-segments N] "
              + "[--inverse-telecine auto|off|force]] <url>")
        exit(64)
    }
    rest.removeAll { $0 == urlArg }
    rejectStrayFlags(rest, subcommand: "scrubpreview")
    let positions = at.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    if stills {
        exit(runScrubStills(url: parseSourceURL(urlArg), positions: positions, warmSeconds: warm,
                            maxConcurrentRequests: maxRequests, forwardBufferSegments: forward,
                            inverseTelecine: stillsInverseTelecine))
    }
    exit(runScrubPreview(url: parseSourceURL(urlArg), positions: positions, warmSeconds: warm, keepDir: keep))
}

// Dolby Vision display-metadata survey: picks the pin for the on-device consumption test.
if first == "dvsurvey" {
    var rest = Array(args.dropFirst(2))
    let frames = takeIntFlag("--frames", from: &rest) ?? 2000
    let list = takeIntFlag("--list", from: &rest) ?? 0
    guard let urlArg = rest.first(where: { !$0.hasPrefix("--") }) else {
        print("ERROR: dvsurvey requires a <file> argument")
        print("Usage: aetherctl dvsurvey [--frames N] [--list K] <file>")
        exit(64)
    }
    rest.removeAll { $0 == urlArg }
    rejectStrayFlags(rest, subcommand: "dvsurvey")
    exit(runDvSurvey(url: parseSourceURL(urlArg), maxFrames: frames, listFrames: list))
}

#if DualLayerDolbyVision
// One FEL frame composed with and without its residual, as raw planes: elframe --at SECONDS --out DIR <url>.
if first == "elframe" {
    var rest = Array(args.dropFirst(2))
    let at = takeDoubleFlag("--at", from: &rest) ?? 0
    guard let outIdx = rest.firstIndex(of: "--out"), outIdx + 1 < rest.count else {
        print("Usage: aetherctl elframe --at SECONDS --out DIR <url>")
        exit(64)
    }
    let out = URL(fileURLWithPath: rest[outIdx + 1])
    rest.removeSubrange(outIdx...(outIdx + 1))
    guard let urlArg = rest.first(where: { !$0.hasPrefix("--") }) else {
        print("Usage: aetherctl elframe --at SECONDS --out DIR <url>")
        exit(64)
    }
    rest.removeAll { $0 == urlArg }
    rejectStrayFlags(rest, subcommand: "elframe")
    exit(runElFrame(url: parseSourceURL(urlArg), seconds: at, outDir: out))
}

// What each title's enhancement layer does to its picture, measured at sampled keyframes: `label<TAB>url` lines on stdin.
if first == "elsurvey" {
    var rest = Array(args.dropFirst(2))
    let parallel = takeIntFlag("--parallel", from: &rest) ?? 8
    let points = takeIntFlag("--points", from: &rest) ?? 48
    rejectStrayFlags(rest, subcommand: "elsurvey")
    exit(runElSurvey(parallel: parallel, points: points))
}
#else
if first == "elframe" || first == "elsurvey" {
    print("ERROR: \(first) needs the DualLayerDolbyVision trait (swift build --traits DualLayerDolbyVision)")
    exit(64)
}
#endif

#if DolbyVisionFelCurves
// A FEL source folded into the luma curve of its Profile 8.1 RPUs (mapping kept), written out: felcurves <url> <out.rpu>.
if first == "felcurves" {
    let rest = Array(args.dropFirst(2))
    guard rest.count == 2 else {
        print("Usage: aetherctl felcurves <url> <out.rpu>")
        exit(64)
    }
    exit(runFelCurves(url: parseSourceURL(rest[0]), outPath: rest[1]))
}
#else
if first == "felcurves" {
    print("ERROR: felcurves needs the DolbyVisionFelCurves trait (swift build --traits DolbyVisionFelCurves)")
    exit(64)
}
#endif

#if DolbyVisionFelCurves && DualLayerDolbyVision
// The fold measured frame by frame against the composed FEL picture: felcheck [--every N] [--step N] [--json FILE] <url>.
if first == "felcheck" {
    var rest = Array(args.dropFirst(2))
    let every = takeIntFlag("--every", from: &rest) ?? 1
    let step = takeIntFlag("--step", from: &rest) ?? 2
    let json = takeStringFlag("--json", from: &rest)
    guard let urlArg = rest.first(where: { !$0.hasPrefix("--") }) else {
        print("Usage: aetherctl felcheck [--every N] [--step N] [--json FILE] <url>")
        exit(64)
    }
    rest.removeAll { $0 == urlArg }
    rejectStrayFlags(rest, subcommand: "felcheck")
    exit(runFelCheck(url: parseSourceURL(urlArg), every: every, step: step, jsonPath: json))
}
#else
if first == "felcheck" {
    print("ERROR: felcheck needs the DolbyVisionFelCurves and DualLayerDolbyVision traits")
    exit(64)
}
#endif

// Per-frame cost of the software path's frame work, against a baseline (AE#957).
if first == "bench" {
    var rest = Array(args.dropFirst(2))
    let iterations = takeIntFlag("--iterations", in: 10...100_000, from: &rest) ?? 300
    let jsonPath = takeStringFlag("--json", from: &rest)
    let baseline = takeStringFlag("--baseline", from: &rest)
    let tolerance = (takeDoubleFlag("--tolerance", in: 1...500, from: &rest) ?? 20) / 100
    var compare: (String, String)?
    if takeFlag("--compare", from: &rest) {
        guard rest.count == 2 else {
            print("Usage: aetherctl bench --compare <base.json> <new.json> [--tolerance PCT]")
            exit(64)
        }
        compare = (rest[0], rest[1])
        rest.removeAll()
    }
    rejectStrayFlags(rest, subcommand: "bench")
    exit(runBench(iterations: iterations, jsonPath: jsonPath, baselinePath: baseline, tolerance: tolerance,
                  compare: compare))
}

// FEL / MEL for many sources at once: `label<TAB>url` lines on stdin.
if first == "eltype" {
    var rest = Array(args.dropFirst(2))
    let parallel = takeIntFlag("--parallel", from: &rest) ?? 8
    rejectStrayFlags(rest, subcommand: "eltype")
    exit(runElType(parallel: parallel))
}

// #93 post-recovery judder: raw video packet timing per demuxer open profile.
if first == "pktdump" {
    var rest = Array(args.dropFirst(2))
    let atSeconds = takeDoubleFlag("--at", from: &rest) ?? 0
    let count = takeIntFlag("--count", from: &rest) ?? 200
    let profileName = takeStringFlag("--profile", from: &rest) ?? "playback"
    guard let urlArg = rest.first(where: { !$0.hasPrefix("--") }) else {
        print("ERROR: pktdump requires a <url> argument")
        print("Usage: aetherctl pktdump [--at S] [--count N] [--profile playback|restartReopen|stillExtraction] <url>")
        exit(64)
    }
    rest.removeAll { $0 == urlArg }
    rejectStrayFlags(rest, subcommand: "pktdump")
    exit(runPktDump(url: parseSourceURL(urlArg), at: atSeconds, count: count, profileName: profileName))
}

// #95 audio tap: decode the loopback audio track to a WAV, print continuity stats.
if first == "audiotap" {
    var rest = Array(args.dropFirst(2))
    let duration = takeDoubleFlag("--duration", from: &rest) ?? 30
    let outPath = takeStringFlag("--out", from: &rest) ?? debugOutputPath("audiotap.wav")
    let remote = rest.contains("--remote")
    rest.removeAll { $0 == "--remote" }
    let software = rest.contains("--software")
    rest.removeAll { $0 == "--software" }
    let dialogue = takeFlag("--dialogue", from: &rest)
    guard let urlArg = rest.first(where: { !$0.hasPrefix("--") }) else {
        print("ERROR: audiotap requires a <url> argument")
        print("Usage: aetherctl audiotap [--duration S] [--out PATH.wav] [--remote | --software] [--dialogue] <url>")
        exit(64)
    }
    rest.removeAll { $0 == urlArg }
    rejectStrayFlags(rest, subcommand: "audiotap")
    exit(runAudioTap(url: parseSourceURL(urlArg), duration: duration, outPath: outPath,
                 remote: remote, software: software, channels: dialogue ? .dialogue : .downmix))
}

// AE#1288: measure the join into a preloaded audio-only item.
if first == "gapless" {
    var rest = Array(args.dropFirst(2))
    if let analyzePath = takeStringFlag("--analyze", from: &rest) {
        rejectStrayFlags(rest, subcommand: "gapless")
        exit(runGaplessAnalyze(path: analyzePath))
    }
    let pathName = takeStringFlag("--path", from: &rest) ?? "auto"
    let lead = takeDoubleFlag("--lead", in: 1...60, from: &rest) ?? 3
    let capture = takeDoubleFlag("--capture", in: 1...120, from: &rest) ?? 6
    let outPath = takeStringFlag("--out", from: &rest)
    let path: DecodePath
    switch pathName {
    case "auto": path = .automatic
    case "software": path = .software
    default:
        print("ERROR: --path must be auto or software (got '\(pathName)')")
        exit(64)
    }
    let urls = rest.filter { !$0.hasPrefix("--") }
    rest.removeAll { !$0.hasPrefix("--") }
    rejectStrayFlags(rest, subcommand: "gapless")
    guard urls.count == 2 else {
        print("Usage: aetherctl gapless [--path auto|software] [--lead S] [--capture S] [--out PATH.wav] <url1> <url2>")
        print("       aetherctl gapless --analyze <file.wav>")
        exit(64)
    }
    exit(runGapless(url1: parseSourceURL(urls[0]), url2: parseSourceURL(urls[1]), path: path,
                    captureSeconds: capture, lead: lead, outPath: outPath))
}

if first == "hlsfixture" {
    let rest = Array(args.dropFirst(2))
    exit(runHLSFixture(args: rest))
}

// SSAI repro via HLSLiveIngestReader (hlslive).
if first == "hlslive" {
    let rest = Array(args.dropFirst(2))
    exit(runHLSLiveRepro(args: rest))
}

if first == "live" {
    var rest = Array(args.dropFirst(2))
    let seconds = takeDoubleFlag("--seconds", in: 0...maxRunSeconds, from: &rest) ?? 20.0
    let dvrWindow = takeDoubleFlag("--dvr-window", from: &rest)
    let seed = takeStringFlag("--seed", from: &rest)
    let serveOnly = takeFlag("--serve-only", from: &rest)
    let measureRSS = takeFlag("--measure-rss", from: &rest)
    let reportCacheBytes = takeFlag("--report-cache-bytes", from: &rest)
    let rewindTest = takeFlag("--rewind-test", from: &rest)
    // --reload-test: macOS repro for tvOS live-reload frozen-frame stall; see liveReloadTest in LiveCmd.
    let reloadTest = takeFlag("--reload-test", from: &rest)
    // --sw: TEST-ONLY force-SoftwarePlaybackHost routing for the H.264 fixture.
    let forceSW = takeFlag("--sw", from: &rest)
    // --drop-after N: close the first connection after N seconds (recoverable drop); AVIOReader reconnects.
    let dropAfter = takeDoubleFlag("--drop-after", from: &rest)
    // --discontinuity-at N: one-shot PTS/PCR forward jump after N seconds (program boundary); engine must keep the session timeline monotonic.
    let discontinuityAt = takeDoubleFlag("--discontinuity-at", from: &rest)
    // --realtime paces fixture output at ~1x wall-clock; default is as-fast-as-socket-drains.
    let realtime = takeFlag("--realtime", from: &rest)
    // The engine default is .fastZap (AE#195); --standard-join loads .standard for an A/B, and
    // --fast-zap is still accepted so older scripts keep running.
    let standardJoin = takeFlag("--standard-join", from: &rest)
    _ = takeFlag("--fast-zap", from: &rest)
    let fastZap = !standardJoin
    // --live-cushion N: LoadOptions.liveEdgeCushionSeconds.
    let liveFixtureCushion = takeDoubleFlag("--live-cushion", from: &rest)
    // --startup-grace S / --single-segment-min S: LoadOptions.liveStartupGraceSeconds and
    // liveStartupSingleSegmentMinimumSeconds, the two fastZap first-serve levers.
    let startupGrace = takeDoubleFlag("--startup-grace", from: &rest)
    let singleSegmentMinimum = takeDoubleFlag("--single-segment-min", from: &rest)
    // --preroll N: backlog seconds the paced fixture bursts before 1x pacing (default 30).
    // 0 models a strict-realtime origin with no backlog (the AE#195 slow-join case).
    let preroll = takeDoubleFlag("--preroll", from: &rest)
    // --realtime-rate X: pace at X times wall clock after the preroll (implies --realtime). 1x is
    // `--realtime`; unpaced is a burst that ENDS. Neither covers an origin that keeps running ahead
    // for the whole session, which is what makes a live edge outrun the client that tracks it.
    let realtimeRate = takeDoubleFlag("--realtime-rate", from: &rest)
    // --origin-lead N: how far ahead of the wall clock the paced origin is allowed to run, which is
    // the standing distance a raw live client ends up reading behind. A tuner or a transcode route
    // hands over seconds at a time and keeps that lead; the built-in 2 s sits exactly on the old
    // edge tolerance and hides everything either side of it (Sodalite#104 round 2).
    let originLead = takeDoubleFlag("--origin-lead", from: &rest)
    // --gen-highbitrate-seed: generate ~22 Mbps 1080p H.264 MPEG-TS seed for RSS-retention measurement.
    if takeFlag("--gen-highbitrate-seed", from: &rest) {
        let path = seed ?? "Fixtures/user/highbitrate-1080p.ts"
        exit(ensureHighBitrateSeed(path: path) ? 0 : 1)
    }
    // AE#442: --freeze-after N freezes the upstream (connection open, no bytes) after N seconds, and
    // --rewind-before-freeze N parks the playhead N seconds inside the DVR window first. Together they
    // are the reporter's shape: a viewer minutes behind live when the source dies.
    let freezeAfter = takeDoubleFlag("--freeze-after", from: &rest)
    let rewindBeforeFreeze = takeDoubleFlag("--rewind-before-freeze", from: &rest)
    // AE#446 round 2: let the frozen upstream start delivering again after N seconds, which is the
    // only way to drive the recovery-after-an-outage path (a window closed with ENDLIST re-opening).
    let unfreezeAfter = takeDoubleFlag("--unfreeze-after", from: &rest)
    // AE#442: drive the stage-2 recovery reload at N seconds instead of waiting for a real item death,
    // so where a parked live session comes back from it is measurable in one run.
    let forceRecoveryReloadAt = takeDoubleFlag("--force-recovery-reload-at", from: &rest)
    // AE#441 follow-up: --rewind-hold N parks the playhead N seconds behind the edge and HOLDS it there
    // for the rest of the run, which is the regime that separates a floor doing its job from a window
    // outrunning the reader. --freeze-after kills the source; --rewind-test samples five seconds.
    let rewindHold = takeDoubleFlag("--rewind-hold", from: &rest)
    // AE#446: force LoadOptions.liveBlockingReload. --no-blocking-reload never advertises
    // CAN-BLOCK-RELOAD, which is the arm that separates "AVPlayer stopped fetching because the
    // playlist stopped changing" from "AVPlayer stopped fetching because it is in low-latency mode".
    let noBlockingReload = takeFlag("--no-blocking-reload", from: &rest)
    // AE#446 round 4: --live-only loads with no DVR window, the shape of a client that keeps its
    // rewind outside the engine. The freeze leg then measures the only timeshift such a session can
    // have, the backlog an outage puts between the closed window's end and the source's return.
    let liveOnly = takeFlag("--live-only", from: &rest)
    // AE#454: --force-master routes the live session behind its master playlist and sets
    // LoadOptions.prepareNativeSubtitles the way a real host does (unconditionally). That pairing is
    // the device's own route, and every live leg before this ran media-direct, so nothing here had
    // ever exercised it.
    let liveForceMaster = takeFlag("--force-master", from: &rest)
    // AE#509: --start-position S loads the live session with a resume anchor, the same one
    // `load(url:startPosition:)` takes. Live callers normally pass nil, so the anchor's own live
    // handling had never been drivable from here.
    let liveStartPosition = takeDoubleFlag("--start-position", from: &rest)
    // --sliding: accepted but ignored; sliding is now unconditional for live sessions.
    _ = takeFlag("--sliding", from: &rest)
    rejectStrayFlags(rest, subcommand: "live")
    exit(runLive(seconds: seconds, seed: seed, dvrWindow: dvrWindow,
                 serveOnly: serveOnly, measureRSS: measureRSS,
                 reportCacheBytes: reportCacheBytes, rewindTest: rewindTest,
                 reloadTest: reloadTest,
                 forceSoftware: forceSW, dropAfter: dropAfter,
                 discontinuityAt: discontinuityAt, realtime: realtime || realtimeRate != nil,
                 fastZap: fastZap, liveCushion: liveFixtureCushion,
                 startupGrace: startupGrace, singleSegmentMinimum: singleSegmentMinimum,
                 pacingPreroll: preroll, pacingRate: realtimeRate,
                 originLead: originLead,
                 freezeAfter: freezeAfter, unfreezeAfter: unfreezeAfter,
                 rewindBeforeFreeze: rewindBeforeFreeze,
                 forceRecoveryReloadAt: forceRecoveryReloadAt,
                 rewindHold: rewindHold,
                 blockingReload: noBlockingReload ? false : nil,
                 liveOnly: liveOnly, forceMaster: liveForceMaster,
                 startPosition: liveStartPosition))
}

if first == "play" {
    var rest = Array(args.dropFirst(2))
    let seconds = takeDoubleFlag("--seconds", in: 0...maxRunSeconds, from: &rest) ?? 30.0
    let live = takeFlag("--live", from: &rest)
    // AE#293: the nativeRemoteHLS bypass, the path the #168 carriage watchdog and the carriage probe
    // live on. Pair with --live; without it the m3u8 goes to the raw live path, which rejects it.
    let nativeHLS = takeFlag("--native-hls", from: &rest)
    // AE#1123: LoadOptions.nativeRemoteHLSReadinessBudgetSeconds, the bypass's #334 ceiling on silence.
    let readinessBudget = takeDoubleFlag("--readiness-budget", in: 0...maxRunSeconds, from: &rest)
    // AE#495: stand in for a host that has answered `EngineTLS.serverTrustEvaluator`, which is what
    // decides whether a remote https master is relayed through the loopback origin instead of being
    // handed to AVPlayer (which asks no delegate and cannot be told about a private certificate).
    // Without it the relay had no harness at all: every run here reaches an origin the system
    // already trusts, which is the one case the relay is deliberately not used for.
    let trustAnyCertificate = takeFlag("--trust-any-certificate", from: &rest)
    // AE#1196: stand in for a host that sends its sources through a proxy of its own
    // (`EngineNetwork.proxyConfigurations`). With `--native-hls` it is also what mounts the relay
    // for an origin the system trusts, since AVPlayer cannot be given a proxy.
    let socks5Proxy = takeStringFlag("--socks5", from: &rest)
    let liveIngest = takeFlag("--live-ingest", from: &rest)
    // AE#374: the join profile a host ships, against an origin of its own rather than the built-in
    // fixture `live` carries. fastZap plus an external HLS origin is the shape a downstream player
    // actually runs, and it could not be driven from here at all: the TARGETDURATION floor comes from
    // the UPSTREAM's observed cadence, so what a fastZap start costs depends on an origin the raw-TS
    // fixture does not have.
    let playStandardJoin = takeFlag("--standard-join", from: &rest)
    _ = takeFlag("--fast-zap", from: &rest)
    let playFastZap = !playStandardJoin
    // AE#440: LoadOptions.liveJoinStartsImmediately. The join tail after the first serve, where AVPlayer
    // holds a presented frame still while it evaluates whether its cushion will sustain playback. The
    // hold does not reproduce on this harness (loopback answers at memory speed, so the evaluation
    // concludes immediately); these flags drive the OTHER end of the A/B on a device.
    //
    // On by default in the engine since 6.55.0, so this mirrors that default rather than passing a
    // literal `false` and silently making the CLI the one place the lever is off. The positive flag
    // stays accepted, since the device A/B script passes it explicitly.
    let playLiveStartImmediately = takeFlag("--live-start-immediately", from: &rest)
    let playNoLiveStartImmediately = takeFlag("--no-live-start-immediately", from: &rest)
    let liveStartImmediately = playLiveStartImmediately ? true : !playNoLiveStartImmediately
    // LoadOptions.liveEdgeCushionSeconds: how far behind the live edge the session plays.
    let liveCushion = takeDoubleFlag("--live-cushion", from: &rest)
    // AE#1168: LoadOptions.liveRebufferResumeSeconds, the engine's own end to a mid-stream live stall.
    let liveRebufferResume = takeDoubleFlag("--live-rebuffer-resume", from: &rest)
    // AE#1090: LoadOptions.liveJoinsAtPlaylistStart, "start from the beginning" on a recording in
    // progress. Pair with `hlsfixture --recording-backlog N`.
    let liveJoinAtStart = takeFlag("--live-join-at-start", from: &rest)
    let dvrWindow = takeDoubleFlag("--dvr-window", from: &rest)
    let subsPick = takeStringFlag("--subs", from: &rest)
    let hostCalls = takeStringFlag("--host-calls", from: &rest).map { $0.split(separator: ",").map(String.init) } ?? []
    // Both drills seek at tick 8, so together each one's verdict would depend on the other's seeks.
    if hostCalls.contains("rescrub"), hostCalls.contains("overlapseek") {
        print("ERROR: --host-calls rescrub and overlapseek both seek at t=8; run them separately")
        exit(64)
    }
    let audioStats = takeFlag("--audio-stats", from: &rest)
    let frameTap = takeFlag("--frame-tap", from: &rest)
    // AE#1100: answers `liveReopenURL` by rewriting this query parameter to a fresh value per reopen,
    // the way a host mints a new HDHomeRun SessionID.
    let liveReopenParameter = takeStringFlag("--live-reopen-param", from: &rest)
    let seekEvery = takeDoubleFlag("--seek-every", from: &rest)
    // #240: absolute far-seek targets, cycled one per --seek-every tick (e.g. 600,30,302,640).
    let seekPattern = takeStringFlag("--seek-pattern", from: &rest)
        .map { $0.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) } } ?? []
    // #362: stop seeking after N seeks, so a run can be a BURST and then play. The reported
    // shape needs both halves: the burst leaves the store in the state under test, and only the
    // playing half shows what the overlay carries through it.
    let seekCount = takeIntFlag("--seek-count", from: &rest)
    // AE#1128: the first seek may come before the producer has a measured march rate, which only a
    // seek in the first seconds of playback reaches. Seeks fire past this tick (default 10).
    let seekAfter = takeIntFlag("--seek-after", from: &rest)
    let mallocCensus = takeFlag("--malloc-census", from: &rest)
    let playForceSW = takeFlag("--sw", from: &rest)
    let playSoftwareEscalation = !takeFlag("--no-sw-escalation", from: &rest)
    // AE#493: `LoadOptions.panelPresentsDolbyVision`, the host assertion. macOS has no per-mode display
    // capability API, so DV is unclaimable from inside the engine and a Mac run routes every DV source
    // as its HDR10 base layer until the host says otherwise.
    let playAssertDV = takeFlag("--assert-dv", from: &rest)
    // `LoadOptions.dolbyVisionHandling = .baseLayerOnly`: the base layer of a Dolby Vision source, the
    // Dolby Vision left out of the container. The harness for a record the bitstream contradicts.
    // AE#1157: `--dv-base-layer-p7` is the same, for a Profile 7 source only.
    let playDVBaseLayerP7 = takeFlag("--dv-base-layer-p7", from: &rest)
    let playDVBaseLayer = takeFlag("--dv-base-layer", from: &rest)
    if playDVBaseLayer && playDVBaseLayerP7 {
        print("ERROR: --dv-base-layer and --dv-base-layer-p7 exclude each other")
        exit(64)
    }
    let playDVHandling: DolbyVisionHandling = playDVBaseLayer
        ? .baseLayerOnly : (playDVBaseLayerP7 ? .baseLayerOnlyForProfile7 : .automatic)
    // `LoadOptions.convertsHDR10PlusToDolbyVision`: an HDR10+ source as Dolby Vision on a DV display.
    let playHDR10PlusDV = takeFlag("--hdr10plus-dv", from: &rest)
    // AE#560: record the live source to a file from the session's existing connection.
    let playRecord = takeStringFlag("--record", from: &rest).map { URL(fileURLWithPath: $0) }
    // AE#1257: with --record, start the recording this many seconds behind the playhead.
    let playRecordBehind = takeStringFlag("--record-behind", from: &rest).flatMap(Double.init)
    // Dolby Vision Profile 7 FEL dual-layer decoding, opt-in like the engine's own
    // `preferDualLayerDolbyVision` (default false): `--fel` turns it on, so a plain `play` runs the
    // route a host gets by default.
    let playFel = takeFlag("--fel", from: &rest)
    let playPreferDualLayerDV = playFel
    // `LoadOptions.dualLayerRoute`: `--fel-output` composes the FEL on AVPlayer's own frames instead of the
    // software host's (needs --fel).
    let playFelOutput = takeFlag("--fel-output", from: &rest)
    // #846: `LoadOptions.upscalesLowResolutionVideo`, off by default as in the engine.
    // AE#1039: `LoadOptions.upscaleScaler = .lineArt`; implies --upscale.
    // AE#1317: `LoadOptions.lineArt` as `MODE[,SIZE]` (restore, restoreSoft, denoise, upscaleOnly; small,
    // medium, large); implies --line-art.
    var playLineArtSettings = LineArtSettings()
    let lineArtSpec = takeStringFlag("--line-art-preset", from: &rest)
    if let spec = lineArtSpec {
        guard let settings = LineArtSettings(aetherctlSpec: spec) else {
            print("ERROR: --line-art-preset takes restore, restoreSoft, denoise or upscaleOnly, then optionally "
                  + ",small, ,medium or ,large; got '\(spec)'")
            exit(64)
        }
        playLineArtSettings = settings
    }
    let playLineArt = takeFlag("--line-art", from: &rest) || lineArtSpec != nil
    let playUpscale = takeFlag("--upscale", from: &rest) || playLineArt
    // `LoadOptions.upscalesFullHDVideo`: Lanczos for 1080p sources, off by default as in the engine.
    let playUpscaleFullHD = takeFlag("--upscale-fullhd", from: &rest)
    // `LoadOptions.ewaLanczos`: EWA in place of the separable Lanczos-3, as
    // `FILTER[,antiring=X][,sigmoid]` with libplacebo's filter names.
    var playEWALanczos: EWALanczosSettings?
    if let spec = takeStringFlag("--ewa-lanczos", from: &rest) {
        guard let settings = EWALanczosSettings(aetherctlSpec: spec) else {
            print("ERROR: --ewa-lanczos takes ewa_lanczos, ewa_lanczossharp or ewa_lanczos4sharpest, then "
                  + "optionally ,antiring=0..1 and ,sigmoid; got '\(spec)'")
            exit(64)
        }
        playEWALanczos = settings
    }
    // #957: `LoadOptions.videoProcessing` with this target peak; off by default as in the engine.
    var playVideoProcessing: VideoProcessingOptions?
    if let spec = takeStringFlag("--tone-map", from: &rest) {
        guard let nits = Double(spec), nits.isFinite, nits > 0 else {
            print("ERROR: --tone-map takes a target peak in nit above 0, got '\(spec)'")
            exit(64)
        }
        playVideoProcessing = VideoProcessingOptions(targetPeakNits: nits)
    }
    let playSurfaceFlag = takeFlag("--surface", from: &rest)
    let playWindowFlag = takeFlag("--window", from: &rest)
    let playAttachSurface = playSurfaceFlag || playWindowFlag
    // `--cycle-el <seconds>`: flip the FEL residual off and on every N seconds (starting with full FEL), so a
    // `--surface` window shows MEL-equivalent output (base layer + RPU mapping) against the full result.
    if let spec = takeStringFlag("--cycle-el", from: &rest) {
        guard let period = Double(spec), period.isFinite, period >= 0.1 else {
            print("ERROR: --cycle-el takes a period of at least 0.1 seconds, got '\(spec)'")
            exit(64)
        }
        #if !DualLayerDolbyVision
        print("ERROR: --cycle-el needs the DualLayerDolbyVision trait (swift build --traits DualLayerDolbyVision)")
        exit(64)
        #else
        if !playFel {
            print("[aetherctl] note: --cycle-el only changes a session on the dual-layer route; add --fel")
        }
        let t = Thread {
            var on = true
            func announce() {
                let name = on ? "FEL (full)" : "MEL (no residual)"
                print("[aetherctl] cycle-el: \(name)")
                DispatchQueue.main.async { NotificationCenter.default.post(name: Notification.Name("aetherctl.elmode"), object: name) }
            }
            announce()
            while true {
                Thread.sleep(forTimeInterval: period)
                on.toggle()
                AetherEngine.felResidualEnabled = on
                announce()
            }
        }
        t.start()
        #endif
    }
    // `--dv-pin <spec>`: arm the Dolby Vision pin test (DEBUG builds), same grammar `dvsurvey` prints.
    if let spec = takeStringFlag("--dv-pin", from: &rest) {
        #if !DualLayerDolbyVision
        print("ERROR: --dv-pin needs the DualLayerDolbyVision trait (swift build --traits DualLayerDolbyVision)")
        exit(64)
        #elseif DEBUG
        guard AetherEngine.armDolbyVisionPinTest(spec) else {
            print("ERROR: --dv-pin '\(spec)' carries no capture rule (e.g. 'darkest:240,period:2')")
            exit(64)
        }
        #else
        print("ERROR: --dv-pin needs a DEBUG build of aetherctl")
        exit(64)
        #endif
    }
    // AE#492: `LoadOptions.deinterlaceFieldRate`. `send_field` (the default) emits one frame per
    // FIELD, so a 29.97i source hands the layer 59.94 frames per second against 23.976 for a
    // progressive one. That is the confound in every per-seek drop count taken across the two, and
    // `--deinterlace-field-rate frame` is the A/B that separates the rate from the path.
    let playFieldRateSpec = takeStringFlag("--deinterlace-field-rate", from: &rest)
    let playFieldRate: DeinterlaceFieldRate
    if let playFieldRateSpec {
        guard let parsed = DeinterlaceFieldRate(rawValue: playFieldRateSpec) else {
            print("ERROR: --deinterlace-field-rate takes field|frame, got '\(playFieldRateSpec)'")
            exit(64)
        }
        playFieldRate = parsed
    } else {
        playFieldRate = .field
    }
    // AE#1230: `LoadOptions.deinterlaceDecomb`, bwdecomb_videotoolbox in bwdif_videotoolbox's place.
    let playDecomb = takeFlag("--deinterlace-decomb", from: &rest)
    // #853: `LoadOptions.inverseTelecine`. `.auto` samples interlaced NTSC-rate sources at load and matches
    // fields on film; `off` is the deinterlacer alone; `force` matches fields whatever the sample says.
    let playInverseTelecineSpec = takeStringFlag("--inverse-telecine", from: &rest)
    let playInverseTelecine: InverseTelecineMode
    if let playInverseTelecineSpec {
        guard let parsed = InverseTelecineMode(rawValue: playInverseTelecineSpec) else {
            print("ERROR: --inverse-telecine takes auto|off|force, got '\(playInverseTelecineSpec)'")
            exit(64)
        }
        playInverseTelecine = parsed
    } else {
        playInverseTelecine = .auto
    }
    // AE#462: force the audio pipeline to fail so the video-only drop is observable end to end.
    // There is no fixture for it: the drop needs a codec this build has no decoder for (AC-4 is the
    // realistic one), and a threshold that plausible is worth less than the real published value.
    if takeFlag("--drop-audio", from: &rest) {
        AetherEngine.setForceAudioPipelineFailureForTesting(true)
        print("[aetherctl] TEST-ONLY: audio pipeline forced to fail (AE#462 video-only drop)")
    }
    let censusThresholdMB = takeIntFlag("--census-threshold-mb", from: &rest)
    let censusHz = takeDoubleFlag("--census-hz", from: &rest)
    // Slow-CDN simulation, same hook as `serve` / `seektest`: a local file lets the producer race
    // minutes ahead, which is the one regime where producer scheduling cannot matter (AE#286).
    let playThrottleKbps = takeIntFlag("--throttle-kbps", from: &rest)
    // Resume anchor, the same one load(startPosition:) takes. AE#287 needs it: the reporter's hard
    // park only reproduces when a rebuilt session opens exactly at the video-exhaustion boundary.
    let playStartPosition = takeDoubleFlag("--start-position", from: &rest)
    // Sequential-origin declaration (LoadOptions.sequentialOrigin): fake-range archives get one
    // unranged GET and no ranged probes; pair with --declared-duration on VOD because the tail
    // duration estimate is skipped along with the other ranged reads.
    let sequentialOrigin = takeFlag("--sequential-origin", from: &rest)
    // #377: LoadOptions.maxConcurrentSourceRequests. Caps how many requests the reader may have
    // open against the origin at once across every path it fetches on. `1` also switches off the
    // speculative parallel paths. This is the knob for reproducing a connection-metered CDN.
    let maxConcurrentRequests = takeIntFlag("--max-concurrent-requests", from: &rest)
    // #377: LoadOptions.heldSourceConnection. The reader asks the origin once and pulls the file
    // over that one connection, instead of ending at the window high water and asking again every
    // drain cycle. This is the knob for an origin that refuses new requests in windows: run it
    // against one and count the ranges in its own log, or read `conn start ... held` here.
    let heldConnection = takeFlag("--held-connection", from: &rest)
    // LoadOptions.progressiveSegmentDelivery, on by default since AE#1129. --no-progressive-segments
    // is the other arm of an A/B against a throttled origin; --progressive-segments stays accepted
    // so older recipes still parse.
    if takeFlag("--progressive-segments", from: &rest) {
        print("NOTE: --progressive-segments is the default now; --no-progressive-segments is the other arm")
    }
    let progressiveSegments = !takeFlag("--no-progressive-segments", from: &rest)
    // AE#1109: the opt-in whole-source prefetch, which is what leaves a resident band behind a
    // resume for a backward seek to restart under.
    PlayCacheOverrides.forwardBufferSegments = takeIntFlag("--forward-buffer-segments", from: &rest)
    PlayCacheOverrides.sessionCacheByteBudget = takeIntFlag("--session-cache-mb", from: &rest).map { $0 << 20 }
    PlayStartOverrides.vodSegmentDuration = takeDoubleFlag("--vod-segment-duration", from: &rest)
    PlayStartOverrides.vodStartsPromptly = takeFlag("--vod-starts-promptly", from: &rest)
    PlayStartOverrides.sourceTailPrefetchBytes = takeIntFlag("--tail-prefetch-kb", in: 0...1_048_576, from: &rest)
        .map { $0 << 10 }
    PlayStartOverrides.boundsResumedHeadFetch = takeFlag("--bound-resumed-head", from: &rest)
    // LoadOptions.sharesSourceBytes: every reader shares the session's fetched bytes. The tick's
    // bytes= field and the end summary count what each reader fetched and read from the store.
    PlayStartOverrides.prefersHLSIngest = takeFlag("--hls-ingest", from: &rest)
    PlayStartOverrides.hlsIngestTimestampOrigin = takeDoubleFlag("--hls-ingest-origin", from: &rest)
    PlayStartOverrides.sharesSourceBytes = takeFlag("--shares-source-bytes", from: &rest)
    PlayStartOverrides.sourceByteStoreMemoryBytes = takeIntFlag("--source-store-mb", in: 4...4096, from: &rest)
        .map { $0 << 20 }
    // #731: TrueHD Atmos or DTS:X rendered into a bed as APAC; the 1 Hz line then reports its objects.
    let playObjectAudio = objectAudioRendering(
        takeStringFlag("--atmos-bed", from: &rest), format: takeStringFlag("--bed-format", from: &rest))
    // AE#1060: TrueHD Atmos renders, DTS keeps the 7.1 channel bridge.
    let playRendersDTSX = !takeFlag("--no-dtsx-objects", from: &rest)
    let declaredDuration = takeDoubleFlag("--declared-duration", from: &rest)
    // #311: install the software frame-time observer and read the presentation timebase, so the
    // per-frame boundaries and the clock a host would pace an overlay against are both observable.
    let frameTimes = takeFlag("--frame-times", from: &rest)
    let presentTimes = takeFlag("--present-times", from: &rest)
    // AE#684: print the loopback URL of every native item, so its init and segments can be fetched.
    let servedURL = takeFlag("--served-url", from: &rest)
    let pictureProbe = takeFlag("--picture-probe", from: &rest)
    let nativeVideoFrameDiagnostics = takeFlag("--native-video-frame-diagnostics", from: &rest)
    let nativeVideoFrameRecovery = takeFlag("--native-video-frame-recovery", from: &rest)
    // AE#534: the source axis's origin, for a container whose timeline does not start at zero.
    // The picture states a frame index, which an -output_ts_offset remux does not move.
    let pictureOrigin = takeDoubleFlag("--picture-origin", from: &rest) ?? 0
    // #316: declare sidecar subtitles at load, the LoadOptions.externalSubtitles a host passes.
    // Comma-separated `lang=path-or-url` entries, e.g. --sidecar en=/tmp/en.srt,de=/tmp/de.srt.
    // On the nativeRemoteHLS bypass this is what makes the engine stand up its rewritten master.
    let sidecars: [ExternalSubtitleTrack] = (takeStringFlag("--sidecar", from: &rest) ?? "")
        .split(separator: ",").compactMap { entry in
            let parts = entry.split(separator: "=", maxSplits: 1).map(String.init)
            let (language, path) = parts.count == 2 ? (parts[0], parts[1]) : (nil, parts[0])
            let url = parseSourceURL(path)
            return ExternalSubtitleTrack(
                url: url,
                name: language.map { $0.uppercased() } ?? url.deletingPathExtension().lastPathComponent,
                language: language)
        }
    // #337: a host's post-play audio pick, `index[@ms]` (default 20 ms, the field case). Selecting a
    // stream whose first packet sits past the renderer's fill point is what wedges the rebuilt
    // session, so the delay has to be short enough that the rebuild still resumes at 0.
    let audioSwitch: AudioSwitchRequest? = takeStringFlag("--switch-audio", from: &rest).flatMap { spec in
        let parts = spec.split(separator: "@", maxSplits: 1).map(String.init)
        guard let index = Int(parts[0]) else {
            print("ERROR: --switch-audio takes <index>[@ms], got '\(spec)'")
            exit(64)
        }
        return AudioSwitchRequest(index: index,
                                  delayMilliseconds: parts.count == 2 ? (Int(parts[1]) ?? 20) : 20)
    }
    let teletextPage = takeIntFlag("--teletext-page", from: &rest)
    // LoadOptions.embeddedClosedCaptionPreference: which caption format is read from A/53 data in the video.
    let closedCaptionValues: [String: EmbeddedClosedCaptionPreference] = ["608": .prefer608, "708": .prefer708, "both": .both]
    let closedCaptions: EmbeddedClosedCaptionPreference? = takeStringFlag("--cc", from: &rest).map { value in
        guard let preference = closedCaptionValues[value.lowercased()] else {
            FileHandle.standardError.write(Data("--cc takes 608, 708 or both\n".utf8))
            exit(64)
        }
        return preference
    }
    // AE#1031: the two directions can be set apart; a direction left out keeps the offset reach.
    let subtitleReach = SubtitleReachRequest(
        offset: takeDoubleFlag("--subtitle-offset-reach", in: 0...600, from: &rest),
        delay: takeDoubleFlag("--subtitle-delay-reach", in: 0...600, from: &rest),
        advance: takeDoubleFlag("--subtitle-advance-reach", in: 0...600, from: &rest))
    // #364: `<page|auto>[@ms]`. The default delay is 20 s, not the audio switch's 20 ms: this one has
    // to land on a channel that is already showing a teletext track, else the run proves nothing the
    // load option did not already prove.
    let teletextSwitch: TeletextPageSwitchRequest? = takeStringFlag("--switch-teletext-page", from: &rest).flatMap { spec in
        let parts = spec.split(separator: "@", maxSplits: 1).map(String.init)
        let page: Int?
        if parts[0].lowercased() == "auto" {
            page = nil
        } else if let parsed = Int(parts[0]) {
            page = parsed
        } else {
            print("ERROR: --switch-teletext-page takes <page|auto>[@ms], got '\(spec)'")
            exit(64)
        }
        return TeletextPageSwitchRequest(page: page,
                                        delayMilliseconds: parts.count == 2 ? (Int(parts[1]) ?? 20_000) : 20_000)
    }
    // AE#464: `--audio-delay <ms>` is the load option, `--switch-audio-delay <ms>[@ms]` is the
    // runtime setter. Same 20 s default as the teletext switch and for the same reason: it has to
    // land on a session that is playing, or it only re-proves the load option.
    let audioDelayMs = takeIntFlag("--audio-delay", from: &rest) ?? 0
    // Round 2: repeatable, so a run can press the stepper more than once. The `@ms` suffixes are
    // what put two presses inside one runloop turn.
    var audioDelaySwitches: [AudioDelaySwitchRequest] = []
    while let spec = takeStringFlag("--switch-audio-delay", from: &rest) {
        let parts = spec.split(separator: "@", maxSplits: 1).map(String.init)
        guard let ms = Int(parts[0]) else {
            print("ERROR: --switch-audio-delay takes <ms>[@ms], got '\(spec)'")
            exit(64)
        }
        audioDelaySwitches.append(AudioDelaySwitchRequest(
            milliseconds: ms,
            delayMilliseconds: parts.count == 2 ? (Int(parts[1]) ?? 20_000) : 20_000))
    }
    // AE#923: `--audio-shaping <spec>` is the load option, `--switch-audio-shaping <spec>[@ms]` the
    // runtime setter. A spec is `off` or a comma list of `ch=N`, `dialogue=DB`, `night`, `gain=DB`,
    // `loudness=LUFS`, `lfe=DB`, `binaural`.
    var audioShaping = AudioShaping()
    if let spec = takeStringFlag("--audio-shaping", from: &rest) {
        guard let parsed = parseAudioShapingSpec(spec) else {
            print("ERROR: --audio-shaping takes off or ch=N,dialogue=DB,night,gain=DB,loudness=LUFS,lfe=DB,binaural; got '\(spec)'")
            exit(64)
        }
        audioShaping = parsed
    }
    var audioShapingSwitches: [AudioShapingSwitchRequest] = []
    while let spec = takeStringFlag("--switch-audio-shaping", from: &rest) {
        let parts = spec.split(separator: "@", maxSplits: 1).map(String.init)
        guard let parsed = parseAudioShapingSpec(parts[0]) else {
            print("ERROR: --switch-audio-shaping takes <spec>[@ms], got '\(spec)'")
            exit(64)
        }
        audioShapingSwitches.append(AudioShapingSwitchRequest(
            shaping: parsed, delayMilliseconds: parts.count == 2 ? (Int(parts[1]) ?? 20_000) : 20_000))
    }
    // AE#464 round 2: mount with `autoplay = false`, the shape of a host that owns transport.
    let pausedMount = takeFlag("--paused", from: &rest)
    // LoadOptions.timelineOrigin: the HLS URL shows the item from this second on (implies nativeRemoteHLS).
    let timelineOrigin = takeDoubleFlag("--timeline-origin", from: &rest)
    // AE#587: LoadOptions.preserveASSMarkup, documented as ASS/SSA only. The report that it leaks
    // into SubRip could only be argued from the source because no harness set the flag at all.
    let preserveASSMarkup = takeFlag("--preserve-ass-markup", from: &rest)
    // AE#956: LoadOptions.skipsContainerAttachments. Pair it with a throttled origin and an MKV that
    // carries fonts to see the open stop paying for them.
    let skipAttachments = takeFlag("--skip-attachments", from: &rest)
    // AE#1129: LoadOptions.readsContainerAttachmentsAtOpen, the read at open the default moved behind
    // the first frame. The FONTS line says when `fontAttachments` filled, against FIRSTFRAME.
    let attachmentsAtOpen = takeFlag("--attachments-at-open", from: &rest)
    // AE#1202: LoadOptions.readsContainerAttachmentsAtFirstFrame, the side read without the cushion wait.
    let attachmentsAtFirstFrame = takeFlag("--attachments-at-first-frame", from: &rest)
    // AE#682: LoadOptions.serveIFramePlaylist on a full session, where the still ladder runs and
    // fills the rendition ahead of AVKit (`[StillLadder] reading through the I-frame rendition`).
    let playServesIFrames = takeFlag("--iframes", from: &rest)
    // AE#1114: LoadOptions.recognizesBitmapSubtitleText; the cue log prints a TEXT line per read.
    let playBitmapText = takeFlag("--bitmap-text", from: &rest)
    // #460: `--reload-applying <key>=<value>`, repeatable, with one shared delay. The delay is a
    // separate flag rather than teletext's `@ms` suffix because a header value can carry an `@`.
    // Default +20 s for the same reason the teletext switch uses it: the correction has to land on
    // a session that is already playing.
    var optionChanges: [LoadOptionChange] = []
    while let spec = takeStringFlag("--reload-applying", from: &rest) {
        guard let eq = spec.firstIndex(of: "=") else {
            print("ERROR: --reload-applying expects <key>=<value>, got '\(spec)'")
            exit(64)
        }
        let key = String(spec[..<eq]).trimmingCharacters(in: .whitespaces)
        let value = String(spec[spec.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        if key.hasPrefix("header.") {
            optionChanges.append(.header(name: String(key.dropFirst("header.".count)), value: value))
        } else if key == "audio-bridge" {
            guard let mode = AudioBridgeMode(rawValue: value) else {
                print("ERROR: --reload-applying audio-bridge takes \(AudioBridgeMode.allCases.map(\.rawValue).joined(separator: "|")), got '\(value)'")
                exit(64)
            }
            optionChanges.append(.audioBridgeMode(mode))
        } else if key == "preferred-audio" {
            optionChanges.append(.preferredAudioLanguages(
                value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }))
        } else if key == "decode-path" {
            guard let path = DecodePath(rawValue: value) else {
                print("ERROR: --reload-applying decode-path takes \(DecodePath.allCases.map(\.rawValue).joined(separator: "|")), got '\(value)'")
                exit(64)
            }
            optionChanges.append(.decodePath(path))
        } else if key == "untagged-color" {
            let colors: [String: UntaggedVideoColor] = ["standard": .standard, "hdr10": .hdr10, "hlg": .hlg]
            guard let color = colors[value] else {
                print("ERROR: --reload-applying untagged-color takes standard|hdr10|hlg, got '\(value)'")
                exit(64)
            }
            optionChanges.append(.untaggedVideoColor(color))
        } else if key == "dolby-vision" {
            guard let handling = DolbyVisionHandling(rawValue: value) else {
                print("ERROR: --reload-applying dolby-vision takes \(DolbyVisionHandling.allCases.map(\.rawValue).joined(separator: "|")), got '\(value)'")
                exit(64)
            }
            optionChanges.append(.dolbyVisionHandling(handling))
        } else if key == "prefer-dual-layer-dv" || key == "fel-mode" {
            guard let flag = Bool(value) else {
                print("ERROR: --reload-applying \(key) takes true|false, got '\(value)'")
                exit(64)
            }
            optionChanges.append(.preferDualLayerDolbyVision(flag))
        } else if key == "is-live" {
            guard let flag = Bool(value) else {
                print("ERROR: --reload-applying is-live takes true|false, got '\(value)'")
                exit(64)
            }
            optionChanges.append(.isLive(flag))
        } else if key == "autoplay" {
            guard let flag = Bool(value) else {
                print("ERROR: --reload-applying autoplay takes true|false, got '\(value)'")
                exit(64)
            }
            optionChanges.append(.autoplay(flag))
        } else if key == "cc" {
            guard let preference = closedCaptionValues[value.lowercased()] else {
                print("ERROR: --reload-applying cc takes 608|708|both, got '\(value)'")
                exit(64)
            }
            optionChanges.append(.closedCaptions(preference))
        } else {
            print("ERROR: --reload-applying key '\(key)' is not one of header.<Name>, audio-bridge, preferred-audio, decode-path, dolby-vision, prefer-dual-layer-dv, fel-mode, is-live, autoplay, cc")
            exit(64)
        }
    }
    let optionCorrectionDelay = takeIntFlag("--reload-applying-at", from: &rest) ?? 20_000
    let optionCorrection: LoadOptionCorrectionRequest? = optionChanges.isEmpty
        ? nil
        : LoadOptionCorrectionRequest(changes: optionChanges, delayMilliseconds: optionCorrectionDelay)
    // AE#363: LoadOptions.httpHeaders, repeatable as `--header "Name: Value"`. Header-enforcing
    // origins (IPTV STB profiles, Referer-locked CDNs) had no CLI harness at all, so neither the
    // AVPlayer bypass nor the ingest reader could be driven against one from here.
    var playHeaders: [String: String] = [:]
    while let spec = takeStringFlag("--header", from: &rest) {
        guard let colon = spec.firstIndex(of: ":") else {
            print("ERROR: --header expects \"Name: Value\", got '\(spec)'")
            exit(64)
        }
        playHeaders[String(spec[..<colon]).trimmingCharacters(in: .whitespaces)] =
            String(spec[spec.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
    }
    // AE#1180: LoadOptions.decryption, repeatable as `--decryption-key [KID:]KEY` (32 hex digits each).
    // Without a key ID it is the default key.
    func hexData(_ text: Substring) -> Data? {
        guard text.count.isMultiple(of: 2) else { return nil }
        var bytes = Data()
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }
    var playDefaultKey: Data?
    var playKeysByKeyID: [Data: Data] = [:]
    while let spec = takeStringFlag("--decryption-key", from: &rest) {
        let parts = spec.split(separator: ":", omittingEmptySubsequences: false).map(hexData)
        switch (parts.count, parts.first ?? nil, parts.last ?? nil) {
        case (1, let key?, _): playDefaultKey = key
        case (2, let keyID?, let key?): playKeysByKeyID[keyID] = key
        default:
            print("ERROR: --decryption-key expects KEY or KID:KEY in hex")
            exit(64)
        }
    }
    let playDecryption: ClearKeyDecryption?
    if playDefaultKey == nil, playKeysByKeyID.isEmpty {
        playDecryption = nil
    } else if let keys = ClearKeyDecryption(defaultKey: playDefaultKey, keysByKeyID: playKeysByKeyID) {
        playDecryption = keys
    } else {
        print("ERROR: --decryption-key: every key and key ID is 16 bytes (32 hex digits)")
        exit(64)
    }
    // AE#551: warm the source before loading it, which is what a host does for the next episode.
    // Bare `--prewarm` takes the engine's default budget, `--prewarm-bytes N` names one. Measuring
    // this needs a real origin: against loopback the round trip it removes costs nothing to begin
    // with, which is the trap #281 was built out of.
    let prewarmRequested = takeFlag("--prewarm", from: &rest)
    let prewarmBytes = takeIntFlag("--prewarm-bytes", from: &rest)
    let prewarmStart = takeFlag("--prewarm-start", from: &rest)
    rejectStrayFlags(rest, subcommand: "play")
    if let playThrottleKbps {
        AetherEngine.setSourceThrottleKbpsForTesting(playThrottleKbps)
        print("[aetherctl] source throttle: \(playThrottleKbps) kbit/s (slow-CDN simulation)")
    }
    guard let urlArg = rest.first else {
        print("ERROR: play requires a <url> argument")
        print("")
        printUsage()
        exit(64)
    }
    if trustAnyCertificate {
        // The blunt answer the engine documents, which is the one a harness wants: every origin.
        EngineTLS.serverTrustEvaluator = { _ in true }
        print("[aetherctl] AE#495: accepting any server certificate for this run")
    }
    if let socks5Proxy {
        guard let configuration = socks5ProxyConfiguration(socks5Proxy) else {
            print("ERROR: --socks5 takes HOST:PORT, got \(socks5Proxy)")
            exit(64)
        }
        EngineNetwork.proxyConfigurations = [configuration]
        print("[aetherctl] AE#1196: every engine request goes through the SOCKS5 proxy at \(socks5Proxy)")
    }
    if prewarmRequested || prewarmBytes != nil || prewarmStart {
        let target = parseSourceURL(urlArg)
        let budget = prewarmBytes ?? AetherEngine.defaultPrewarmByteBudget
        let started = Date()
        let done = DispatchSemaphore(value: 0)
        // Detached, not `Task {}`: top-level code is MainActor-isolated under the Swift 6 language
        // mode, so an inheriting task enqueues on the main actor that `done.wait()` is blocking,
        // and the warm never starts. That deadlock is why this flag measured nothing (#551).
        Task.detached {
            let report = await AetherEngine.prewarm(url: target, httpHeaders: playHeaders,
                                                    byteBudget: budget,
                                                    startPosition: prewarmStart ? playStartPosition : nil,
                                                    vodSegmentDuration: PlayStartOverrides.vodSegmentDuration)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            if let declined = report.declined {
                print("[aetherctl] prewarm declined after \(ms)ms: \(declined)")
            } else {
                print("[aetherctl] prewarm retained \(report.retainedBytes)B of "
                      + "\(report.contentLength.map(String.init) ?? "?")B in \(ms)ms"
                      + (prewarmStart ? ", \(report.startPositionBytes)B of it at the start position" : ""))
            }
            done.signal()
        }
        done.wait()
    }
    exit(runPlay(url: parseSourceURL(urlArg), seconds: seconds, live: live, nativeHLS: nativeHLS, liveIngest: liveIngest, fastZap: playFastZap, liveStartImmediately: liveStartImmediately, liveRebufferResume: liveRebufferResume, liveCushion: liveCushion, liveJoinAtStart: liveJoinAtStart, dvrWindow: dvrWindow, subsPick: subsPick, hostCalls: hostCalls, audioStats: audioStats, frameTap: frameTap, liveReopenParameter: liveReopenParameter, seekEvery: seekEvery, seekPattern: seekPattern, seekCount: seekCount, seekAfter: seekAfter, startPosition: playStartPosition, mallocCensus: mallocCensus, forceSoftware: playForceSW, softwareEscalation: playSoftwareEscalation,
                 censusThresholdMB: censusThresholdMB, censusHz: censusHz, frameTimes: frameTimes, presentTimes: presentTimes, servedURL: servedURL, pictureProbe: pictureProbe, pictureOrigin: pictureOrigin, nativeVideoFrameDiagnostics: nativeVideoFrameDiagnostics, nativeVideoFrameRecovery: nativeVideoFrameRecovery, sidecars: sidecars,
                 audioSwitch: audioSwitch,
                 teletextPage: teletextPage, closedCaptions: closedCaptions, teletextSwitch: teletextSwitch,
                 subtitleReach: subtitleReach,
                 audioDelayMs: audioDelayMs, audioDelaySwitches: audioDelaySwitches,
                 audioShaping: audioShaping, audioShapingSwitches: audioShapingSwitches,
                 pausedMount: pausedMount,
                 optionCorrection: optionCorrection,
                 sequentialOrigin: sequentialOrigin, maxConcurrentRequests: maxConcurrentRequests,
                 heldConnection: heldConnection,
                 progressiveSegments: progressiveSegments,
                 objectAudioRendering: playObjectAudio,
                 rendersDTSX: playRendersDTSX,
                 declaredDuration: declaredDuration,
                 httpHeaders: playHeaders,
                 decryption: playDecryption,
                 deinterlaceFieldRate: playFieldRate,
                 deinterlaceDecomb: playDecomb,
                 inverseTelecine: playInverseTelecine,
                 assertDolbyVision: playAssertDV,
                 preserveASSMarkup: preserveASSMarkup,
                 skipAttachments: skipAttachments,
                 attachmentsAtOpen: attachmentsAtOpen,
                 attachmentsAtFirstFrame: attachmentsAtFirstFrame,
                 serveIFrames: playServesIFrames,
                 bitmapText: playBitmapText,
                 dolbyVisionHandling: playDVHandling,
                 convertsHDR10PlusToDolbyVision: playHDR10PlusDV,
                 preferDualLayerDolbyVision: playPreferDualLayerDV,
                 dualLayerRoute: playFelOutput ? .avPlayerOutput : .softwareHost,
                 upscalesLowResolutionVideo: playUpscale,
                 upscaleScaler: playLineArt ? .lineArt : .automatic,
                 upscalesFullHDVideo: playUpscaleFullHD,
                 ewaLanczos: playEWALanczos,
                 lineArt: playLineArtSettings,
                 videoProcessing: playVideoProcessing,
                 attachSurface: playAttachSurface,
                 record: playRecord,
                 recordBehind: playRecordBehind,
                 readinessBudget: readinessBudget, timelineOrigin: timelineOrigin))
}

if ["probe", "serve", "validate", "swdecode", "extract", "audio", "customio"].contains(first) {
    var rest = Array(args.dropFirst(2))
    let noDV = takeFlag("--no-dv", from: &rest)
    // AE#455: opt-in P8.1-as-P5 routing, which only has an effect alongside --no-dv.
    let forceDV = takeFlag("--force-dv", from: &rest)
    // The base layer of a Dolby Vision source, the Dolby Vision left out of the container.
    let dvHandling: DolbyVisionHandling = takeFlag("--dv-base-layer", from: &rest) ? .baseLayerOnly : .automatic
    let hdr10PlusDV = takeFlag("--hdr10plus-dv", from: &rest)
    let framesOverride = takeIntFlag("--frames", from: &rest)
    let atSeconds = takeDoubleFlag("--at", from: &rest) ?? 60.0
    let extractLoops = takeIntFlag("--loops", from: &rest) ?? 1
    let extractWidth = takeIntFlag("--width", from: &rest) ?? 320
    let previewMode = takeFlag("--preview", from: &rest)
    let snapshotMode = takeFlag("--snapshot", from: &rest)
    // The opt-in detail passes of `AetherEngine.probe(url:detecting:)`, so both are observable from the CLI
    // instead of only through a host. Each costs reads past find_stream_info; the bare `probe` does neither.
    var probeDetail: ProbeDetail = []
    if takeFlag("--detect-hdr10plus", from: &rest) { probeDetail.insert(.hdr10Plus) }
    if takeFlag("--detect-hdr-vivid", from: &rest) { probeDetail.insert(.hdrVivid) }
    if takeFlag("--detect-dv-el", from: &rest) { probeDetail.insert(.dolbyVisionEnhancementLayer) }
    if takeFlag("--detect-atmos", from: &rest) { probeDetail.insert(.atmos) }
    let inMemory = takeFlag("--memory", from: &rest)
    let forwardOnly = takeFlag("--forward-only", from: &rest)
    let customAudioIndex = takeIntFlag("--audio-index", from: &rest).map(Int32.init)
    // `--title N`: probe a disc title other than the main one (AE#1172).
    let probeTitleID = takeIntFlag("--title", from: &rest)
    if probeTitleID != nil, first != "probe" {
        print("ERROR: --title applies to probe only")
        exit(64)
    }
    // `--playlist 00800.mpls`: probe a Blu-ray title by its playlist file (AE#1171).
    let probePlaylist = takeStringFlag("--playlist", from: &rest)
    if probePlaylist != nil, first != "probe" {
        print("ERROR: --playlist applies to probe only")
        exit(64)
    }
    // `--untagged-color hdr10|hlg`: LoadOptions.untaggedVideoColor (AE#1103), for probe and serve.
    let untaggedColor: UntaggedVideoColor
    switch takeStringFlag("--untagged-color", from: &rest) {
    case nil, "standard": untaggedColor = .standard
    case "hdr10": untaggedColor = .hdr10
    case "hlg": untaggedColor = .hlg
    case let other?:
        print("ERROR: --untagged-color takes standard|hdr10|hlg, got '\(other)'")
        exit(64)
    }
    // `--stereo auto|mono|sbs|ou`: serve a 3D source the way visionOS gets it, from any system.
    let serveStereo: StereoPresentation? = takeStringFlag("--stereo", from: &rest).map {
        switch $0 {
        case "mono": return .mono
        case "sbs": return .sideBySide
        case "ou": return .overUnder
        default: return .automatic
        }
    }
    // AE#1260: `--picture-area x,y,w,h` (normalized, top-left) is LoadOptions.declaredPictureArea.
    let servePictureArea: CGRect? = takeStringFlag("--picture-area", from: &rest).map { raw in
        let parts = raw.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 4 else {
            print("ERROR: --picture-area takes x,y,w,h normalized to the frame, got '\(raw)'")
            exit(64)
        }
        return CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
    }
    // AE#1260: `--detect-picture-area` surveys the source first, like LoadOptions.declaresDetectedPictureArea.
    let serveDetectsPictureArea = takeFlag("--detect-picture-area", from: &rest)
    let servePictureAreaBudget = takeDoubleFlag("--picture-area-budget", from: &rest) ?? 3
    let audioOnlyFlag = takeFlag("--audio-only", from: &rest)
    // AE#445: the custom-source live shape had no harness at all, so a retention question about it
    // could only be reasoned about. These four flags are the reporter's reader in parameters.
    let customLive = takeFlag("--live", from: &rest)
    let customRateKbps = takeIntFlag("--rate-kbps", from: &rest) ?? 8000
    let customDvrWindow = takeDoubleFlag("--dvr-window", from: &rest)
    let customReportsSize = takeFlag("--report-size", from: &rest)
    let customNoWrap = takeFlag("--no-wrap", from: &rest)
    // AE#1117: the same spool as a closed recording instead of a live edge. The value is the
    // declared duration; the load goes out VOD with sequentialOrigin, which is how a host that
    // reads a finished HLS playlist itself hands it over.
    let customVodSequential = takeDoubleFlag("--vod-sequential", from: &rest)
    // AE#1117 round 2: a seek the host issues while the load is still in flight, which the engine
    // stashes and replays once the session settles. Theamo seeks to 0 at every start and resume.
    let customSeekDuringLoad = takeDoubleFlag("--seek-during-load", from: &rest)
    // AE#1117 round 3: play() pressed while the load is in flight, the other half of Theamo's start.
    let customPlayDuringLoad = takeFlag("--play-during-load", from: &rest)
    let customMallocCensus = takeFlag("--malloc-census", from: &rest)
    // AE#445 round 2: the reader arm is the measurement's subject, so it is a flag rather than a
    // fixed choice. Default reads with pread and allocates nothing, which is the reporter's shape
    // and measures the ENGINE; --foundation-reader restores the FileHandle arm, which allocates one
    // autoreleased Data per read and is now the control that proves the bridge pool drains it.
    let customFoundationReader = takeFlag("--foundation-reader", from: &rest)
    // AE#445 round 3: a positive control for the reporter's own shape. removeFirst puts an
    // ingest-side Data carry back on the delivery path (bounded count, unbounded backing store);
    // subdata is the same carry re-based, i.e. the fix. Default none measures the engine alone.
    // AE#460 follow-up: fire an in-place option correction on the live spool N seconds in, so the
    // custom-source reload branch can be watched on a reader that has run past its base.
    let customReloadAt = takeDoubleFlag("--reload-at", from: &rest)
    // The non-conforming arm: a reader that reads `cancel()` as terminal, which is what a network
    // reader's in-flight-request cancel becomes. Contract says unblock only; this measures the cost
    // of the other reading rather than leaving it to be discovered on a host.
    let customCancelLatches = takeFlag("--cancel-latches", from: &rest)
    // AE#460 round 3: which byte axis the harness reader speaks. `join` is the reporter's shape (a
    // spool that counts from where its stream joined), `mismatched` the non-conforming control that
    // reports one axis and takes the other. `--join-offset-mb` is where in the file the join sits,
    // so the two axes are far enough apart for a disagreement to show as bytes rather than as noise.
    let customReaderAxis: ReaderAxis = takeStringFlag("--reader-axis", from: &rest).map { value in
        guard let axis = ReaderAxis(rawValue: value) else {
            print("ERROR: --reader-axis takes absolute|join|mismatched, got '\(value)'")
            exit(64)
        }
        return axis
    } ?? .absolute
    let customJoinOffsetMB = takeIntFlag("--join-offset-mb", from: &rest) ?? 4
    // AE#461 follow-up: drive the decode-path correction on a CUSTOM source. `--reload-at`'s own
    // correction (an httpHeaders probe) is inert on this shape by design, so it measures the rebuild
    // and cannot measure this field; this one is the field.
    let customReloadDecodePath: DecodePath? = takeStringFlag("--reload-decode-path", from: &rest).flatMap { value in
        guard let path = DecodePath(rawValue: value) else {
            print("ERROR: --reload-decode-path takes \(DecodePath.allCases.map(\.rawValue).joined(separator: "|")), got '\(value)'")
            exit(64)
        }
        return path
    }
    let customHostCarry = takeStringFlag("--host-carry", from: &rest) ?? "none"
    guard let customCarryTrim = HostCarryTrim(rawValue: customHostCarry) else {
        print("ERROR: --host-carry expects none|removeFirst|subdata, got '\(customHostCarry)'")
        exit(64)
    }
    let reloadFlag = takeFlag("--reload", from: &rest)
    let switchAudioFlag = takeFlag("--switch-audio", from: &rest)
    let selectSubsFlag = takeFlag("--select-subs", from: &rest)
    let extractFlag = takeFlag("--extract", from: &rest)
    let secondsFlag = takeDoubleFlag("--seconds", in: 0...maxRunSeconds, from: &rest)
    let audioSeconds = secondsFlag ?? 10
    let audioGain = takeDoubleFlag("--gain", from: &rest)   // Sodalite#242
    // --native-subs: diagnostics affordance for mov_text subtitle track (#55); serve only.
    let nativeSubsIndex = takeIntFlag("--native-subs", from: &rest)
    // AE#682: list an I-frame rendition in the master; serve only.
    let serveIFrames = takeFlag("--iframes", from: &rest)
    // --throttle-kbps: slow-CDN simulation; starves the producer below real-time to provoke rebuffers.
    let throttleKbps = takeIntFlag("--throttle-kbps", from: &rest)
    // --start-position: anchor the first producer at a resume position like load(startPosition:) (#99); serve only.
    let startPosition = takeDoubleFlag("--start-position", from: &rest)
    // AE#464: park the server with an audio offset already in the muxer, so the delivered offset can
    // be read straight off the segments (ffprobe the audio and video first-packet PTS) instead of
    // being judged by ear.
    let serveAudioDelayMs = takeIntFlag("--audio-delay", from: &rest) ?? 0
    // #731: TrueHD Atmos or DTS:X rendered into a speaker bed and served as APAC (LoadOptions.objectAudioRendering).
    let serveObjectAudioRendering = objectAudioRendering(
        takeStringFlag("--atmos-bed", from: &rest), format: takeStringFlag("--bed-format", from: &rest))
    rejectStrayFlags(rest, subcommand: first)
    guard let urlArg = rest.first else {
        print("ERROR: \(first) requires a <url> argument")
        print("")
        printUsage()
        exit(64)
    }
    let url = parseSourceURL(urlArg)
    let dvModeAvailable = !noDV
    if let throttleKbps {
        AetherEngine.setSourceThrottleKbpsForTesting(throttleKbps)
        print("[aetherctl] source throttle: \(throttleKbps) kbit/s (slow-CDN simulation)")
    }
    switch first {
    case "probe":
        exit(runProbe(url: url, detecting: probeDetail, untaggedColor: untaggedColor, discTitleID: probeTitleID,
                       discPlaylist: probePlaylist))
    case "serve":
        runServe(url: url, dvModeAvailable: dvModeAvailable, forceDVWithoutDisplay: forceDV,
                 dolbyVisionHandling: dvHandling, convertsHDR10PlusToDolbyVision: hdr10PlusDV,
                 nativeSubsIndex: nativeSubsIndex, startPosition: startPosition,
                 audioDelayMs: serveAudioDelayMs, iFrames: serveIFrames,
                 objectAudioRendering: serveObjectAudioRendering,
                 // `--audio-index` (parsed once above, shared with customio): serve that source stream.
                 audioStreamIndex: customAudioIndex, stereo: serveStereo, untaggedColor: untaggedColor,
                 pictureArea: servePictureArea ?? (serveDetectsPictureArea
                     ? surveyPictureArea(url: url, budgetSeconds: servePictureAreaBudget) : nil))
    case "validate":
        exit(runValidate(url: url, dvModeAvailable: dvModeAvailable, forceDVWithoutDisplay: forceDV,
                         dolbyVisionHandling: dvHandling, convertsHDR10PlusToDolbyVision: hdr10PlusDV))
    case "swdecode":
        exit(runSWDecode(url: url, maxPackets: framesOverride ?? 100))
    case "extract":
        if previewMode, snapshotMode {
            print("ERROR: extract accepts only one of --preview or --snapshot")
            exit(64)
        }
        exit(runExtract(
            url: url,
            at: atSeconds,
            mode: previewMode ? .preview : (snapshotMode ? .snapshot : .thumbnail),
            loops: extractLoops,
            maxWidth: extractWidth
        ))
    case "audio":
        exit(runAudio(url: url, seconds: audioSeconds, gainDB: audioGain))
    case "customio":
        if customLive {
            exit(runCustomLiveSpool(path: urlArg, seconds: secondsFlag ?? 720, rateKbps: customRateKbps,
                                    dvrWindow: customDvrWindow, reportsSize: customReportsSize,
                                    wraps: !customNoWrap, mallocCensus: customMallocCensus,
                                    foundationReader: customFoundationReader,
                                    carryTrim: customCarryTrim, reloadAt: customReloadAt,
                                    cancelLatches: customCancelLatches,
                                    reloadDecodePath: customReloadDecodePath,
                                    axis: customReaderAxis, joinOffsetMB: customJoinOffsetMB,
                                    vodDeclaredSeconds: customVodSequential,
                                    seekDuringLoad: customSeekDuringLoad,
                                    playDuringLoad: customPlayDuringLoad))
        }
        exit(runCustomIO(path: urlArg, inMemory: inMemory, forwardOnly: forwardOnly, audioOnly: audioOnlyFlag, reload: reloadFlag, switchAudio: switchAudioFlag, selectSubs: selectSubsFlag, extract: extractFlag, audioIndex: customAudioIndex, reloadDecodePath: customReloadDecodePath))
    default:
        printUsage()
        exit(64)
    }
}

// Bare URL: backwards-compat alias for `serve`.
let url = parseSourceURL(first)
runServe(url: url, dvModeAvailable: true)
