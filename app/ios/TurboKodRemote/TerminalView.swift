import SwiftUI
import UIKit

/// The colors a terminal draws with: the Mac theme's ANSI 16 and pane
/// colors (`theme`), the xterm cube and grays above them — as the Mac's
/// `vt.mojo` maps them.
struct TermPalette {
    var ansi: [UInt32]
    var fg: UInt32
    var bg: UInt32

    static let fallback = TermPalette(
        ansi: [0x000000, 0xAA0000, 0x00AA00, 0xAA5500, 0x0000AA, 0xAA00AA, 0x00AAAA, 0xAAAAAA,
               0x555555, 0xFF5555, 0x55FF55, 0xFFFF55, 0x5555FF, 0xFF55FF, 0x55FFFF, 0xFFFFFF],
        fg: 0xAAAAAA, bg: 0x000000)

    func rgb(_ index: Int) -> UInt32 {
        if index < 16 { return ansi[index] }
        if index < 232 {
            let i = index - 16
            let steps: [UInt32] = [0, 95, 135, 175, 215, 255]
            return steps[i / 36] << 16 | steps[(i / 6) % 6] << 8 | steps[i % 6]
        }
        let g = UInt32(8 + (index - 232) * 10)
        return g << 16 | g << 8 | g
    }

    /// A snapshot color word (tk_vt.c: tag << 24 | value).
    func resolve(_ word: UInt32, default d: UInt32) -> UInt32 {
        switch word >> 24 {
        case 1: return rgb(Int(word & 0xFF))
        case 2: return word & 0xFFFFFF
        default: return d
        }
    }
}

extension UIColor {
    convenience init(rgb: UInt32) {
        self.init(red: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255,
                  blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }
}

/// Draws a `Vt` and turns touches and keys into what the program reads.
final class TerminalCanvas: UIView, UIKeyInput, UIEditMenuInteractionDelegate {
    let vt = Vt(cols: 80, rows: 24)
    var palette = TermPalette.fallback { didSet { setNeedsDisplay() } }
    /// Bytes for the program.
    var send: ([UInt8]) -> Void = { _ in }
    /// The grid changed size (cols, rows): tell the pty.
    var onResize: (Int, Int) -> Void = { _, _ in }
    var onTitle: (String) -> Void = { _ in }

