import Testing
import Foundation
import CoreGraphics
import CoreText
import Vision
@testable import AetherEngine

// The fallback tests temporarily change the process-wide accurate-model availability flag.
@Suite("Subtitle image OCR", .serialized, .timeLimit(.minutes(3)))
struct SubtitleOCRTests {
    @Test("track languages normalize to alpha-2 for Vision, unknown tags pass through")
    func languageMapping() {
        #expect(SubtitleImageOCR.recognitionLanguage(forTrackLanguage: "ger") == "de")
        #expect(SubtitleImageOCR.recognitionLanguage(forTrackLanguage: "eng") == "en")
        #expect(SubtitleImageOCR.recognitionLanguage(forTrackLanguage: "de") == "de")
        #expect(SubtitleImageOCR.recognitionLanguage(forTrackLanguage: nil) == nil)
        #expect(SubtitleImageOCR.recognitionLanguage(forTrackLanguage: "") == nil)
    }

    @Test("flatten produces an opaque black canvas with the source drawn on top")
    func flatten() throws {
        // 2x1 image: left pixel white opaque, right pixel fully transparent.
        let ctx = CGContext(data: nil, width: 2, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        let src = ctx.makeImage()!
        let flat = try #require(SubtitleImageOCR.flattenedOntoBlack(src))
        let out = CGContext(data: nil, width: 2, height: 1, bitsPerComponent: 8, bytesPerRow: 8,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        out.draw(flat, in: CGRect(x: 0, y: 0, width: 2, height: 1))
        let p = out.data!.assumingMemoryBound(to: UInt8.self)
        #expect(p[0] > 200)   // white pixel survives
        #expect(p[4] < 30)    // transparent pixel is now opaque black
    }

    /// On the fast reader. The accurate one precompiles its model on a process's first pass, about a
    /// minute alone and past the three-minute limit in a loaded full run, and on macOS 27 it then fails
    /// about half the time and falls back to fast anyway (`recognizeDetailedSynchronously`). Which
    /// reader ran was never something this test could rely on.
    @Test("Vision recognizes clean synthetic subtitle text")
    func visionSynthetic() async throws {
        SubtitleImageOCR.setAccurateUnavailableForTesting(true)
        defer { SubtitleImageOCR.setAccurateUnavailableForTesting(false) }
        let width = 480, height = 96
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 48, nil)
        let attrs: [CFString: Any] = [kCTFontAttributeName: font,
                                      kCTForegroundColorAttributeName: CGColor(red: 1, green: 1, blue: 1, alpha: 1)]
        let line = CTLineCreateWithAttributedString(
            CFAttributedStringCreate(kCFAllocatorDefault, "HELLO 123" as CFString, attrs as CFDictionary)!)
        ctx.textPosition = CGPoint(x: 24, y: 28)
        CTLineDraw(line, ctx)
        let image = ctx.makeImage()!
        let recognized = await SubtitleImageOCR.recognizeText(in: image, language: "en")
        let text = try #require(recognized)
        #expect(text.contains("HELLO"))
        #expect(text.contains("123"))
    }

    /// AE#1114: the box a host places the line with has to come out top-left, like the picture's.
    /// Text drawn in the upper half of a tall picture must read as the upper half.
    /// On the fast reader, for the reason `visionSynthetic` gives.
    @Test("a real reading reports lines, the pinned language, and a top-left box")
    func detailedReadingGeometry() async throws {
        SubtitleImageOCR.setAccurateUnavailableForTesting(true)
        defer { SubtitleImageOCR.setAccurateUnavailableForTesting(false) }
        let ctx = CGContext(data: nil, width: 480, height: 240, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 48, nil)
        let attrs: [CFString: Any] = [kCTFontAttributeName: font,
                                      kCTForegroundColorAttributeName: CGColor(red: 1, green: 1, blue: 1, alpha: 1)]
        let line = CTLineCreateWithAttributedString(
            CFAttributedStringCreate(kCFAllocatorDefault, "HELLO 123" as CFString, attrs as CFDictionary)!)
        ctx.textPosition = CGPoint(x: 24, y: 170)   // CoreGraphics: y up, so this is near the top
        CTLineDraw(line, ctx)

        let read = try #require(await SubtitleImageOCR.recognizeDetailed(in: ctx.makeImage()!, language: "en"))
        let first = try #require(read.lines.first, "nothing read")
        #expect(first.text.contains("HELLO"))
        #expect(first.boundingBox.midY < 0.5, "box \(first.boundingBox) is not in the upper half")
        #expect((0...1).contains(first.confidence))
        #expect(read.language == "en")
    }

    /// #552: the accurate model is an OPTIONAL system model. On macOS 27 it spends about a minute
    /// precompiling for the Neural Engine on first use in a process and then throws about half the
    /// time, and a process that has seen it fail once sees it fail forever. Pinned alone, that took
    /// PGS / DVB / DVD subtitles out of PiP, AirPlay and the external display entirely.
    ///
    /// Driven through the seam rather than the weather: a machine whose model works cannot reach
    /// the fallback, and a machine whose model is broken cannot be asked for on demand.
    @Test("a subtitle is still read when the accurate model is unavailable")
    func fallsBackToFastRecognition() async throws {
        SubtitleImageOCR.setAccurateUnavailableForTesting(true)
        defer { SubtitleImageOCR.setAccurateUnavailableForTesting(false) }

        let width = 480, height = 96
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 48, nil)
        let attrs: [CFString: Any] = [kCTFontAttributeName: font,
                                      kCTForegroundColorAttributeName: CGColor(red: 1, green: 1, blue: 1, alpha: 1)]
        let line = CTLineCreateWithAttributedString(
            CFAttributedStringCreate(kCFAllocatorDefault, "HELLO 123" as CFString, attrs as CFDictionary)!)
        ctx.textPosition = CGPoint(x: 24, y: 28)
        CTLineDraw(line, ctx)
        let image = ctx.makeImage()!

        let recognized = await SubtitleImageOCR.recognizeText(in: image, language: "en")
        let text = try #require(recognized,
                                "the fallback read nothing, so the cue would have been dropped")
        #expect(text.contains("HELLO"))
        #expect(text.contains("123"))
        // Deliberately no assertion on how LONG this took, though the cost is half the point of
        // the sticky flag. Measured on this machine, the same test took 0.24 s, then 6.9 s, then
        // 61.4 s across three runs of the same code, because the fast model gets its own Neural
        // Engine precompile on a cold system cache exactly as the accurate one does. A wall clock
        // here measures the OS's cache, not the engine, and any bound over it is a coin toss that
        // fails for reasons that have nothing to do with its subject. What the flag guarantees is
        // structural and is visible in the code instead: with it set, the accurate request is
        // never constructed.
    }

    /// A language the fast model does not speak must not take the line down with it. Vision's fast
    /// list is six languages; the accurate one is thirty-three.
    @Test("a language the fallback does not support drops the pin, not the line")
    func fallbackDropsUnsupportedLanguagePin() async throws {
        SubtitleImageOCR.setAccurateUnavailableForTesting(true)
        defer { SubtitleImageOCR.setAccurateUnavailableForTesting(false) }

        let ctx = CGContext(data: nil, width: 480, height: 96, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 48, nil)
        let attrs: [CFString: Any] = [kCTFontAttributeName: font,
                                      kCTForegroundColorAttributeName: CGColor(red: 1, green: 1, blue: 1, alpha: 1)]
        let line = CTLineCreateWithAttributedString(
            CFAttributedStringCreate(kCFAllocatorDefault, "HELLO 123" as CFString, attrs as CFDictionary)!)
        ctx.textPosition = CGPoint(x: 24, y: 28)
        CTLineDraw(line, ctx)

        // Japanese: on the accurate list, not on the fast one.
        let text = await SubtitleImageOCR.recognizeText(in: ctx.makeImage()!, language: "ja")
        #expect(text?.contains("HELLO") == true,
                "an unsupported language pin took the whole recognition down: \(text ?? "nil")")
    }

    /// White text cropped to its ink, the way a Blu-ray PGS object is.
    private static func cueCroppedToItsInk(_ text: String) throws -> CGImage {
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: CTFontCreateWithName("Arial-BoldMT" as CFString, 32, nil),
            kCTForegroundColorAttributeName: CGColor(red: 1, green: 1, blue: 1, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(
            CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attrs as CFDictionary)!)
        let ink = CTLineGetImageBounds(line, try bitmapContext(8, 8))
        let ctx = try bitmapContext(Int(ink.width.rounded(.up)), Int(ink.height.rounded(.up)))
        ctx.textPosition = CGPoint(x: -ink.minX, y: -ink.minY)
        CTLineDraw(line, ctx)
        return try #require(ctx.makeImage())
    }

    private static func bitmapContext(_ width: Int, _ height: Int) throws -> CGContext {
        try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    }

    private static func blank(_ width: Int, _ height: Int) throws -> CGImage {
        let ctx = try bitmapContext(width, height)
        return try #require(ctx.makeImage())
    }

    /// The red channel of every pixel, top row first.
    private static func redRows(of image: CGImage) throws -> [[UInt8]] {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let ctx = try #require(CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return (0..<height).map { y in (0..<width).map { x in bytes[(y * width + x) * 4] } }
    }

    private static func isClose(_ a: CGRect, _ b: CGRect, within tolerance: Double = 1e-9) -> Bool {
        abs(a.minX - b.minX) < tolerance && abs(a.minY - b.minY) < tolerance
            && abs(a.maxX - b.maxX) < tolerance && abs(a.maxY - b.maxY) < tolerance
    }

    /// Real Vision. Without the border it read these as "•", nothing and "e left at 9:30 toda" on
    /// macOS 27.2. `eachReaderGetsItsOwnBorder` holds whatever an OS's reader makes of them.
    @Test("the fast reader reads a cue cropped to its ink in full (#552)", arguments: [
        ("HELLO 123", "en"), ("BONJOUR 456", nil), ("He left at 9:30 today", "en"),
    ] as [(String, String?)])
    func fastReaderReadsATightCropInFull(text: String, language: String?) async throws {
        SubtitleImageOCR.setAccurateUnavailableForTesting(true)
        defer { SubtitleImageOCR.setAccurateUnavailableForTesting(false) }

        let read = try #require(await SubtitleImageOCR.recognizeDetailed(
            in: Self.cueCroppedToItsInk(text), language: language))
        #expect(read.level == .fast)
        let words = text.split(separator: " ")
        #expect((read.text ?? "").hasPrefix(words[0]) && (read.text ?? "").hasSuffix(words[words.count - 1]),
                "read \(String(reflecting: read.text))")
        let line = try #require(read.lines.first)
        #expect(CGRect(x: 0, y: 0, width: 1, height: 1).contains(line.boundingBox), "\(line.boundingBox)")
        #expect(line.boundingBox.width > 0.9, "the line spans its whole crop: \(line.boundingBox)")
    }

    @Test("each reader gets its own border, and the fast one's boxes come back on the cue's picture (#552)")
    func eachReaderGetsItsOwnBorder() throws {
        SubtitleImageOCR.setAccurateUnavailableForTesting(false)
        defer { SubtitleImageOCR.setAccurateUnavailableForTesting(false) }

        // 100x20 takes a border of 8 for the fast reader, so its canvas is 116x36 and the picture its inner 100x20.
        let image = try Self.blank(100, 20)
        var given: [(level: VNRequestTextRecognitionLevel, width: Int, height: Int)] = []
        let read = SubtitleImageOCR.read(image, language: "en") { picture, level, _ in
            given.append((level, picture.width, picture.height))
            guard level == .fast else { return nil }
            // The picture's left half and upper half, as Vision reports it on the canvas (y up).
            let box = CGRect(x: 8.0 / 116, y: 18.0 / 36, width: 50.0 / 116, height: 10.0 / 36)
            return ([.init(text: "HELLO", confidence: 0.5, visionBox: box)], "en")
        }
        #expect(given.map(\.level) == [.accurate, .fast])
        let accurate = try #require(given.first), fast = try #require(given.last)
        #expect(accurate.width == 108 && accurate.height == 28, "a border of 4, not enlarged")
        #expect(abs(Double(fast.width) / Double(fast.height) - 116.0 / 36) < 0.02, "a border of 8, enlarged")
        #expect(read.level == .fast && read.language == "en" && read.text == "HELLO")
        let box = try #require(read.lines.first?.boundingBox)
        #expect(Self.isClose(box, CGRect(x: 0, y: 0, width: 0.5, height: 0.5)), "top-left origin: \(box)")
    }

    /// Without the border the accurate reader read a "HELLO 123" cropped to its hard-edged pixels as
    /// "TELLO 123" (macOS 27.3). Not tested on real Vision, for the reason `visionSynthetic` gives.
    @Test("an accurate reading's boxes come back on the cue's picture, and it never reaches the fast reader")
    func accurateReadingMapsBackOntoThePicture() throws {
        SubtitleImageOCR.setAccurateUnavailableForTesting(false)
        defer { SubtitleImageOCR.setAccurateUnavailableForTesting(false) }

        var levels: [VNRequestTextRecognitionLevel] = []
        let read = try SubtitleImageOCR.read(Self.blank(100, 20), language: nil) { picture, level, _ in
            levels.append(level)
            // Pixels 25 to 75 across and 10 to 15 up from the bottom of the picture, 4 further in on the canvas.
            #expect(picture.width == 108 && picture.height == 28)
            let box = CGRect(x: 29.0 / 108, y: 14.0 / 28, width: 50.0 / 108, height: 5.0 / 28)
            return ([.init(text: "HELLO", confidence: 1, visionBox: box)], nil)
        }
        #expect(levels == [.accurate])
        #expect(read.level == .accurate)
        let box = try #require(read.lines.first?.boundingBox)
        #expect(Self.isClose(box, CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.25)), "top-left origin: \(box)")
    }

    @Test("the accurate canvas is the picture inside 4 black pixels, or as it is near the size limit", arguments: [
        (30, 10, 4), (1, 1, 4), (4088, 2152, 4), (4089, 2152, 0), (4088, 2153, 0), (64, 2161, 0),
    ])
    func accurateCanvasPixels(width: Int, height: Int, border: Int) throws {
        let ctx = try Self.bitmapContext(width, height)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let white = try #require(ctx.makeImage())
        let canvas = try #require(SubtitleImageOCR.accurateCanvas(for: white))
        #expect(canvas.border == border)
        try #require(canvas.image.width == width + 2 * border && canvas.image.height == height + 2 * border)
        // The large ones are checked for size only; reading their pixels back costs seconds in a debug build.
        guard width <= 64, height <= 64 else { return }
        for (y, row) in try Self.redRows(of: canvas.image).enumerated() {
            for (x, red) in row.enumerated() {
                let inside = (border..<border + height).contains(y) && (border..<border + width).contains(x)
                #expect(inside ? red > 250 : red < 5, "pixel \(x),\(y) is \(red)")
            }
        }
    }

    @Test("a failed fast request reports no lines")
    func failedFastRequestReportsNoLines() throws {
        SubtitleImageOCR.setAccurateUnavailableForTesting(true)
        defer { SubtitleImageOCR.setAccurateUnavailableForTesting(false) }

        let read = try SubtitleImageOCR.read(Self.blank(100, 20), language: "en") { _, _, _ in nil }
        #expect(read.lines.isEmpty && read.level == .fast && read.language == nil)
    }

    /// Width and height of a picture, then the border and the size its canvas must have.
    @Test("the fast canvas is bounded at both ends", arguments: [
        (250, 37, 15, 669, 160),       // enlarged to 160 tall
        (2, 1, 8, 72, 68),             // enlarged by the 4x cap
        (1900, 60, 24, 1948, 108),     // already wider than 1024
        (720, 576, 32, 784, 640),      // a DVD plane
        (1920, 1080, 32, 1984, 1144),  // a full HD plane
        (4032, 2096, 32, 4096, 2160),  // the largest that takes the border
        (4033, 2096, 0, 4033, 2096),   // one column too wide for it
        (4096, 2160, 0, 4096, 2160),
    ])
    func fastCanvasIsBounded(width: Int, height: Int, border: Int, canvasWidth: Int, canvasHeight: Int) throws {
        let canvas = try #require(SubtitleImageOCR.fastCanvas(for: Self.blank(width, height)))
        #expect(canvas.border == border)
        #expect(canvas.image.width == canvasWidth && canvas.image.height == canvasHeight,
                "\(canvas.image.width)x\(canvas.image.height)")
    }

    @Test("a picture past the canvas ceiling is read as it is")
    func oversizedPictureIsReadAsItIs() throws {
        SubtitleImageOCR.setAccurateUnavailableForTesting(true)
        defer { SubtitleImageOCR.setAccurateUnavailableForTesting(false) }

        let image = try Self.blank(64, 2161)
        #expect(SubtitleImageOCR.fastCanvas(for: image) == nil)
        let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        let read = SubtitleImageOCR.read(image, language: nil) { picture, _, _ in
            #expect(picture.width == 64 && picture.height == 2161)
            return ([.init(text: "HELLO", confidence: 1, visionBox: whole)], nil)
        }
        #expect(read.lines.first?.boundingBox == whole)
    }

    @Test("the fast canvas is the picture inside an opaque black border")
    func fastCanvasPixels() throws {
        // 300x150 takes a border of 32 and is not enlarged (364x214), so pixels map one to one.
        let ctx = try Self.bitmapContext(300, 150)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 150))
        let white = try #require(ctx.makeImage())
        let canvas = try #require(SubtitleImageOCR.fastCanvas(for: white))
        try #require(canvas.image.width == 364 && canvas.image.height == 214)
        let rows = try Self.redRows(of: canvas.image)
        for (y, row) in rows.enumerated() {
            for x in [0, 31, 32, 331, 332, 363] {
                let inside = (32..<182).contains(y) && (32..<332).contains(x)
                #expect(inside ? row[x] > 250 : row[x] < 5, "pixel \(x),\(y) is \(row[x])")
            }
        }
    }

    @Test("a box on the fast canvas maps back onto the picture and stays inside it")
    func fastCanvasBoxMapping() throws {
        // A 100x20 picture with a border of 10 on a 120x40 canvas.
        let canvas = try SubtitleImageOCR.Canvas(image: Self.blank(1, 1), border: 10, sourceWidth: 100, sourceHeight: 20)
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        func onCanvas(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> CGRect {
            CGRect(x: x / 120, y: y / 40, width: width / 120, height: height / 40)
        }
        #expect(Self.isClose(canvas.sourceBox(onCanvas(10, 10, 100, 20)), unit), "the whole picture")
        #expect(Self.isClose(canvas.sourceBox(onCanvas(35, 15, 50, 5)),
                             CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.25)), "a part of it")
        #expect(Self.isClose(canvas.sourceBox(unit), unit), "a box reaching into the border is clamped")
        let outside = canvas.sourceBox(onCanvas(0, 0, 5, 5))
        #expect(outside.width == 0 && outside.height == 0, "a box in the border holds nothing of the picture")

        let bare = try SubtitleImageOCR.Canvas(image: Self.blank(1, 1), border: 0, sourceWidth: 100, sourceHeight: 20)
        let box = CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.25)
        #expect(Self.isClose(bare.sourceBox(box), box), "no border, no move")
    }
}

