import Foundation

/// CEA-708 (DTVCC) caption decoder. Takes the packets `DTVCCPacketAssembler` builds and produces, per
/// caption service, the same kind of `Action` the 608 decoder does: show this text, or clear it.
///
/// What it follows: service blocks (extended service numbers included), the C0, C1, G0, G1, G2 and G3
/// code sets, 16-bit characters (P16), and the eight windows of a service (define, set current, show,
/// hide, toggle, clear, delete, pen location, carriage return, form feed, backspace, reset).
///
/// What it parses and skips: pen and window colours, fonts, pen attributes, window positions (used only
/// to order windows top to bottom), print and scroll directions other than left to right and bottom to
/// top, and the delay command. The output is plain text, like the 608 decoder's. To keep styling,
/// store the pen on each `Cell` where `Service.execute` now skips the pen commands, and have `render`
/// return runs (`SubtitleTextRun`) instead of a string. Window anchors are kept and could become a
/// cue's `SubtitleTextPlacement`. `flush()` is for the end of a stream; nothing calls it yet.
///
/// When text is shown. A real receiver paints every character as it arrives. Doing that here would
/// publish a cue per keystroke, so text is shown at three kinds of moment:
///
/// - A window command or a carriage return changed what is visible: at once.
/// - Characters went into a visible window and nothing followed for `quietFlushSeconds`: then, stamped
///   at the last character's time. Broadcasts that send the carriage return first and the line after it
///   would otherwise run one line behind.
/// - A command is about to remove text that still waits for that quiet period: first the text, stamped
///   at its last character's time, then the command's result. Otherwise that text would never be shown.
///
/// Not thread-safe; the owning `ClosedCaptionTap` calls it under its lock.
final class CEA708Decoder {

    enum Action: Equatable {
        /// The visible text of the service changed to this (rows joined with "\n").
        case display(String)
        /// Nothing of the service is visible any more.
        case clear
    }

    struct Event: Equatable {
        /// Caption service number, 1 to 63.
        let service: Int
        /// Presentation time the action takes effect at, in seconds.
        let pts: Double
        let action: Action
    }

    /// How long a visible window must go without a new character before painted text is shown.
    static let quietFlushSeconds: Double = 0.5

    static let windowCount = 8
    static let maximumRows = 15
    static let maximumColumns = 42
    /// How many of a service's latest 16-bit codes decide its character set, and how many of them
    /// must fall outside EUC-KR for the service to count as Unicode. One damaged code in a Korean
    /// stream is then one wrong character, not a service read as Unicode from there on.
    static let p16HistoryLength = 16
    static let p16UnicodeEvidence = 2

    private var services: [Int: Service] = [:]
    /// EUC-KR conversions already made, by 16-bit code.
    private var eucKRCache: [UInt16: Character] = [:]

    /// Clear all state. Called on a seek discontinuity.
    func reset() {
        services.removeAll()
    }

    /// Time of the last non-space character the service wrote into a window, nil when it never has.
    /// A service that only sends commands (or nothing) never counts as carrying captions.
    func lastTextPTS(service: Int) -> Double? { services[service]?.lastTextPTS }

    /// Services that have written at least one non-space character, in ascending order.
    var servicesWithText: [Int] {
        services.filter { $0.value.lastTextPTS != nil }.keys.sorted()
    }

    // MARK: - Input

    /// Decode one DTVCC packet that completed at presentation time `pts`. Call `advance(to:)` after
    /// the packets of a frame to collect what changed.
    func feed(_ packet: DTVCCPacketAssembler.Packet, pts: Double) {
        if packet.afterSequenceBreak {
            for service in services.values { service.deleteAllWindows(at: pts, decoder: self) }
        }
        let data = packet.data
        var i = 0
        while i < data.count {
            let header = data[i]
            i += 1
            var number = Int(header >> 5)
            let size = Int(header & 0x1F)
            if number == 7, size != 0 {
                guard i < data.count else { return }
                number = Int(data[i] & 0x3F)
                i += 1
                if number < 7 { number = -1 }   // not a valid extended number: skip the block
            }
            guard number != 0 else { return }   // null block: the rest of the packet is padding
            guard i + size <= data.count else { return }
            if number > 0, size > 0 {
                let service = services[number] ?? {
                    let created = Service()
                    services[number] = created
                    return created
                }()
                service.consume(data[i..<(i + size)], pts: pts, decoder: self)
            }
            i += size
        }
    }

