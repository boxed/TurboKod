import CoreText
import UIKit

/// The Mac's cell font, the IBM VGA font in a 1:2 cell
/// (`app/assets/TurboKodVGA16x32.ttf`, bundled): a 16×32 redraw as
/// outlines, plus the original 8×16 pixels as a 16 px bitmap strike.
///
/// A size is a cell height in device pixels, and every size the app offers
/// is drawn sharp: a multiple of 32 draws the outlines unsmoothed, as the
/// Mac does on a Retina screen; an odd multiple of 16 draws the original
/// pixels at 16 px and scales them up by a whole number, unsmoothed.
///
/// Or (`init(points:family:)`, the terminal's by default) a monospaced font
/// iOS has, drawn smoothed in a cell no bigger than its line: SF Mono gives a
/// third more columns and rows than the VGA font at its default size, and
/// every size is drawable.
struct CellFace: Equatable {
    /// Cell height in device pixels.
    let px: Int
    /// The cell, in points.
    let cell: CGSize
    /// The smoothed font's size; nil for the VGA font.
    let points: CGFloat?
    let family: CellFamily

    static let pointSizes: ClosedRange<CGFloat> = 6...24
    static let defaultPoints: CGFloat = 10

    static let postScriptName = "TurboKodVGA16x32"
    static let sizes = [32, 48, 64, 80, 96, 112, 128]
    /// About the Mac's 8×16 pt cell, which reads well on a phone.
    static let defaultPx = 48

    private static let registered: Bool = {
        if let url = Bundle.main.url(forResource: postScriptName, withExtension: "ttf") {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
        return true
    }()

    /// Device pixels per point.
    static var scale: CGFloat { UITraitCollection.current.displayScale > 0 ? UITraitCollection.current.displayScale : 3 }

    init(px: Int) {
        _ = Self.registered
        let p = Self.sizes.min { abs($0 - px) < abs($1 - px) } ?? Self.defaultPx
        self.px = p
        points = nil
        family = .vga
        let h = CGFloat(p) / Self.scale
        cell = CGSize(width: h / 2, height: h)
    }

    /// A smoothed monospaced font at `points`, to the nearest half point
    /// (SF Mono for `.vga`, which has no such sizes).
    init(points: CGFloat, family: CellFamily = .sfMono) {
        let size = min(max((points * 2).rounded() / 2, Self.pointSizes.lowerBound), Self.pointSizes.upperBound)
        self.points = size
        self.family = family == .vga ? .sfMono : family
        let font = Self.textFont(self.family, size)
        let advance = ("0" as NSString).size(withAttributes: [.font: font]).width
        // Whole device pixels, so cells' backgrounds meet; the width rounded
        // down, so a box's lines do too.
        px = Int(((font.ascender - font.descender) * Self.scale).rounded())
        cell = CGSize(width: max((advance * Self.scale).rounded(.down), 1) / Self.scale, height: CGFloat(px) / Self.scale)
    }

    private static func textFont(_ family: CellFamily, _ points: CGFloat) -> UIFont {
        family.postScriptName.flatMap { UIFont(name: $0, size: points) }
            ?? .monospacedSystemFont(ofSize: points, weight: .regular)
    }

    /// The font its cells are drawn in.
    var font: UIFont { points.map { Self.textFont(family, $0) } ?? Self.font(points: cell.height) }

    /// `scale` times this face, as a pinch makes it: the VGA font's nearest
    /// sharp size, another's nearest half point.
    func scaled(_ scale: CGFloat) -> CellFace {
        if let points { return CellFace(points: points * scale, family: family) }
        return CellFace(px: Self.snapped(CGFloat(px) * scale))
    }

    /// The face `area` was last pinched to in `family`. The VGA font keeps
    /// its size apart from the others, which share one in points.
    static func saved(_ area: CellArea, family: CellFamily) -> CellFace {
        let defaults = UserDefaults.standard
        if family == .vga {
            let px = defaults.integer(forKey: area.pxKey)
            return CellFace(px: px > 0 ? px : defaultPx)
        }
        let points = defaults.double(forKey: area.pointsKey)
        return CellFace(points: points > 0 ? points : defaultPoints, family: family)
    }

    /// Remember this face's size for `area`.
    func save(_ area: CellArea) {
        if let points {
            UserDefaults.standard.set(Double(points), forKey: area.pointsKey)
        } else {
            UserDefaults.standard.set(px, forKey: area.pxKey)
        }
    }

    /// The size nearest `px` that `sizes` offers.
    static func snapped(_ px: CGFloat) -> Int {
        sizes.min { abs(CGFloat($0) - px) < abs(CGFloat($1) - px) } ?? defaultPx
    }

    /// The whole number the original 16 px pixels are scaled up by; 0 when
    /// the outlines are drawn instead.
    var upscale: Int { points != nil || px % 32 == 0 ? 0 : px / 16 }

    static func font(points: CGFloat) -> UIFont {
        _ = registered
        return UIFont(name: postScriptName, size: points)
            ?? .monospacedSystemFont(ofSize: points * 0.8, weight: .regular)
    }
}

/// The fonts a cell grid can be drawn in: the Mac's VGA font (bundled) and
/// the monospaced fonts every iPhone has.
enum CellFamily: String, CaseIterable, Identifiable {
    case vga, sfMono, menlo, courier