    /// The font chosen (`PhoneSettings.terminalFont`), at the size pinched
    /// to (remembered).
    private(set) var face = CellFace(points: CellFace.defaultPoints)
    private var cell: CGSize { face.cell }
    private var pinchStart = CellFace(points: CellFace.defaultPoints)
    private var scrollCarry: CGFloat = 0
    private var lastTitle = ""
    /// Ctrl and Alt from the key bar: on for the next key, or locked on.
    var ctrl = Latch.off { didSet { onLatch() } }
    var alt = Latch.off { didSet { onLatch() } }
    var onLatch: () -> Void = {}
    /// The key bar, shown above the keyboard while the canvas has it.
    var keyBar: UIView?
    override var inputAccessoryView: UIView? { keyBar }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        contentMode = .redraw
        setFace(CellFace.saved(.terminal, family: PhoneSettings.shared.terminalFont))
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(longPressed(_:))))
        addInteraction(editMenu)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.maximumNumberOfTouches = 1
        addGestureRecognizer(pan)
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
    }

    required init?(coder: NSCoder) { fatalError() }

    func setFace(_ newFace: CellFace) {
        face = newFace
        setNeedsLayout()
        setNeedsDisplay()
    }

    /// Draw in another font, at the size last pinched to in it.
    func setFamily(_ family: CellFamily) {
        if family != face.family { setFace(CellFace.saved(.terminal, family: family)) }
    }

    /// Program output arrived.
    func feed(_ bytes: [UInt8]) {
        send(vt.write(bytes))
        checkSelection()
        let t = vt.title
        if t != lastTitle { lastTitle = t; onTitle(t) }
        setNeedsDisplay()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let cols = max(Int(bounds.width / cell.width), 10)
        let rows = max(Int(bounds.height / cell.height), 4)
        if cols != vt.cols || rows != vt.rows {
            vt.resize(cols: cols, rows: rows)
            selection = nil
            onResize(cols, rows)
            setNeedsDisplay()
        }
    }

    var gridSize: (cols: Int, rows: Int) { (vt.cols, vt.rows) }

    // MARK: drawing

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        context.setFillColor(UIColor(rgb: palette.bg).cgColor)
        context.fill(bounds)
        let (cols, rows, cells) = vt.cells()
        guard cols > 0 else { return }
        let cursor = vt.cursor
        let palette = self.palette
        func colors(_ x: Int, _ y: Int) -> (UInt32, UInt32) {
            let c = cells[y * cols + x]
            var fg = palette.resolve(c.fg, default: palette.fg)
            var bg = palette.resolve(c.bg, default: palette.bg)
            if c.flags & (1 << 4) != 0 { swap(&fg, &bg) }  // inverse
            if cursor.visible && x == cursor.x && y == cursor.y { swap(&fg, &bg) }
            if selection?.contains(row: y, col: x) == true { swap(&fg, &bg) }
            return (fg, bg)
        }
        CellPainter.paint(context, face: face, origin: .zero, rows: rows, cols: cols,
                          background: palette.bg) { y, x in
            let c = cells[y * cols + x]
            if c.spacer {
                // A wide glyph's second half: its background.
                let (fg, bg) = colors(max(x - 1, 0), y)
                return DrawCell(scalar: 0, fg: fg, bg: bg, width: 0)
            }
            let (fg, bg) = colors(x, y)
            let hidden = c.flags & (1 << 5) != 0
            return DrawCell(scalar: hidden ? 0 : (c.text.unicodeScalars.first?.value ?? 0), fg: fg, bg: bg,
                            underline: (c.flags >> 8) & 0x7 != 0, strike: c.flags & (1 << 6) != 0,
                            dim: c.flags & (1 << 2) != 0, width: c.wide ? 2 : 1)
        }
        if let selection {
            context.setFillColor(UIColor.systemBlue.cgColor)
            for handle in [handlePoint(.start, of: selection), handlePoint(.end, of: selection)] {
                context.fillEllipse(in: CGRect(x: handle.x - 5, y: handle.y - 5, width: 10, height: 10))
            }
        }
    }

    // MARK: input

    override var canBecomeFirstResponder: Bool { true }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardAppearance: UIKeyboardAppearance = .dark
    var hasText: Bool { true }

    func insertText(_ text: String) {
        for scalar in text.unicodeScalars {
            if scalar == "\n" || scalar == "\r" {
                key(.enter)
            } else {
                type(Int64(scalar.value), [])
            }
        }
    }

    func deleteBackward() { key(.backspace) }

    func key(_ k: Vt.Key, _ mods: Vt.Mods = []) { type(k.rawValue, mods) }

    private func type(_ code: Int64, _ mods: Vt.Mods) {
        selection = nil
        if vt.viewOffset != 0 { vt.scrollToBottom(); setNeedsDisplay() }
        var mods = mods
        if ctrl != .off { mods.insert(.ctrl) }
        if alt != .off { mods.insert(.alt) }
        if ctrl == .once { ctrl = .off }
        if alt == .once { alt = .off }
        send(vt.encode(key: code, mods: mods))
    }

    /// Text typed as is, the key bar's modifiers left alone (a command).
    func typeText(_ text: String, run: Bool) {
        if vt.viewOffset != 0 { vt.scrollToBottom(); setNeedsDisplay() }
        send(Array(text.utf8))
        if run { send(vt.encode(key: Vt.Key.enter.rawValue, mods: [])) }
    }

    func pasteText(_ text: String) {
        if vt.viewOffset != 0 { vt.scrollToBottom(); setNeedsDisplay() }
        var bytes = Array(text.replacingOccurrences(of: "\r\n", with: "\r")
            .replacingOccurrences(of: "\n", with: "\r").utf8)
        if vt.bracketedPaste {
            bytes = Array("\u{1B}[200~".utf8) + bytes + Array("\u{1B}[201~".utf8)
        }
        send(bytes)
    }

    /// A hardware keyboard's keys that never reach `insertText`.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for press in presses {
            guard let pressed = press.key else { unhandled.insert(press); continue }
            var mods: Vt.Mods = []
            if pressed.modifierFlags.contains(.shift) { mods.insert(.shift) }
            if pressed.modifierFlags.contains(.alternate) { mods.insert(.alt) }
            if pressed.modifierFlags.contains(.control) { mods.insert(.ctrl) }
            let named: [UIKeyboardHIDUsage: Vt.Key] = [
                .keyboardUpArrow: .up, .keyboardDownArrow: .down,
                .keyboardLeftArrow: .left, .keyboardRightArrow: .right,
                .keyboardEscape: .escape, .keyboardTab: .tab,
                .keyboardHome: .home, .keyboardEnd: .end,
                .keyboardPageUp: .pageUp, .keyboardPageDown: .pageDown,
                .keyboardDeleteForward: .delete,
            ]
            if let n = named[pressed.keyCode] {
                key(n, mods)
            } else if mods.contains(.ctrl) || mods.contains(.alt),
                      let ch = pressed.charactersIgnoringModifiers.unicodeScalars.first {
                type(Int64(ch.value), mods)
            } else {
                unhandled.insert(press)
            }
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) { tap(at: g.location(in: self)) }

    /// A tap at the cursor is about the text there: it offers Paste, with
    /// the keyboard up. One anywhere else shows or hides the keyboard.
    func tap(at point: CGPoint) {
        // A tap with text selected only deselects it.
        if selection != nil { selection = nil; closeMenu(); return }
        // A tap with the menu open only closes it (iOS may have already).
        if menuShown { closeMenu(); return }
        if Date().timeIntervalSince(menuClosed) < 0.5 { return }
        if isNearCursor(point) {
            showMenu(at: nil)
        } else if isFirstResponder {
            _ = resignFirstResponder()
        } else {
            _ = becomeFirstResponder()
        }
    }

    @objc private func longPressed(_ g: UILongPressGestureRecognizer) {
        let point = g.location(in: self)
        switch g.state {
        case .began: press(at: point)
        case .changed: drag(to: point)
        case .ended, .cancelled: release(at: point)
        default: break
        }
    }

    // MARK: selecting

    /// The selected text's cells. Of the screen as it is: it goes when the
    /// program writes over it.
    private(set) var selection: TerminalSelection? {
        didSet { if selection != oldValue { setNeedsDisplay() } }
    }
    private(set) var selectedText = ""
    /// What the finger selecting started on: its cell, and the word there.
    private var pressed: (at: TerminalSelection.Position, word: TerminalSelection?)?

    private enum Handle { case start, end }
    /// The end of the selection being dragged, and how far the finger is
    /// from it.
    private var grabbed: (handle: Handle, offset: CGSize)?
    private static let handleReach: CGFloat = 26

    private func position(at point: CGPoint) -> TerminalSelection.Position {
        TerminalSelection.Position(row: min(max(Int(point.y / cell.height), 0), vt.rows - 1),
                                   col: min(max(Int(point.x / cell.width), 0), vt.cols - 1))
    }

    /// A long press selects the word under it, and goes on to select as it
    /// moves; on a blank, it offers Paste.
    func press(at point: CGPoint) {
        closeMenu()
        let at = position(at: point)
        let word = TerminalSelection.word(at: at, in: vt.cells())
        pressed = (at, word)
        select(word)
        if word != nil { UISelectionFeedbackGenerator().selectionChanged() }
    }

    func drag(to point: CGPoint) {
        guard let pressed else { return }
        let to = position(at: point)
        if pressed.word == nil && to == pressed.at { return }
        select((pressed.word ?? TerminalSelection(pressed.at, pressed.at)).extended(to: to))
    }

    func release(at point: CGPoint) {
        pressed = nil
        if selectedText.isEmpty { select(nil) }
        if selection != nil { showSelectionMenu() } else { showMenu(at: point) }
    }

    private func select(_ new: TerminalSelection?) {
        selection = new
        selectedText = new?.text(in: vt.cells()) ?? ""
    }

    /// The program wrote: the selection stays if what it's on did.
    private func checkSelection() {
        guard let selection else { return }
        let text = selection.text(in: vt.cells())
        if text == selectedText { return }
        if pressed != nil || grabbed != nil {
            selectedText = text
        } else {
            select(nil)
            closeMenu()
        }
    }

    /// The knob to drag an end by: the first cell's top left corner, the
    /// last one's bottom right.
    private func handlePoint(_ handle: Handle, of selection: TerminalSelection) -> CGPoint {
        switch handle {
        case .start:
            return CGPoint(x: CGFloat(selection.start.col) * cell.width, y: CGFloat(selection.start.row) * cell.height)
        case .end:
            return CGPoint(x: CGFloat(selection.end.col + 1) * cell.width, y: CGFloat(selection.end.row + 1) * cell.height)
        }
    }

    /// Take hold of the selection's nearest end, if `point` is at one.
    func grabHandle(at point: CGPoint) -> Bool {
        guard let selection else { return false }
        func offset(_ handle: Handle) -> CGSize {
            let knob = handlePoint(handle, of: selection)
            return CGSize(width: point.x - knob.x, height: point.y - knob.y)
        }
        func distance(_ offset: CGSize) -> CGFloat { hypot(offset.width, offset.height) }
        let start = offset(.start), end = offset(.end)
        guard min(distance(start), distance(end)) <= Self.handleReach else { return false }
        grabbed = distance(start) < distance(end) ? (.start, start) : (.end, end)
        closeMenu()
        return true
    }

    func dragHandle(to point: CGPoint) {
        guard let grabbed, let selection else { return }
        // The cell inside the selection at that corner.
        let inward: CGFloat = grabbed.handle == .start ? 0.5 : -0.5
        let to = position(at: CGPoint(x: point.x - grabbed.offset.width + inward * cell.width,
                                      y: point.y - grabbed.offset.height + inward * cell.height))
        // An end stops at the other one.
        select(grabbed.handle == .start ? TerminalSelection(min(to, selection.end), selection.end)
                                        : TerminalSelection(selection.start, max(to, selection.start)))
    }

    func releaseHandle() {
        grabbed = nil
        if selection != nil { showSelectionMenu() }
    }

    override func copy(_ sender: Any?) {
        guard selection != nil else { return }
        UIPasteboard.general.string = selectedText
        select(nil)
    }

    override func selectAll(_ sender: Any?) {
        select(TerminalSelection.all(of: vt.cells()))
        // The menu again, for Copy, once this one is gone.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.showSelectionMenu() }
    }

    // MARK: the edit menu

    private lazy var editMenu = UIEditMenuInteraction(delegate: self)
    private(set) var menuShown = false
    private var menuClosed = Date.distantPast
    /// Where the menu points; nil is at the cursor.
    private var menuPoint: CGPoint?
    /// How far from the cursor a tap still means it: a fingertip.
    private static let cursorReach: CGFloat = 32

    /// The cursor's cell. A program that draws its own cursor (Claude) still
    /// leaves the hidden one there.
    var cursorRect: CGRect {
        CGRect(x: CGFloat(vt.cursor.x) * cell.width, y: CGFloat(vt.cursor.y) * cell.height,
               width: cell.width, height: cell.height)
    }

    private func isNearCursor(_ point: CGPoint) -> Bool {
        vt.viewOffset == 0 && cursorRect.insetBy(dx: -Self.cursorReach, dy: -Self.cursorReach).contains(point)
    }

    private func showMenu(at point: CGPoint?) {
        let keyboardUp = isFirstResponder
        guard keyboardUp || becomeFirstResponder() else { return }
        // A keyboard on its way up moves the cursor: wait for it.
        DispatchQueue.main.asyncAfter(deadline: .now() + (keyboardUp ? 0 : 0.4)) { [weak self] in
            guard let self, isFirstResponder else { return }
            menuPoint = point
            editMenu.presentEditMenu(with: UIEditMenuConfiguration(
                identifier: nil, sourcePoint: point ?? CGPoint(x: cursorRect.midX, y: cursorRect.midY)))
        }
    }

    private func closeMenu() {
        menuShown = false
        editMenu.dismissMenu()
    }

    override func resignFirstResponder() -> Bool {
        closeMenu()
        return super.resignFirstResponder()
    }

    /// Copy and Select All. Doesn't bring the keyboard up: that would
    /// resize the terminal under the selection.
    private func showSelectionMenu() {
        guard selection != nil else { return }
        let rect = selectionRect
        editMenu.presentEditMenu(with: UIEditMenuConfiguration(
            identifier: nil, sourcePoint: CGPoint(x: rect.midX, y: rect.minY)))
    }

    private var selectionRect: CGRect {
        guard let selection else { return cursorRect }
        let oneRow = selection.start.row == selection.end.row
        let left = oneRow ? handlePoint(.start, of: selection).x : 0
        let right = oneRow ? handlePoint(.end, of: selection).x : bounds.width
        let top = handlePoint(.start, of: selection).y, bottom = handlePoint(.end, of: selection).y
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? {
        // The system's come from the first responder: with the keyboard up.
        if isFirstResponder || selection == nil { return UIMenu(children: suggestedActions) }
        return UIMenu(children: [
            UIAction(title: "Copy") { [weak self] _ in self?.copy(nil) },
            UIAction(title: "Select All") { [weak self] _ in self?.selectAll(nil) },
        ])
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction,
                             targetRectFor configuration: UIEditMenuConfiguration) -> CGRect {
        if selection != nil { return selectionRect.insetBy(dx: 0, dy: -8) }
        return menuPoint.map { CGRect(origin: $0, size: .zero) } ?? cursorRect
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, willPresentMenuFor configuration: UIEditMenuConfiguration,
                             animator: any UIEditMenuInteractionAnimating) {
        menuShown = true
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, willDismissMenuFor configuration: UIEditMenuConfiguration,
                             animator: any UIEditMenuInteractionAnimating) {
        menuShown = false
        menuClosed = Date()
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(copy(_:)): return selection != nil
        case #selector(selectAll(_:)): return true
        case #selector(paste(_:)): return UIPasteboard.general.hasStrings
        default: return false
        }
    }

    /// Paste in the menu, or Cmd+V on a hardware keyboard.
    override func paste(_ sender: Any?) {
        selection = nil
        if let text = UIPasteboard.general.string { pasteText(text) }
    }

    /// A vertical drag scrolls: the program's own wheel when it tracks the
    /// mouse (tmux does, with `mouse on`), else the emulator's history. One
    /// from an end of the selection moves that.
    @objc private func panned(_ g: UIPanGestureRecognizer) {
        if g.state == .began {
            let moved = g.translation(in: self), now = g.location(in: self)
            _ = grabHandle(at: CGPoint(x: now.x - moved.x, y: now.y - moved.y))
        }
        if grabbed != nil {
            dragHandle(to: g.location(in: self))
            if [.ended, .cancelled, .failed].contains(g.state) { releaseHandle() }
            return
        }
        if g.state == .began { scrollCarry = 0 }
        scrollCarry += g.translation(in: self).y
        g.setTranslation(.zero, in: self)
        let point = g.location(in: self)
        let col = min(max(Int(point.x / cell.width), 0), vt.cols - 1)
        let row = min(max(Int(point.y / cell.height), 0), vt.rows - 1)
        while abs(scrollCarry) >= cell.height {
            let up = scrollCarry > 0
            scrollCarry += up ? -cell.height : cell.height
            if vt.mouseTracking {
                send(vt.encodeWheel(up: up, col: col, row: row))
            } else {
                selection = nil
                vt.scroll(older: up ? 1 : -1)
                setNeedsDisplay()
            }
        }
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began:
            pinchStart = face
        case .changed:
            let pinched = pinchStart.scaled(g.scale)
            if pinched != face { setFace(pinched) }
        case .ended:
            face.save(.terminal)
        default:
            break
        }
    }
}

