import SwiftUI
import UIKit

/// A file as the Mac has it — the open buffer, unsaved changes included,
/// or the file on disk — shown by the Mac's own editor, compiled for the
/// phone (`EditorDoc`): the text comes over, the rest happens here.
///
/// Over it, the files open on the Mac as tabs in its window order: tap
/// one or swipe sideways to go through them, as on the Mac's tab bar.
struct CodeScreen: View {
    @ObservedObject var connection: Connection
    let project: String
    /// The file to show first, project-relative or absolute.
    let path: String
    /// Its line to show (0-based); nil: the Mac's cursor if the Mac has
    /// the file open, else the top.
    var row: Int?
    /// Start out following the Mac.
    var startFollowing = false
    @State private var shown: String?
    @State private var file: FileText?
    @State private var doc: EditorDoc?
    @State private var error: String?
    @ObservedObject private var settings = PhoneSettings.shared
    @State private var editors: [EditorInfo] = []
    /// Bumped to put the Mac's cursor at the golden-ratio line again.
    @State private var jump = 0
    /// Files already read, for going back to one at once.
    @State private var cache: [String: (FileText, EditorDoc)] = [:]
    /// Following the Mac: its focused file, its edits, selection and scroll.
    @State private var following = false
    /// The Mac's copy the doc shown is of: path and change count.
    @State private var have = ("", -1)
    @State private var macTop: Int?
    /// Bumped to redraw after the doc's selection changed under the view.
    @State private var redraw = 0
    /// The file shown, offered to the Mac (Handoff).
    @State private var offer = HandoffOffer()

    private var current: String { shown ?? path }

    /// The tabs: the Mac's open files, and the one shown if it isn't one.
    private var tabs: [String] {
        var t = editors.map(\.path)
        if let f = file, !t.contains(f.path) { t.insert(f.path, at: 0) }
        return t
    }

    /// The Mac's cursor in the file shown, when the Mac has it open.
    private var macCursor: Int? {
        guard let f = file, f.open else { return nil }
        return editors.first { $0.path == f.path }?.row ?? f.row
    }

    var body: some View {
        if ImageScreen.shows(path) {
            ImageScreen(connection: connection, project: project, path: path)
        } else {
            code
        }
    }

