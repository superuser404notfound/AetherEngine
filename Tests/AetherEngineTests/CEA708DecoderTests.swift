import Testing
@testable import AetherEngine

// The CEA-708 (DTVCC) decoder: service blocks in, per-service "show this text" and "clear" out.
// Every byte here is synthetic.
@Suite("CEA708Decoder window and text decoding", .timeLimit(.minutes(3)))
struct CEA708DecoderTests {

    private typealias Bytes = CEA708TestBytes
    private typealias Event = CEA708Decoder.Event

    /// Feed service bytes as one frame at `pts` and collect what changed.
    @discardableResult
    private func frame(_ decoder: CEA708Decoder, service: Int = 1, _ bytes: [UInt8], at pts: Double,
                       afterSequenceBreak: Bool = false) -> [Event] {
        decoder.feed(.init(data: Bytes.serviceBlocks(service, bytes), afterSequenceBreak: afterSequenceBreak),
                     pts: pts)
        return decoder.advance(to: pts)
    }

    private func display(_ text: String, at pts: Double, service: Int = 1) -> Event {
        Event(service: service, pts: pts, action: .display(text))
    }

    // MARK: Pop-on

    @Test("A hidden window shows its text when it is displayed and clears when it is deleted")
    func popOnDisplayAndDelete() {
        let d = CEA708Decoder()
        let loading = frame(d, Bytes.defineWindow(0, visible: false, rows: 2)
                            + Bytes.setPenLocation(row: 0, column: 4) + Bytes.text("FIRST LINE")
                            + Bytes.setPenLocation(row: 1, column: 0) + Bytes.text("SECOND"), at: 1.0)
        #expect(loading.isEmpty)
        #expect(frame(d, Bytes.displayWindows(0x01), at: 1.5) == [display("FIRST LINE\nSECOND", at: 1.5)])
        #expect(frame(d, Bytes.deleteWindows(0x01), at: 3.0) == [Event(service: 1, pts: 3.0, action: .clear)])
    }

    @Test("Toggling swaps the shown window for the loaded one in a single change")
    func popOnToggle() {
        let d = CEA708Decoder()
        frame(d, Bytes.defineWindow(0, visible: false, rows: 1) + Bytes.text("ONE"), at: 1.0)
        #expect(frame(d, Bytes.toggleWindows(0xFF), at: 1.2) == [display("ONE", at: 1.2)])
        frame(d, Bytes.defineWindow(1, visible: false, rows: 1) + Bytes.text("TWO"), at: 2.0)
        // Clear the shown window and toggle both: the frame ends with only window 1 visible.
        #expect(frame(d, Bytes.clearWindows(0x01) + Bytes.toggleWindows(0xFF), at: 2.2) == [display("TWO", at: 2.2)])
    }

    @Test("Hiding a window clears its text from the screen and showing it brings the text back")
    func hideAndShow() {
        let d = CEA708Decoder()
        frame(d, Bytes.defineWindow(0, visible: false, rows: 1) + Bytes.text("KEPT") + Bytes.displayWindows(0x01), at: 1.0)
        #expect(frame(d, Bytes.hideWindows(0x01), at: 2.0) == [Event(service: 1, pts: 2.0, action: .clear)])
        #expect(frame(d, Bytes.displayWindows(0x01), at: 3.0) == [display("KEPT", at: 3.0)])
    }

    @Test("Defining a window again with more rows keeps the first row's text")
    func redefinitionGrowsWindow() {
        let d = CEA708Decoder()
        frame(d, Bytes.defineWindow(1, visible: false, rows: 1) + Bytes.text("TOP"), at: 1.0)
        frame(d, Bytes.defineWindow(1, visible: false, rows: 2)
              + Bytes.setPenLocation(row: 1, column: 0) + Bytes.text("BOTTOM"), at: 1.1)
        #expect(frame(d, Bytes.displayWindows(0x02), at: 1.2) == [display("TOP\nBOTTOM", at: 1.2)])
    }

    @Test("A row filled past the width its window declares keeps every character")
    func overfilledRowKeepsText() {
        let d = CEA708Decoder()
        let line = "FORTY CHARACTERS SENT INTO THIRTY-TWO..."
        #expect(line.count == 40)
        frame(d, Bytes.defineWindow(0, visible: false, rows: 1, columns: 32) + Bytes.text(line), at: 1.0)
        #expect(frame(d, Bytes.displayWindows(0x01), at: 1.2) == [display(line, at: 1.2)])
    }

