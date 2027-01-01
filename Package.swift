// swift-tools-version: 6.1

import PackageDescription

let package = Package(
    name: "AetherEngine",
    platforms: [
        .iOS("17.4"),
        .tvOS("17.4"),
        .macOS("14.4"),
        .visionOS(.v1),
    ],
    products: [
        .library(
            name: "AetherEngine",
            targets: ["AetherEngine"]
        ),
        .library(
            name: "AetherEngineSMB",
            targets: ["AetherEngineSMB"]
        ),
        // aetherctl is intentionally not exposed as a product. The target
        // uses Foundation.Process, which is unavailable on tvOS/iOS, so
        // exposing it would force SPM consumers to compile it on those
        // platforms. The target is preserved below so `swift build` on
        // macOS still produces the CLI for upstream development.
    ],
    // Six optional components, all off by default except the Dolby Vision stills: without those
    // `scrubThumbnail` is nil for a Profile 5 title, and the missing preview reads as a bug. A host that wants one enables its trait
    // (`.package(url:..., traits: [...])`, or the package's traits in Xcode); without it the code is not
    // compiled and the library behind it is not linked. These components may be subject to third-party
    // patent licensing; an integrator that enables one is responsible for its own licensing. Off, the
    // matching LoadOptions are accepted and change nothing: object audio keeps the channel bridge, a
    // Profile 7 source keeps the native route, and a Dolby Vision Profile 5 / 10.0 source yields no
    // scrub still. A host that lists traits replaces the default, so it names the stills too if it wants them. LibDovi, FFmpeg and everything else are unaffected.
    traits: [
        .trait(
            name: "TrueHDObjectAudio",
            description: "Link LibTrueHD and the bed regression, so objectAudioRendering can deliver TrueHD Atmos with its heights."
        ),
        .trait(
            name: "DTSXObjectAudio",
            description: "Compile the DTS:X decoder (FFmpeg's dca with FFmpegBuild's height patch) and the object renderer, so objectAudioRendering can render DTS:X heights to APAC."
        ),
        .trait(
            name: "DualLayerDolbyVision",
            description: "Compile the Dolby Vision Profile 7 FEL dual-layer composer, so preferDualLayerDolbyVision can take that route."
        ),
        .trait(
            name: "DolbyVisionFelCurves",
            description: "Fold a Dolby Vision Profile 7 FEL source's enhancement layer into per-scene reshaping curves of the Profile 8.1 RPU, so the platform's Dolby Vision decoder applies most of its effect on the native route."
        ),
        .trait(
            name: "DolbyVisionStillReshaping",
            description: "Compile the CPU reshaping that turns a Dolby Vision Profile 5 / 10.0 frame into a still (scrub thumbnails, I-frame stills, held pictures)."
        ),
        .trait(
            name: "BitstreamMediaClock",
            description: "Compile Remote IO's undocumented clock property for audioBitstreamMediaClock (tvOS), which TrueHD bitstream output needs. Not a public API, so not for an App Store build."
        ),
        .default(enabledTraits: ["DolbyVisionStillReshaping"]),
    ],
    dependencies: [
        // Trimmed FFmpeg build (avcodec, avformat, avutil, swresample, swscale, avfilter).
        // No network stack, we use custom AVIO + URLSession for HTTP streams.
        // Resolved over Git rather than a local path so consumers (and
        // Xcode Cloud) can build without a sibling FFmpegBuild checkout.
        // FFmpegBuild-SPM is the same release as ZIPs: FFmpegBuild itself carries every binary ever
        // released in its history, about 890 MB per fresh clone (FFmpegBuild#20).
        // Pinned to the minor rather than `from:`: this package ships the
        // prebuilt decode stack, so a floating minor silently changes which
        // FFmpeg a released engine tag runs (2.3.0 -> 2.4.0 did exactly that
        // under 5.28.0), and a minor that raises a platform floor retroactively
        // breaks every tag that floats onto it (LibDovi 1.1.0, below). Patch
        // rebuilds still reach existing tags, which is where a pure rebuild
        // belongs; anything that adds slices or enables a component is a minor
        // and reaches consumers through an engine release.
        .package(url: "https://github.com/superuser404notfound/FFmpegBuild-SPM", .upToNextMinor(from: "4.5.0")),  // 4.5.0: the VVC decoder, x86 assembly in the macOS slice, a wider motion check and a stricter comb check in bwdecomb_videotoolbox (#1501), both fields per submission in the Metal deinterlacers (#1493), dav1d 1.6.0, libzvbi 0.2.47 (two out-of-bounds writes); same n9.1 otherwise; 4.4.0: the TrueHD parser gives the first unit after a seek its own time (#1406), find_stream_info no longer waits for section-only mpegts streams (#1432), strict_still for bwdif_videotoolbox and bwdecomb_videotoolbox (#1413), the VC-1 aarch64 transform overflow fix of FFmpeg PR 25869 and a loop filter without branches (#1407), a cheaper block_diff in decimate_videotoolbox (#1243); same n9.1 otherwise; 4.3.0: a Mac Catalyst slice in every framework (#1318), same machine code everywhere else; same n9.1 otherwise; 4.2.2: bwdif_videotoolbox runs two luma samples per thread with NV12 and P010 layouts fixed at compile time, 31% less GPU time per 1080i NV12 field on an M1 Max, and bwdecomb_videotoolbox's weave gets the same layouts (8 to 12% less), same output (#1193); same n9.1 otherwise; 4.2.1: bwdecomb_videotoolbox 29 to 47% less GPU time per field with the same output, a frame clock that recovers from a pts glitch, psf_frame=0 / psf_cut=0 fixed, every first field counted, init refuses a GPU without Apple7 or Mac2 (#1230); same n9.1 otherwise; 4.2.0: the spdif muxer, which wraps AC-3, E-AC-3, DTS, DTS-HD and TrueHD into IEC 61937 bursts for bitstream passthrough (SpdifMuxer); same n9.1 otherwise; 4.1.4: the rv34 parser, so RealVideo B pictures in .rm/.rmvb get their own presentation time from the slice header instead of the next reference picture's time plus 1-3 ms (FFmpegBuild#17); same n9.1 otherwise; 4.1.3: a one-byte E-AC-3 addbsi no longer sets the JOC flag, so the dec3 box claims no Atmos objects that are not there (FFmpeg PR 24963); same n9.1 otherwise; 4.1.2: the aarch64 ac3dsp files are back under the LGPL header FFmpeg relicensed them to (6fa44faf5d), so the AC-3 and E-AC-3 encoders run NEON again (FFmpegBuild#16); same n9.1 otherwise; 4.1.1: the aarch64 ac3dsp files (GPL-2.0-or-later header) are left out, so the AC-3 and E-AC-3 encoders run the C functions (about 5% slower, decoders unchanged), and crc.S carries the LGPL header FFmpeg relicensed it to (FFmpegBuild#16); fieldmatch_videotoolbox and decimate_videotoolbox about a third faster with the same output (#1243); same n9.1 otherwise; 4.1.0: bwdecomb_videotoolbox, bwdif plus a per-block weave of fields that come from one picture, behind LoadOptions.deinterlaceDecomb (#1230); same n9.1 otherwise; 4.0.1: bwdif_videotoolbox reads integer texture views and runs one lane for luma, same output, about 40% faster on an M1 (#1193); same n9.1 otherwise; 4.0.0: FFmpeg n9.1 (every library a new major: lavc/lavf 63, lavu 61, lavfi 12, lsws 10, lswr 7); the DOVI RPU is found in any NAL of an access unit, PTS correction resets on flush, fMP4 seeks with split audio and video fragments, skip_samples with a mismatched time base, and initial_padding comes from an MP4 audio edit list; four of our patches went upstream (vc1_parser, dav1, dec3 chan_loc, the yadif autorelease and texture fixes); yadif_videotoolbox and bwdif_videotoolbox return a GPU failure as an error instead of sending a stale frame; the mpegts DOVI descriptors carry the PMT size check of FFmpeg PR 26097; same dav1d 1.5.5, zimg 3.0.6, libzvbi 0.2.46; 3.19.3: vc1 and wmv3 frame threading at the fifth review round of FFmpeg PR 26273: a top edge motion compensation read no longer passes its wait before the reference row is decoded (intact streams too), error concealment stays below the last reported row, a repeated slice header cannot turn a B picture into a reference picture, and three smaller races are gone; same n8.1.3 otherwise; 3.19.2: bwdif_videotoolbox and yadif_videotoolbox at their reviewed upstream state (FFmpeg PR 26276, 26244): a reused output buffer no longer keeps an earlier frame's color tags (also in fieldmatch_videotoolbox), the progressive output drops the field attachments, full-range NV12 behind hwupload gets a full-range output pool, and bwdif unpacks 10-bit samples with an integer shift; same n8.1.3 otherwise; 3.19.1: dav1d 1.5.5 (AArch64 CDEF, emu_edge and ipred_filter assembly, faster film grain and palette decoding, error path fixes; FFmpegBuild#15); same n8.1.3 otherwise; 3.19.0: fieldmatch_videotoolbox and decimate_videotoolbox, inverse telecine as Metal kernels whose output equals CPU fieldmatch and decimate (#1108); same n8.1.3 otherwise; 3.18.0: vc1 and wmv3 decode with frame threads (#1107, FFmpeg PR 26273); same n8.1.3 otherwise; 3.17.0: bwdif_videotoolbox, bwdif as a Metal kernel whose output equals CPU bwdif (#1102), and yadif_videotoolbox sends each frame to the GPU once instead of once per plane (#1101, FFmpeg PR 26244); same n8.1.3 otherwise; 3.16.1: the mpegts Dolby Vision descriptors follow the upstream review (FFmpeg PR 26097): DOVI registration only for compatibility ID 0, written before the HEVC registration so a recording reads back with codec_tag HEVC, and only for a record with base layer and RPU; same n8.1.3 otherwise; 3.16.0: the mov demuxer takes lazy_frag_index, which indexes a fragmented MP4 without a complete sidx as seeks need it instead of reading every moof while the file opens (FFmpegBuild#14), and the mpegts muxer writes the Dolby Vision descriptors, so a live recording keeps its Dolby Vision (FFmpegBuild#11); same n8.1.3 otherwise; 3.15.0: the remaining PCM decoders (pcm_s8, pcm_s24be, pcm_s32le, pcm_s32be, pcm_f32be, pcm_f64le, pcm_f64be) and mp1, so a camera MOV with in24 audio, a 32-bit WAV track or MPEG-1 Layer I plays with sound instead of dropping to video-only; same n8.1.3 otherwise; 3.14.0: the dca decoder's x_heights also decodes the four fixed heights of DTS:X's alternate presentations ("DTS:X IMAX"), the object channels left in the bed, and the read-only x_presentation names the presentation the heights came from; same n8.1.3 otherwise; 3.13.0: the dca decoder's x_heights outputs the DTS:X bed exactly as coded, the four heights still folded into it at -3 dB, next to the heights, and no longer subtracts the fold (BedRegression separates them); same n8.1.3 otherwise; 3.12.1: the matroska demuxer forgets an end of stream after a byte seek or the generic fallback of a failed index seek, which never reached its read_seek, so a read after one returned EOF wherever it landed once the file had been read to its end or a read had failed (#944, FFmpeg PR 25665); same n8.1.3 otherwise; 3.12.0: the matroska demuxer takes skip_attachments, which passes over the Attachments element (before the first Cluster or reached through the SeekHead) so an open no longer reads the fonts of ASS subtitles it will not use (#956); off by default, same n8.1.3 otherwise; 3.11.1: an AV1 Temporal Unit with a Sequence Header and a hidden Key Frame refreshing all eight reference slots is a keyframe in matroskadec and av1_parser, so a forward key frame encode gets keyframes, Cues-less index entries and working seeks (#931, FFmpeg PR 25607); partial-refresh hidden Key Frames (libaom fwd-kf) stay inter frames; same n8.1.3 otherwise; 3.11.0: libavfilter gains the audio shaping graph (abuffer, abuffersink, aformat, aresample, pan, dialoguenhance, acompressor, alimiter; #923) and inverse telecine (idet, fieldmatch, decimate; #853), all LGPL; same n8.1.3 and patches otherwise; 3.10.2: PrivacyInfo.xcprivacy in AetherLibavformat, AetherLibavutil and AetherLibzvbi, the three that stat files (file timestamp, C617.1 + 3B52.1; FFmpegBuild#10, #920); repackaged, code byte-identical to 3.10.1; 3.10.1: libzvbi 0.2.46 for CVE-2026-110654 (GHSA-p2vx-rpw8-hp43, OOB write in the teletext DRCS conversion, reachable through libzvbi_teletext); FFmpeg, dav1d and zimg unchanged in content; 3.10.0: the AAC (LC) and ALAC encoders, so a stream-copied AAC or ALAC track whose audio ends before its video gets its silent tail in its own codec (AE#847; AC-3, E-AC-3 and FLAC already had theirs); first release with BUILD-INFO.txt, every binary rebuilt, only libavcodec changed in content; same n8.1.3 and patches otherwise; 3.9.0: the dca decoder decodes the height channels of DTS:X's standard presentation with its new x_heights option (7.1.4, the -3 dB fold removed from the bed), which replaces LibDTSX (#798); without the option byte-identical to 3.8.0; 3.8.0: RealMedia (rm demuxer, rv10-rv40, every RealAudio), 3GP H.263 + AMR, Theora, VobSub sidecars and DVD LPCM (FFmpegBuild#7); same n8.1.3 otherwise; 3.7.1: the mp4 muxer no longer aborts the process when a fragment is flushed with a packet still queued in the interleaver behind the samples already written for its track (check_pkt had clamped them past it, so get_cluster_duration hit av_assert0(next_dts >= 0)); same n8.1.3 otherwise; 3.7.0: the mp4 muxer's dec3 box describes a DD+ track whose height channels and Atmos objects live in a dependent substream (Blu-ray style AC-3 core plus E-AC-3 dependent frame): chan_loc is derived from chanmap per TS 102 366 (upstream f10fdd6310, backported) and the TS 103 420 JOC extension is taken from the dependent substream too, so such a track is no longer described as a bare 5.1 bed and an Atmos receiver no longer reports multichannel PCM (#728); same n8.1.3 otherwise; 3.6.0: an MPEG-TS audio PID is identified by its payload when its label does not name the codec: the raw dts / truehd / loas demuxers are in, so the mpegts content probe can confirm DTS, TrueHD and LATM at all (without them the lenient mp3 probe named the track, whatever the label), and a PID labelled 0x03 (MPEG-1 audio) gets the same content probe as 0x04; a DTS-HD IPTV channel opened as mp3 and never produced a frame (#641); same n8.1.3 otherwise; 3.5.0: FFmpeg n8.1.3, 268 upstream commits over n8.1.2, of which six touch code this engine ships: VP9 kept `next_refs[]` referenced across `avcodec_flush_buffers()`, so a worker could reseed its references from the pre-flush set and the first inter frame after a seek decoded against released buffers (heap OOB read and write, and this engine decodes VP9 with frame threading and flushes on every reposition); the Dolby Vision RPU parser trims trailing zero padding again, which n8.1.2 had stopped doing, so a padded RPU no longer fails the ext-block size check and loses its dynamic metadata, and the RPU partition counts are bounded; a VC-1 picture ending on a one-bit skipped macroblock keeps that macroblock instead of falling into error concealment; the `dca_core` bsf clears the profile it has just stripped; and a container channel layout survives a failed decoder open during probing. Same dav1d 1.5.4, zimg 3.0.6 and libzvbi 0.2.45 (all current upstream), same component set, same six local patches, unchanged soname majors; 3.4.0: FFmpeg learns the `dav1` sample entry in both directions, the AV1 variant of `av01` that signals Dolby Vision, so a Profile 10.0 source can be read at all and can be remuxed with the tag its packaging requires; stock FFmpeg has it in neither of its two mp4 tag tables, so the read probes as "unknown codec" and the write fails EINVAL (#547); same n8.1.2 binaries as 3.3.0 otherwise, compiled against the Xcode 27 SDKs with unchanged deployment targets; 3.3.0: every slice a shipped app can embed carries its dSYM inside the xcframework, so Xcode copies it into `.xcarchive/dSYMs` and a crash inside FFmpeg symbolicates instead of staying a list of addresses (FFmpegBuild#4); same n8.1.2 binaries as 3.2.1 apart from their UUID, the libraries just compile with `-gline-tables-only` now and the debug map is harvested before the shipped binary is stripped; 3.2.1: vc1_parser seeds its parse context from extradata, so a seek landing on an entry point alone keeps its picture size instead of falling back to 0x0 or to a size read out of the following payload (#490, FFmpeg PR 24458); 3.2.0: the legacy Flash tail, video and audio together (flv1 / vp6 / vp6f / vp6a, nellymoser, adpcm_swf, speex, and FLV's pcm_s16be / pcm_u8 / pcm_alaw / pcm_mulaw), so a pre-2008 .flv plays with sound where before only H.264-in-FLV did; flashsv stays out, it needs zlib and would have been dropped silently; 3.1.0: native .wmv / .asf, the asf demuxer plus every WMA decoder (Standard, Pro, Lossless, Voice), which is the container half of the legacy Microsoft support 2.4.3 started (FFmpegBuild#3); 3.0.0: every target, product, framework bundle and install name carries an `Aether` prefix, so this build can sit in an app that already has an FFmpeg (FFmpegKit, MobileVLCKit, mpv); same n8.1.2 binaries as 2.5.0, only names changed; 2.5.0: libzvbi 0.2.45 for GHSA-86rm-g7qf-j2fh (OOB read/write + integer underflow, reachable through the libzvbi_teletext decoder), dav1d 1.5.4, zimg 3.0.6, and the concat demuxer removed (a script demuxer selectable by probing alone, which made any stream a potential file-open primitive); 2.4.3: the legacy Microsoft video decoders (msmpeg4v1/v2/v3, wmv1/wmv2/wmv3; FFmpegBuild#3); 2.4.2: pgssubdec missing-palette recovery, replaces the 2.1.1 Epoch-Continue retain (#142); 2.4.1: qtrle decoder; 2.4.0: visionOS (xros) device + simulator slices; 2.3.0: webvtt demuxer (standalone .vtt sidecars, plus the cue settings as packet side data); 2.2.0: matroska TTS warn-only per RFC 9559 (#145 rework); 2.1.3: sup demuxer (raw PGS sidecars); 2.1.2: matroska TrackTimestampScale clamp (#145, dropped in 2.2.0); 2.1.1: pgssubdec Epoch-Continue retain (#142); 2.1.0: yadif_videotoolbox + hwupload (Metal GPU deinterlace); 2.0.0: dynamic frameworks (LGPL), zvbi GPL excision
        // Pure-Swift SMB2 client (MIT) that speaks the protocol over
        // NWConnection. Replaces AMSMB2/libsmb2, which EPERMs on tvOS/iOS.
        // Pinned to the 0.3.x minor: SMBClient is pre-1.0 with an actively
        // moving API, so allow patch updates but not a minor bump.
        .package(url: "https://github.com/kishikawakatsumi/SMBClient", .upToNextMinor(from: "0.3.1")),
        // libdovi (Dolby Vision RPU parser/converter). Resolved over Git like
        // FFmpegBuild so consumers (and Xcode Cloud) build without a sibling
        // LibDovi checkout; the prebuilt xcframework needs no Rust at build time.
        // Pinned to the minor for the same reason as FFmpegBuild above, with a
        // worked example: 1.1.0 shipped a tvOS floor raise as a minor, SwiftPM
        // floated every `from: "1.0.x"` consumer onto it and then failed on the
        // floor instead of backing off, so all of 5.x stopped resolving.
        .package(url: "https://github.com/superuser404notfound/LibDovi", .upToNextMinor(from: "2.4.0")),  // 2.4.0: dolby_vision 3.5.0, errors instead of panics on damaged RPUs, level 253 blocks (header additive: level253 at the end of DoviDmData, mode 5); 2.3.0: a Mac Catalyst slice (#1318), the other slices byte-identical; 2.2.0: dovi_rpu_set_polynomial_mapping (one additive C entry point, for the DolbyVisionFelCurves fold), same dolby_vision 3.4.0; 2.1.0: dolby_vision 3.4.0, header additive only (two new CMv4.0 metadata entry points, nothing removed); 2.0.0: visionOS (xros) device + simulator slices, declared tvOS floor corrected to 17.0 (was published as 1.1.0, withdrawn: a floor raise is breaking and broke every 5.x pin that floated onto it); 1.0.2: iOS slices + x86_64 (Intel Macs)
        // TrueHD decoder that also decodes the Atmos object presentation (beds, objects, OAMD) for
        // `objectAudioRendering` (#731). The Rust `truehd` crate (Apache-2.0) behind a C API, prebuilt
        // as an xcframework like LibDovi so consumers need no Rust. Pinned to the minor for the same reason.
        .package(url: "https://github.com/superuser404notfound/LibTrueHD", .upToNextMinor(from: "3.3.0")),  // 3.3.0: a Mac Catalyst slice (#1318), the other slices unchanged; 3.2.1: built for iOS / tvOS 17.4 and macOS 14.4, the engine's floor, same decoder; 3.2.0: the shipped binary leaves the interpolating decode out again, the engine's bed regression needs only the channel presentation exact (#731); same API 2; 3.1.0: the shipped binary decodes exactly again, matrix interpolation included (the object renderer needs it, #731); same API 2; 3.0.0: API 2, the bed companion (the channel presentation decoded with the object presentation) and a per-handle interpolation switch; the interpolating decode an opt-in build feature, off in that binary (#731); 2.3.1: truehd_atmos_version_string() names the truehd commit actually built in (read from Cargo.lock, LibTrueHD#2), same decoder; 2.3.0: decodes about a third faster again (harletty's truehd speed work: blocks decoded in place, table-driven Huffman, vectorised prediction filters, whole-block matrices; truehdd#42 included), byte-identical output; 2.2.1: rust_eh_personality exported weak, so it coalesces with LibDovi's copy and a host with its own Objective-C and C++ stays within compact unwind's three personality routines (#752); same decoder; 2.2.0: decodes about 30% faster (the truehd crate with its block and PCM buffers sized to the samples they hold, truehdd#42, from a fork of upstream main until that is merged), byte-identical output; 2.1.0: x86_64 in the iOS simulator slice, so a generic iOS Simulator build of a host links; same decoder; 2.0.0: transferred from Silo-Server/SiloObjectAudio and renamed (product TrueHD), rebuilt from source; same decoder as SiloObjectAudio 1.0.0
    ],
    targets: [
        .target(
            name: "AetherEngine",
            dependencies: [
                .product(name: "AetherFFmpegBuild", package: "FFmpegBuild-SPM"),
                .product(name: "Dovi", package: "LibDovi"),
                .product(name: "TrueHD", package: "LibTrueHD", condition: .when(traits: ["TrueHDObjectAudio"])),
            ],
            // Silent E-AC-3 Atmos that `AtmosOutputActivator` loops beside an APAC track on tvOS, and the
            // privacy manifest for the required-reason APIs the engine calls (#920): systemUptime for
            // elapsed time, volumeAvailableCapacity before spooling to disk, and stat / attributesOfItem /
            // creationDate on its own temp files and on local media the host opens.
            resources: [
                .copy("Resources/silent-atmos.mp4"),
                .copy("Resources/PrivacyInfo.xcprivacy"),
            ],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("AVKit"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("AudioToolbox"),
            ]
        ),
        .target(
            name: "AetherEngineSMB",
            dependencies: [
                "AetherEngine",
                .product(name: "SMBClient", package: "SMBClient"),
            ],
            path: "Sources/AetherEngineSMB"
        ),
        .executableTarget(
            name: "aetherctl",
            dependencies: ["AetherEngine", "AetherEngineSMB"],
            path: "Sources/aetherctl"
        ),
        // The samples in Examples/ are drop-in files rather than apps, so nothing used to
        // compile them and they could rot the way prose rots, except a reader trusts them
        // more. Compiling them as a target (never a product, so no consumer builds it)
        // makes `swift build` and CI the guard. DemoPlayerMac is its own package and
        // excluded here; it builds with `swift build --package-path Examples/DemoPlayerMac`.
        .target(
            name: "ExampleSources",
            dependencies: ["AetherEngine"],
            path: "Examples",
            exclude: ["README.md", "DemoPlayerMac"]
        ),
        .testTarget(
            name: "AetherEngineTests",
            dependencies: ["AetherEngine"],
            path: "Tests/AetherEngineTests"
        ),
        .testTarget(
            name: "AetherEngineSMBTests",
            dependencies: ["AetherEngineSMB"],
            path: "Tests/AetherEngineSMBTests"
        ),
    ]
)