    /// Collect the display changes up to presentation time `pts`. Call once per frame of caption
    /// data, whether or not the frame carried 708 bytes: it is also the clock for the quiet rule.
    func advance(to pts: Double) -> [Event] {
        var events: [Event] = []
        for number in services.keys.sorted() {
            guard let service = services[number] else { continue }
            emitKeptText(service, number, into: &events)
            if service.structuralChange {
                service.structuralChange = false
                service.pendingTextPTS = nil
                emit(render(service), service, number, at: pts, into: &events)
            } else if let painted = service.pendingTextPTS,
                      pts - painted >= Self.quietFlushSeconds || pts < painted {
                service.pendingTextPTS = nil
                emit(render(service), service, number, at: painted, into: &events)
            }
        }
        return events
    }

    /// Flush after EOF: show painted text that was still waiting for its quiet period.
    func flush() -> [Event] {
        var events: [Event] = []
        for number in services.keys.sorted() {
            guard let service = services[number] else { continue }
            emitKeptText(service, number, into: &events)
            guard let painted = service.pendingTextPTS else { continue }
            service.pendingTextPTS = nil
            emit(render(service), service, number, at: painted, into: &events)
        }
        return events
    }

    /// The text a service kept ahead of a command that removed it (`Service.keepPaintedText`).
    private func emitKeptText(_ service: Service, _ number: Int, into events: inout [Event]) {
        for kept in service.keptTexts { emit(kept.text, service, number, at: kept.pts, into: &events) }
        service.keptTexts.removeAll()
    }

    private func emit(_ rendered: String, _ service: Service, _ number: Int, at pts: Double,
                      into events: inout [Event]) {
        guard rendered != service.lastRendered else { return }
        if rendered.isEmpty, service.lastRendered == nil, !service.sawErase { return }
        service.lastRendered = rendered
        events.append(Event(service: number, pts: pts, action: rendered.isEmpty ? .clear : .display(rendered)))
    }

    // MARK: - Rendering

    /// The visible windows as text: windows top to bottom by their place on screen, each window's rows
    /// top to bottom, rows trimmed, empty rows dropped.
    fileprivate func render(_ service: Service) -> String {
        let visible = service.windows.indices
            .filter { service.windows[$0].defined && service.windows[$0].visible }
            .sorted { a, b in
                let wa = service.windows[a], wb = service.windows[b]
                if wa.top != wb.top { return wa.top < wb.top }
                if wa.anchorHorizontal != wb.anchorHorizontal { return wa.anchorHorizontal < wb.anchorHorizontal }
                return a < b
            }
        var lines: [String] = []
        for index in visible {
            for row in service.windows[index].cells {
                var line = ""
                for cell in row { line.append(character(cell, service)) }
                let trimmed = line.replacingOccurrences(of: "\u{00A0}", with: " ")
                    .trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { lines.append(trimmed) }
            }
        }
        return lines.joined(separator: "\n")
    }

    fileprivate func character(_ cell: Cell, _ service: Service) -> Character {
        switch cell {
        case .blank: return " "
        case .character(let c): return c
        case .wide(let code): return wideCharacter(code, unicode: service.p16IsUnicode)
        }
    }

    /// A 16-bit (P16) code as a character. The standard does not say which character set P16 uses,
    /// and the descriptor that does is not visible here, so the bytes decide: a zero high byte is
    /// Unicode, a service whose recent codes include pairs EUC-KR cannot hold is Unicode (see
    /// `p16UnicodeEvidence`), and anything else is read as EUC-KR (the Korean broadcast case).
    private func wideCharacter(_ code: UInt16, unicode: Bool) -> Character {
        if code < 0x0100 {
            return code < 0x20 ? " " : Character(Unicode.Scalar(UInt8(code)))
        }
        // Only a pair EUC-KR can hold goes to the converter: it would read any other pair as two
        // single-byte characters and hand back the first, a control code for a damaged pair.
        if !unicode, Self.fitsEUCKR(code) {
            if let cached = eucKRCache[code] { return cached }
            let bytes = Data([UInt8(code >> 8), UInt8(code & 0xFF)])
            if let converted = String(data: bytes, encoding: Self.eucKR)?.first {
                eucKRCache[code] = converted
                return converted
            }
        }
        return Unicode.Scalar(UInt32(code)).map(Character.init) ?? "\u{FFFD}"
    }

