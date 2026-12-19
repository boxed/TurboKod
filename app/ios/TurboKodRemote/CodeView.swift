import SwiftUI
import UIKit

/// A file as the Mac has it — the open buffer, unsaved changes included,
/// or the file on disk — shown by the Mac's own editor, compiled for the
/// phone (`EditorDoc`): the text comes over, the rest happens here.
struct CodeScreen: View {
    @ObservedObject var conn: Connection
    let project: String
    let path: String
    let row: Int
    @State private var file: FileText?
    @State private var doc: EditorDoc?
    @State private var error: String?
    @State private var wrap = true

    var body: some View {
        Group {
            if let doc, let file {
                CodeGrid(doc: doc, view: file.view, wrap: wrap, line: file.open ? file.row : row,
                         bg: conn.editorBg)
                    .ignoresSafeArea(edges: .bottom)
            } else if let error {
                Text(error).foregroundStyle(.red).padding()
            } else {
                ProgressView()
            }
        }
        .linkBanner(conn)
        .navigationTitle((path as NSString).lastPathComponent + (file?.dirty == true ? " *" : ""))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button { wrap.toggle() } label: {
                Image(systemName: wrap ? "text.alignleft" : "arrow.left.and.right.text.vertical")
            }
            Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
        }
        .task { await load() }
    }

    private func load() async {
        guard let remote = conn.remote else { return }
        do {
            let f = try await remote.read(project: project, path: path)
            let d = await Task.detached(priority: .userInitiated) {
                let d = EditorDoc(text: f.text, path: f.path)
                if f.open { d.setCursor(row: f.row, col: f.col) }
                return d
            }.value
            if file == nil { wrap = f.view.wrapMode != 0 }
            file = f
            doc = d
            error = nil
        } catch {
            if conn.link == .up { self.error = error.localizedDescription }
        }
    }
}

struct CodeGrid: UIViewRepresentable {
    let doc: EditorDoc
    let view: ViewSettings
    let wrap: Bool
    /// The buffer line to show at the golden-ratio line when `doc` arrives.
    let line: Int
    let bg: UInt32

    func makeUIView(context: Context) -> CodeGridView { CodeGridView() }

    func updateUIView(_ v: CodeGridView, context: Context) {
        v.backgroundColor = UIColor(rgb: bg)
        v.show(doc, view: view, wrap: wrap, line: line)
    }
}

/// Scrolls a laid-out `EditorDoc`: the content is as big as the layout, and
/// a canvas the size of the screen follows the offset and paints the rows
/// under it, so a long file costs no more than the rows on screen.
final class CodeGridView: UIScrollView {
    private let canvas = CodeCanvas()
    private var doc: EditorDoc?
    private var view: ViewSettings?
    private var wrap = true
    private var cols = 0
    private var pendingLine: Int?
    private var pinchStart = 0
    private static let faceKey = "codeCellPx"

    init() {
        super.init(frame: .zero)
        alwaysBounceVertical = true
        indicatorStyle = .white
        canvas.isUserInteractionEnabled = false
        addSubview(canvas)
        let saved = UserDefaults.standard.integer(forKey: Self.faceKey)
        canvas.setFace(px: saved > 0 ? saved : CellFace.defaultPx)
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
        // Selecting is the editor's own mouse handling (`EditorDoc.touch`):
        // a long press is the button held, then dragged; two and three taps
        // are a double and triple click (word, line).
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = 0.3
        addGestureRecognizer(press)
        let triple = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        triple.numberOfTapsRequired = 3
        let double = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        double.numberOfTapsRequired = 2
        double.require(toFail: triple)
        let single = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        single.require(toFail: double)
        for g in [triple, double, single] { addGestureRecognizer(g) }
        addInteraction(editMenu)
    }

    private lazy var editMenu = UIEditMenuInteraction(delegate: nil)