    @Test("Windows are read top to bottom by their place on screen, not by their number")
    func windowOrder() {
        let d = CEA708Decoder()
        frame(d, Bytes.defineWindow(0, visible: false, rows: 1, anchorVertical: 90) + Bytes.text("LOWER"), at: 1.0)
        frame(d, Bytes.defineWindow(1, visible: false, rows: 1, anchorVertical: 10) + Bytes.text("UPPER"), at: 1.0)
        #expect(frame(d, Bytes.displayWindows(0x03), at: 1.5) == [display("UPPER\nLOWER", at: 1.5)])
    }

    // MARK: Roll-up and painted text

    @Test("A carriage return on the last row scrolls the window and shows what it holds")
    func rollUpScrolls() {
        let d = CEA708Decoder()
        let line = { (text: String) in
            Bytes.setPenLocation(row: 1, column: 0) + Bytes.carriageReturn + Bytes.text(text)
        }
        #expect(frame(d, Bytes.defineWindow(0, visible: true, rows: 2) + line("LINE ONE"), at: 1.0)
                == [display("LINE ONE", at: 1.0)])
        #expect(frame(d, line("LINE TWO"), at: 2.0) == [display("LINE ONE\nLINE TWO", at: 2.0)])
        #expect(frame(d, line("LINE THREE"), at: 3.0) == [display("LINE TWO\nLINE THREE", at: 3.0)])
    }

    @Test("Text painted into a visible window shows after the quiet period, stamped at its last character")
    func paintedTextWaitsForQuiet() {
        let d = CEA708Decoder()
        #expect(frame(d, Bytes.defineWindow(0, visible: true, rows: 1) + Bytes.text("HE"), at: 1.0).isEmpty)
        #expect(frame(d, Bytes.text("LLO") + Bytes.endOfText, at: 1.2).isEmpty)
        // Frames without 708 bytes still move the clock.
        #expect(d.advance(to: 1.2 + CEA708Decoder.quietFlushSeconds - 0.01).isEmpty)
        #expect(d.advance(to: 1.2 + CEA708Decoder.quietFlushSeconds) == [display("HELLO", at: 1.2)])
        #expect(d.advance(to: 5.0).isEmpty)
    }

    @Test("Typing that keeps going is held until the line's carriage return")
    func steadyTypingShowsOnCarriageReturn() {
        let d = CEA708Decoder()
        frame(d, Bytes.defineWindow(0, visible: true, rows: 2) + Bytes.setPenLocation(row: 1, column: 0), at: 0)
        var events: [Event] = []
        for (i, word) in ["A ", "LINE ", "TYPED ", "LIVE"].enumerated() {
            events += frame(d, Bytes.text(word) + Bytes.endOfText, at: 0.1 + Double(i) * 0.3)
        }
        #expect(events.isEmpty)
        #expect(frame(d, Bytes.carriageReturn, at: 1.1) == [display("A LINE TYPED LIVE", at: 1.1)])
    }

    @Test("Text still waiting for its quiet period is shown before a command removes it",
          arguments: [Bytes.clearWindows(0x01), Bytes.deleteWindows(0x01), Bytes.hideWindows(0x01),
                      Bytes.toggleWindows(0x01), Bytes.reset, [0x0C], [0x0E],
                      Bytes.defineWindow(0, visible: false, rows: 2)])
    func pendingTextIsShownBeforeItIsRemoved(removal: [UInt8]) {
        let d = CEA708Decoder()
        frame(d, Bytes.defineWindow(0, visible: true, rows: 2), at: 0.9)
        var events: [Event] = []
        for (i, word) in ["TYPED ", "WITHOUT ", "A ", "PAUSE"].enumerated() {
            events += frame(d, Bytes.text(word), at: 1.0 + Double(i) * 0.3)
        }
        #expect(events.isEmpty)
        // 0.3 s after the last character: the quiet period has not run out.
        #expect(frame(d, removal, at: 2.2)
                == [display("TYPED WITHOUT A PAUSE", at: 1.9), Event(service: 1, pts: 2.2, action: .clear)])
    }

    @Test("A break in the packet sequence shows the text that was still waiting, then clears")
    func pendingTextIsShownBeforeASequenceBreak() {
        let d = CEA708Decoder()
        frame(d, Bytes.defineWindow(0, visible: true, rows: 1) + Bytes.text("ON SCREEN"), at: 1.0)
        #expect(frame(d, Bytes.text("ORPHAN"), at: 1.3, afterSequenceBreak: true)
                == [display("ON SCREEN", at: 1.0), Event(service: 1, pts: 1.3, action: .clear)])
    }

    @Test("A one-row roll-up window shows each line before its carriage return scrolls it away")
    func oneRowRollUpKeepsEveryLine() {
        let d = CEA708Decoder()
        frame(d, Bytes.defineWindow(0, visible: true, rows: 1), at: 0.9)
        var events: [Event] = []
        // Live typing: a word every 0.35 s, and the next line's carriage return 0.3 s after the last word.
        for (i, last) in ["ONE", "TWO", "THREE"].enumerated() {
            let start = 1.0 + Double(i)
            events += frame(d, Bytes.carriageReturn + Bytes.text("LINE"), at: start)
            events += frame(d, Bytes.text(" NUMBER"), at: start + 0.35)
            events += frame(d, Bytes.text(" " + last), at: start + 0.7)
        }
        events += d.advance(to: 4.5)
        #expect(events.map(\.action) == [
            .display("LINE"), .display("LINE NUMBER ONE"),
            .display("LINE"), .display("LINE NUMBER TWO"),
            .display("LINE"), .display("LINE NUMBER THREE"),
        ])
        #expect(events.contains(display("LINE NUMBER ONE", at: 1.7)))
    }

    @Test("Text painted and removed in the same frame was never on screen and is not shown")
    func textRemovedInItsOwnFrameIsNotShown() {
        let d = CEA708Decoder()
        frame(d, Bytes.defineWindow(0, visible: true, rows: 1), at: 0.9)
        #expect(frame(d, Bytes.text("GONE AT ONCE") + Bytes.clearWindows(0x01), at: 1.0).map(\.action) == [.clear])
        #expect(d.advance(to: 5.0).isEmpty)
    }

    @Test("Defining a visible window again with the same shape is not a display change")
    func identicalRedefinitionIsQuiet() {
        let d = CEA708Decoder()
        frame(d, Bytes.defineWindow(0, visible: true, rows: 2) + Bytes.setPenLocation(row: 1, column: 0), at: 0)
        frame(d, Bytes.text("STILL TYPING"), at: 0.1)
        #expect(frame(d, Bytes.defineWindow(0, visible: true, rows: 2) + Bytes.styling, at: 0.2).isEmpty)
    }

    @Test("Painted text that never got its quiet period is flushed at end of stream")
    func flushShowsPendingText() {
        let d = CEA708Decoder()
        frame(d, Bytes.defineWindow(0, visible: true, rows: 1) + Bytes.text("LAST WORDS"), at: 9.0)
        #expect(d.flush() == [display("LAST WORDS", at: 9.0)])
        #expect(d.flush().isEmpty)
    }

    // MARK: Characters

    @Test("G0, G1, G2 and G3 map to their characters")
    func codeSets() {
        let d = CEA708Decoder()
        let bytes: [UInt8] = Bytes.defineWindow(0, visible: false, rows: 1)
            + [0x41, 0x7F]                       // G0: A, music note
            + [0xE9, 0xF1]                       // G1: Latin-1 é, ñ
            + [0x10, 0x25, 0x10, 0x39]           // G2: ellipsis, trade mark
            + [0x10, 0xA0]                       // G3: the CC sign
            + [0x10, 0x26]                       // G2 code the standard leaves undefined
            + Bytes.displayWindows(0x01)
        #expect(frame(d, bytes, at: 1.0) == [display("A♪éñ…™㏄_", at: 1.0)])
    }

    @Test("Styling commands and the skipped C0, C2 and C3 codes consume their parameters")
    func skippedCommands() {
        let d = CEA708Decoder()
        let bytes: [UInt8] = Bytes.defineWindow(0, visible: false, rows: 1)
            + Bytes.styling
            + [0x8D, 0x0A, 0x8E]                           // Delay 1 s, DelayCancel
            + [0x11, 0x41]                                 // C0 with one parameter byte
            + [0x19, 0x41, 0x42]                           // C0 with two
            + [0x10, 0x09, 0x41]                           // C2 with one
            + [0x10, 0x12, 0x41, 0x42]                     // C2 with two
            + [0x10, 0x1A, 0x41, 0x42, 0x43]               // C2 with three
            + [0x10, 0x81, 0x41, 0x42, 0x43, 0x44]         // C3 with four
            + [0x10, 0x89, 0x41, 0x42, 0x43, 0x44, 0x45]   // C3 with five
            + [0x10, 0x91, 0x02, 0x41, 0x42]               // C3 variable length, two bytes
            + Bytes.text("OK") + Bytes.displayWindows(0x01)
        #expect(frame(d, bytes, at: 1.0) == [display("OK", at: 1.0)])
    }

    @Test("16-bit characters with a zero high byte are Unicode, others read as EUC-KR")
    func wideCharactersEUCKR() {
        let d = CEA708Decoder()
        // "[" as a 16-bit code, then the two EUC-KR syllables 0xB1E2 and 0xC0DA, then "]".
        let bytes = Bytes.defineWindow(0, visible: false, rows: 1)
            + Bytes.wide(0x005B) + Bytes.wide(0xB1E2) + Bytes.wide(0xC0DA) + Bytes.wide(0x005D)
            + Bytes.displayWindows(0x01)
        #expect(frame(d, bytes, at: 1.0) == [display("[\u{AE30}\u{C790}]", at: 1.0)])
    }

    @Test("Two 16-bit codes EUC-KR cannot hold make the whole service Unicode, earlier cells included")
    func wideCharactersUnicode() {
        let d = CEA708Decoder()
        // U+B1E2 fits the EUC-KR byte ranges, U+4E2D and U+6587 do not: all three are meant as Unicode.
        frame(d, Bytes.defineWindow(0, visible: false, rows: 1) + Bytes.wide(0xB1E2), at: 1.0)
        frame(d, Bytes.wide(0x4E2D) + Bytes.wide(0x6587), at: 1.1)
        #expect(frame(d, Bytes.displayWindows(0x01), at: 1.2) == [display("\u{B1E2}\u{4E2D}\u{6587}", at: 1.2)])
        #expect(CEA708Decoder.fitsEUCKR(0xB1E2))
        #expect(!CEA708Decoder.fitsEUCKR(0x4E2D))
    }

    @Test("One damaged 16-bit code does not turn a Korean service into Unicode")
    func oneDamagedCodeKeepsEUCKR() {
        let d = CEA708Decoder()
        // 0x1234 stands for a code hit by a transmission error, between two EUC-KR syllables.
        let bytes = Bytes.defineWindow(0, visible: false, rows: 1)
            + Bytes.wide(0xB1E2) + Bytes.wide(0x1234) + Bytes.wide(0xC0DA) + Bytes.displayWindows(0x01)
        #expect(frame(d, bytes, at: 1.0) == [display("\u{AE30}\u{1234}\u{C790}", at: 1.0)])
    }

    @Test("Codes outside EUC-KR stop counting once they are older than the history")
    func characterSetEvidenceAgesOut() {
        let d = CEA708Decoder()
        frame(d, Bytes.defineWindow(0, visible: false, rows: 1) + Bytes.wide(0x1234) + Bytes.wide(0x1235), at: 1.0)
        // Enough Korean text to push both damaged codes out of the history.
        let korean = (0..<CEA708Decoder.p16HistoryLength).flatMap { _ in Bytes.wide(0xB1E2) }
        frame(d, Bytes.clearWindows(0x01) + Bytes.setPenLocation(row: 0, column: 0) + korean, at: 2.0)
        #expect(frame(d, Bytes.displayWindows(0x01), at: 2.1)
                == [display(String(repeating: "\u{AE30}", count: CEA708Decoder.p16HistoryLength), at: 2.1)])
    }

    @Test("A break in the packet sequence forgets which character set the service used")
    func sequenceBreakForgetsCharacterSet() {
        let d = CEA708Decoder()
        frame(d, Bytes.defineWindow(0, visible: false, rows: 1) + Bytes.wide(0x1234) + Bytes.wide(0x1235), at: 1.0)
        let after = Bytes.defineWindow(0, visible: false, rows: 1) + Bytes.wide(0xB1E2) + Bytes.displayWindows(0x01)
        #expect(frame(d, after, at: 2.0, afterSequenceBreak: true) == [display("\u{AE30}", at: 2.0)])
    }

    // MARK: Services and framing

    @Test("Each service decodes into its own windows, extended service numbers included")
    func servicesAreSeparate() {
        let d = CEA708Decoder()
        let english = Bytes.defineWindow(0, visible: false, rows: 1) + Bytes.text("HELLO") + Bytes.displayWindows(0x01)
        let spanish = Bytes.defineWindow(0, visible: false, rows: 1) + Bytes.text("HOLA") + Bytes.displayWindows(0x01)
        let french = Bytes.defineWindow(0, visible: false, rows: 1) + Bytes.text("SALUT") + Bytes.displayWindows(0x01)
        d.feed(.init(data: Bytes.serviceBlocks(1, english) + Bytes.serviceBlocks(2, spanish)
                     + Bytes.serviceBlocks(9, french), afterSequenceBreak: false), pts: 1.0)
        #expect(d.advance(to: 1.0) == [display("HELLO", at: 1.0, service: 1),
                                       display("HOLA", at: 1.0, service: 2),
                                       display("SALUT", at: 1.0, service: 9)])
        #expect(d.servicesWithText == [1, 2, 9])
    }

    @Test("A service that only sends commands never counts as carrying text")
    func commandOnlyServiceHasNoText() {
        let d = CEA708Decoder()
        frame(d, service: 2, Bytes.deleteWindows(0x0F), at: 1.0)
        frame(d, service: 3, Bytes.defineWindow(0, visible: true, rows: 2) + Bytes.text("   "), at: 1.0)
        #expect(d.servicesWithText.isEmpty)
        #expect(d.lastTextPTS(service: 2) == nil)
        frame(d, service: 3, Bytes.text("X"), at: 2.0)
        #expect(d.servicesWithText == [3])
        #expect(d.lastTextPTS(service: 3) == 2.0)
    }

    @Test("A null service block ends the packet: bytes after it are padding")
    func nullBlockEndsPacket() {
        let d = CEA708Decoder()
        let real = Bytes.serviceBlocks(1, Bytes.defineWindow(0, visible: false, rows: 1) + Bytes.text("REAL")
                                       + Bytes.displayWindows(0x01))
        let afterNull = Bytes.serviceBlocks(1, Bytes.text("JUNK"))
        d.feed(.init(data: real + [0x00] + afterNull, afterSequenceBreak: false), pts: 1.0)
        #expect(d.advance(to: 1.0) == [display("REAL", at: 1.0)])
    }

    @Test("A command split over two service blocks is put back together")
    func commandAcrossBlocks() {
        let d = CEA708Decoder()
        let define = Bytes.defineWindow(0, visible: false, rows: 1)
        d.feed(.init(data: Bytes.serviceBlock(1, Array(define.prefix(3))), afterSequenceBreak: false), pts: 1.0)
        d.feed(.init(data: Bytes.serviceBlock(1, Array(define.dropFirst(3)) + Bytes.text("WHOLE")
                                              + Bytes.displayWindows(0x01)), afterSequenceBreak: false), pts: 1.0)
        #expect(d.advance(to: 1.0) == [display("WHOLE", at: 1.0)])
    }

    @Test("Text sent before any window exists is dropped")
    func textWithoutWindow() {
        let d = CEA708Decoder()
        #expect(frame(d, Bytes.text("NOWHERE") + Bytes.carriageReturn, at: 1.0).isEmpty)
        #expect(d.advance(to: 5.0).isEmpty)
        #expect(d.servicesWithText.isEmpty)
    }

    @Test("A packet after a sequence break starts from an empty screen")
    func sequenceBreakClearsWindows() {
        let d = CEA708Decoder()
        frame(d, Bytes.defineWindow(0, visible: false, rows: 1) + Bytes.text("SHOWN") + Bytes.displayWindows(0x01), at: 2.0)
        let events = frame(d, Bytes.text("ORPHAN"), at: 3.0, afterSequenceBreak: true)
        #expect(events == [Event(service: 1, pts: 3.0, action: .clear)])
    }

    @Test("Reset, as a command and as a call, removes every window")
    func resets() {
        let d = CEA708Decoder()
        frame(d, Bytes.defineWindow(0, visible: false, rows: 1) + Bytes.text("GONE") + Bytes.displayWindows(0x01), at: 1.0)
        #expect(frame(d, Bytes.reset, at: 2.0) == [Event(service: 1, pts: 2.0, action: .clear)])
        frame(d, Bytes.defineWindow(0, visible: false, rows: 1) + Bytes.text("AGAIN") + Bytes.displayWindows(0x01), at: 3.0)
        d.reset()
        #expect(d.servicesWithText.isEmpty)
        #expect(frame(d, Bytes.displayWindows(0x01), at: 4.0).isEmpty)
    }
}