    private static let eucKR = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.EUC_KR.rawValue)))

    /// True when both bytes of a 16-bit code are in the range EUC-KR uses for a two-byte character.
    static func fitsEUCKR(_ code: UInt16) -> Bool {
        let high = code >> 8, low = code & 0xFF
        return (0xA1...0xFE).contains(high) && (0xA1...0xFE).contains(low)
    }

    // MARK: - Character tables

    /// G2, reached through EXT1: 0x20 to 0x7F. Codes the standard leaves undefined show as "_".
    static func g2Character(_ b: UInt8) -> Character {
        switch b {
        case 0x20: return " "            // transparent space
        case 0x21: return "\u{00A0}"     // non-breaking transparent space
        case 0x25: return "…"
        case 0x2A: return "Š"
        case 0x2C: return "Œ"
        case 0x30: return "█"
        case 0x31: return "‘"
        case 0x32: return "’"
        case 0x33: return "“"
        case 0x34: return "”"
        case 0x35: return "•"
        case 0x39: return "™"
        case 0x3A: return "š"
        case 0x3C: return "œ"
        case 0x3D: return "℠"
        case 0x3F: return "Ÿ"
        case 0x76: return "⅛"
        case 0x77: return "⅜"
        case 0x78: return "⅝"
        case 0x79: return "⅞"
        case 0x7A: return "│"
        case 0x7B: return "┐"
        case 0x7C: return "└"
        case 0x7D: return "─"
        case 0x7E: return "┘"
        case 0x7F: return "┌"
        default: return "_"
        }
    }

    /// G3, reached through EXT1: 0xA0 to 0xFF. Only the "CC" sign is defined.
    static func g3Character(_ b: UInt8) -> Character {
        b == 0xA0 ? "㏄" : "_"
    }

    // MARK: - Command lengths

    /// Length in bytes of the command or character that starts at `i`, or nil when `bytes` ends
    /// before the length is known or the command is complete.
    static func commandLength(_ bytes: [UInt8], at i: Int) -> Int? {
        let b = bytes[i]
        let length: Int
        switch b {
        case 0x10:   // EXT1: the next byte picks the code set
            guard i + 1 < bytes.count else { return nil }
            let e = bytes[i + 1]
            switch e {
            case 0x00...0x07: length = 2
            case 0x08...0x0F: length = 3
            case 0x10...0x17: length = 4
            case 0x18...0x1F: length = 5
            case 0x80...0x87: length = 6
            case 0x88...0x8F: length = 7
            case 0x90...0x9F:   // variable length: a header byte with the count in its low 5 bits
                guard i + 2 < bytes.count else { return nil }
                length = 3 + Int(bytes[i + 2] & 0x1F)
            default: length = 2   // G2 or G3 character
            }
        case 0x00...0x0F: length = 1
        case 0x11...0x17: length = 2
        case 0x18...0x1F: length = 3   // 0x18 is P16
        case 0x20...0x7F: length = 1
        case 0x80...0x87: length = 1   // CW0 to CW7
        case 0x88...0x8D: length = 2   // CLW, DSW, HDW, TGW, DLW, DLY
        case 0x8E, 0x8F: length = 1    // DLC, RST
        case 0x90: length = 3          // SPA
        case 0x91: length = 4          // SPC
        case 0x92: length = 3          // SPL
        case 0x93...0x96: length = 1
        case 0x97: length = 5          // SWA
        case 0x98...0x9F: length = 7   // DF0 to DF7
        default: length = 1            // G1
        }
        return i + length <= bytes.count ? length : nil
    }
}

// MARK: - Service state

/// One cell of a window: empty, a decoded character, or a raw 16-bit code. The raw code is kept
/// because its character set is only known once the service has sent enough of them.
private enum Cell: Equatable {
    case blank
    case character(Character)
    case wide(UInt16)
}