    /// The cell under `p` (content coordinates): visual row, column.
    private func cellAt(_ p: CGPoint) -> (row: Int, x: Int) {
        (Int(floor(p.y / canvas.cell.height)), Int(floor(max(p.x, 0) / canvas.cell.width)))
    }

    @objc private func pressed(_ g: UILongPressGestureRecognizer) {
        guard let doc else { return }
        var p = g.location(in: self)
        switch g.state {
        case .began:
            editMenu.dismissMenu()
            let c = cellAt(p)
            doc.touch(row: c.row, x: c.x, phase: .press)
        case .changed:
            // Near the top or bottom edge, scroll on as the finger moves.
            let y = p.y - contentOffset.y
            let edge: CGFloat = 40
            if y > bounds.height - adjustedContentInset.bottom - edge {
                contentOffset.y = clampY(contentOffset.y + canvas.cell.height)
            } else if y < adjustedContentInset.top + edge {
                contentOffset.y = clampY(contentOffset.y - canvas.cell.height)
            }
            p = g.location(in: self)
            let c = cellAt(p)
            doc.touch(row: c.row, x: c.x, phase: .drag)
        case .ended, .cancelled:
            let c = cellAt(p)
            doc.touch(row: c.row, x: c.x, phase: .release)
            showMenu(at: p)
        default:
            break
        }
        canvas.setNeedsDisplay()
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        guard let doc else { return }
        let p = g.location(in: self)
        let c = cellAt(p)
        doc.touch(row: c.row, x: c.x, phase: .press, clicks: g.numberOfTapsRequired)
        doc.touch(row: c.row, x: c.x, phase: .release, clicks: g.numberOfTapsRequired)
        canvas.setNeedsDisplay()
        if g.numberOfTapsRequired > 1 {
            showMenu(at: p)
        } else {
            editMenu.dismissMenu()
        }
    }

    private func showMenu(at p: CGPoint) {
        guard doc?.selection != nil else { return }
        becomeFirstResponder()
        editMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: p))
    }

    override var canBecomeFirstResponder: Bool { true }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(copy(_:)): return doc?.selection != nil
        case #selector(selectAll(_:)): return doc != nil
        default: return false
        }
    }

    override func copy(_ sender: Any?) {
        if let text = doc?.selection { UIPasteboard.general.string = text }
    }

    override func selectAll(_ sender: Any?) {
        doc?.selectAll()
        canvas.setNeedsDisplay()
        // The menu again, for Copy.
        DispatchQueue.main.async { [self] in
            showMenu(at: CGPoint(x: contentOffset.x + bounds.midX, y: contentOffset.y + bounds.midY))
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ doc: EditorDoc, view: ViewSettings, wrap: Bool, line: Int) {
        let newDoc = doc !== self.doc
        guard newDoc || wrap != self.wrap else { return }
        let keep = newDoc ? nil : topLine()
        self.doc = doc
        self.view = view
        self.wrap = wrap
        canvas.doc = doc
        doc.setView(view, wrap: wrap)
        if newDoc { pendingLine = line }
        cols = 0
        relayout(keeping: keep)
    }

    private var textWidth: CGFloat {
        bounds.width - adjustedContentInset.left - adjustedContentInset.right
    }

    /// The buffer line at the top of the screen, to keep there across a
    /// re-layout.
    private func topLine() -> Int? {
        guard let doc, doc.rows > 0 else { return nil }
        let row = Int((contentOffset.y + adjustedContentInset.top) / canvas.cell.height)
        let line = doc.line(ofRow: max(0, min(row, doc.rows - 1)))
        return line >= 0 ? line : nil
    }

    private func relayout(keeping line: Int?) {
        guard let doc, bounds.width > 0 else { return }
        cols = max(Int(textWidth / canvas.cell.width), 20)
        doc.layout(cols: cols)
        contentSize = CGSize(width: CGFloat(doc.width) * canvas.cell.width,
                             height: CGFloat(doc.rows) * canvas.cell.height)
        if let line, let row = Optional(doc.row(ofLine: line)), row >= 0 {
            let y = CGFloat(row) * canvas.cell.height - adjustedContentInset.top
            contentOffset = CGPoint(x: wrap ? -adjustedContentInset.left : contentOffset.x, y: clampY(y))
        }
        canvas.setNeedsDisplay()
    }

    private func clampY(_ y: CGFloat) -> CGFloat {
        let maxY = max(contentSize.height - bounds.height + adjustedContentInset.bottom, -adjustedContentInset.top)
        return min(max(y, -adjustedContentInset.top), maxY)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if doc != nil, bounds.width > 0, max(Int(textWidth / canvas.cell.width), 20) != cols {
            relayout(keeping: topLine())
        }
        if let line = pendingLine, let doc, doc.rows > 0, bounds.height > 0 {
            pendingLine = nil
            // The Mac's jumps put their target at the golden-ratio line.
            let row = max(doc.row(ofLine: line), 0)
            let visible = bounds.height - adjustedContentInset.top - adjustedContentInset.bottom
            let y = CGFloat(row) * canvas.cell.height - visible * 0.382 - adjustedContentInset.top
            contentOffset = CGPoint(x: -adjustedContentInset.left, y: clampY(y))
        }
        canvas.frame = CGRect(origin: contentOffset, size: bounds.size)
        canvas.backgroundColor = backgroundColor
        canvas.setNeedsDisplay()
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began:
            pinchStart = canvas.face.px
        case .changed:
            let px = CellFace.snapped(CGFloat(pinchStart) * g.scale)
            if px != canvas.face.px {
                let keep = topLine()
                canvas.setFace(px: px)
                relayout(keeping: keep)
            }
        case .ended:
            UserDefaults.standard.set(canvas.face.px, forKey: Self.faceKey)
        default:
            break
        }
    }
}

