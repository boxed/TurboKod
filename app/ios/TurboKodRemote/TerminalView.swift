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
final class TerminalCanvas: UIView, UIKeyInput {
    let vt = Vt(cols: 80, rows: 24)
    var palette = TermPalette.fallback { didSet { setNeedsDisplay() } }
    /// Bytes for the program.
    var send: ([UInt8]) -> Void = { _ in }
    /// The grid changed size (cols, rows): tell the pty.
    var onResize: (Int, Int) -> Void = { _, _ in }
    var onTitle: (String) -> Void = { _ in }

    /// The Mac's VGA font, at the size pinched to (remembered).
    private(set) var face = CellFace(px: CellFace.defaultPx)
    private var cell: CGSize { face.cell }
    private var pinchStart = 0
    private static let faceKey = "terminalCellPx"
    private var scrollCarry: CGFloat = 0
    private var lastTitle = ""
    fileprivate var ctrlLatched = false { didSet { onCtrl(ctrlLatched) } }
    fileprivate var onCtrl: (Bool) -> Void = { _ in }
    /// The key bar, shown above the keyboard while the canvas has it.
    var keyBar: UIView?
    override var inputAccessoryView: UIView? { keyBar }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        contentMode = .redraw
        let saved = UserDefaults.standard.integer(forKey: Self.faceKey)
        setFace(px: saved > 0 ? saved : CellFace.defaultPx)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.maximumNumberOfTouches = 1
        addGestureRecognizer(pan)
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
    }

    required init?(coder: NSCoder) { fatalError() }

    func setFace(px: Int) {
        face = CellFace(px: px)
        setNeedsLayout()
        setNeedsDisplay()
    }

    /// Program output arrived.
    func feed(_ bytes: [UInt8]) {
        send(vt.write(bytes))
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
            onResize(cols, rows)
            setNeedsDisplay()
        }
    }

    var gridSize: (cols: Int, rows: Int) { (vt.cols, vt.rows) }

    // MARK: drawing

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        ctx.setFillColor(UIColor(rgb: palette.bg).cgColor)
        ctx.fill(bounds)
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
            return (fg, bg)
        }
        CellPainter.paint(ctx, face: face, origin: .zero, rows: rows, cols: cols,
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
                var mods: Vt.Mods = []
                if ctrlLatched { mods.insert(.ctrl); ctrlLatched = false }
                type(Int64(scalar.value), mods)
            }
        }
    }

    func deleteBackward() { key(.backspace) }

    func key(_ k: Vt.Key, _ mods: Vt.Mods = []) { type(k.rawValue, mods) }

    private func type(_ code: Int64, _ mods: Vt.Mods) {
        if vt.viewOffset != 0 { vt.scrollToBottom(); setNeedsDisplay() }
        send(vt.encode(key: code, mods: mods))
    }

    func paste(_ text: String) {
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
            guard let k = press.key else { unhandled.insert(press); continue }
            var mods: Vt.Mods = []
            if k.modifierFlags.contains(.shift) { mods.insert(.shift) }
            if k.modifierFlags.contains(.alternate) { mods.insert(.alt) }
            if k.modifierFlags.contains(.control) { mods.insert(.ctrl) }
            let named: [UIKeyboardHIDUsage: Vt.Key] = [
                .keyboardUpArrow: .up, .keyboardDownArrow: .down,
                .keyboardLeftArrow: .left, .keyboardRightArrow: .right,
                .keyboardEscape: .escape, .keyboardTab: .tab,
                .keyboardHome: .home, .keyboardEnd: .end,
                .keyboardPageUp: .pageUp, .keyboardPageDown: .pageDown,
                .keyboardDeleteForward: .delete,
            ]
            if let n = named[k.keyCode] {
                key(n, mods)
            } else if mods.contains(.ctrl) || mods.contains(.alt),
                      let ch = k.charactersIgnoringModifiers.unicodeScalars.first {
                type(Int64(ch.value), mods)
            } else {
                unhandled.insert(press)
            }
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    @objc private func tapped() {
        if isFirstResponder { _ = resignFirstResponder() } else { _ = becomeFirstResponder() }
    }

    /// A vertical drag scrolls: the program's own wheel when it tracks the
    /// mouse (tmux does, with `mouse on`), else the emulator's history.
    @objc private func panned(_ g: UIPanGestureRecognizer) {
        if g.state == .began { scrollCarry = 0 }
        scrollCarry += g.translation(in: self).y
        g.setTranslation(.zero, in: self)
        let p = g.location(in: self)
        let col = min(max(Int(p.x / cell.width), 0), vt.cols - 1)
        let row = min(max(Int(p.y / cell.height), 0), vt.rows - 1)
        while abs(scrollCarry) >= cell.height {
            let up = scrollCarry > 0
            scrollCarry += up ? -cell.height : cell.height
            if vt.mouseTracking {
                send(vt.encodeWheel(up: up, col: col, row: row))
            } else {
                vt.scroll(older: up ? 1 : -1)
                setNeedsDisplay()
            }
        }
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began:
            pinchStart = face.px
        case .changed:
            let px = CellFace.snapped(CGFloat(pinchStart) * g.scale)
            if px != face.px { setFace(px: px) }
        case .ended:
            UserDefaults.standard.set(face.px, forKey: Self.faceKey)
        default:
            break
        }
    }
}