private struct Window {
    var defined = false
    var visible = false
    var rows = 1
    /// Every row holds `CEA708Decoder.maximumColumns` cells, whatever width the window declares.
    /// The output is text without positions, so a declared width has nothing to lay out; it would
    /// only cut the end off a row that a broadcaster filled past it (seen on a live sports channel:
    /// 40 characters sent into a window declared 32 wide).
    static let columns = CEA708Decoder.maximumColumns
    var relativePositioning = false
    var anchorVertical = 0
    var anchorHorizontal = 0
    var anchorPoint = 0
    var penRow = 0
    var penColumn = 0
    var cells: [[Cell]] = []

    /// Top edge on a 0 to 1 screen scale, for ordering windows. The anchor is a percentage with
    /// relative positioning and one of 75 rows without; the anchor point says which edge it names.
    var top: Double {
        let anchor = Double(anchorVertical) / (relativePositioning ? 100 : 75)
        let height = Double(rows) / Double(CEA708Decoder.maximumRows)
        switch anchorPoint {
        case 3...5: return anchor - height / 2
        case 6...8: return anchor - height
        default: return anchor
        }
    }

    var hasText: Bool { cells.contains { $0.contains { $0 != .blank } } }

    static let blankRow = [Cell](repeating: .blank, count: columns)

    mutating func clearText() {
        cells = [[Cell]](repeating: Self.blankRow, count: rows)
    }

    /// Change the row count, keeping the text. A window grows by a row to take a second line, and
    /// shrinks when a roll-up loses a row: rows are dropped from the top only as far as needed to
    /// keep the pen's row.
    mutating func resize(rows newRows: Int) {
        if newRows < rows {
            let dropFromTop = max(0, penRow - (newRows - 1))
            cells = Array(cells.dropFirst(dropFromTop).prefix(newRows))
            penRow -= dropFromTop
        }
        while cells.count < newRows { cells.append(Self.blankRow) }
        rows = newRows
        penRow = min(penRow, rows - 1)
    }
}

private final class Service {
    var windows = [Window](repeating: Window(), count: CEA708Decoder.windowCount)
    var currentWindow: Int?
    /// The start of a command whose end is in a later service block.
    var carry: [UInt8] = []
    /// A window command or carriage return changed what is visible since the last `advance`.
    var structuralChange = false
    /// Time of the last character painted into a visible window and not shown yet.
    var pendingTextPTS: Double?
    /// nil until this run has shown or erased something. The screen may then still hold a caption from
    /// before a seek, so the first erase counts even though the window it names is unknown here.
    var lastRendered: String?
    /// An erase command arrived while `lastRendered` was nil.
    var sawErase = false
    var lastTextPTS: Double?
    /// Painted text a command was about to remove before its quiet period ran out: what was visible,
    /// and the time of its last character. `CEA708Decoder.advance` shows it ahead of the command's result.
    var keptTexts: [(pts: Double, text: String)] = []
    /// For each of the latest `p16HistoryLength` 16-bit codes above 0x00FF: was it outside EUC-KR?
    var p16History: [Bool] = []
    var p16IsUnicode: Bool {
        p16History.lazy.filter { $0 }.count >= CEA708Decoder.p16UnicodeEvidence
    }

    /// RST, and a break in the packet sequence. The character set evidence goes too: a break is
    /// where damaged codes come from.
    func deleteAllWindows(at pts: Double, decoder: CEA708Decoder) {
        if windows.contains(where: { $0.defined && $0.visible }) {
            keepPaintedText(before: pts, decoder: decoder)
            structuralChange = true
        }
        windows = [Window](repeating: Window(), count: CEA708Decoder.windowCount)
        currentWindow = nil
        carry.removeAll()
        p16History.removeAll()
    }

    /// Call before a command removes visible text. Text painted earlier that still waits for its
    /// quiet period is kept as it stands now, to be shown at the time it was painted. Text painted
    /// in this same frame was never on screen and is not kept.
    private func keepPaintedText(before pts: Double, decoder: CEA708Decoder) {
        guard let painted = pendingTextPTS, painted < pts else { return }
        pendingTextPTS = nil
        keptTexts.append((painted, decoder.render(self)))
    }

    /// True when a window named in `bitmap` is visible and holds text.
    private func showsText(in bitmap: UInt8) -> Bool {
        windows.indices.contains {
            bitmap & (1 << $0) != 0 && windows[$0].defined && windows[$0].visible && windows[$0].hasText
        }
    }

