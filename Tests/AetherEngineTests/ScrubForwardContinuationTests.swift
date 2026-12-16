import Foundation
import CoreGraphics
import Testing
@testable import AetherEngine

/// AetherPlayer#21: a slow swipe asks for one frame after the next. Each still used to flush and seek
/// back to the keyframe, so a long GOP was decoded again for every step. A still just ahead of the last
/// one now keeps decoding from there, and must come out the same as a fresh seek would give.
struct ScrubForwardContinuationTests {
    @Test("forward step: resume inside the window, repeat on the last frame, seek otherwise",
          .timeLimit(.minutes(3)))
    func decision() {
        let window: Int64 = 100
        #expect(FrameDecodeContext.forwardStep(targetPTS: 150, lastPTS: 100, previousPTS: 90,
                                               windowTicks: window, sameSize: true) == .resume)
        #expect(FrameDecodeContext.forwardStep(targetPTS: 150, lastPTS: 100, previousPTS: 90,
                                               windowTicks: window, sameSize: false) == .resume)
        #expect(FrameDecodeContext.forwardStep(targetPTS: 201, lastPTS: 100, previousPTS: 90,
                                               windowTicks: window, sameSize: true) == .seek)
        #expect(FrameDecodeContext.forwardStep(targetPTS: 95, lastPTS: 100, previousPTS: 90,
                                               windowTicks: window, sameSize: true) == .repeatLast)
        #expect(FrameDecodeContext.forwardStep(targetPTS: 95, lastPTS: 100, previousPTS: 90,
                                               windowTicks: window, sameSize: false) == .seek)
        #expect(FrameDecodeContext.forwardStep(targetPTS: 90, lastPTS: 100, previousPTS: 90,
                                               windowTicks: window, sameSize: true) == .seek)
        #expect(FrameDecodeContext.forwardStep(targetPTS: 100, lastPTS: 100, previousPTS: nil,
                                               windowTicks: window, sameSize: true) == .seek)
        #expect(FrameDecodeContext.forwardStep(targetPTS: .max, lastPTS: -10, previousPTS: nil,
                                               windowTicks: .max, sameSize: true) == .seek)
    }

    @Test("stepping forward resumes the decoder and matches a fresh seek", .timeLimit(.minutes(3)))
    func forwardMatchesFreshSeek() throws {
        let data = try #require(Data(base64Encoded: FrameDecodeContextHardwareTests.previewFixtureBase64,
                                     options: .ignoreUnknownCharacters))
        let context = FrameDecodeContext(reader: DataIOReader(data: data), formatHint: "mp4", allowsHardwareDecode: false)
        defer { context.close() }
        try context.ensureOpen()

        var actual: Double?
        _ = try #require(context.decodeFrame(at: 0.25, mode: .preview, targetWidth: 16, maxSize: nil,
                                             isCancelled: { false }))
        #expect(context.lastForwardStep == .seek)
        _ = try #require(context.decodeFrame(at: 0.5, mode: .preview, targetWidth: 16, maxSize: nil,
                                             isCancelled: { false }))
        #expect(context.lastForwardStep == .resume)
        let stepped = try #require(context.decodeFrame(at: 0.75, mode: .preview, targetWidth: 16, maxSize: nil,
                                                       isCancelled: { false }, reportDecodedTime: { actual = $0 }))
        #expect(context.lastForwardStep == .resume)
        #expect(actual == 0.75)

        // 0.6 lands on the 0.75 frame again: no decode, same image, same reported time.
        actual = nil
        let repeated = context.decodeFrame(at: 0.6, mode: .preview, targetWidth: 16, maxSize: nil,
                                           isCancelled: { false }, reportDecodedTime: { actual = $0 })
        #expect(context.lastForwardStep == .repeatLast)
        #expect(repeated === stepped)
        #expect(actual == 0.75)

        let fresh = FrameDecodeContext(reader: DataIOReader(data: data), formatHint: "mp4", allowsHardwareDecode: false)
        defer { fresh.close() }
        try fresh.ensureOpen()
        let sought = try #require(fresh.decodeFrame(at: 0.75, mode: .preview, targetWidth: 16, maxSize: nil,
                                                    isCancelled: { false }))
        #expect(fresh.lastForwardStep == .seek)
        let steppedData = try #require(stepped.dataProvider?.data)
        let soughtData = try #require(sought.dataProvider?.data)
        #expect(steppedData as Data == soughtData as Data)
    }

    @Test("backwards, another mode, a cancelled decode and a close all seek again", .timeLimit(.minutes(3)))
    func otherwiseSeeks() throws {
        let data = try #require(Data(base64Encoded: FrameDecodeContextHardwareTests.previewFixtureBase64,
                                     options: .ignoreUnknownCharacters))
        let context = FrameDecodeContext(reader: DataIOReader(data: data), formatHint: "mp4", allowsHardwareDecode: false)
        defer { context.close() }
        try context.ensureOpen()

        var actual: Double?
        _ = context.decodeFrame(at: 0.75, mode: .preview, targetWidth: 16, maxSize: nil, isCancelled: { false })
        _ = try #require(context.decodeFrame(at: 0.25, mode: .preview, targetWidth: 16, maxSize: nil,
                                             isCancelled: { false }, reportDecodedTime: { actual = $0 }))
        #expect(context.lastForwardStep == .seek)
        #expect(actual == 0.25)

        _ = context.decodeFrame(at: 0.5, mode: .snapshot, targetWidth: 0,
                                maxSize: CGSize(width: 16, height: 16), isCancelled: { false })
        #expect(context.lastForwardStep == .seek)

        _ = context.decodeFrame(at: 0.5, mode: .preview, targetWidth: 16, maxSize: nil, isCancelled: { false })
        #expect(context.decodeFrame(at: 0.75, mode: .preview, targetWidth: 16, maxSize: nil,
                                    isCancelled: { true }) == nil)
        _ = context.decodeFrame(at: 1.0, mode: .preview, targetWidth: 16, maxSize: nil, isCancelled: { false })
        #expect(context.lastForwardStep == .seek)

        context.close()
        try context.ensureOpen()
        _ = context.decodeFrame(at: 1.25, mode: .preview, targetWidth: 16, maxSize: nil, isCancelled: { false })
        #expect(context.lastForwardStep == .seek)
    }

    /// Resuming leaves frames inside a reordering decoder between two stills. Stepping through every frame
    /// of a B-frame HEVC GOP must give the same frame and time as a fresh seek. This fixture does not make
    /// the software decoder refuse a packet (EAGAIN on send), so that path is covered by review, not here.
    @Test("every step through an HEVC GOP with B-frames matches a fresh seek", .timeLimit(.minutes(3)))
    func hevcStepsMatchFreshSeeks() throws {
        let data = try #require(Data(base64Encoded: Self.hevcFixtureBase64, options: .ignoreUnknownCharacters))
        let stepping = FrameDecodeContext(reader: DataIOReader(data: data), formatHint: "mp4", allowsHardwareDecode: false)
        defer { stepping.close() }
        try stepping.ensureOpen()
        var steps: [FrameDecodeContext.ForwardStep] = []
        for index in 0..<16 {
            let seconds = Double(index) / 8
            var steppedTime: Double?
            let stepped = try #require(stepping.decodeFrame(at: seconds, mode: .preview, targetWidth: 32, maxSize: nil,
                                                            isCancelled: { false }, reportDecodedTime: { steppedTime = $0 }),
                                       "no frame at step \(index)")
            steps.append(stepping.lastForwardStep)

            let fresh = FrameDecodeContext(reader: DataIOReader(data: data), formatHint: "mp4", allowsHardwareDecode: false)
            defer { fresh.close() }
            try fresh.ensureOpen()
            var freshTime: Double?
            let sought = try #require(fresh.decodeFrame(at: seconds, mode: .preview, targetWidth: 32, maxSize: nil,
                                                        isCancelled: { false }, reportDecodedTime: { freshTime = $0 }))
            #expect(steppedTime == freshTime, "time at step \(index)")
            let steppedData = try #require(stepped.dataProvider?.data)
            let soughtData = try #require(sought.dataProvider?.data)
            #expect(steppedData as Data == soughtData as Data, "pixels at step \(index)")
        }
        // The last two frames only come out of the drain at EOF, and a drained decoder cannot go on.
        #expect(steps == [.seek] + Array(repeating: .resume, count: 13) + [.seek, .seek])
    }

    /// Sixteen 32x32 HEVC frames at 8 fps in one GOP, with B-frames.
    /// ffmpeg -f lavfi -i testsrc2=size=32x32:rate=8:duration=2 -c:v libx265
    ///   -x265-params keyint=100:min-keyint=100:scenecut=0:bframes=4 -tag:v hvc1 -pix_fmt yuv420p
    ///   -movflags +faststart hevc.mp4
    static let hevcFixtureBase64 = """
        AAAAHGZ0eXBpc29tAAACAGlzb21pc28ybXA0MQAADV9tb292AAAAbG12aGQAAAAAAAAAAAAAAAAAAAPoAAAH0AABAAABAAAAAAAA
        AAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAAMiXRy
        YWsAAABcdGtoZAAAAAMAAAAAAAAAAAAAAAEAAAAAAAAH0AAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAA
        AAAAAAAAAEAAAAAAIAAAACAAAAAAACRlZHRzAAAAHGVsc3QAAAAAAAAAAQAAB9AAABAAAAEAAAAADAFtZGlhAAAAIG1kaGQAAAAA
        AAAAAAAAAAAAAEAAAACAAFXEAAAAAAAtaGRscgAAAAAAAAAAdmlkZQAAAAAAAAAAAAAAAFZpZGVvSGFuZGxlcgAAAAusbWluZgAA
        ABR2bWhkAAAAAQAAAAAAAAAAAAAAJGRpbmYAAAAcZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAALbHN0YmwAAAoYc3RzZAAAAAAA
        AAABAAAKCGh2YzEAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAIAAgAEgAAABIAAAAAAAAAAEVTGF2YzYzLjI0LjEwMCBsaWJ4MjY1
        AAAAAAAAAAAAAAAY//8AAAmEaHZjQwEBYAAAAJAAAAAAAB7wAPz9+PgAAA8EoAABABhAAQwB//8BYAAAAwCQAAADAAADAB6VmAmh
        AAEAKEIBAQFgAAADAJAAAAMAAAMAHqBCCFllZrkyvAWgIAAAAwAgAAADAQGiAAEABkQBwXPQiScAAQkLTgEF////////////Biyi
        3gm1F0fbu1Wk/n/C/E54MjY1IChidWlsZCAyMTcpIC0gNC4zKzEtZTliODgxMjpbTWFjIE9TIFhdW2NsYW5nIDIxLjAuMF1bNjQg
        Yml0XSA4Yml0KzEwYml0KzEyYml0IC0gSC4yNjUvSEVWQyBjb2RlYyAtIENvcHlyaWdodCAyMDEzLTIwMTggKGMpIE11bHRpY29y
        ZXdhcmUsIEluYyAtIGh0dHA6Ly94MjY1Lm9yZyAtIG9wdGlvbnM6IGNwdWlkPTM0IGZyYW1lLXRocmVhZHM9MSBuby13cHAgbm8t
        cG1vZGUgbm8tcG1lIG5vLXBzbnIgbm8tc3NpbSBsb2ctbGV2ZWw9MCBiaXRkZXB0aD04IGlucHV0LWNzcD0xIGZwcz04LzEgaW5w
        dXQtcmVzPTMyeDMyIGludGVybGFjZT0wIHRvdGFsLWZyYW1lcz0wIGxldmVsLWlkYz0wIGhpZ2gtdGllcj0xIHVoZC1iZD0wIHJl
        Zj0zIG5vLWFsbG93LW5vbi1jb25mb3JtYW5jZSBuby1yZXBlYXQtaGVhZGVycyBhbm5leGIgbm8tYXVkIG5vLWVvYiBuby1lb3Mg
        bm8taHJkIGluZm8gaGFzaD0wIHRlbXBvcmFsLWxheWVycz0wIG9wZW4tZ29wIG1pbi1rZXlpbnQ9MTAwIGtleWludD0xMDAgZ29w
        LWxvb2thaGVhZD0wIGJmcmFtZXM9NCBiLWFkYXB0PTIgYi1weXJhbWlkIGJmcmFtZS1iaWFzPTAgcmMtbG9va2FoZWFkPTIwIGxv
        b2thaGVhZC1zbGljZXM9MCBzY2VuZWN1dD0wIG5vLWhpc3Qtc2NlbmVjdXQgcmFkbD0wIG5vLXNwbGljZSBuby1pbnRyYS1yZWZy
        ZXNoIGN0dT0zMiBtaW4tY3Utc2l6ZT04IG5vLXJlY3Qgbm8tYW1wIG1heC10dS1zaXplPTMyIHR1LWludGVyLWRlcHRoPTEgdHUt
        aW50cmEtZGVwdGg9MSBsaW1pdC10dT0wIHJkb3EtbGV2ZWw9MCBkeW5hbWljLXJkPTAuMDAgbm8tc3NpbS1yZCBzaWduaGlkZSBu
        by10c2tpcCBuci1pbnRyYT0wIG5yLWludGVyPTAgbm8tY29uc3RyYWluZWQtaW50cmEgc3Ryb25nLWludHJhLXNtb290aGluZyBt
        YXgtbWVyZ2U9MyBsaW1pdC1yZWZzPTEgbm8tbGltaXQtbW9kZXMgbWU9MSBzdWJtZT0yIG1lcmFuZ2U9NTcgdGVtcG9yYWwtbXZw
        IG5vLWZyYW1lLWR1cCBuby1obWUgd2VpZ2h0cCBuby13ZWlnaHRiIG5vLWFuYWx5emUtc3JjLXBpY3MgZGVibG9jaz0wOjAgc2Fv
        IG5vLXNhby1ub24tZGVibG9jayByZD0zIHNlbGVjdGl2ZS1zYW89NCBlYXJseS1za2lwIHJza2lwIG5vLWZhc3QtaW50cmEgbm8t
        dHNraXAtZmFzdCBuby1jdS1sb3NzbGVzcyBiLWludHJhIG5vLXNwbGl0cmQtc2tpcCByZHBlbmFsdHk9MCBwc3ktcmQ9Mi4wMCBw
        c3ktcmRvcT0wLjAwIG5vLXJkLXJlZmluZSBuby1sb3NzbGVzcyBjYnFwb2Zmcz0wIGNycXBvZmZzPTAgcmM9Y3JmIGNyZj0yOC4w
        IHFjb21wPTAuNjAgcXBzdGVwPTQgc3RhdHMtd3JpdGU9MCBzdGF0cy1yZWFkPTAgaXByYXRpbz0xLjQwIHBicmF0aW89MS4zMCBh
        cS1tb2RlPTIgYXEtc3RyZW5ndGg9MS4wMCBjdXRyZWUgem9uZS1jb3VudD0wIG5vLXN0cmljdC1jYnIgcWctc2l6ZT0zMiBuby1y
        Yy1ncmFpbiBxcG1heD02OSBxcG1pbj0wIG5vLWNvbnN0LXZidiBzYXI9MSBvdmVyc2Nhbj0wIHZpZGVvZm9ybWF0PTUgcmFuZ2U9
        MCBjb2xvcnByaW09MiB0cmFuc2Zlcj0yIGNvbG9ybWF0cml4PTIgY2hyb21hbG9jPTAgZGlzcGxheS13aW5kb3c9MCBjbGw9MCww
        IG1pbi1sdW1hPTAgbWF4LWx1bWE9MjU1IGxvZzItbWF4LXBvYy1sc2I9OCB2dWktdGltaW5nLWluZm8gdnVpLWhyZC1pbmZvIHNs
        aWNlcz0xIG5vLW9wdC1xcC1wcHMgbm8tb3B0LXJlZi1saXN0LWxlbmd0aC1wcHMgbm8tbXVsdGktcGFzcy1vcHQtcnBzIHNjZW5l
        Y3V0LWJpYXM9MC4wNSBuby1vcHQtY3UtZGVsdGEtcXAgbm8tYXEtbW90aW9uIG5vLWhkcjEwIG5vLWhkcjEwLW9wdCBuby1kaGRy
        MTAtb3B0IG5vLWlkci1yZWNvdmVyeS1zZWkgYW5hbHlzaXMtcmV1c2UtbGV2ZWw9MCBhbmFseXNpcy1zYXZlLXJldXNlLWxldmVs
        PTAgYW5hbHlzaXMtbG9hZC1yZXVzZS1sZXZlbD0wIHNjYWxlLWZhY3Rvcj0wIHJlZmluZS1pbnRyYT0wIHJlZmluZS1pbnRlcj0w
        IHJlZmluZS1tdj0xIHJlZmluZS1jdHUtZGlzdG9ydGlvbj0wIG5vLWxpbWl0LXNhbyBjdHUtaW5mbz0wIG5vLWxvd3Bhc3MtZGN0
        IHJlZmluZS1hbmFseXNpcy10eXBlPTAgY29weS1waWM9MSBtYXgtYXVzaXplLWZhY3Rvcj0xLjAgbm8tZHluYW1pYy1yZWZpbmUg
        bm8tc2luZ2xlLXNlaSBuby1oZXZjLWFxIG5vLXN2dCBuby1maWVsZCBxcC1hZGFwdGF0aW9uLXJhbmdlPTEuMDAgc2NlbmVjdXQt
        YXdhcmUtcXA9MGNvbmZvcm1hbmNlLXdpbmRvdy1vZmZzZXRzIHJpZ2h0PTAgYm90dG9tPTAgZGVjb2Rlci1tYXgtcmF0ZT0wIG5v
        LXZidi1saXZlLW11bHRpLXBhc3Mgbm8tbWNzdGYgbm8tc2JyYyBuby1mcmFtZS1yY4AAAAAKZmllbAEAAAAAEHBhc3AAAAABAAAA
        AQAAABRidHJ0AAAAAAAAD0gAAAAAAAAAGHN0dHMAAAAAAAAAAQAAABAAAAgAAAAAFHN0c3MAAAAAAAAAAQAAAAEAAAAcc2R0cAAA
        AAAgEBgQEBgYEBAQEBgYGBAYAAAAgGN0dHMAAAAAAAAADgAAAAEAABAAAAAAAQAAGAAAAAABAAAIAAAAAAEAACgAAAAAAQAAEAAA
        AAABAAAAAAAAAAEAAAgAAAAAAgAAEAAAAAABAAAwAAAAAAEAABgAAAAAAgAAAAAAAAABAAAIAAAAAAEAABgAAAAAAQAACAAAAAAc
        c3RzYwAAAAAAAAABAAAAAQAAABAAAAABAAAAVHN0c3oAAAAAAAAAAAAAABAAAAHQAAAAUwAAAA0AAABlAAAAKAAAABsAAAAPAAAA
        EQAAABEAAABEAAAAGwAAABIAAAASAAAADwAAACgAAAAPAAAAFHN0Y28AAAAAAAAAAQAADYsAAABidWR0YQAAAFptZXRhAAAAAAAA
        ACFoZGxyAAAAAAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAAC1pbHN0AAAAJal0b28AAAAdZGF0YQAAAAEAAAAATGF2ZjYzLjE2LjEw
        MAAAAAhmcmVlAAAD2m1kYXQAAAHMKAGvNqZiY/o0wvrStlwBkHIpb0be1PU3F8bQ7sg8WRAmfLcu6n/+Q3uq7LJ5y/a1KiIeLUen
        67V1FolFze5AV87E1uAq8ad9P1Z22IMNf3bsoB9S1Oq4HDRBs7XYk9afsD0udLL///AVErq0ZVs7TwaXatz4er/asGV6vGZzgtVZ
        g9Q6DYxmB8bNBkoiTwA+OCux6u+TknMpQUV0ocOBKgpimHCsDJLeiXhx2ybcDx80M1nO93i/k19wFD0QV6vAyunXvgoPVK8d2sQx
        K679htqMG+4lkNg9VQs5d5RSW6HmUKBvPr6UVwFb1sEjgdecaxkZK5zjbNS/rEhfLmnghc5awRWlxJ1MoLcefgPHRlrdKraSOB+b
        oySjdInUF0XQaCTKLxuiLegJWqxNv5398Hg+48+vOie7Gyukaa/EAQICuzlMSE71BqyJRNoAKpLlOcYtIUYIFhkueAmz8BZXjrT8
        IhxjMX7rlr+ua+tJ+q7attWMXVg+1xRXwNuR3sGhUwW5H9ecI4bQBVxdYqYiX5wxhbDzQCm0cmLnf0Ti5T/PlfNhkwHwu/0nY3sR
        DTbq9PbqCP3+fKmG5aR+ejAaJTw7znLYAyK/rY5f4AAAAE8CAdARV4QxmRb9SWEP6NYKLg0shC1fz/Z42NC2fXxC7XfP//nyWE04
        49kPUv////g6mcz178AX0rthuWlg7T9GAC+aRAnu3BE1tde9DP6gAAAACQAB4CS/hjNBeQAAAGECAdAxyV9RDBmwkXmkRyjJgRie
        mSNJfpsyEZ6DbZwH4KS0yq1wJapWx+DIdSf/1Fh43N1+9BwyJXMuxPgFgl6yyckxF0+/4mWjJ/+CQUZq4OGnyyMfpHkmHC27n9aY
        LRG6AAAAJAIB4IaVV9RisNXPP0/uqG9KicUBMtLRoWJ670oQ3Wnna2UdQAAAABcAAeBm9dfSLGLto5HbAYsI3k53wBiQwgAAAAsA
        AeCiLVf3GMS/IAAAAA0CAdA4vVV9xDAZkPoOAAAADQIB0EC/VfcQwGZA+g4AAABAAgHQaLL9fcQwGZCjJ+hM67J/tNY0HOHSDyD4
        1RJbxknMX8YNC3B7ATa0MbVYTqbzvrQVbBmknwOplr/N017/IAAAABcCAeFiJ919xivz9552EVvp+2yDWQA04AAAAA4AAeEm/VfS
        LGb4h5XCQAAAAA4AAeFG19fSLGL4h5XCQAAAAAsAAeGCLf/cYxC/IAAAACQCAdB4tVf9xDAZkKKC2+EtaP8OV0s4HBRwxzTxwaGR
        OUXclhAAAAALAAHhwi1f9xjMvyA=
        """
}