    private var code: some View {
        VStack(spacing: 0) {
            if tabs.count > 1 { tabStrip }
            ZStack(alignment: .bottom) {
                if let doc, let file {
                    CodeGrid(doc: doc, view: settings.view(file.view),
                             line: following ? (macTop ?? 0)
                                : shown == nil ? (row ?? (file.open ? file.row : 0)) : (file.open ? file.row : 0),
                             jumpTo: following ? macTop.map { (jump, $0) } : jump == 0 ? nil : (jump, macCursor ?? 0),
                             atTop: following, redraw: redraw, family: settings.codeFont,
                             palette: EditorCore.shared.paletteVersion, bg: EditorCore.shared.editorBg,
                             path: file.path, project: project,
                             swipe: { step($0) }, onLine: { offer.line($0) })
                        .ignoresSafeArea(edges: .bottom)
                } else if let error {
                    Text(error).foregroundStyle(.red).padding().frame(maxHeight: .infinity)
                } else {
                    ProgressView().frame(maxHeight: .infinity)
                }
                if following {
                    Button { following = false } label: {
                        Label("Following the Mac", systemImage: "dot.radiowaves.left.and.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(.green, in: Capsule())
                    }
                    .padding(.bottom, 24)
                } else if let line = macCursor {
                    Button { jump += 1 } label: {
                        Label("Mac's cursor · line \(line + 1)", systemImage: "scope")
                            .font(.footnote)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .padding(.bottom, 24)
                }
            }
        }
        .linkBanner(connection)
        .navigationTitle((current as NSString).lastPathComponent + (file?.dirty == true ? " *" : ""))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button { following.toggle() } label: {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .foregroundStyle(following ? Color.green : Color.primary)
            }
            .accessibilityLabel(following ? "Stop following the Mac" : "Follow the Mac")
            viewMenu
            Button { Task { await load(fresh: true) } } label: { Image(systemName: "arrow.clockwise") }
        }
        .task {
            if startFollowing { following = true }
            await load(fresh: false)
        }
        .task { await poll(every: 3) { await loadEditors() } }
        .task(id: following) { if following { await follow() } }
        .onChange(of: file?.path, initial: true) { _, p in
            guard let p, let file else { return }
            offer.show(file: p, line: file.open ? file.row : 0, host: connection.hello?.hostname ?? connection.host.hostname)
        }
        // Following is watching the Mac's screen: don't let the phone's lock.
        .onChange(of: following) { _, on in UIApplication.shared.isIdleTimerDisabled = on }
        .onDisappear {
            offer.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    /// How the code is shown: the phone's choices (`PhoneSettings`), also
    /// in Settings, each of which can be left to the Mac.
    private var viewMenu: some View {
        Menu {
            Section("Wrap") {
                Picker("Wrap", selection: $settings.wrap) {
                    ForEach(PhoneSettings.Wrap.allCases) { Text($0.label(mac: file?.view.wrapMode)).tag($0) }
                }
                .pickerStyle(.inline)
            }
            Section("Line numbers") {
                Picker("Line numbers", selection: $settings.lineNumbers) {
                    ForEach(PhoneSettings.LineNumbers.allCases) { Text($0.label(mac: file?.view.lineNumbers)).tag($0) }
                }
                .pickerStyle(.inline)
            }
            Picker("Font", selection: $settings.codeFont) {
                ForEach(CellFamily.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)
            ThemePicker(theme: $settings.theme, macName: connection.macThemeName)
                .pickerStyle(.menu)
        } label: {
            Image(systemName: "textformat")
        }
        .accessibilityLabel("View options")
    }

    private var tabStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(tabs, id: \.self) { t in
                        let on = t == file?.path
                        let info = editors.first { $0.path == t }
                        Button { show(t) } label: {
                            HStack(spacing: 4) {
                                if info?.dirty == true { Circle().fill(.orange).frame(width: 7, height: 7) }
                                Text((t as NSString).lastPathComponent)
                                    .italic(info == nil)
                            }
                            .font(.footnote.weight(on ? .semibold : .regular))
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .foregroundStyle(on ? .white : .secondary)
                            .background(on ? Color.accentColor : Color(.secondarySystemBackground),
                                        in: RoundedRectangle(cornerRadius: 8))
                        }
                        .id(t)
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
            }
            .onChange(of: file?.path) { _, p in
                if let p { withAnimation { proxy.scrollTo(p, anchor: .center) } }
            }
        }
    }

    /// The next (`by` 1) or previous (-1) tab.
    private func step(_ by: Int) {
        let t = tabs
        guard let f = file, let index = t.firstIndex(of: f.path) else { return }
        let n = index + by
        if t.indices.contains(n) { show(t[n]) }
    }

    private func show(_ p: String) {
        guard p != file?.path else { return }
        following = false
        shown = p
        if let (f, d) = cache[p] {
            file = f
            doc = d
        }
        Task { await load(fresh: cache[p] == nil) }
    }

    /// Keep up with the Mac's focused editor until `following` goes off:
    /// a new file or an edit brings the text (`follow` sends it only then),
    /// otherwise just the selection and the scroll move.
    private func follow() async {
        have = ("", -1)
        while following && !Task.isCancelled {
            if let remote = connection.remote,
               let f = try? await remote.follow(project: project, path: have.0, change: have.1),
               following, !f.path.isEmpty {
                if let text = f.file {
                    let d = await Task.detached(priority: .userInitiated) {
                        EditorDoc(text: text.text, path: text.path)
                    }.value
                    guard following else { return }
                    d.follow(anchorRow: f.anchorRow ?? 0, anchorCol: f.anchorCol ?? 0, row: f.row ?? 0, col: f.col ?? 0)
                    have = (f.path, f.change ?? -1)
                    cache[f.path] = (text, d)
                    shown = f.path
                    macTop = f.top
                    file = text
                    doc = d
                } else if let doc {
                    doc.follow(anchorRow: f.anchorRow ?? 0, anchorCol: f.anchorCol ?? 0, row: f.row ?? 0, col: f.col ?? 0)
                    redraw += 1
                    if f.top != macTop {
                        macTop = f.top
                        jump += 1
                    }
                }
            }
            try? await Task.sleep(for: .milliseconds(400))
        }
    }

    private func loadEditors() async {
        guard let remote = connection.remote else { return }
        if let e = try? await remote.editors(project: project) { editors = e }
    }

    /// Read the file shown; `fresh`: drop the shown copy while it comes.
    private func load(fresh: Bool) async {
        guard let remote = connection.remote else { return }
        let want = current
        do {
            let f = try await remote.read(project: project, path: want)
            let d = await Task.detached(priority: .userInitiated) {
                let d = EditorDoc(text: f.text, path: f.path)
                if f.open { d.setCursor(row: f.row, col: f.col) }
                return d
            }.value
            guard want == current else { return }  // another tab meanwhile
            cache[f.path] = (f, d)
            if shown != nil { shown = f.path }
            file = f
            doc = d
            error = nil
        } catch {
            if connection.link == .up { self.error = error.localizedDescription }
        }
    }
}

/// An image a chat (or anything else) links to: as text it can't be sent
/// (the Mac's `read` refuses it), so its bytes come over SSH and it is
/// shown fitted to the screen, pinch or double-tap to zoom.
struct ImageScreen: View {
    @ObservedObject var connection: Connection
    let project: String
    /// Project-relative or absolute.
    let path: String
    @State private var image: UIImage?
    @State private var error: String?

    /// The Mac's `opens_in_viewer` list (`open_url.mojo`), less the PDF.
    static func shows(_ path: String) -> Bool {
        ["png", "jpg", "jpeg", "gif", "webp", "heic", "avif", "bmp", "tif", "tiff", "ico", "icns"]
            .contains((path as NSString).pathExtension.lowercased())
    }

    private static let limit = 32 << 20

    var body: some View {
        Group {
            if let image {
                ZoomableImage(image: image).ignoresSafeArea(edges: .bottom)
            } else if let error {
                Text(error).foregroundStyle(.red).padding().frame(maxHeight: .infinity)
            } else {
                ProgressView().frame(maxHeight: .infinity)
            }
        }
        .linkBanner(connection)
        .navigationTitle((path as NSString).lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
        }
        .task { await load() }
    }

    private func load() async {
        guard let ssh = connection.ssh else { return }
        let absolute = path.hasPrefix("/") ? path : (project as NSString).appendingPathComponent(path)
        do {
            let (out, status) = try await ssh.output("cat -- \(shq(absolute))", limit: Self.limit)
            if status != 0 {
                error = "Can't read \(absolute)."
            } else if out.count >= Self.limit {
                error = "Too big to show here."
            } else if let decoded = UIImage(data: Data(out)) {
                image = decoded
                error = nil
            } else {
                error = "Not an image this phone can show."
            }
        } catch {
            if connection.link == .up { self.error = error.localizedDescription }
        }
    }
}

/// `UIScrollView` zooming: SwiftUI's own has no pinch-to-zoom that keeps
/// the image's point under the fingers.
private struct ZoomableImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.delegate = context.coordinator
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 8
        scroll.bouncesZoom = true
        let view = UIImageView(image: image)
        view.contentMode = .scaleAspectFit
        view.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            view.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            view.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            view.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            view.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])
        let doubleTap = UITapGestureRecognizer(target: context.coordinator,
                                               action: #selector(Coordinator.doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)
        context.coordinator.imageView = view
        return scroll
    }

    func updateUIView(_ scroll: UIScrollView, context: Context) {
        context.coordinator.imageView?.image = image
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        var imageView: UIImageView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        /// In 3× at the tap, or back out.
        @objc func doubleTapped(_ tap: UITapGestureRecognizer) {
            guard let scroll = tap.view as? UIScrollView, let imageView else { return }
            if scroll.zoomScale > 1 {
                scroll.setZoomScale(1, animated: true)
            } else {
                let at = tap.location(in: imageView)
                let size = CGSize(width: scroll.bounds.width / 3, height: scroll.bounds.height / 3)
                scroll.zoom(to: CGRect(x: at.x - size.width / 2, y: at.y - size.height / 2,
                                       width: size.width, height: size.height), animated: true)
            }
        }
    }
}