    var id: String { rawValue }

    var label: String {
        switch self {
        case .vga: "IBM VGA"
        case .sfMono: "SF Mono"
        case .menlo: "Menlo"
        case .courier: "Courier New"
        }
    }

    /// nil: the VGA font (`CellFace.font(points:)`) or the system's.
    var postScriptName: String? {
        switch self {
        case .vga, .sfMono: nil
        case .menlo: "Menlo-Regular"
        case .courier: "CourierNewPSMT"
        }
    }
}

/// Where a grid of cells is drawn: each has its font and remembers its size.
enum CellArea {
    case code, terminal

    var pxKey: String { self == .code ? "codeCellPx" : "terminalCellPx" }
    var pointsKey: String { self == .code ? "codeFontPoints" : "terminalFontPoints" }
}

/// One cell to draw.
struct DrawCell {
    var scalar: UInt32
    var fg: UInt32
    var bg: UInt32
    var underline = false
    var strike = false
    var dim = false
    /// 2 for a wide glyph's cell, 0 for the cell its second half covers.
    var width = 1
}

/// Draws a grid of cells in a `CellFace`, for the terminal and the code view
/// alike. Every glyph is put at its own cell, never laid out as a string: a
/// cell left empty (tmux moves the cursor over blank cells rather than
/// writing spaces) or a glyph from another font (Claude's ❯ ⏺ ╭) would
/// otherwise move everything after it on the row.
enum CellPainter {
    /// Draw `rows` × `cols` cells, `cell(r, c)`, with the top-left cell's
    /// corner at `origin` (points, in `ctx`'s coordinates). `background`
    /// is already filled.
    static func paint(_ context: CGContext, face: CellFace, origin: CGPoint, rows: Int, cols: Int,
                      background: UInt32, cell: (Int, Int) -> DrawCell) {
        guard rows > 0, cols > 0 else { return }
        let scale = CellFace.scale
        let o = CGPoint(x: (origin.x * scale).rounded() / scale, y: (origin.y * scale).rounded() / scale)
        let grid = (0..<rows).map { r in
            (0..<cols).map { c -> DrawCell in
                var d = cell(r, c)
                d.scalar = shown(d.scalar, squareCorners: face.points == nil)
                return d
            }
        }
        let font = face.font
        if face.upscale == 0 {
            context.saveGState()
            context.setShouldAntialias(face.points != nil)
            context.setAllowsAntialiasing(face.points != nil)
            draw(context, size: face.cell, font: font, origin: o, grid: grid, background: background,
                 backgrounds: true, glyphs: .all)
            context.restoreGState()
            return
        }
        // The 8×16 strike, one image pixel a VGA pixel, then scaled up.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let base = CGSize(width: 8, height: 16)
        let image = UIGraphicsImageRenderer(
            size: CGSize(width: CGFloat(cols) * base.width, height: CGFloat(rows) * base.height),
            format: format
        ).image { r in
            let c = r.cgContext
            c.setFillColor(UIColor(rgb: background).cgColor)
            c.fill(r.format.bounds)
            c.setShouldAntialias(false)
            c.setAllowsAntialiasing(false)
            draw(c, size: base, font: CellFace.font(points: 16), origin: .zero, grid: grid,
                 background: background, backgrounds: true, glyphs: .font)
        }
        context.saveGState()
        context.interpolationQuality = .none
        image.draw(in: CGRect(x: o.x, y: o.y, width: CGFloat(cols) * face.cell.width,
                              height: CGFloat(rows) * face.cell.height))
        context.restoreGState()
        // What the VGA font hasn't got (wide glyphs, Claude's symbols): the
        // system's, at full resolution, over their cells.
        draw(context, size: face.cell, font: font, origin: o, grid: grid, background: background,
             backgrounds: false, glyphs: .fallback)
    }

    /// What a scalar is drawn as: the VGA font's square corners for the
    /// rounded ones (Claude's boxes), which then join its lines, as the
    /// Mac's Turbo Vision look draws them; Claude's ⎿ as a corner too, and
    /// its ⏺ as a dot rather than the emoji it has a form of. The system
    /// font has the rounded corners (`squareCorners` off).
    static func shown(_ scalar: UInt32, squareCorners: Bool = true) -> UInt32 {
        switch scalar {
        case 0x256D where squareCorners: return 0x250C  // ╭ ┌
        case 0x256E where squareCorners: return 0x2510  // ╮ ┐
        case 0x256F where squareCorners: return 0x2518  // ╯ ┘
        case 0x2570 where squareCorners: return 0x2514  // ╰ └
        case 0x23BF: return 0x2514  // ⎿ └
        case 0x23FA: return 0x25CF  // ⏺ ●
        default: return scalar
        }
    }

    /// Which glyphs a pass draws: the cell font's, the ones it hasn't got
    /// (another font's, smoothed), or both.
    private enum Glyphs { case font, fallback, all }

