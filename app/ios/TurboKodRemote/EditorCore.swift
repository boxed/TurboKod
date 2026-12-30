import Foundation

/// The Mac's editor, compiled for iOS (app/ios/core): grammars, wrapping
/// and painting are the Mac's own code. One for the app; it isn't
/// reentrant, so every call into it holds `lock`.
final class EditorCore: @unchecked Sendable {
    static let shared = EditorCore()
    let handle: Int64
    let lock = NSLock()

    private init() {
        // The core loads its grammars from src/turbokod/grammars relative to
        // the working directory: the app's resources hold that tree.
        if let res = Bundle.main.resourcePath {
            FileManager.default.changeCurrentDirectoryPath(res)
        }
        handle = tk_ios_core_new()
        var out = [UInt32](repeating: 0, count: 256)
        // The default theme's, as the core starts with.
        _ = out.withUnsafeMutableBufferPointer { tk_ios_theme_palette(0, $0.baseAddress) }
        palette = out
    }

    /// The colors docs paint in: the Mac's default theme until `setPalette`.
    private(set) var palette: [UInt32]
    /// Bumped by every `setPalette`, for views to repaint on.
    private(set) var paletteVersion = 0
    /// The editor's background in `palette`.
    var editorBg: UInt32 { palette.count > 16 ? palette[16] : 0x0000AA }

    /// The theme's 256 colors (`theme`'s `palette`, or one of `themeNames`).
    func setPalette(_ rgb: [UInt32]) {
        lock.lock()
        defer { lock.unlock() }
        guard rgb.count == 256, rgb != palette else { return }
        rgb.withUnsafeBufferPointer { tk_ios_core_set_palette(handle, $0.baseAddress, Int64($0.count)) }
        palette = rgb
        paletteVersion += 1
    }

    /// The themes the Mac ships, in its Settings' order.
    private(set) lazy var themeNames: [String] = {
        lock.lock()
        defer { lock.unlock() }
        return (0..<Int(tk_ios_theme_count())).map { index in
            var buf = [UInt8](repeating: 0, count: 128)
            let n = buf.withUnsafeMutableBufferPointer { tk_ios_theme_name(Int64(index), $0.baseAddress, 128) }
            return String(decoding: buf.prefix(Int(min(n, 128))), as: UTF8.self)
        }
    }()

    /// The theme by that name's 256 colors; nil for a name it hasn't got.
    func themePalette(named name: String) -> [UInt32]? {
        guard let index = themeNames.firstIndex(of: name) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        var out = [UInt32](repeating: 0, count: 256)
        let n = out.withUnsafeMutableBufferPointer { tk_ios_theme_palette(Int64(index), $0.baseAddress) }
        return n == 256 ? out : nil
    }
}

/// One file in the core: its `Editor`, highlighted, laid out at a width.
final class EditorDoc: @unchecked Sendable {
    private let core = EditorCore.shared
    private let handle: Int64
    /// Visual rows of the last layout.
    private(set) var rows = 0
    /// Cells per row of the last layout.
    private(set) var width = 0

    /// Tokenizes the whole file, so call it off the main thread.
    init(text: String, path: String) {
        var text = text
        var path = path
        core.lock.lock()
        defer { core.lock.unlock() }
        let core = self.core.handle
        handle = text.withUTF8 { t in
            path.withUTF8 { p in
                t.withMemoryRebound(to: CChar.self) { t in
                    p.withMemoryRebound(to: CChar.self) { p in
                        tk_ios_doc_new(core, t.baseAddress, Int64(t.count), p.baseAddress, Int64(p.count))
                    }
                }
            }
        }
    }

    deinit {
        core.lock.lock()
        tk_ios_doc_free(handle)
        core.lock.unlock()
    }

    /// No spelling squiggles: for a diff or a log, which isn't prose.
    func noSpelling() {
        core.lock.lock()
        defer { core.lock.unlock() }
        tk_ios_doc_no_spelling(handle)
    }