struct CodeGrid: UIViewRepresentable {
    let doc: EditorDoc
    /// The settings to lay it out with (`PhoneSettings.view`).
    let view: ViewSettings
    /// The buffer line to show at the golden-ratio line when `doc` arrives.
    let line: Int
    /// A request (numbered, so each is done once) to show a line there.
    let jumpTo: (Int, Int)?
    /// Put lines at the top rather than the golden-ratio line (following
    /// the Mac's scroll).
    var atTop = false
    /// Bumped when the doc changed under the view (its selection).
    var redraw = 0
    var family: CellFamily = PhoneSettings.shared.codeFont
    /// `EditorCore.paletteVersion`: a new theme repaints.
    var palette = 0
    let bg: UInt32
    /// The file, absolute on the Mac, and its project: a long press on a
    /// line number copies `path:line`. nil: no such menu.
    var path: String?
    var project: String?
    /// A sideways swipe: 1 for the next file, -1 for the previous.
    var swipe: (Int) -> Void = { _ in }
    /// The buffer line at the golden-ratio line, as the view scrolls.
    var onLine: (Int) -> Void = { _ in }

    func makeUIView(context: Context) -> CodeGridView { CodeGridView() }

    func updateUIView(_ v: CodeGridView, context: Context) {
        v.backgroundColor = UIColor(rgb: bg)
        v.onSwipe = swipe
        v.onLine = onLine
        v.atTop = atTop
        v.path = path
        v.project = project
        v.setFamily(family)
        v.show(doc, view: view, line: line)
        if redraw != v.redrawn || palette != v.palette {
            v.redrawn = redraw
            v.palette = palette
            v.repaint()
        }
        if let (n, line) = jumpTo, n != v.jumped {
            v.jumped = n
            v.reveal(line: line, animated: true)
        }
    }
}