/// The keys a phone keyboard lacks, above it.
final class KeyBar: UIInputView {
    private weak var canvas: TerminalCanvas?
    private var ctrlButton: UIButton!

    init(canvas: TerminalCanvas) {
        self.canvas = canvas
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 44), inputViewStyle: .keyboard)
        autoresizingMask = .flexibleWidth
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -6),
            stack.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            stack.heightAnchor.constraint(equalToConstant: 34),
        ])
        func button(_ title: String, _ action: @escaping () -> Void) -> UIButton {
            var cfg = UIButton.Configuration.gray()
            cfg.title = title
            cfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
            let b = UIButton(configuration: cfg, primaryAction: UIAction { _ in action() })
            stack.addArrangedSubview(b)
            return b
        }
        _ = button("esc") { [weak self] in self?.canvas?.key(.escape) }
        ctrlButton = button("ctrl") { [weak self] in
            guard let c = self?.canvas else { return }
            c.ctrlLatched.toggle()
        }
        _ = button("tab") { [weak self] in self?.canvas?.key(.tab) }
        _ = button("←") { [weak self] in self?.canvas?.key(.left) }
        _ = button("↑") { [weak self] in self?.canvas?.key(.up) }
        _ = button("↓") { [weak self] in self?.canvas?.key(.down) }
        _ = button("→") { [weak self] in self?.canvas?.key(.right) }
        for s in ["|", "~", "/", "-", "`"] {
            _ = button(s) { [weak self] in self?.canvas?.insertText(s) }
        }
        _ = button("paste") { [weak self] in
            if let s = UIPasteboard.general.string { self?.canvas?.paste(s) }
        }
        _ = button("⌄") { [weak self] in _ = self?.canvas?.resignFirstResponder() }
        canvas.onCtrl = { [weak self] on in
            self?.ctrlButton.configuration = on ? .filled() : .gray()
            self?.ctrlButton.configuration?.title = "ctrl"
        }
    }

    required init?(coder: NSCoder) { fatalError() }
}

final class TerminalController: UIViewController {
    let conn: Connection
    let terminal: TerminalInfo
    private var palette: TermPalette { conn.palette }
    /// The connection the session is on (`Connection.generation`): a
    /// reconnect makes a new one, and the terminal attaches again on it.
    private var attachedOn = -1
    private var visible = false
    private let canvas = TerminalCanvas()
    private var session: SSHSession?
    private var bar: KeyBar?
    private let status = UILabel()

    init(conn: Connection, terminal: TerminalInfo) {
        self.conn = conn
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
        bar = KeyBar(canvas: canvas)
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

    /// The link changed: after a reconnect, attach on the new connection.
    func linkChanged() {
        guard conn.generation != attachedOn else { return }
        session?.close()
        session = nil
        attach()
    }

    private func attach() {
        guard visible, session == nil, let ssh = conn.ssh, let hello = conn.hello else { return }
        attachedOn = conn.generation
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
                guard visible, attachedOn == conn.generation, session == nil else { s.close(); return }
                session = s
                _ = canvas.becomeFirstResponder()
            } catch {
                status.text = error.localizedDescription
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        visible = false
        // Closing the channel hangs up the tmux client: a detach.
        session?.close()
        session = nil
    }
}

/// `s` single-quoted for the remote shell.
func shq(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

struct TerminalScreen: UIViewControllerRepresentable {
    @ObservedObject var conn: Connection
    let terminal: TerminalInfo

    func makeUIViewController(context: Context) -> TerminalController {
        TerminalController(conn: conn, terminal: terminal)
    }

    func updateUIViewController(_ vc: TerminalController, context: Context) {
        vc.linkChanged()
    }
}