    /// The view settings: the Mac's, with the phone's choices over them
    /// (`PhoneSettings.view`).
    func setView(_ v: ViewSettings) {
        core.lock.lock()
        defer { core.lock.unlock() }
        tk_ios_doc_set_view(handle, Int64(v.wrapMode), v.lineNumbers ? 1 : 0, Int64(v.smartWrapCommaThreshold),
                            v.compressKwargs ? 1 : 0, Int64(v.indentSize))
    }

    /// Highlight spans: 0 when the language has no grammar here.
    var highlightCount: Int {
        core.lock.lock()
        defer { core.lock.unlock() }
        return Int(tk_ios_doc_highlights(handle))
    }

    func setCursor(row: Int, col: Int) {
        core.lock.lock()
        defer { core.lock.unlock() }
        tk_ios_doc_set_cursor(handle, Int64(row), Int64(col))
    }

    /// Show the Mac's selection (anchor to cursor) and its caret.
    func follow(anchorRow: Int, anchorCol: Int, row: Int, col: Int) {
        core.lock.lock()
        defer { core.lock.unlock() }
        tk_ios_doc_follow(handle, Int64(anchorRow), Int64(anchorCol), Int64(row), Int64(col))
    }

    func layout(cols: Int) {
        core.lock.lock()
        defer { core.lock.unlock() }
        rows = Int(tk_ios_doc_layout(handle, Int64(cols)))
        width = Int(tk_ios_doc_width(handle))
    }

    /// Cells the line numbers and marks take on the left of every row.
    var gutter: Int {
        core.lock.lock()
        defer { core.lock.unlock() }
        return Int(tk_ios_doc_gutter(handle))
    }

    func row(ofLine line: Int) -> Int {
        core.lock.lock()
        defer { core.lock.unlock() }
        return Int(tk_ios_doc_row_of_line(handle, Int64(line)))
    }

    func line(ofRow row: Int) -> Int {
        core.lock.lock()
        defer { core.lock.unlock() }
        return Int(tk_ios_doc_line_of_row(handle, Int64(row)))
    }

    enum TouchPhase: Int64 { case press = 0, drag = 1, release = 2 }

    /// A touch at visual `row`, cell `x`, as the editor's left button. A
    /// press with `clicks` 2 or 3 is that many quick presses there, which
    /// the editor takes as a double (word) or triple (line) click.
    func touch(row: Int, x: Int, phase: TouchPhase, clicks: Int = 1) {
        core.lock.lock()
        defer { core.lock.unlock() }
        if phase == .press {
            for _ in 1..<max(clicks, 1) {
                _ = tk_ios_doc_mouse(handle, Int64(row), Int64(x), TouchPhase.press.rawValue)
                _ = tk_ios_doc_mouse(handle, Int64(row), Int64(x), TouchPhase.release.rawValue)
            }
        }
        _ = tk_ios_doc_mouse(handle, Int64(row), Int64(x), phase.rawValue)
    }

    func selectAll() {
        core.lock.lock()
        defer { core.lock.unlock() }
        tk_ios_doc_select_all(handle)
    }

    /// The selected text; nil when nothing is selected.
    var selection: String? {
        core.lock.lock()
        defer { core.lock.unlock() }
        let n = Int(tk_ios_doc_selection(handle, nil, 0))
        guard n > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: n)
        _ = buf.withUnsafeMutableBufferPointer { tk_ios_doc_selection(handle, $0.baseAddress, Int64(n)) }
        return String(decoding: buf, as: UTF8.self)
    }

    /// Visual rows `[first, first + count)`, `width` cells each, four words a
    /// cell: codepoint (0 for a wide glyph's second half), fg, bg
    /// (`0xRRGGBB`), style bits | cell width << 8.
    func paint(first: Int, count: Int) -> [UInt32] {
        guard width > 0, count > 0 else { return [] }
        core.lock.lock()
        defer { core.lock.unlock() }
        var out = [UInt32](repeating: 0, count: width * count * 4)
        let n = out.withUnsafeMutableBufferPointer {
            tk_ios_doc_paint(core.handle, handle, Int64(first), Int64(count), $0.baseAddress)
        }
        return Array(out.prefix(Int(n) * width * 4))
    }
}