/// Draws the rows of an `EditorDoc` under the scroll offset it's placed at.
final class CodeCanvas: UIView {
    var doc: EditorDoc?
    /// The Mac's VGA font, at the size pinched to.
    private(set) var face = CellFace(px: CellFace.defaultPx)
    var cell: CGSize { face.cell }

    func setFace(px: Int) {
        face = CellFace(px: px)
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        ctx.setFillColor((backgroundColor ?? .black).cgColor)
        ctx.fill(bounds)
        guard let doc, doc.rows > 0, doc.width > 0 else { return }
        let origin = frame.origin
        let first = max(0, Int(floor(origin.y / cell.height)))
        let last = min(doc.rows, Int(ceil((origin.y + bounds.height) / cell.height)))
        guard last > first else { return }
        let w = doc.width
        let cells = doc.paint(first: first, count: last - first)
        let n = cells.count / (4 * w)
        var c0 = max(0, Int(floor(origin.x / cell.width)))
        let c1 = min(w, Int(ceil((origin.x + bounds.width) / cell.width)))
        guard n > 0, c1 > c0 else { return }
        // Start on a wide glyph's first half when the edge cuts through it.
        if c0 > 0 && (0..<n).contains(where: { cells[($0 * w + c0) * 4 + 3] >> 8 == 0 }) { c0 -= 1 }
        CellPainter.paint(ctx, face: face,
                          origin: CGPoint(x: CGFloat(c0) * cell.width - origin.x,
                                          y: CGFloat(first) * cell.height - origin.y),
                          rows: n, cols: c1 - c0, background: UInt32.max) { r, c in
            let i = (r * w + c0 + c) * 4
            let st = cells[i + 3]
            var fg = cells[i + 1], bg = cells[i + 2]
            if st & 0x10 != 0 { swap(&fg, &bg) }  // reverse
            return DrawCell(scalar: cells[i], fg: fg, bg: bg, underline: st & (8 | 64) != 0,
                            strike: st & 32 != 0, dim: st & 2 != 0, width: Int(st >> 8))
        }
    }
}