@Suite("Subtitle recognition executor", .timeLimit(.minutes(3)))
struct SubtitleOCRExecutorTests {
    @Test("a blocked recognition leaves the cooperative executor free")
    func blockedRecognitionAllowsProgress() async throws {
        let executor = SubtitleImageOCR.Executor()
        let entered = AtomicBool(false)
        let onTask = AtomicBool(true)
        let onMain = AtomicBool(true)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let recognition = Task {
            await executor.run {
                onTask.set(withUnsafeCurrentTask { $0 != nil })
                onMain.set(Thread.isMainThread)
                entered.set(true)
                release.wait()
                return "recognized"
            }
        }
        defer { recognition.cancel() }
        try await waitFor { entered.get() }
        #expect(!onTask.get(), "Vision must not synchronously occupy a Swift task's executor")
        #expect(!onMain.get())
        release.signal()
        #expect(await recognition.value == "recognized")
    }

    @Test("cancellation keeps active admission occupied and removes queued work")
    func cancellationKeepsAdmissionUntilNativeReturn() async throws {
        let executor = SubtitleImageOCR.Executor()
        let entered = AtomicBool(false)
        let queuedRan = AtomicBool(false)
        let replacementRan = AtomicBool(false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let recognition = Task {
            await executor.run {
                entered.set(true)
                release.wait()
                return "completed cue"
            }
        }
        defer { recognition.cancel() }
        try await waitFor { entered.get() }
        let queued = Task {
            await executor.run { queuedRan.set(true); return "cancelled cue" }
        }
        defer { queued.cancel() }
        try await waitFor { await executor.pendingCount == 1 }
        queued.cancel()
        #expect(await queued.value == nil)
        #expect(!queuedRan.get())
        recognition.cancel()
        let replacement = Task {
            await executor.run { replacementRan.set(true); return "replacement" }
        }
        defer { replacement.cancel() }
        try await waitFor { await executor.pendingCount == 1 }
        #expect(!replacementRan.get(), "cancellation must not free a running native operation's slot")
        release.signal()
        #expect(await recognition.value == "completed cue")
        #expect(await replacement.value == "replacement")
    }

    @Test("concurrent callers never overlap native recognition")
    func concurrentRecognitionIsBounded() async throws {
        let executor = SubtitleImageOCR.Executor()
        let counter = RecognitionCounter()
        let entered = AtomicBool(false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let first = Task {
            await executor.run {
                counter.begin()
                defer { counter.end() }
                entered.set(true)
                release.wait()
                return "recognized"
            }
        }
        defer { first.cancel() }
        try await waitFor { entered.get() }
        let queued = (0..<19).map { _ in
            Task {
                await executor.run {
                    counter.begin()
                    defer { counter.end() }
                    return "recognized"
                }
            }
        }
        defer { queued.forEach { $0.cancel() } }
        try await waitFor { await executor.pendingCount == 19 }
        #expect(counter.maximum == 1)
        release.signal()
        #expect(await first.value == "recognized")
        for task in queued { #expect(await task.value == "recognized") }
        #expect(counter.maximum == 1)
    }

    @MainActor
    @Test("cancelling an unfinished embedded batch invalidates only its advanced coverage")
    func cancelledBatchIsCollectedAgain() throws {
        let engine = try AetherEngine()
        engine.subtitleOCRArmedOrdinal = 0
        engine.subtitleOCRBatchInFlight = true
        engine.subtitleOCRCursors[0] = SubtitleDrainCursor(lastDecodedPts: 120, lastPlayhead: 100)
        engine.subtitleOCRPendingStates[0] = SubtitleOCRPendingState()
        engine.subtitleOCRCursors[1] = SubtitleDrainCursor(lastDecodedPts: 80, lastPlayhead: 60)
        engine.cancelSubtitleOCRWorker()
        #expect(engine.subtitleOCRCursors[0] == nil)
        #expect(engine.subtitleOCRPendingStates[0] == nil)
        #expect(engine.subtitleOCRCursors[1]?.lastDecodedPts == 80)
        #expect(!engine.subtitleOCRBatchInFlight)
        engine.subtitleOCRArmedOrdinal = 1
        engine.cancelSubtitleOCRWorker()
        #expect(engine.subtitleOCRCursors[1]?.lastDecodedPts == 80,
                "completed coverage must survive re-selection")
    }

    @Test("cancelling a batch retains its completed cue in the originally captured store")
    func cancellationRetainsCompletedCue() async throws {
        let original = NativeSubtitleCueStore()
        let replacement = NativeSubtitleCueStore()
        let entered = AtomicBool(false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let fill = Task {
            await SubtitleImageOCR.appendRecognized(
                cues: [imageCue(1, 10, 12), imageCue(2, 12, 14)], language: "eng",
                to: original
            ) { _, _ in
                entered.set(true)
                release.wait()
                return "completed cue"
            }
        }
        defer { fill.cancel() }
        try await waitFor { entered.get() }
        fill.cancel()
        release.signal()
        await fill.value
        let retained = original.snapshotCues()
        #expect(retained.count == 1)
        #expect(retained.first?.text == "completed cue")
        #expect(retained.first?.startTime == 10)
        #expect(replacement.cueCount == 0)
    }
}

private final class RecognitionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private var highWater = 0

    func begin() {
        lock.lock()
        active += 1
        highWater = max(highWater, active)
        lock.unlock()
    }

    func end() {
        lock.lock()
        active -= 1
        lock.unlock()
    }

    var maximum: Int {
        lock.lock()
        defer { lock.unlock() }
        return highWater
    }
}

private func imageCue(_ id: Int, _ start: Double, _ end: Double) -> SubtitleCue {
    // Minimal 1x1 image body; only timing matters for the pending state.
    let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let image = SubtitleImage(cgImage: ctx.makeImage()!, position: .zero, canvasSize: .zero)
    return SubtitleCue(id: id, startTime: start, endTime: end, body: .image(image))
}

@Suite("OCR pending-composition end clamp")
struct SubtitleOCRPendingStateTests {
    @Test("the next event closes an open composition at its PTS; earlier real ends survive")
    func clampSemantics() {
        var state = SubtitleOCRPendingState()
        // Placeholder end (start+5) still open at the next event: clamps to event PTS.
        #expect(state.consume(eventPts: 10, cues: [imageCue(1, 10, 15)], trimAt: nil).isEmpty)
        let closed = state.consume(eventPts: 12, cues: [imageCue(2, 12, 17)], trimAt: nil)
        #expect(closed.map(\.id) == [1])
        #expect(closed[0].endTime == 12)
        // Real earlier end survives a later successor.
        var s2 = SubtitleOCRPendingState()
        _ = s2.consume(eventPts: 10, cues: [imageCue(3, 10, 11.5)], trimAt: nil)
        let c2 = s2.consume(eventPts: 20, cues: [], trimAt: 20)
        #expect(c2[0].endTime == 11.5)
    }

    @Test("a clear event closes via trimAt; expired emits with the decoder end at EOF")
    func clearAndExpiry() {
        var state = SubtitleOCRPendingState()
        _ = state.consume(eventPts: 10, cues: [imageCue(1, 10, 15)], trimAt: nil)
        let cleared = state.consume(eventPts: 13, cues: [], trimAt: 13)
        #expect(cleared[0].endTime == 13)
        _ = state.consume(eventPts: 30, cues: [imageCue(2, 30, 35)], trimAt: nil)
        #expect(state.expired(asOf: 36).isEmpty)          // margin not yet passed
        let expired = state.expired(asOf: 38)             // 35 + 2s margin crossed, no successor
        #expect(expired.map(\.id) == [2])
        #expect(expired[0].endTime == 35)
        #expect(state.expired(asOf: 60).isEmpty)          // emitted only once
    }
}
