import Foundation

/// The Mac's terminal emulator (libghostty-vt behind `tk_vt.c`), for one
/// remote terminal. Main-thread only, like everything that draws it.
final class Vt {
    // `tk_vt_get` keys and `tk_vt_peek` channels, as in tk_vt.c.
    private enum Get: Int64 {
        case cols = 0, rows = 1, cursorX = 2, cursorY = 3, cursorVisible = 4
        case altScreen = 5, scrollbackRows = 6, viewOffset = 7, mouseTracking = 8
        case bracketedPaste = 12
    }
    private enum Chan: Int64 { case reply = 0, clipboard = 1, title = 2, scratch = 3 }

    // turbokod's key vocabulary (events.mojo `KEY_*`, mirrored in tk_vt.c).
    enum Key: Int64 {
        case enter = 0xE001, tab = 0xE002, backspace = 0xE003, escape = 0xE004
        case up = 0xE010, down = 0xE011, left = 0xE012, right = 0xE013
        case home = 0xE014, end = 0xE015, pageUp = 0xE016, pageDown = 0xE017
        case delete = 0xE019
    }
    struct Mods: OptionSet {
        let rawValue: Int64
        static let shift = Mods(rawValue: 1 << 0)
        static let alt = Mods(rawValue: 1 << 1)
        static let ctrl = Mods(rawValue: 1 << 2)
        static let meta = Mods(rawValue: 1 << 3)
    }

    /// One snapshot cell (see tk_vt.c's `put_cell` for the encoding).
    struct Cell {
        var text: String
        var fg: UInt32
        var bg: UInt32
        var flags: UInt32
        var wide: Bool { (flags >> 12) & 0x3 == 1 }
        var spacer: Bool { (flags >> 12) & 0x3 >= 2 }
    }

    private let h: UnsafeMutableRawPointer

    init(cols: Int, rows: Int) {
        h = tk_vt_new(Int64(cols), Int64(rows), 5000)
    }

    deinit { _ = tk_vt_free(h) }

    var cols: Int { Int(tk_vt_get(h, Get.cols.rawValue)) }
    var rows: Int { Int(tk_vt_get(h, Get.rows.rawValue)) }
    var cursor: (x: Int, y: Int, visible: Bool) {
        (Int(tk_vt_get(h, Get.cursorX.rawValue)), Int(tk_vt_get(h, Get.cursorY.rawValue)),
         tk_vt_get(h, Get.cursorVisible.rawValue) != 0 && viewOffset == 0)
    }
    var viewOffset: Int { Int(tk_vt_get(h, Get.viewOffset.rawValue)) }
    var mouseTracking: Bool { tk_vt_get(h, Get.mouseTracking.rawValue) != 0 }
    var bracketedPaste: Bool { tk_vt_get(h, Get.bracketedPaste.rawValue) != 0 }
    var altScreen: Bool { tk_vt_get(h, Get.altScreen.rawValue) != 0 }

    var title: String { String(decoding: peek(.title), as: UTF8.self) }

    /// Feed program output. Returns what the terminal has to say back to the
    /// program (query replies), for the channel.
    func write(_ data: [UInt8]) -> [UInt8] {
        data.withUnsafeBufferPointer { tk_vt_write(h, $0.baseAddress, Int64($0.count)) }
        let reply = peek(.reply)
        if !reply.isEmpty { tk_vt_consume(h, Chan.reply.rawValue) }
        return reply
    }

    func resize(cols: Int, rows: Int) { tk_vt_resize(h, Int64(cols), Int64(rows)) }
    func scroll(older: Int) { tk_vt_scroll(h, Int64(older)) }
    func scrollToBottom() { tk_vt_scroll_to_bottom(h) }

    /// The bytes a key press sends, honoring the program's modes.
    func encode(key: Int64, mods: Mods = []) -> [UInt8] {
        tk_vt_encode_key(h, key, mods.rawValue) > 0 ? peek(.scratch) : []
    }

    /// The bytes a wheel step sends (button 4 up, 5 down) at a cell, when the
    /// program tracks the mouse.
    func encodeWheel(up: Bool, col: Int, row: Int) -> [UInt8] {
        tk_vt_encode_mouse(h, 0, up ? 4 : 5, Int64(col), Int64(row), 0) > 0 ? peek(.scratch) : []
    }

    func focus(_ on: Bool) -> [UInt8] {
        tk_vt_notify_focus(h, on ? 1 : 0)
        let reply = peek(.reply)
        if !reply.isEmpty { tk_vt_consume(h, Chan.reply.rawValue) }
        return reply
    }

    /// The viewport's cells, row-major.
    func cells() -> (cols: Int, rows: Int, cells: [Cell]) {
        var out: [Int64] = [0, 0, 0]
        guard let words = tk_vt_cells(h, 0, &out) else { return (0, 0, []) }
        let text = UnsafePointer<UInt8>(bitPattern: Int(out[0]))
        let cols = Int(out[1]), rows = Int(out[2])
        var cells: [Cell] = []
        cells.reserveCapacity(cols * rows)
        for cellIndex in 0..<(cols * rows) {
            let w = words + cellIndex * 6
            var s = ""
            if w[1] > 0, let text {
                s = String(decoding: UnsafeBufferPointer(start: text + Int(w[0]), count: Int(w[1])),
                           as: UTF8.self)
            }
            cells.append(Cell(text: s, fg: w[2], bg: w[3], flags: w[4]))
        }
        return (cols, rows, cells)
    }

    private func peek(_ chan: Chan) -> [UInt8] {
        var p: UnsafePointer<UInt8>?
        let n = tk_vt_peek(h, chan.rawValue, &p)
        guard n > 0, let p else { return [] }
        return Array(UnsafeBufferPointer(start: p, count: Int(n)))
    }
}