    func consume(_ block: ArraySlice<UInt8>, pts: Double, decoder: CEA708Decoder) {
        let bytes = carry + block
        var i = 0
        while i < bytes.count, let length = CEA708Decoder.commandLength(bytes, at: i) {
            execute(bytes, at: i, pts: pts, decoder: decoder)
            i += length
        }
        // An unfinished command waits for the next block. The longest command is 34 bytes, so
        // anything longer left over is damage, not a command.
        carry = bytes.count - i <= 34 ? Array(bytes[i...]) : []
    }

    private func execute(_ bytes: [UInt8], at i: Int, pts: Double, decoder: CEA708Decoder) {
        let b = bytes[i]
        if lastRendered == nil, b == 0x8F || ([0x88, 0x8A, 0x8C].contains(b) && bytes[i + 1] != 0) {   // RST, CLW, HDW, DLW
            sawErase = true
            structuralChange = true
        }
        switch b {
        case 0x08: backspace(pts: pts)
        case 0x0C: formFeed(pts: pts, decoder: decoder)
        case 0x0D: carriageReturn(pts: pts, decoder: decoder)
        case 0x0E: horizontalCarriageReturn(pts: pts, decoder: decoder)
        case 0x10:
            let e = bytes[i + 1]
            if (0x20...0x7F).contains(e) {
                write(.character(CEA708Decoder.g2Character(e)), pts: pts, decoder: decoder)
            } else if e >= 0xA0 {
                write(.character(CEA708Decoder.g3Character(e)), pts: pts, decoder: decoder)
            }
        case 0x18:
            let code = UInt16(bytes[i + 1]) << 8 | UInt16(bytes[i + 2])
            if code >= 0x0100 {
                p16History.append(!CEA708Decoder.fitsEUCKR(code))
                if p16History.count > CEA708Decoder.p16HistoryLength { p16History.removeFirst() }
            }
            write(.wide(code), pts: pts, decoder: decoder)
        case 0x00...0x1F: break   // NUL, ETX and the reserved C0 codes
        case 0x20...0x7E: write(.character(Character(Unicode.Scalar(b))), pts: pts, decoder: decoder)
        case 0x7F: write(.character("♪"), pts: pts, decoder: decoder)
        case 0x80...0x87:
            let index = Int(b - 0x80)
            if windows[index].defined { currentWindow = index }
        case 0x88:                                                      // CLW
            if showsText(in: bytes[i + 1]) { keepPaintedText(before: pts, decoder: decoder) }
            forEachDefinedWindow(in: bytes[i + 1]) { window in
                if window.visible, window.hasText { structuralChange = true }
                window.clearText()
            }
        case 0x89: setVisibility(bytes[i + 1]) { _ in true }            // DSW
        case 0x8A, 0x8B:                                                // HDW, TGW
            if showsText(in: bytes[i + 1]) { keepPaintedText(before: pts, decoder: decoder) }
            setVisibility(bytes[i + 1]) { b == 0x8B ? !$0 : false }
        case 0x8C:                                                      // DLW
            if showsText(in: bytes[i + 1]) { keepPaintedText(before: pts, decoder: decoder) }
            deleteWindows(bytes[i + 1])
        case 0x8F: deleteAllWindows(at: pts, decoder: decoder)          // RST
        case 0x92:                                                      // SPL
            guard let index = currentWindow else { break }
            windows[index].penRow = min(Int(bytes[i + 1] & 0x0F), windows[index].rows - 1)
            windows[index].penColumn = min(Int(bytes[i + 2] & 0x3F), Window.columns - 1)
        case 0x98...0x9F:
            let index = Int(b - 0x98)
            // A definition that hides a shown window removes its text like HDW does.
            if bytes[i + 1] & 0x20 == 0, showsText(in: 1 << index) { keepPaintedText(before: pts, decoder: decoder) }
            defineWindow(index, Array(bytes[(i + 1)...(i + 6)]))
        case 0x8D, 0x8E, 0x90, 0x91, 0x93...0x97: break   // DLY, DLC, SPA, SPC, reserved, SWA
        default: write(.character(Character(Unicode.Scalar(b))), pts: pts, decoder: decoder)   // G1 is Latin-1
        }
    }

    // MARK: Windows

