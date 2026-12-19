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
struct CellFace: Equatable {
    /// Cell height in device pixels.
    let px: Int
    /// The cell, in points.
    let cell: CGSize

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
        let h = CGFloat(p) / Self.scale
        cell = CGSize(width: h / 2, height: h)
    }

    /// The size nearest `px` that `sizes` offers.
    static func snapped(_ px: CGFloat) -> Int {
        sizes.min { abs(CGFloat($0) - px) < abs(CGFloat($1) - px) } ?? defaultPx
    }

    /// Whether the original pixels, scaled up, are drawn (else the outlines).
    var upscale: Int { px % 32 == 0 ? 0 : px / 16 }

    static func font(points: CGFloat) -> UIFont {
        _ = registered
        return UIFont(name: postScriptName, size: points)
            ?? .monospacedSystemFont(ofSize: points * 0.8, weight: .regular)
    }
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
/// alike.
enum CellPainter {
    /// Draw `rows` × `cols` cells, `cell(r, c)`, with the top-left cell's
    /// corner at `origin` (points, in `ctx`'s coordinates). `background`
    /// is already filled.
    static func paint(_ ctx: CGContext, face: CellFace, origin: CGPoint, rows: Int, cols: Int,
                      background: UInt32, cell: (Int, Int) -> DrawCell) {
        guard rows > 0, cols > 0 else { return }
        let scale = CellFace.scale
        let o = CGPoint(x: (origin.x * scale).rounded() / scale, y: (origin.y * scale).rounded() / scale)
        let k = face.upscale
        if k == 0 {
            ctx.saveGState()
            ctx.setShouldAntialias(false)
            ctx.setAllowsAntialiasing(false)
            draw(ctx, size: face.cell, font: CellFace.font(points: face.cell.height), origin: o,
                 rows: rows, cols: cols, background: background, cell: cell)
            ctx.restoreGState()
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
            draw(c, size: base, font: CellFace.font(points: 16), origin: .zero,
                 rows: rows, cols: cols, background: background, cell: cell, wide: false)
        }
        ctx.saveGState()
        ctx.interpolationQuality = .none
        image.draw(in: CGRect(x: o.x, y: o.y, width: CGFloat(cols) * face.cell.width,
                              height: CGFloat(rows) * face.cell.height))
        ctx.restoreGState()
        // Wide glyphs (CJK, emoji) aren't the VGA font's: the system's, at
        // full resolution, over their cells.
        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }
        let font = CellFace.font(points: face.cell.height)
        for r in 0..<rows {
            for c in 0..<cols {
                let d = cell(r, c)
                guard d.width == 2, d.scalar != 0, let u = Unicode.Scalar(d.scalar) else { continue }
                (String(u) as NSString).draw(
                    at: CGPoint(x: o.x + CGFloat(c) * face.cell.width, y: o.y + CGFloat(r) * face.cell.height),
                    withAttributes: [.font: font, .foregroundColor: UIColor(rgb: d.fg)])
            }
        }
    }

    /// `wide` false leaves wide glyphs out (their backgrounds stay).
    private static func draw(_ ctx: CGContext, size: CGSize, font: UIFont, origin: CGPoint,
                             rows: Int, cols: Int, background: UInt32, cell: (Int, Int) -> DrawCell,
                             wide: Bool = true) {
        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }
        for r in 0..<rows {
            let y = origin.y + CGFloat(r) * size.height
            let cells = (0..<cols).map { cell(r, $0) }
            // Backgrounds, a run of one color at a time.
            var x = 0
            while x < cols {
                let bg = cells[x].bg
                var e = x + 1
                while e < cols && cells[e].bg == bg { e += 1 }
                if bg != background {
                    ctx.setFillColor(UIColor(rgb: bg).cgColor)
                    ctx.fill(CGRect(x: origin.x + CGFloat(x) * size.width, y: y,
                                    width: CGFloat(e - x) * size.width, height: size.height))
                }
                x = e
            }
            // Text, a run of one look at a time; a wide glyph on its own.
            x = 0
            while x < cols {
                let c = cells[x]
                if c.width == 0 || c.scalar == 0 || c.scalar == 32 { x += 1; continue }
                var scalars = String.UnicodeScalarView()
                var e = x
                if c.width == 2 {
                    if !wide { x += 2; continue }
                    scalars.append(Unicode.Scalar(c.scalar) ?? " ")
                    e = x + 2
                } else {
                    while e < cols {
                        let d = cells[e]
                        if d.width != 1 || d.fg != c.fg || d.underline != c.underline
                            || d.strike != c.strike || d.dim != c.dim { break }
                        scalars.append(Unicode.Scalar(d.scalar) ?? " ")
                        e += 1
                    }
                }
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: UIColor(rgb: c.fg).withAlphaComponent(c.dim ? 0.6 : 1),
                ]
                if c.underline { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                if c.strike { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                (String(scalars) as NSString).draw(
                    at: CGPoint(x: origin.x + CGFloat(x) * size.width, y: y), withAttributes: attrs)
                x = e
            }
        }
    }
}