/// Scrolls a laid-out `EditorDoc`: the content is as big as the layout, and
/// a canvas the size of the screen follows the offset and paints the rows
/// under it, so a long file costs no more than the rows on screen.
final class CodeGridView: UIScrollView {
    private let canvas = CodeCanvas()
    private var doc: EditorDoc?
    private var view: ViewSettings?
    private var wrap: Bool { (view?.wrapMode ?? 1) != 0 }
    private var cols = 0
    private var pendingLine: Int?
    private var pinchStart = CellFace(px: CellFace.defaultPx)
    var palette = 0
    var path: String?
    var project: String?
    /// Selecting: the editor's held button (`pressed`).
    private var press: UILongPressGestureRecognizer!
    /// The visual row whose line number the context menu is for.
    private var menuRow: Int?
    var onSwipe: (Int) -> Void = { _ in }
    var onLine: (Int) -> Void = { _ in }
    private var lineReported = -1
    /// The last `CodeGrid.jumpTo` done.
    var jumped = 0
    var redrawn = 0
    /// `reveal` puts its line at the top, not the golden-ratio line.
    var atTop = false

    func repaint() { canvas.setNeedsDisplay() }

    init() {
        super.init(frame: .zero)
        alwaysBounceVertical = true
        indicatorStyle = .white
        canvas.isUserInteractionEnabled = false
        addSubview(canvas)
        canvas.face = CellFace.saved(.code, family: PhoneSettings.shared.codeFont)
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
        // Selecting is the editor's own mouse handling (`EditorDoc.touch`):
        // a long press is the button held, then dragged; two and three taps
        // are a double and triple click (word, line).
        press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = 0.3
        addGestureRecognizer(press)
        // A line number held: copy where it is, as a context menu, which
        // opens while the finger is still down.
        addInteraction(UIContextMenuInteraction(delegate: self))
        let triple = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        triple.numberOfTapsRequired = 3
        let double = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        double.numberOfTapsRequired = 2
        double.require(toFail: triple)
        let single = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        single.require(toFail: double)
        for g in [triple, double, single] { addGestureRecognizer(g) }
        addInteraction(editMenu)
        for dir in [UISwipeGestureRecognizer.Direction.left, .right] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            swipe.direction = dir
            swipe.delegate = self
            addGestureRecognizer(swipe)
        }
    }

    @objc private func swiped(_ g: UISwipeGestureRecognizer) {
        onSwipe(g.direction == .left ? 1 : -1)
    }

    /// `line` at the golden-ratio line, where the Mac's jumps put it.
    func reveal(line: Int, animated: Bool) {
        guard let doc, doc.rows > 0 else { return }
        let row = max(doc.row(ofLine: line), 0)
        let visible = bounds.height - adjustedContentInset.top - adjustedContentInset.bottom
        let y = CGFloat(row) * canvas.cell.height - (atTop ? 0 : visible * 0.382) - adjustedContentInset.top
        setContentOffset(CGPoint(x: -adjustedContentInset.left, y: clampY(y)), animated: animated)
    }

    private lazy var editMenu = UIEditMenuInteraction(delegate: nil)

    /// Draw in another font, at the size last pinched to in it.
    func setFamily(_ family: CellFamily) {
        guard family != canvas.face.family else { return }
        let keep = topLine()
        canvas.face = CellFace.saved(.code, family: family)
        relayout(keeping: keep)
    }

    /// The cell under `p` (content coordinates): visual row, column.
    private func cellAt(_ point: CGPoint) -> (row: Int, x: Int) {
        (Int(floor(point.y / canvas.cell.height)), Int(floor(max(point.x, 0) / canvas.cell.width)))
    }

    @objc private func pressed(_ g: UILongPressGestureRecognizer) {
        guard let doc else { return }
        var point = g.location(in: self)
        switch g.state {
        case .began:
            editMenu.dismissMenu()
            let c = cellAt(point)
            doc.touch(row: c.row, x: c.x, phase: .press)
        case .changed:
            // Near the top or bottom edge, scroll on as the finger moves.
            let y = point.y - contentOffset.y
            let edge: CGFloat = 40
            if y > bounds.height - adjustedContentInset.bottom - edge {
                contentOffset.y = clampY(contentOffset.y + canvas.cell.height)
            } else if y < adjustedContentInset.top + edge {
                contentOffset.y = clampY(contentOffset.y - canvas.cell.height)
            }
            point = g.location(in: self)
            let c = cellAt(point)
            doc.touch(row: c.row, x: c.x, phase: .drag)
        case .ended, .cancelled:
            let c = cellAt(point)
            doc.touch(row: c.row, x: c.x, phase: .release)
            showMenu(at: point)
        default:
            break
        }
        canvas.setNeedsDisplay()
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        guard let doc else { return }
        let point = g.location(in: self)
        let c = cellAt(point)
        doc.touch(row: c.row, x: c.x, phase: .press, clicks: g.numberOfTapsRequired)
        doc.touch(row: c.row, x: c.x, phase: .release, clicks: g.numberOfTapsRequired)
        canvas.setNeedsDisplay()
        if g.numberOfTapsRequired > 1 {
            showMenu(at: point)
        } else {
            editMenu.dismissMenu()
        }
    }

    private func showMenu(at point: CGPoint) {
        guard doc?.selection != nil else { return }
        becomeFirstResponder()
        editMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point))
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

    func show(_ doc: EditorDoc, view: ViewSettings, line: Int) {
        let newDoc = doc !== self.doc
        guard newDoc || view != self.view else { return }
        let keep = newDoc ? nil : topLine()
        self.doc = doc
        self.view = view
        canvas.doc = doc
        doc.setView(view)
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
            reveal(line: line, animated: false)
        }
        canvas.frame = CGRect(origin: contentOffset, size: bounds.size)
        canvas.backgroundColor = backgroundColor
        canvas.setNeedsDisplay()
        if let doc, doc.rows > 0, canvas.cell.height > 0 {
            let visible = bounds.height - adjustedContentInset.top - adjustedContentInset.bottom
            let y = contentOffset.y + adjustedContentInset.top + visible * 0.382
            let line = doc.line(ofRow: min(max(Int(y / canvas.cell.height), 0), doc.rows - 1))
            if line != lineReported {
                lineReported = line
                onLine(line)
            }
        }
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began:
            pinchStart = canvas.face
        case .changed:
            let face = pinchStart.scaled(g.scale)
            if face != canvas.face {
                let keep = topLine()
                canvas.face = face
                relayout(keeping: keep)
            }
        case .ended:
            canvas.face.save(.code)
        default:
            break
        }
    }
}