    private func forEachDefinedWindow(in bitmap: UInt8, _ body: (inout Window) -> Void) {
        for index in 0..<CEA708Decoder.windowCount where bitmap & (1 << index) != 0 && windows[index].defined {
            body(&windows[index])
        }
    }

    private func setVisibility(_ bitmap: UInt8, _ newValue: (Bool) -> Bool) {
        forEachDefinedWindow(in: bitmap) { window in
            let visible = newValue(window.visible)
            if visible != window.visible, window.hasText { structuralChange = true }
            window.visible = visible
        }
    }

    private func deleteWindows(_ bitmap: UInt8) {
        forEachDefinedWindow(in: bitmap) { window in
            if window.visible, window.hasText { structuralChange = true }
            window = Window()
        }
        if let index = currentWindow, !windows[index].defined { currentWindow = nil }
    }

    /// DefineWindow. Six parameter bytes: visible and priority, anchor vertical with the relative
    /// flag, anchor horizontal, anchor point and row count, column count, window and pen style.
    /// Defining a window that exists keeps its text, and makes the window the current one. The
    /// column count is not used (see `Window.columns`).
    private func defineWindow(_ index: Int, _ p: [UInt8]) {
        let visible = p[0] & 0x20 != 0
        let rows = min(Int(p[3] & 0x0F) + 1, CEA708Decoder.maximumRows)
        var window = windows[index]
        if window.defined {
            if window.hasText, visible != window.visible || (visible && rows < window.rows) { structuralChange = true }
            window.resize(rows: rows)
        } else {
            window = Window()
            window.defined = true
            window.rows = rows
            window.clearText()
        }
        window.visible = visible
        window.relativePositioning = p[1] & 0x80 != 0
        window.anchorVertical = Int(p[1] & 0x7F)
        window.anchorHorizontal = Int(p[2])
        window.anchorPoint = Int(p[3] >> 4)
        windows[index] = window
        currentWindow = index
    }

    // MARK: Text

    private func write(_ cell: Cell, pts: Double, decoder: CEA708Decoder) {
        guard let index = currentWindow, windows[index].defined else { return }
        windows[index].cells[windows[index].penRow][windows[index].penColumn] = cell
        if windows[index].penColumn < Window.columns - 1 { windows[index].penColumn += 1 }
        if windows[index].visible { pendingTextPTS = pts }
        if !decoder.character(cell, self).isWhitespace { lastTextPTS = pts }
    }

    private func backspace(pts: Double) {
        guard let index = currentWindow, windows[index].penColumn > 0 else { return }
        windows[index].penColumn -= 1
        windows[index].cells[windows[index].penRow][windows[index].penColumn] = .blank
        if windows[index].visible { pendingTextPTS = pts }
    }

    /// CR: down one row, or scroll the window up a row when the pen is on the last one. In a window
    /// of one row the scroll removes the row the pen just wrote.
    private func carriageReturn(pts: Double, decoder: CEA708Decoder) {
        guard let index = currentWindow else { return }
        if windows[index].penRow + 1 < windows[index].rows {
            windows[index].penRow += 1
        } else {
            if windows[index].penRow == 0, showsText(in: 1 << index) { keepPaintedText(before: pts, decoder: decoder) }
            windows[index].cells.removeFirst()
            windows[index].cells.append(Window.blankRow)
        }
        windows[index].penColumn = 0
        if windows[index].visible { structuralChange = true }
    }

    /// HCR: empty the pen's row and go back to its start.
    private func horizontalCarriageReturn(pts: Double, decoder: CEA708Decoder) {
        guard let index = currentWindow else { return }
        if showsText(in: 1 << index) { keepPaintedText(before: pts, decoder: decoder) }
        windows[index].cells[windows[index].penRow] = Window.blankRow
        windows[index].penColumn = 0
        if windows[index].visible { structuralChange = true }
    }

    /// FF: empty the window and put the pen at its top left.
    private func formFeed(pts: Double, decoder: CEA708Decoder) {
        guard let index = currentWindow else { return }
        if showsText(in: 1 << index) { keepPaintedText(before: pts, decoder: decoder) }
        if windows[index].visible, windows[index].hasText { structuralChange = true }
        windows[index].clearText()
        windows[index].penRow = 0
        windows[index].penColumn = 0
    }
}