/// A key bar modifier: off, on for the next key, or locked on.
enum Latch {
    case off, once, locked

    /// The next state for a tap: off → once → locked → off.
    var tapped: Latch {
        switch self {
        case .off: return .once
        case .once: return .locked
        case .locked: return .off
        }
    }
}

/// A strip to drag on for arrow keys: one arrow for every `step` points
/// moved, as fast as the finger goes, either axis.
final class ArrowPad: UIView {
    var send: (Vt.Key) -> Void = { _ in }
    static let step: CGFloat = 14
    private var carry = CGPoint.zero
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .tertiarySystemFill
        layer.cornerRadius = 17
        label.text = "◂ ▴  drag for arrows  ▾ ▸"
        label.font = .preferredFont(forTextStyle: .caption1)
        label.textColor = .secondaryLabel
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            widthAnchor.constraint(equalToConstant: 170),
        ])
        addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(panned(_:))))
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            carry = .zero
            backgroundColor = .systemFill
        case .changed:
            let t = g.translation(in: self)
            g.setTranslation(.zero, in: self)
            moved(dx: t.x, dy: t.y)
        default:
            backgroundColor = .tertiarySystemFill
        }
    }

    /// The finger moved by (dx, dy): the arrows that makes.
    func moved(dx: CGFloat, dy: CGFloat) {
        carry.x += dx
        carry.y += dy
        while abs(carry.x) >= Self.step || abs(carry.y) >= Self.step {
            if abs(carry.x) >= abs(carry.y) {
                send(carry.x > 0 ? .right : .left)
                carry.x -= carry.x > 0 ? Self.step : -Self.step
            } else {
                send(carry.y > 0 ? .down : .up)
                carry.y -= carry.y > 0 ? Self.step : -Self.step
            }
        }
    }
}