extension CodeGridView: UIContextMenuInteractionDelegate {
    /// The visual row whose line number is under `point` (content
    /// coordinates); nil off the gutter or with no file to name.
    private func gutterRow(at point: CGPoint) -> Int? {
        guard let doc, path != nil else { return nil }
        let c = cellAt(point)
        guard c.x < doc.gutter, c.row >= 0, c.row < doc.rows, doc.line(ofRow: c.row) >= 0 else { return nil }
        return c.row
    }

    /// On a line number, copying where it is: relative to the project (what
    /// a terminal there or a chat takes) or absolute. Elsewhere none, and
    /// holding selects (`pressed`).
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let doc, let path, let row = gutterRow(at: location) else { return nil }
        menuRow = row
        let texts = Self.references(path: path, project: project, line: doc.line(ofRow: row))
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            UIMenu(children: texts.map { text in
                UIAction(title: "Copy \(text)", image: UIImage(systemName: "doc.on.doc")) { _ in
                    UIPasteboard.general.string = text
                }
            })
        }
    }

    /// The pressed row lifts out, not the whole view.
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
                                highlightPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
        rowPreview()
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
                                dismissalPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
        rowPreview()
    }

    private func rowPreview() -> UITargetedPreview? {
        guard let row = menuRow, canvas.window != nil else { return nil }
        let rect = CGRect(x: 0, y: CGFloat(row) * canvas.cell.height - canvas.frame.minY,
                          width: canvas.bounds.width, height: canvas.cell.height)
        let parameters = UIPreviewParameters()
        parameters.visiblePath = UIBezierPath(roundedRect: rect.insetBy(dx: 0, dy: -2), cornerRadius: 4)
        parameters.backgroundColor = backgroundColor
        return UITargetedPreview(view: canvas, parameters: parameters)
    }

    /// `path:line` (1-based), relative to `project` when it's inside it,
    /// then absolute.
    static func references(path: String, project: String?, line: Int) -> [String] {
        var places = [path]
        if let project, path.hasPrefix(project.hasSuffix("/") ? project : project + "/") {
            places.insert(String(path.dropFirst(project.count).drop { $0 == "/" }), at: 0)
        }
        return places.map { "\($0):\(line + 1)" }
    }
}

extension CodeGridView: UIGestureRecognizerDelegate {
    /// Sideways swipes change files only while nothing scrolls sideways:
    /// with long lines unwrapped, a sideways drag is for scrolling.
    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        // Held on a line number is the context menu's, not a selection.
        if g === press, gutterRow(at: g.location(in: self)) != nil { return false }
        if g is UISwipeGestureRecognizer {
            return contentSize.width <= bounds.width - adjustedContentInset.left - adjustedContentInset.right + 1
        }
        return super.gestureRecognizerShouldBegin(g)
    }
}

/// Draws the rows of an `EditorDoc` under the scroll offset it's placed at.
final class CodeCanvas: UIView {
    var doc: EditorDoc?
    /// The font chosen (`PhoneSettings.codeFont`), at the size pinched to.
    var face = CellFace(px: CellFace.defaultPx) { didSet { setNeedsDisplay() } }
    var cell: CGSize { face.cell }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        context.setFillColor((backgroundColor ?? .black).cgColor)
        context.fill(bounds)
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
        CellPainter.paint(context, face: face,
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