    private static func draw(_ context: CGContext, size: CGSize, font: UIFont, origin: CGPoint, grid: [[DrawCell]],
                             background: UInt32, backgrounds: Bool, glyphs: Glyphs) {
        let ctFont = font as CTFont
        var lookup: [UInt32: CGGlyph] = [:]
        func glyph(_ scalar: UInt32) -> CGGlyph {
            if let g = lookup[scalar] { return g }
            var g: CGGlyph = 0
            if scalar <= 0xFFFF {
                var unit = UniChar(scalar)
                if !CTFontGetGlyphsForCharacters(ctFont, &unit, &g, 1) { g = 0 }
            }
            lookup[scalar] = g
            return g
        }
        let line = max(size.height / 16, 1 / CellFace.scale)
        for (r, cells) in grid.enumerated() {
            let top = origin.y + CGFloat(r) * size.height
            let cols = cells.count
            if backgrounds {
                // A run of one color at a time.
                var x = 0
                while x < cols {
                    let bg = cells[x].bg
                    var e = x + 1
                    while e < cols && cells[e].bg == bg { e += 1 }
                    if bg != background {
                        context.setFillColor(UIColor(rgb: bg).cgColor)
                        context.fill(CGRect(x: origin.x + CGFloat(x) * size.width, y: top,
                                        width: CGFloat(e - x) * size.width, height: size.height))
                    }
                    x = e
                }
            }
            // The cell font's glyphs, a run of one color at a time, each at
            // its cell; the rest one by one.
            var x = 0
            while x < cols {
                let c = cells[x]
                if c.width == 0 || c.scalar == 0 || c.scalar == 32 { x += 1; continue }
                let g = c.width == 1 ? glyph(c.scalar) : 0
                if g == 0 {
                    if glyphs != .font { drawFallback(context, c, font: font, at: CGPoint(x: origin.x + CGFloat(x) * size.width, y: top), size: size) }
                    x += max(c.width, 1)
                    continue
                }
                var run: [CGGlyph] = []
                var positions: [CGPoint] = []
                var e = x
                while e < cols {
                    let d = cells[e]
                    if d.width == 1, d.scalar != 0, d.scalar != 32, d.fg == c.fg, d.dim == c.dim {
                        let drawn = glyph(d.scalar)
                        if drawn == 0 { break }
                        run.append(drawn)
                        positions.append(CGPoint(x: origin.x + CGFloat(e) * size.width, y: 0))
                    } else if d.scalar != 0 && d.scalar != 32 || d.width != 1 {
                        break
                    }
                    e += 1
                }
                if glyphs != .fallback {
                    context.saveGState()
                    context.setFillColor(UIColor(rgb: c.fg).withAlphaComponent(c.dim ? 0.6 : 1).cgColor)
                    context.translateBy(x: 0, y: top + font.ascender)
                    context.scaleBy(x: 1, y: -1)
                    context.textMatrix = .identity
                    CTFontDrawGlyphs(ctFont, run, positions, run.count, context)
                    context.restoreGState()
                }
                x = max(e, x + 1)
            }
            // Underlines and strikes, per cell, in the pass with backgrounds.
            if backgrounds {
                for (x, c) in cells.enumerated() where (c.underline || c.strike) && c.width != 0 {
                    context.setFillColor(UIColor(rgb: c.fg).cgColor)
                    let left = origin.x + CGFloat(x) * size.width
                    let w = CGFloat(max(c.width, 1)) * size.width
                    if c.underline { context.fill(CGRect(x: left, y: top + size.height - 2 * line, width: w, height: line)) }
                    if c.strike { context.fill(CGRect(x: left, y: top + (size.height - line) / 2, width: w, height: line)) }
                }
            }
        }
    }

    /// A glyph the cell font hasn't got, from the font the system picks for
    /// it, smoothed, centered in its cell(s) and made smaller to fit them.
    private static func drawFallback(_ context: CGContext, _ c: DrawCell, font: UIFont, at point: CGPoint, size: CGSize) {
        guard let u = Unicode.Scalar(c.scalar) else { return }
        let w = CGFloat(max(c.width, 1)) * size.width
        // In one cell, a symbol's text form: not the emoji some have.
        let s = (c.width == 2 ? String(u) : String(u) + "\u{FE0E}") as NSString
        var f = font
        let color = UIColor(rgb: c.fg).withAlphaComponent(c.dim ? 0.6 : 1)
        var width = s.size(withAttributes: [.font: f]).width
        if width > w, width > 0 {
            f = f.withSize(f.pointSize * w / width)
            width = s.size(withAttributes: [.font: f]).width
        }
        context.saveGState()
        context.setShouldAntialias(true)
        context.setAllowsAntialiasing(true)
        UIGraphicsPushContext(context)
        // On the cell font's baseline, so a symbol lines up with the text.
        s.draw(at: CGPoint(x: point.x + (w - width) / 2, y: point.y + font.ascender - f.ascender),
               withAttributes: [.font: f, .foregroundColor: color])
        UIGraphicsPopContext()
        context.restoreGState()
    }
}