/// Commands sent often, per Mac (`UserDefaults`, by host id).
enum Snippets {
    static let initial = ["git status", "git diff --stat", "clear"]

    static func load(_ key: String) -> [String] {
        UserDefaults.standard.stringArray(forKey: "snippets." + key) ?? initial
    }

    static func save(_ key: String, _ list: [String]) {
        UserDefaults.standard.set(list, forKey: "snippets." + key)
    }
}

/// Over the keyboard: the keys it lacks, sticky Ctrl and Alt, a drag strip
/// for the arrows, and a row of Paste and commands sent often.
final class KeyBar: UIInputView {
    private weak var canvas: TerminalCanvas?
    private var ctrlButton: UIButton!
    private var altButton: UIButton!
    private let snippetKey: String
    private let snippetRow = UIStackView()
    /// Shows an alert for editing a command.
    var present: (UIViewController) -> Void = { _ in }
    let pad = ArrowPad()

    init(canvas: TerminalCanvas, snippetKey: String) {
        self.canvas = canvas
        self.snippetKey = snippetKey
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 88), inputViewStyle: .keyboard)
        autoresizingMask = .flexibleWidth
        let keys = UIStackView()
        keys.axis = .horizontal
        keys.spacing = 6
        let top = row(keys)
        snippetRow.axis = .horizontal
        snippetRow.spacing = 6
        let bottom = row(snippetRow)
        let rows = UIStackView(arrangedSubviews: [top, bottom])
        rows.axis = .vertical
        rows.spacing = 4
        rows.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rows)
        NSLayoutConstraint.activate([
            rows.leadingAnchor.constraint(equalTo: leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: trailingAnchor),
            rows.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            rows.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            top.heightAnchor.constraint(equalToConstant: 38),
        ])
        func button(_ title: String, _ action: @escaping () -> Void) -> UIButton {
            var config = UIButton.Configuration.gray()
            config.title = title
            config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
            let button = UIButton(configuration: config, primaryAction: UIAction { _ in action() })
            keys.addArrangedSubview(button)
            return button
        }
        _ = button("esc") { [weak self] in self?.canvas?.key(.escape) }
        ctrlButton = button("ctrl") { [weak self] in
            guard let c = self?.canvas else { return }
            c.ctrl = c.ctrl.tapped
        }
        altButton = button("alt") { [weak self] in
            guard let c = self?.canvas else { return }
            c.alt = c.alt.tapped
        }
        _ = button("tab") { [weak self] in self?.canvas?.key(.tab) }
        pad.send = { [weak self] k in self?.canvas?.key(k) }
        keys.addArrangedSubview(pad)
        for s in ["|", "~", "/", "-", "`"] {
            _ = button(s) { [weak self] in self?.canvas?.insertText(s) }
        }
        _ = button("⌄") { [weak self] in _ = self?.canvas?.resignFirstResponder() }
        canvas.onLatch = { [weak self] in self?.showLatches() }
        showLatches()
        buildSnippets()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// A row that scrolls sideways when it doesn't fit.
    private func row(_ stack: UIStackView) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])
        return scroll
    }

    private func showLatches() {
        guard let c = canvas else { return }
        for (b, latch, title) in [(ctrlButton!, c.ctrl, "ctrl"), (altButton!, c.alt, "alt")] {
            var config: UIButton.Configuration
            switch latch {
            case .off: config = .gray()
            case .once: config = .tinted()
            case .locked: config = .filled()
            }
            config.title = title
            if latch == .locked {
                config.image = UIImage(systemName: "lock.fill",
                                    withConfiguration: UIImage.SymbolConfiguration(scale: .small))
                config.imagePlacement = .trailing
                config.imagePadding = 4
            }
            config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
            b.configuration = config
        }
    }

    private func buildSnippets() {
        for v in snippetRow.arrangedSubviews { v.removeFromSuperview() }
        // First, so it's on screen however narrow the phone.
        var paste = UIButton.Configuration.gray()
        paste.image = UIImage(systemName: "doc.on.clipboard", withConfiguration: UIImage.SymbolConfiguration(scale: .small))
        paste.title = "paste"
        paste.imagePadding = 4
        paste.contentInsets = NSDirectionalEdgeInsets(top: 3, leading: 10, bottom: 3, trailing: 10)
        snippetRow.addArrangedSubview(UIButton(configuration: paste, primaryAction: UIAction { [weak self] _ in
            self?.canvas?.paste(nil)
        }))
        let list = Snippets.load(snippetKey)
        for (snippetIndex, text) in list.enumerated() {
            var config = UIButton.Configuration.bordered()
            config.title = text
            config.cornerStyle = .capsule
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { a in
                var a = a
                a.font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
                return a
            }
            config.contentInsets = NSDirectionalEdgeInsets(top: 3, leading: 10, bottom: 3, trailing: 10)
            let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in
                self?.canvas?.typeText(text, run: true)
            })
            // A long press: the other things to do with it.
            button.menu = UIMenu(title: text, children: [
                UIAction(title: "Type without running", image: UIImage(systemName: "text.cursor")) { [weak self] _ in
                    self?.canvas?.typeText(text, run: false)
                },
                UIAction(title: "Edit", image: UIImage(systemName: "pencil")) { [weak self] _ in
                    self?.edit(at: snippetIndex)
                },
                UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                    guard let self else { return }
                    var l = Snippets.load(snippetKey)
                    l.remove(at: snippetIndex)
                    Snippets.save(snippetKey, l)
                    buildSnippets()
                },
            ])
            snippetRow.addArrangedSubview(button)
        }
        var add = UIButton.Configuration.borderless()
        add.image = UIImage(systemName: "plus")
        snippetRow.addArrangedSubview(UIButton(configuration: add, primaryAction: UIAction { [weak self] _ in
            self?.edit(at: nil)
        }))
    }

    /// Edit command `at`, or add one (nil).
    private func edit(at index: Int?) {
        var list = Snippets.load(snippetKey)
        let alert = UIAlertController(title: index == nil ? "New command" : "Edit command",
                                      message: "Sent to the terminal with Return.", preferredStyle: .alert)
        alert.addTextField { f in
            f.text = index.map { list[$0] }
            f.font = .monospacedSystemFont(ofSize: 15, weight: .regular)
            f.autocapitalizationType = .none
            f.autocorrectionType = .no
            f.spellCheckingType = .no
            f.smartQuotesType = .no
            f.smartDashesType = .no
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Save", style: .default) { [weak self, weak alert] _ in
            guard let self, let text = alert?.textFields?.first?.text, !text.isEmpty else { return }
            if let index { list[index] = text } else { list.append(text) }
            Snippets.save(snippetKey, list)
            buildSnippets()
        })
        present(alert)
    }
}

final class TerminalController: UIViewController {
    let connection: Connection
    let terminal: TerminalInfo
    private var palette: TermPalette { connection.palette }
    /// The connection the session is on (`Connection.generation`): a
    /// reconnect makes a new one, and the terminal attaches again on it.
    private var attachedOn = -1
    private var visible = false
    private let canvas = TerminalCanvas()
    private var session: SSHSession?
    private var bar: KeyBar?
    private let status = UILabel()

    init(connection: Connection, terminal: TerminalInfo) {
        self.connection = connection
        self.terminal = terminal
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(rgb: palette.bg)
        canvas.palette = palette
        canvas.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(canvas)
        status.translatesAutoresizingMaskIntoConstraints = false
        status.textColor = .secondaryLabel
        status.font = .preferredFont(forTextStyle: .footnote)
        view.addSubview(status)
        NSLayoutConstraint.activate([
            canvas.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            canvas.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            canvas.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            status.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            status.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        bar = KeyBar(canvas: canvas, snippetKey: connection.host.id.uuidString)
        bar?.present = { [weak self] vc in self?.present(vc, animated: true) }
        canvas.keyBar = bar
        canvas.send = { [weak self] bytes in self?.session?.write(bytes) }
        canvas.onResize = { [weak self] cols, rows in self?.session?.resize(cols: cols, rows: rows) }
        canvas.onTitle = { [weak self] t in self?.navigationItem.prompt = t.isEmpty ? nil : t }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        visible = true
        attach()
    }

    /// The theme or the font changed (Settings, or the code view's menu).
    func restyle(family: CellFamily) {
        canvas.setFamily(family)
        if canvas.palette.bg != palette.bg || canvas.palette.ansi != palette.ansi || canvas.palette.fg != palette.fg {
            canvas.palette = palette
            view.backgroundColor = UIColor(rgb: palette.bg)
        }
    }

    /// The link changed: after a reconnect, attach on the new connection.
    func linkChanged() {
        guard connection.generation != attachedOn else { return }
        session?.close()
        session = nil
        attach()
    }

    private func attach() {
        guard visible, session == nil, let ssh = connection.ssh, let hello = connection.hello else { return }
        attachedOn = connection.generation
        view.layoutIfNeeded()
        let (cols, rows) = canvas.gridSize
        // tmux owns the session; this is one more client of it, attached
        // to it by exact name. `-u`: UTF-8 whatever the SSH locale.
        let cmd = "exec \(shq(hello.tmux)) -u -S \(shq(hello.tmuxSocket)) attach -t \(shq("=" + terminal.session))"
        status.text = nil
        Task { @MainActor in
            do {
                let s = try await ssh.exec(
                    cmd, pty: .init(cols: cols, rows: rows),
                    onData: { [weak self] in self?.canvas.feed($0) },
                    onExit: { [weak self] _ in
                        self?.status.text = "Detached"
                        self?.session = nil
                    })
                // Gone from the screen, or another attach won meanwhile.
                guard visible, attachedOn == connection.generation, session == nil else { s.close(); return }
                session = s
                _ = canvas.becomeFirstResponder()
                markSeen()
            } catch {
                status.text = error.localizedDescription
            }
        }
    }

    /// Clear the terminal's pings on the Mac, which can't tell that the
    /// user is looking at it here. A Mac too old to know the request
    /// refuses it, and the bell stays as it did.
    private func markSeen() {
        guard let remote = connection.remote else { return }
        let session = terminal.session
        Task { try? await remote.terminalSeen(session: session) }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // What pinged while it was on screen.
        if session != nil { markSeen() }
        visible = false
        // Closing the channel hangs up the tmux client: a detach.
        session?.close()
        session = nil
    }
}

/// `s` single-quoted for the remote shell.
func shq(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

struct TerminalScreen: UIViewControllerRepresentable {
    @ObservedObject var connection: Connection
    @ObservedObject private var settings = PhoneSettings.shared
    let terminal: TerminalInfo

    func makeUIViewController(context: Context) -> TerminalController {
        TerminalController(connection: connection, terminal: terminal)
    }

    func updateUIViewController(_ controller: TerminalController, context: Context) {
        controller.linkChanged()
        controller.restyle(family: settings.terminalFont)
    }
}
