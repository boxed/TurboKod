import AppKit
import CoreText
import CoreGraphics
import CryptoKit
import SystemConfiguration
import Combine
import SwiftUI
import TurboKodChat

/// Call ``body`` with ``s`` as a C-ABI ``(ptr, len)`` UTF-8 argument pair —
/// the shape every ``tk_*`` entry point that takes a string expects. The
/// pointer is only valid for the duration of ``body``.
@discardableResult
func withUTF8Arg<T>(_ text: String, _ body: (Int64, Int64) -> T) -> T {
    let bytes = Array(text.utf8)
    return bytes.withUnsafeBufferPointer { b in
        body(Int64(Int(bitPattern: b.baseAddress)), Int64(bytes.count))
    }
}

/// A scripted headless render (``TK_CAPTURE``) is in progress. Read once:
/// ``ProcessInfo.environment`` builds a fresh dictionary per access, and the
/// check sits on every mouse-move / key / timer path.
let isCapturing = ProcessInfo.processInfo.environment["TK_CAPTURE"] != nil
/// Read once, for the same reason: the check sits in `scrollWheel`.
let isScrollDebug = ProcessInfo.processInfo.environment["TK_SCROLL_DEBUG"] != nil

/// A fingerprint of `bytes` — a cheap "did this buffer change?" check for
/// the laid-out frame and the menu snapshot. Through the standard library's
/// hasher, which runs at full speed whatever this file is compiled with (a
/// hand-written loop over a whole frame every tick did not). Seeded per
/// launch, so only good for comparing within one run.
func fingerprint(_ bytes: UnsafeRawBufferPointer) -> UInt64 {
    var h = Hasher()
    h.combine(bytes: bytes)
    return UInt64(bitPattern: Int64(h.finalize()))
}

// The bundled IBM VGA font, TurboKodVGA16x32.ttf: a 1:2 cell, so 16pt gives
// an 8×16pt cell. A 16×32 redraw of the VGA font as outlines, plus embedded
// bitmap strikes of the original 8×16 pixels (16px) and a 12×24 (24px).
// Core Text picks a strike when a cell is 16 or 24 device pixels tall and
// the outlines otherwise (`bundledFontCrisp`).
let BUNDLED_FONT_FILE = "TurboKodVGA16x32.ttf"
// Family names of the bundled fonts, kept out of the system font list:
// they're registered in-process, so FontCatalog would otherwise list them
// alongside the built-in rows.
let BUNDLED_FONT_FAMILIES: Set<String> = ["TurboKod VGA 16x32"]
// config.font value for the classic Mac system font — CHICAGO_FONT in
// config.mojo. Drawn with Silom, which ships with macOS: its Latin glyphs
// are Chicago's on a 12-pixels-per-em grid, so at 12pt (its default here)
// digits and most letters are 8 points wide and a line is 16 tall — the
// VGA font's cell. Proportional, so `cellFontIsProportional` fits each
// glyph to its cell.
let CHICAGO_FONT_NAME = "Chicago"
let CHICAGO_FONT_DEFAULT_SIZE = 12

/// Silom, standing in for Chicago, at `size` points (0 = 12). nil when the
/// system doesn't have it.
func chicagoFont(size: CGFloat) -> NSFont? {
    NSFont(name: "Silom", size: size > 0 ? size : CGFloat(CHICAGO_FONT_DEFAULT_SIZE))
}

// Falls back to Menlo if the bundled TTF is missing.
func loadCellFont(size: CGFloat = 16, file: String = BUNDLED_FONT_FILE) -> NSFont {
    if let res = Bundle.main.resourcePath {
        let url = URL(fileURLWithPath: res + "/" + file)
        if FileManager.default.fileExists(atPath: url.path) {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            if let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL)
                as? [CTFontDescriptor], let description = descriptors.first {
                return CTFontCreateWithFontDescriptor(description, size, nil) as NSFont
            }
        }
    }
    return NSFont(name: "Menlo", size: 13)
        ?? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
}

// Default point sizes when config.font_size is 0 ("the font's default"):
// the bundled bitmap font's 16px design size, and the conventional 13pt
// for system monospace families.
let BITMAP_FONT_DEFAULT_SIZE = 16
let VECTOR_FONT_DEFAULT_SIZE = 13

// Active cell font (Settings ▸ Font). Defaults to the bundled bitmap font;
// `applyCellFont` swaps in a system monospace family and/or point size and
// recomputes the cell metrics — every CellView reads these globals per draw,
// so the whole grid reflows on the next frame. `cellFontIsPixelExact` gates the
// no-antialias path: bitmap glyphs at their pixel-exact size must render
// crisp, everything else must not. `cellFontIsAdaptive` marks the default
// bundled font, whose pixel-exact sizes depend on the screen's backing
// scale — see `cellFontRendersCrisp`.
var cellFont = loadCellFont()
var cellFontIsPixelExact = true
var cellFontIsAdaptive = true
// A proportional cell font (Chicago): each glyph is centered in its cell,
// and one wider than the cell is squeezed to fit rather than run into its
// neighbors.
var cellFontIsProportional = false
// Points to move a proportional cell font's glyphs down (negative: up) so
// its baseline sits at its ascender. AppKit sets Silom's baseline 15 into
// a 19-point line, which would hang its descenders into the next row.
var cellFontBaselineShift: CGFloat = 0

/// Whether the bundled font is pixel-exact with a cell `px` device pixels
/// tall: 16 (its embedded 8×16 strike), 24 (its embedded 12×24 strike) or
/// a multiple of 32 (its 16×32 outlines).
func bundledFontCrisp(px: Int) -> Bool {
    px == 16 || px == 24 || px % 32 == 0
}

/// Whether cells should render without antialiasing on a screen with
/// `backingScale`. The default bundled font follows `bundledFontCrisp`;
/// every other font follows `cellFontIsPixelExact`.
func cellFontRendersCrisp(backingScale: CGFloat) -> Bool {
    if cellFontIsAdaptive {
        return bundledFontCrisp(px: Int((CGFloat(cellFontEffectiveSize) * backingScale).rounded()))
    }
    return cellFontIsPixelExact
}

// Per-codepoint "does the cell font actually have a glyph for this?" cache.
// The bundled Px437 bitmap font only covers CP437, so codepoints outside it
// (e.g. U+00B3 ³ — there's no superscript-three in CP437, though ² U+00B2 is
// present) have no glyph. Left to `NSString.draw`, Core Text silently swaps in
// a system fallback font whose metrics overflow the 8×16 cell and bleed over
// the neighboring cell — so the same character renders differently depending
// on what sits beside it. We detect the gap and render it cell-fitted instead.
// Cleared whenever `cellFont` changes (Settings ▸ Font).
var cellFontGlyphCache: [UInt32: Bool] = [:]

func cellFontHasGlyph(_ cp: UInt32) -> Bool {
    if let v = cellFontGlyphCache[cp] { return v }
    var present = false
    if let scalar = Unicode.Scalar(cp) {
        var utf16 = Array(String(scalar).utf16)
        var glyphs = [CGGlyph](repeating: 0, count: utf16.count)
        let ok = CTFontGetGlyphsForCharacters(
            cellFont as CTFont, &utf16, &glyphs, utf16.count)
        present = ok && glyphs[0] != 0
    }
    cellFontGlyphCache[cp] = present
    return present
}

// Per-codepoint advance of the cell font, for `cellFontIsProportional`.
// Cleared with `cellFontGlyphCache`.
var cellFontAdvanceCache: [UInt32: CGFloat] = [:]

func cellFontAdvance(_ cp: UInt32) -> CGFloat {
    if let v = cellFontAdvanceCache[cp] { return v }
    var w: CGFloat = 0
    if let scalar = Unicode.Scalar(cp) {
        w = (String(scalar) as NSString).size(withAttributes: [.font: cellFont]).width
    }
    cellFontAdvanceCache[cp] = w
    return w
}
// MARK: - Per-area fonts

/// The face of one font slot (bits 21..23 of a cell's word 0: 0 UI, 1 code,
/// 2 terminal, 3 debugger) that isn't the cell font. The cell size stays
/// the cell font's, so a face is fitted to that cell: the bundled VGA fonts
/// stretched to fill it exactly (their box drawing joins cell to cell),
/// any other font sized so its line fits the cell's height and its advance
/// its width, and centered.
final class SlotFace {
    let font: NSFont
    let bundled: Bool        // the VGA font: fill the cell exactly
    let proportional: Bool   // Chicago: each glyph fitted to its cell
    let scaleX: CGFloat      // horizontal stretch (bundled) at draw time
    let offset: NSPoint      // where the glyph's line box sits in its cell
    let baselineShift: CGFloat
    private var glyphs: [UInt32: Bool] = [:]
    private var advances: [UInt32: CGFloat] = [:]

    init(name: String) {
        bundled = name.isEmpty
        var shift: CGFloat = 0
        if bundled {
            // The glyph grid is size/2 × size: draw at the cell's height and
            // stretch the width onto the cell's.
            font = loadCellFont(size: CELL_H)
            proportional = false
            scaleX = CELL_W / (CELL_H / 2)
            offset = .zero
        } else if name == CHICAGO_FONT_NAME, let f = chicagoFont(size: CELL_H * 3 / 4) {
            font = f
            proportional = true
            scaleX = 1
            offset = .zero
            shift = ceil(f.ascender) - NSLayoutManager().defaultBaselineOffset(for: f)
        } else {
            let probe = NSFontManager.shared.font(withFamily: name, traits: [], weight: 5, size: 100)
                ?? NSFont(name: name, size: 100)
                ?? NSFont.monospacedSystemFont(ofSize: 100, weight: .regular)
            let line = probe.ascender - probe.descender + probe.leading
            let adv = ("0" as NSString).size(withAttributes: [.font: probe]).width
            var size = 100 * CELL_H / max(1, line)
            if adv * size / 100 > CELL_W { size = 100 * CELL_W / max(1, adv) }
            let f = NSFontManager.shared.font(withFamily: probe.familyName ?? name,
                                              traits: [], weight: 5, size: size)
                ?? NSFont(name: probe.fontName, size: size) ?? probe
            font = f
            proportional = !f.isFixedPitch
            scaleX = 1
            let w = ("0" as NSString).size(withAttributes: [.font: f]).width
            let h = f.ascender - f.descender + f.leading
            offset = NSPoint(x: floor((CELL_W - w) / 2), y: floor((CELL_H - h) / 2))
        }
        baselineShift = shift
    }

    /// Whether the face lands on whole device pixels (draw it unsmoothed).
    func crisp(backingScale: CGFloat) -> Bool {
        guard bundled, scaleX == 1 else { return false }
        return bundledFontCrisp(px: Int((CELL_H * backingScale).rounded()))
    }

    func hasGlyph(_ cp: UInt32) -> Bool {
        if let v = glyphs[cp] { return v }
        var present = false
        if let scalar = Unicode.Scalar(cp) {
            var utf16 = Array(String(scalar).utf16)
            var gs = [CGGlyph](repeating: 0, count: utf16.count)
            present = CTFontGetGlyphsForCharacters(font as CTFont, &utf16, &gs, utf16.count)
                && gs[0] != 0
        }
        glyphs[cp] = present
        return present
    }

    func advance(_ cp: UInt32) -> CGFloat {
        if let v = advances[cp] { return v }
        var w: CGFloat = 0
        if let scalar = Unicode.Scalar(cp) {
            w = (String(scalar) as NSString).size(withAttributes: [.font: font]).width
        }
        advances[cp] = w
        return w
    }

    /// One glyph in the cell at (`x`, `y`).
    func draw(_ context: CGContext, _ text: NSString, _ cp: UInt32, color: NSColor,
              cellX x: CGFloat, cellY y: CGFloat) {
        let a: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        var sx = scaleX
        var dx = offset.x
        if proportional {
            let adv = advance(cp)
            if adv <= CELL_W { dx = floor((CELL_W - adv) / 2) } else { dx = 0; sx = CELL_W / adv }
        }
        if sx == 1 {
            text.draw(at: NSPoint(x: x + dx, y: y + offset.y + baselineShift), withAttributes: a)
            return
        }
        context.saveGState()
        context.translateBy(x: x + dx, y: 0)
        context.scaleBy(x: sx, y: 1)
        text.draw(at: NSPoint(x: 0, y: y + offset.y + baselineShift), withAttributes: a)
        context.restoreGState()
    }
}

// The faces by slot; nil draws the slot with the cell font. Rebuilt by
// `applySlotFonts` when a name or the cell size changes.
var slotFaces: [SlotFace?] = [nil, nil, nil, nil]
private var slotFaceKeys: [String] = ["", "", "", ""]
// Bumped whenever the cell font or a slot face changes. They're global, so
// every view — every window, the floating panels, the dialog windows —
// redraws when it moves, not only the one whose Desktop asked.
var fontGeneration = 0

/// Fit each slot's font (`names`, encoded like config.font, resolved by
/// the core — `tk_font_area_name`) to the current cell. A slot whose font
/// is the cell font draws with it.
func applySlotFonts(_ names: [String]) {
    for slot in 0..<slotFaces.count {
        let name = slot < names.count ? names[slot] : currentCellFontName
        let key = name == currentCellFontName ? "" : "\(name)\u{0}\(CELL_W)x\(CELL_H)"
        if key == slotFaceKeys[slot] { continue }
        slotFaceKeys[slot] = key
        slotFaces[slot] = key.isEmpty ? nil : SlotFace(name: name)
        fontGeneration += 1
    }
}

/// An area's own grid (Settings ▸ Terminal / Debugger font size): its cell,
/// measured from the area's font at that size as the cell font's would be,
/// and the face drawn in it. The core lays out the area's panes in these
/// cells and sends them as sub-grids (`CellView.drawSubGrids`).
struct AreaGrid {
    let cw: CGFloat
    let ch: CGFloat
    let face: SlotFace
    let key: String
}

// The areas' grids by slot; nil for an area at the cell's size.
var areaGrids: [AreaGrid?] = [nil, nil, nil, nil]
private var areaGridKeys: [String] = ["", "", "", ""]

/// Run `body` with CELL_W/CELL_H set to another cell's, so a face or glyph
/// for an area's grid is fitted and drawn the way the cell font's are.
func withCellMetrics<T>(_ w: CGFloat, _ h: CGFloat, _ body: () -> T) -> T {
    let savedWidth = CELL_W, savedHeight = CELL_H
    CELL_W = w; CELL_H = h
    defer { CELL_W = savedWidth; CELL_H = savedHeight }
    return body()
}

/// The cell `name` at `size` points would have as the cell font — the same
/// arithmetic as `applyCellFont`.
func naturalCell(_ name: String, size: CGFloat) -> CGSize {
    if name == CHICAGO_FONT_NAME, let f = chicagoFont(size: size) {
        return CGSize(width: max(1, ceil(("0" as NSString).size(withAttributes: [.font: f]).width)),
                      height: max(1, ceil(f.pointSize * 4 / 3)))
    }
    if !name.isEmpty, let f = NSFontManager.shared.font(withFamily: name, traits: [],
                                                         weight: 5, size: size)
        ?? NSFont(name: name, size: size) {
        let adv = ("0" as NSString).size(withAttributes: [.font: f]).width
        return CGSize(width: max(1, ceil(adv)),
                      height: max(1, ceil(f.ascender - f.descender + f.leading)))
    }
    return CGSize(width: max(1, (size / 2).rounded()), height: max(1, size.rounded()))
}

/// Rebuild the areas' grids from each slot's (font, own size); size 0 means
/// the area draws at the cell's size, in the shared grid.
func applyAreaGrids(_ specs: [(String, CGFloat)]) {
    for slot in 0..<areaGrids.count {
        let (name, size) = slot < specs.count ? specs[slot] : ("", 0)
        let key = size > 0 ? "\(name)\u{0}\(size)" : ""
        if key == areaGridKeys[slot] { continue }
        areaGridKeys[slot] = key
        fontGeneration += 1
        guard size > 0 else { areaGrids[slot] = nil; continue }
        let c = naturalCell(name, size: size)
        let face = withCellMetrics(c.width, c.height) { SlotFace(name: name) }
        areaGrids[slot] = AreaGrid(cw: c.width, ch: c.height, face: face, key: key)
    }
}

var currentCellFontName = ""             // "" = the bundled default
var currentCellFontSize: CGFloat = -1    // 0 = font default; -1 forces the first apply through
// Resolved size info the host reports back to the Mojo core after every
// apply (tk_desktop_set_font_size_info): the point size actually rendering,
// and the active font's design ("ideal") size — 0 when it has none.
var cellFontEffectiveSize = BITMAP_FONT_DEFAULT_SIZE
var cellFontIdealSize = BITMAP_FONT_DEFAULT_SIZE

// The font families the user may pick from (Settings ▸ Font and the area
// fonts): every installed one, monospace or not — a proportional one is
// fitted to the cell glyph by glyph. A lazy static (not a top-level let —
// those initialize eagerly in main-file mode) enumerated once. Hidden
// system families (leading ".") are skipped.
enum FontCatalog {
    static let families: [String] = {
        NSFontManager.shared.availableFontFamilies
            .filter { !$0.hasPrefix(".") && !BUNDLED_FONT_FAMILIES.contains($0) }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }()
}

/// Read the configured cell-font family name out of a Mojo Desktop
/// (empty = the bundled bitmap font).
func fetchFontName(_ handle: Int64) -> String {
    var buf = [UInt8](repeating: 0, count: 256)
    let n = buf.withUnsafeMutableBufferPointer { b -> Int in
        Int(tk_font_name(handle, Int64(Int(bitPattern: b.baseAddress)), Int64(b.count)))
    }
    return n > 0 ? (String(bytes: buf[0..<n], encoding: .utf8) ?? "") : ""
}

/// Read the font of area `slot` out of a Mojo Desktop, encoded like
/// `fetchFontName`.
func fetchAreaFontName(_ handle: Int64, _ slot: Int) -> String {
    var buf = [UInt8](repeating: 0, count: 256)
    let n = buf.withUnsafeMutableBufferPointer { b -> Int in
        Int(tk_font_area_name(handle, Int64(slot), Int64(Int(bitPattern: b.baseAddress)), Int64(b.count)))
    }
    return n > 0 ? (String(bytes: buf[0..<n], encoding: .utf8) ?? "") : ""
}

/// FourCC for a CTFontCopyTable tag (e.g. "EBLC").
private func fontTableTag(_ text: String) -> CTFontTableTag {
    var v: UInt32 = 0
    for u in text.unicodeScalars { v = (v << 8) | (u.value & 0xFF) }
    return CTFontTableTag(v)
}

/// Native ("ideal") pixel-per-em size of a font's embedded bitmap strikes,
/// or 0 when the font has none (ordinary vector fonts). A true bitmap font
/// only looks right at a strike size — Settings surfaces this as the
/// "Restore ideal" button. EBLC / CBLC / bloc share the 48-byte
/// bitmapSize-record layout (ppemY at record offset 45); sbix keeps a
/// u16 ppem per strike. When a font ships several strikes, pick the one
/// closest to 16 — the app's classic cell height — preferring the larger
/// on ties.
func bitmapStrikePPEM(_ font: NSFont) -> Int {
    var strikes: [Int] = []
    let ctFont = font as CTFont
    for tag in ["EBLC", "CBLC", "bloc"] {
        guard let table = CTFontCopyTable(ctFont, fontTableTag(tag), []) else { continue }
        let d = [UInt8](table as Data)
        guard d.count >= 8 else { continue }
        let numSizes = Int(d[4]) << 24 | Int(d[5]) << 16 | Int(d[6]) << 8 | Int(d[7])
        for sizeIndex in 0..<numSizes {
            let record = 8 + sizeIndex * 48
            guard record + 48 <= d.count else { break }
            let pixelsPerEm = Int(d[record + 45])   // ppemY
            if pixelsPerEm > 0 { strikes.append(pixelsPerEm) }
        }
    }
    if let table = CTFontCopyTable(ctFont, fontTableTag("sbix"), []) {
        let d = [UInt8](table as Data)
        if d.count >= 8 {
            let numStrikes = Int(d[4]) << 24 | Int(d[5]) << 16 | Int(d[6]) << 8 | Int(d[7])
            for strikeIndex in 0..<numStrikes {
                let op = 8 + strikeIndex * 4
                guard op + 4 <= d.count else { break }
                let off = Int(d[op]) << 24 | Int(d[op + 1]) << 16
                        | Int(d[op + 2]) << 8 | Int(d[op + 3])
                guard off >= 0, off + 2 <= d.count else { continue }
                let pixelsPerEm = Int(d[off]) << 8 | Int(d[off + 1])
                if pixelsPerEm > 0 { strikes.append(pixelsPerEm) }
            }
        }
    }
    return strikes.min { a, b in
        let (da, db) = (abs(a - 16), abs(b - 16))
        return da != db ? da < db : a > b
    } ?? 0
}

/// The bundled VGA font at `size` points (0 = its 16pt design size). Its
/// glyph grid is exactly 8×16pt at 16pt, so the cell scales as a strict
/// 1:2 box. Crisp (no-AA) rendering only where the pixels land exactly on
/// device pixels (`cellFontRendersCrisp`) — fractional scales look better
/// antialiased.
private func applyBundledCellFont(_ size: CGFloat) {
    let eff = size > 0 ? size : CGFloat(BITMAP_FONT_DEFAULT_SIZE)
    cellFont = loadCellFont(size: eff)
    cellFontGlyphCache.removeAll()
    cellFontAdvanceCache.removeAll()
    cellFontEffectiveSize = Int(eff.rounded())
    cellFontIdealSize = BITMAP_FONT_DEFAULT_SIZE
    cellFontIsPixelExact = bundledFontCrisp(px: cellFontEffectiveSize)
    cellFontIsAdaptive = true
    cellFontIsProportional = false
    cellFontBaselineShift = 0
    CELL_W = max(1, (eff / 2).rounded())
    CELL_H = max(1, eff.rounded())
}

/// Switch the cell font to `name` (a family from `FontCatalog.families`;
/// empty = the bundled VGA font) at `size` points (0 = the font's
/// default) and recompute CELL_W/CELL_H from its metrics. No-op when both
/// are already active. Derives `cellFontEffectiveSize` / `cellFontIdealSize`
/// for the caller to report back to the Mojo core.
func applyCellFont(_ name: String, size: CGFloat = 0) {
    if name == currentCellFontName && size == currentCellFontSize { return }
    currentCellFontName = name
    currentCellFontSize = size
    fontGeneration += 1
    if name.isEmpty {
        applyBundledCellFont(size)
        return
    }
    if name == CHICAGO_FONT_NAME, let f = chicagoFont(size: size) {
        let eff = f.pointSize
        cellFont = f
        cellFontGlyphCache.removeAll()
        cellFontAdvanceCache.removeAll()
        cellFontIsAdaptive = false
        cellFontIsProportional = true
        cellFontEffectiveSize = Int(eff.rounded())
        cellFontIdealSize = CHICAGO_FONT_DEFAULT_SIZE
        // Silom's outlines sit on whole pixels at multiples of 12pt.
        cellFontIsPixelExact = cellFontEffectiveSize % CHICAGO_FONT_DEFAULT_SIZE == 0
        // The width of its digits and most letters (8 at 12pt); the line
        // rounded up to a whole point (16 at 12pt).
        CELL_W = max(1, ceil(("0" as NSString).size(withAttributes: [.font: f]).width))
        CELL_H = max(1, ceil(eff * 4 / 3))
        cellFontBaselineShift = ceil(f.ascender) - NSLayoutManager().defaultBaselineOffset(for: f)
        return
    }
    let eff = size > 0 ? size : CGFloat(VECTOR_FONT_DEFAULT_SIZE)
    guard let f = NSFontManager.shared.font(withFamily: name, traits: [],
                                            weight: 5, size: eff)
        ?? NSFont(name: name, size: eff) else {
        // Unknown family (e.g. config written on another machine): keep
        // the bundled default rather than rendering nothing.
        applyBundledCellFont(size)
        return
    }
    cellFont = f
    cellFontGlyphCache.removeAll()
    cellFontAdvanceCache.removeAll()
    cellFontIsAdaptive = false
    // Any family can be picked; a proportional one is fitted per glyph.
    cellFontIsProportional = !f.isFixedPitch
    cellFontBaselineShift = 0
    cellFontEffectiveSize = Int(eff.rounded())
    cellFontIdealSize = bitmapStrikePPEM(f)
    // A font with embedded bitmap strikes renders crisp (no AA) at exactly
    // its strike size — same rule as the bundled bitmap font.
    cellFontIsPixelExact = cellFontIdealSize > 0
        && cellFontEffectiveSize == cellFontIdealSize
    // Cell metrics: a monospace glyph advance for the width, the font's
    // line height for the cell height — same numbers a terminal emulator
    // would use for its grid.
    let adv = ("0" as NSString).size(withAttributes: [.font: f]).width
    CELL_W = max(1, ceil(adv))
    CELL_H = max(1, ceil(f.ascender - f.descender + f.leading))
}

// MARK: - 256-color palette (mirrors theme.mojo's _standard_palette)

func buildPalette() -> [UInt32] {
    let base16: [UInt32] = [
        0x000000, 0xCD0000, 0x00CD00, 0xCDCD00, 0x0021AA, 0xCD00CD, 0x00CDCD, 0xE5E5E5,
        0x7F7F7F, 0xFF0000, 0x00FF00, 0xFFFF00, 0x5C5CFF, 0xFF00FF, 0x00FFFF, 0xFFFFFF,
    ]
    let cube: [UInt32] = [0, 95, 135, 175, 215, 255]
    var p = [UInt32](repeating: 0, count: 256)
    for slot in 0..<16 { p[slot] = base16[slot] }
    var slot = 16
    for r in 0..<6 { for g in 0..<6 { for b in 0..<6 {
        p[slot] = (cube[r] << 16) | (cube[g] << 8) | cube[b]; slot += 1
    }}}
    for step in 0..<24 { let v = UInt32(8 + 10 * step); p[232 + step] = (v << 16) | (v << 8) | v }
    return p
}

// Style bits (colors.mojo)
let STYLE_BOLD: UInt32 = 1 << 0
let STYLE_DIM: UInt32 = 1 << 1
let STYLE_UNDERLINE: UInt32 = 1 << 3
let STYLE_REVERSE: UInt32 = 1 << 4
let STYLE_UNDERLINE_CURLY: UInt32 = 1 << 6

// color_mode bits (colors.mojo): fg/bg carry 24-bit truecolor in the
// per-cell fg_rgb / bg_rgb words instead of a palette index.
let FG_TRUECOLOR: UInt32 = 1 << 0
let BG_TRUECOLOR: UInt32 = 1 << 1
// Per-cell word stride of the layout buffer (host_abi.mojo pack_canvas):
// [codepoint|font<<21|width<<24|sub<<26, fg|bg<<8|style<<16|color_mode<<24,
// underline_color, fg_rgb, bg_rgb].
let CELL_WORDS = 5
// Reserved palette index for the editor background (colors.mojo EDITOR_BG).
// The smooth-scroll composite fills the clip with this before drawing the
// region so a rubber-band gap past the top/bottom edge reads as empty
// editor space, not the default desktop background.
let EDITOR_BG_INDEX = 16

// turbokod key constants (events.mojo private-use codes)
let KEY_ENTER: UInt32 = 0xE001, KEY_TAB: UInt32 = 0xE002, KEY_BACKSPACE: UInt32 = 0xE003
let KEY_ESC: UInt32 = 0xE004
let KEY_UP: UInt32 = 0xE010, KEY_DOWN: UInt32 = 0xE011, KEY_LEFT: UInt32 = 0xE012, KEY_RIGHT: UInt32 = 0xE013
let KEY_HOME: UInt32 = 0xE014, KEY_END: UInt32 = 0xE015, KEY_PAGEUP: UInt32 = 0xE016
let KEY_PAGEDOWN: UInt32 = 0xE017, KEY_INSERT: UInt32 = 0xE018, KEY_DELETE: UInt32 = 0xE019
let KEY_F1: UInt32 = 0xE020

let MOD_SHIFT: UInt8 = 1, MOD_ALT: UInt8 = 2, MOD_CTRL: UInt8 = 4, MOD_META: UInt8 = 8
// Modifier IDs for bare-transition events (EVENT_MOD_KEY) — see events.mojo.
let MOD_KEY_ALT: UInt32 = 2

var CELL_W: CGFloat = 8, CELL_H: CGFloat = 16

/// The 256-entry theme palette (0xRRGGBB per index) of desktop `h`, all
/// zeros when there is none.
func themePalette(_ handle: Int64) -> [UInt32] {
    var p = [UInt32](repeating: 0, count: 256)
    if handle != 0 {
        p.withUnsafeMutableBufferPointer { b in
            _ = tk_theme_palette(handle, Int64(Int(bitPattern: b.baseAddress)), Int64(b.count))
        }
    }
    return p
}

func nscolor(_ rgb: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255.0,
            green: CGFloat((rgb >> 8) & 0xFF) / 255.0,
            blue: CGFloat(rgb & 0xFF) / 255.0, alpha: 1.0)
}

func cgcolor(_ rgb: UInt32) -> CGColor {
    CGColor(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255.0,
            green: CGFloat((rgb >> 8) & 0xFF) / 255.0,
            blue: CGFloat(rgb & 0xFF) / 255.0, alpha: 1.0)
}

// MARK: - Cell-grid view, backed by a Mojo Desktop handle

/// The ``UI_*`` flag bits of a declarative node (ui_tree.mojo), for every
/// projector. ``static let``s in an enum: constants below ``app.run()``
/// read 0.
enum UIFlag {
    static let DISABLED = 1 << 0, DEFAULT = 1 << 1, CANCEL = 1 << 2, DESTRUCTIVE = 1 << 3
    static let CENTER = 1 << 4, SECONDARY = 1 << 5, HEADING = 1 << 6, HOTKEY = 1 << 7
    static let CHECKABLE = 1 << 8, BROWSE = 1 << 9, NAV = 1 << 10, MULTI = 1 << 11
    static let CODE = 1 << 12, LARGE = 1 << 13, CLICK = 1 << 14
}

/// A span's `UI_TONE | TONE_*` color (`ui_tree.mojo`): what it means, in
/// each look's own color for it.
enum UITone {
    static let tag = 1 << 25
    static let good = 1, warn = 2, bad = 3, dim = 4, attention = 5

    static func mac(_ t: Int) -> NSColor {
        switch t {
        case good: return .systemGreen
        case warn: return .systemOrange
        case bad: return .systemRed
        case attention: return .systemOrange
        default: return .tertiaryLabelColor
        }
    }

    static func platinum(_ t: Int) -> NSColor {
        switch t {
        case good: return .rgb(0x007A00)
        case warn: return .rgb(0xB35900)
        case bad: return .rgb(0xCC0000)
        case attention: return Platinum.accent
        default: return Platinum.shadow
        }
    }
}

// Which Mojo render surface a CellView draws. `.main` is the project window
// (editors + file tree + status, panels docked unless floated). `.panels` is
// the separate floating-panels window, which shares the main view's Desktop
// handle and draws ONLY the tool panels, through the surface C ABI
// (tk_desktop_surface_*, with its `code`). See docs/floating-panels.md.
// `.settings` is the standalone Settings window — like `.panels` it shares the
// main view's Desktop handle and never ticks; it renders through the same
// surface C ABI and is opened/closed by polling tk_desktop_settings_active.
/// `.frame` is the Turbo Vision look's project frame (`TVMainFrame`): the
/// ring of cells around a window's grid. It only draws, and through
/// `TVRingStrip`s, which take its clicks.
/// `.dialog` is the Turbo Vision look's dialog window (`TVDialogWindow`): a
/// declarative dialog, frame and all, in a window of its own.
/// `.git` is the Turbo Vision look's git window (`TVDialogWindow` too).
enum CellSurface {
    case main, panels, settings, frame, dialog, git
    /// Its ``HOST_SURFACE_*`` code (canvas.mojo), for the surface C ABI.
    var code: Int64 {
        switch self {
        case .main, .frame: return 0
        case .panels: return 1
        case .settings: return 2
        case .dialog: return 3
        case .git: return 4
        }
    }
}

/// The one-shot window requests `tk_desktop_take_window_requests` drains.
enum WindowRequest {
    static let panelFocus: Int32 = 1
    static let panelFront: Int32 = 2
    static let mainFocus: Int32 = 4
    static let gitFront: Int32 = 8
    static let panelsFloat: Int32 = 16
}

/// The process-wide language-server pool every window's Desktop shares
/// (`tk_lsp_pool_new`). A `static let` rather than a top-level constant:
/// constants below `app.run()` in this file read 0.
enum SharedLsp {
    static let pool: Int64 = tk_lsp_pool_new()
}

/// The process-wide spelling word set every window's Desktop reads
/// (`tk_spell_base_new`), so the dictionary is loaded once.
enum SharedSpelling {
    static let base: Int64 = tk_spell_base_new()
}

/// The process-wide compiled syntax grammars every window's Desktop
/// tokenizes through (`tk_grammar_store_new`), so a language's grammar
/// is compiled once however many windows show it.
enum SharedGrammars {
    static let store: Int64 = tk_grammar_store_new()
}

/// The process-wide task registry (`tk_task_registry_new`): every window's
/// Desktop publishes its task there for the Tasks panels, and the app shows
/// and closes task windows on its requests (`drainTaskRequests`). A task is
/// a worktree in a window of its own; a repository's task windows share one
/// frame and one of them is shown at a time. See docs/tasks.md.
enum SharedTasks {
    static let registry: Int64 = tk_task_registry_new()
}

final class CellView: NSView {
    var handle: Int64 = 0
    var surface: CellSurface = .main
    // For a `.panels` view: the project window's view it mirrors. Actions the
    // panel surface bubbles up (e.g. an open-file from a debug-output link)
    // route to this peer so they land in the project window, not the panel
    // window. nil for `.main` views.
    weak var mainPeer: CellView?
    var project: String?      // set when a project is opened; drives session save
    /// A press the window chrome takes before the core sees it (true: taken).
    var onChromeMouse: ((NSEvent) -> Bool)?
    private var buf = UnsafeMutablePointer<UInt32>.allocate(capacity: CELL_WORDS)
    private var bufCells = 1
    // Last cell a passive (no-button) mouse move was dispatched for. macOS
    // delivers bare motion at the display refresh rate (60–120 Hz), but the
    // Mojo side works in cell coordinates — every pixel move inside one cell
    // produces identical hover state and pointer shape. Dispatching them is
    // pure waste (two FFI hit-tests per event), so we drop motion that didn't
    // cross a cell boundary. -1 forces the first move through.
    private var lastPassiveCol: Int64 = -1, lastPassiveRow: Int64 = -1
    // Accumulated vertical scroll delta not yet turned into wheel notches.
    // macOS delivers scroll as a high-frequency stream of small (often
    // sub-line) deltas plus post-liftoff momentum; the Mojo core consumes
    // discrete wheel notches (3 lines each). We integrate the delta here
    // and emit one notch per notch-worth of travel so scroll speed tracks
    // the gesture, not the raw event rate. See scrollWheel.
    private var scrollAccumulatorY: CGFloat = 0
    // Horizontal twin of scrollAccumulatorY — a trackpad horizontal swipe or
    // Shift+wheel is integrated here and emitted as Shift+wheel notches.
    private var scrollAccumulatorX: CGFloat = 0
    // --- Native smooth (pixel-level) scrolling, main surface only --------
    // The host owns a continuous scroll position in fractional visual rows
    // for the focused editor; the Mojo core stores the integer split +
    // sub-row anchor (tk_editor_smooth_set) and reports the scroll region
    // (tk_editor_scroll_regions). When the fraction is non-zero, `draw`
    // composites an overdraw render of the editor body translated by the
    // pixel offset. `smoothVisualRow` is the *raw* continuous position (it
    // overshoots [0, max] during a rubber-band); damping is applied only to
    // the displayed value. `smoothActive` is true while a precise gesture /
    // momentum is in flight (events drive it); the spring timer drives the
    // post-gesture rubber-band release and stores into the core.
    private var smoothWindowIndex = -1
    private var smoothVisualRow: CGFloat = 0
    private var smoothMax = 0
    private var smoothActive = false
    private var springTarget: CGFloat = 0
    private var springTimer: Timer?
    // The vsync-driven stepper (a `CADisplayLink`, macOS 14+) and the
    // previous frame's target time; `springTimer` is the older-OS fallback.
    private var springLink: AnyObject?
    // Rendered glyphs by (codepoint, font slot, wide, fg); see `drawCells`.
    // One set for every view (the fonts and the cell size are the app's,
    // not a window's), per screen scale and per area grid (`AreaGrid.key`,
    // empty for the cell grid). Dropped when the font changes.
    private static var sharedGlyphs: [String: GlyphStore] = [:]
    private static var sharedGlyphGen = -1
    private var springLastTime: CFTimeInterval = 0
    // Wall time (CACurrentMediaTime) the ease last stepped, or was started.
    // A display link that stops firing (its window went off screen mid-ease)
    // would otherwise leave `springRunning` true forever, and every later
    // `easeTo` — the mouse wheel's only path — would just retarget a dead
    // animation: the wheel goes inert in that window until a trackpad
    // gesture happens to cancel it.
    private var springLastStep: CFTimeInterval = 0
    // Per-run easing factor for the spring timer (fraction of the remaining
    // distance closed each 120 Hz tick). The post-gesture rubber-band release
    // wants a brisker snap than the mouse-wheel glide.
    private var springSpeed: CGFloat = 0.30
    // Cap on how far the *raw* `smoothVisualRow` may run past an edge. The
    // rubber-band curve pins the *displayed* overshoot to a few rows no matter
    // how large the raw is, but momentum can drive the raw hundreds of rows out
    // — and then the spring-back wastes its first dozen ticks dragging the raw
    // back toward the edge while the displayed position sits pinned at the
    // asymptote (the "floats out there, then snaps" sluggishness). Clamping the
    // raw keeps the visible overshoot identical but lets the release move the
    // displayed position from the very first tick.
    private let smoothOvershootCap: CGFloat = 12
    // True while a post-overshoot spring-back is in flight. macOS keeps
    // delivering momentum events for ~1-2 s after finger-lift; without this
    // latch each one cancels the spring and re-pins the view at the overshoot,
    // so the bounce wouldn't fire until momentum fully decayed. While set, the
    // momentum tail is dropped. Cleared by a fresh finger-down or when the
    // spring settles.
    private var smoothReleasing = false
    // Second cell buffer for the overdraw region render (the editor body one
    // grid taller than the viewport), packed by tk_editor_region_layout.
    private var regionBuf = UnsafeMutablePointer<UInt32>.allocate(capacity: CELL_WORDS)
    private var regionBufCells = 1
    // The last layout's sub-grids (`layoutAndHashSubGrids` lays them out, and
    // `drawSubGrids` draws those same buffers rather than a second layout).
    private var subGrids: [SubGridFrame] = []
    private var subGridCount = 0
    // True while a left-drag that began on the minimap gutter is in flight.
    // The minimap doubles as a scrollbar; we scroll it from the raw sub-cell
    // pointer Y (proportional) instead of the cell-quantized core hit-test,
    // so dragging a large file scrolls finely rather than ~100 lines a cell.
    private var minimapDragging = false
    // True while a left-drag on the window-border vertical scrollbar thumb is
    // in flight. The core owns the drag state; we just route motion through
    // the sub-cell `tk_desktop_vscroll_drag` so a long file scrolls
    // line-by-line instead of ~150 lines per (cell-quantized) thumb cell.
    private var scrollBarDragging = false
    // Last-seen Option/Alt key state, so flagsChanged (which fires for any
    // modifier transition) can detect Option's own up/down edges and report
    // them as bare EVENT_MOD_KEY transitions for the Alt-tap gestures.
    private var optionDown = false
    // Palette is the active theme's index→RGB table. Seeded with the classic
    // built-in palette and refreshed from the Mojo core whenever the theme
    // version changes (Settings ▸ Theme). `themeVersion = -1` forces the first
    // refresh through.
    private var palette = buildPalette()
    private var themeVersion: Int64 = -1
    // Cell-font version mirror — like `themeVersion`, but for Settings ▸
    // Font. When the Mojo counter moves we refetch the family name and
    // swap the global `cellFont` + cell metrics. -1 forces the first
    // check through (a no-op while the config holds the default).
    private var fontVersion: Int64 = -1
    // The look the fonts were fetched for: the core resolves the cell font
    // and the UI face from it (the Turbo Vision look draws its UI in the VGA
    // font at its ideal size), so a look switch refetches.
    private var fontTVLook: Bool? = nil
    // The `fontGeneration` this view last drew with.
    private var drawnFontGeneration = -1

    /// Refetch the cell font + size and the area faces if the Mojo core's
    /// font version or the look has moved. Returns true when anything this
    /// view draws with changed — its own refetch or another view's (the
    /// fonts are global) — so it must re-lay-out and redraw every cell.
    @discardableResult
    private func refreshFontIfNeeded() -> Bool {
        guard handle != 0 else { return false }
        let v = tk_font_version(handle)
        let tvLook = tk_desktop_native_ui(handle) == 0 && tk_desktop_platinum_ui(handle) == 0
        if v != fontVersion || tvLook != fontTVLook {
            fontVersion = v
            fontTVLook = tvLook
            applyCellFont(fetchFontName(handle),
                          size: CGFloat(tk_font_size(handle)))
            applySlotFonts((0..<slotFaces.count).map { fetchAreaFontName(handle, $0) })
            applyAreaGrids((0..<areaGrids.count).map {
                (fetchAreaFontName(handle, $0), CGFloat(tk_font_area_size(handle, Int64($0))))
            })
            // Report the resolved effective + ideal sizes back to the core —
            // the Settings size stepper and "Restore ideal" button read these.
            tk_desktop_set_font_size_info(handle,
                                          Int64(cellFontEffectiveSize),
                                          Int64(cellFontIdealSize))
        }
        if drawnFontGeneration == fontGeneration { return false }
        drawnFontGeneration = fontGeneration
        reportAreaScales()
        return true
    }

    /// Tell the core each area's cell relative to the screen's, so its
    /// panes lay out grids of that size. Rounded up, so a grid never
    /// reaches past the rect it's drawn in.
    private func reportAreaScales() {
        for slot in 0..<areaGrids.count {
            var w: Int64 = 1000, h: Int64 = 1000
            if let g = areaGrids[slot] {
                w = Int64(ceil(g.cw / CELL_W * 1000))
                h = Int64(ceil(g.ch / CELL_H * 1000))
            }
            tk_desktop_set_area_scale(handle, Int64(slot), w, h)
        }
    }

    /// Refetch the active theme's palette if the Mojo core's theme version has
    /// moved. Returns true when the palette changed (so a redraw is warranted
    /// even if the cell buffer is byte-identical — a theme swap changes only
    /// the index→RGB mapping, not the indices in the buffer).
    @discardableResult
    private func refreshPaletteIfNeeded() -> Bool {
        guard handle != 0 else { return false }
        let v = tk_theme_version(handle)
        if v == themeVersion { return false }
        themeVersion = v
        palette = themePalette(handle)
        return true
    }

    // Change detection. There is no cursor blink, so an idle Desktop lays out
    // a byte-identical frame every tick — `pollFrame` hashes the laid-out
    // buffer and reports whether anything actually changed, letting the timer
    // skip the (expensive) Core Text draw when nothing did. When a change is
    // detected the buffer it produced is handed to the next `draw` verbatim
    // (`framePending`) so we tick + layout only once per presented frame.
    private var lastFrameHash: UInt64 = 0
    private var framePending = false
    private var frameCols = 0, frameRows = 0, frameN = 0

    private func hashBuf(_ words: Int) -> UInt64 {
        fingerprint(UnsafeRawBufferPointer(start: buf, count: words * MemoryLayout<UInt32>.stride))
    }

    /// Lay out the frame's sub-grids into `subGrids` and hash them: a pane
    /// on one leaves only blank cells in the frame itself, so its output
    /// alone wouldn't read as a change. Called right after every layout of
    /// the frame, so `drawSubGrids` draws what this laid out.
    private func layoutAndHashSubGrids() -> UInt64 {
        subGridCount = 0
        guard surface == .main || surface == .panels else { return 0 }
        let surf: Int64 = surface == .panels ? 1 : 0
        let count = Int(tk_desktop_sub_grid_count(handle, surf))
        while subGrids.count < count { subGrids.append(SubGridFrame()) }
        subGridCount = count
        var h: UInt64 = UInt64(count)
        for gridIndex in 0..<count {
            let g = subGrids[gridIndex]
            g.n = 0
            let ok = g.info.withUnsafeMutableBufferPointer { b in
                tk_desktop_sub_grid_info(handle, surf, Int64(gridIndex), Int64(Int(bitPattern: b.baseAddress)))
            }
            guard ok == 1 else { continue }
            let cells = Int(g.info[5]) * Int(g.info[6])
            guard cells > 0 else { continue }
            Self.growCells(&g.buf, &g.cells, cells)
            g.n = Int(tk_desktop_sub_grid_layout(handle, surf, Int64(gridIndex),
                Int64(Int(bitPattern: g.buf)), Int64(cells)))
            h = (h &* 0x100000001b3) ^ g.info.withUnsafeBytes { fingerprint($0) }
                ^ fingerprint(UnsafeRawBufferPointer(
                    start: g.buf, count: g.n * CELL_WORDS * MemoryLayout<UInt32>.stride))
        }
        return h
    }

    override var isFlipped: Bool { true }            // y increases downward (row index)
    override var acceptsFirstResponder: Bool { surface != .frame }
    override var wantsDefaultClipping: Bool { false }
    // The floating panels window is a companion to the project window, which
    // normally holds key focus (e.g. after a breakpoint stop jumps the editor).
    // Without click-through, AppKit spends the first click only activating the
    // panels window, so a click on the debug console's `>>>` line never
    // reached the pane — it stayed unfocused and the typing that followed was
    // dropped. Let that first click through to the panel under it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { surface == .panels }

    func cols() -> Int { max(1, Int(bounds.width / CELL_W)) }
    func rows() -> Int { max(1, Int(bounds.height / CELL_H)) }

    // Surface-aware C-ABI shims: `.main` drives the whole Desktop; `.panels`
    // draws only the tool panels and never ticks (the main window's tick runs
    // the shared Desktop's per-frame work for both surfaces).
    private func layoutSurface(_ c: Int, _ row: Int, _ cap: Int) -> Int {
        let p = Int64(Int(bitPattern: buf))
        switch surface {
        case .main:     return Int(tk_desktop_layout(handle, Int64(c), Int64(row), p, Int64(cap)))
        case .panels, .settings, .dialog, .git:
            return Int(tk_desktop_surface_layout(handle, surface.code, Int64(c), Int64(row), p, Int64(cap)))
        case .frame:
            let w = window
            let zoomed = (w?.styleMask.contains(.fullScreen) ?? false) || ((w as? MainWindow)?.filled ?? false)
            return Int(tk_desktop_layout_frame(handle, Int64(c), Int64(row), zoomed ? 1 : 0, p, Int64(cap)))
        }
    }
    private func tickSurface(_ c: Int, _ row: Int) {
        if surface == .main { tk_desktop_tick(handle, Int64(c), Int64(row)) }
    }
    private func keySurface(_ key: UInt32, _ m: UInt8, _ c: Int, _ row: Int) -> Int32 {
        // The frame ring only draws (its code is the main surface's).
        if surface == .frame { return 0 }
        return tk_desktop_surface_key(handle, surface.code, key, m, Int64(c), Int64(row))
    }
    private func modKeySurface(_ modId: UInt32, _ pressed: UInt8) -> Int32 {
        // Editors only live on the main Desktop surface; the floating
        // panels and Settings windows have no text editors, so a bare
        // modifier transition there has nothing to drive.
        switch surface {
        case .main: return tk_desktop_mod_key(handle, modId, pressed)
        default:    return 0
        }
    }
    private func mouseSurface(_ col: Int64, _ row: Int64, _ button: UInt8,
                              _ pressed: UInt8, _ motion: UInt8, _ m: UInt8,
                              _ c: Int, _ r: Int, _ cc: UInt8) -> Int32 {
        if surface == .frame { return 0 }
        return tk_desktop_surface_mouse(handle, surface.code, col, row, button, pressed, motion, m,
                                        Int64(c), Int64(r), cc)
    }
    /// Show the cursor for a ``host_abi.SHAPE_*`` code.
    private func applyCursorShape(_ code: Int32) {
        switch code {
        case 1: NSCursor.iBeam.set()
        case 2: NSCursor.pointingHand.set()
        case 3: NSCursor.resizeUpDown.set()
        case 4: NSCursor.resizeLeftRight.set()
        default: NSCursor.arrow.set()
        }
    }

    private func pointerShapeSurface(_ col: Int64, _ row: Int64, _ c: Int, _ r: Int) -> Int32 {
        if surface == .frame { return 0 }
        return tk_desktop_surface_pointer_shape(handle, surface.code, col, row, Int64(c), Int64(r))
    }

    // `buf`, `regionBuf` and the sub-grid buffers are manual allocations, so ARC
    // releasing the view reclaims the object but not them. They're grown to
    // the window's cell count and never shrink, so a closed window stranded
    // them at their final size (~1.6 MB for a large grid) for the life of
    // the app — and the app deliberately outlives its windows.
    deinit {
        buf.deallocate()
        regionBuf.deallocate()
    }

    // Grow-only cell buffer: reallocate when `cells` exceeds `capacity`.
    static func growCells(_ p: inout UnsafeMutablePointer<UInt32>,
                                  _ capacity: inout Int, _ cells: Int) {
        if cells > capacity {
            p.deallocate()
            p = UnsafeMutablePointer<UInt32>.allocate(capacity: cells * CELL_WORDS)
            capacity = cells
        }
    }

    private func ensureBuf(_ cells: Int) { Self.growCells(&buf, &bufCells, cells) }

    /// Run the Mojo per-frame tick + layout into `buf` and report whether the
    /// resulting frame differs from the one last presented. The timer uses this
    /// to decide whether to invalidate the view: with no cursor blink an idle
    /// Desktop produces an identical frame, so we can skip the Core Text draw
    /// entirely. On a real change the buffer is kept for the next `draw`
    /// (`framePending`) so the frame is laid out exactly once.
    @discardableResult
    func pollFrame() -> Bool {
        guard handle != 0 else { return false }
        tickSurface(cols(), rows())
        return detectChange()
    }

    /// Bare tick with no layout / change detection — for views whose window
    /// is hidden or fully occluded. Keeps the Mojo state machines (pty
    /// drain, LSP, DAP) advancing so attention events (a Claude turn
    /// finishing, the debugger stopping) still fire and badge the Dock
    /// while the app is buried, without paying for Core Text repaints.
    func tickOnly() {
        guard handle != 0, surface == .main else { return }
        tickSurface(cols(), rows())
    }

    /// Lay out the current Desktop state and report whether it differs from
    /// what's on screen, caching the buffer for the next `draw` if so. Unlike
    /// `pollFrame` this does *not* run the async tick — callers that already
    /// know why the frame might have changed (a mouse/scroll event) use it to
    /// avoid a full repaint when the event didn't actually change anything.
    @discardableResult
    func detectChange() -> Bool {
        guard handle != 0 else { return false }
        // Font first — a swap changes CELL_W/CELL_H, and cols()/rows()
        // below must already see the new grid metrics.
        let fontChanged = refreshFontIfNeeded()
        let c = cols(), r = rows()
        ensureBuf(c * r)
        let n = layoutSurface(c, r, c * r)
        frameCols = c; frameRows = r; frameN = n
        let hash = hashBuf(n * CELL_WORDS) ^ layoutAndHashSubGrids()
        // A theme swap changes only the palette, not the laid-out indices, so
        // force a frame through even when the buffer hash is unchanged.
        let themeChanged = refreshPaletteIfNeeded()
        if hash == lastFrameHash && !themeChanged && !fontChanged { return false }
        lastFrameHash = hash
        framePending = true
        return true
    }

    /// Drop the cached frame so the next `draw` re-runs tick + layout. Input
    /// handlers call this because a key/mouse event mutates the Desktop, making
    /// any frame an earlier `pollFrame` left behind stale.
    func invalidateFrame() { framePending = false }

    /// Refetch the frame from the core and repaint.
    func redraw() { invalidateFrame(); needsDisplay = true }

    /// Views that draw parts of this grid in its place (`TVRingStrip`),
    /// when the view itself is hidden: they repaint when it is asked to.
    var standIns: [NSView] = []
    override var needsDisplay: Bool {
        didSet { if needsDisplay { for v in standIns { v.needsDisplay = true } } }
    }
    override func setNeedsDisplay(_ rect: NSRect) {
        super.setNeedsDisplay(rect)
        for v in standIns {
            let r = rect.intersection(v.bounds)
            if !r.isEmpty { v.setNeedsDisplay(r) }
        }
    }

    /// Resolve a cell's foreground/background to 24-bit ``0xRRGGBB``, honoring
    /// the ``color_mode`` truecolor bits (real RGB from the per-cell fg_rgb /
    /// bg_rgb words) and the ``STYLE_REVERSE`` fg/bg swap. Non-truecolor
    /// channels look up the theme palette by index, as before.
    private func cellColors(_ p: UnsafeMutablePointer<UInt32>, _ i: Int)
        -> (fg: UInt32, bg: UInt32, style: UInt32) {
        let packed = p[i * CELL_WORDS + 1]
        let mode = (packed >> 24) & 0xFF
        let style = (packed >> 16) & 0xFF
        var fgIndex = Int(packed & 0xFF)
        // Bold (SGR 1) brightens the 8 base ANSI colors to their bright
        // variants (0..7 -> 8..15) — the classic terminal behavior, and how
        // bold reads here since the Px437 bitmap cell font has no heavier
        // weight. Truecolor / already-bright / 256-cube fg are left as-is.
        if style & STYLE_BOLD != 0 && (mode & FG_TRUECOLOR) == 0 && fgIndex < 8 {
            fgIndex += 8
        }
        var fg = (mode & FG_TRUECOLOR) != 0 ? p[i * CELL_WORDS + 3]
                                            : palette[fgIndex]
        var bg = (mode & BG_TRUECOLOR) != 0 ? p[i * CELL_WORDS + 4]
                                            : palette[Int((packed >> 8) & 0xFF)]
        if style & STYLE_REVERSE != 0 { swap(&fg, &bg) }
        // Faint (SGR 2): scale the foreground toward black. Claude Code paints
        // ghost/suggestion text dim, and without this it'd be indistinguishable
        // from normal input. Foreground only — faint never touches the bg.
        if style & STYLE_DIM != 0 { fg = dimmed(fg) }
        return (fg, bg, style)
    }

    /// Scale a packed ``0xRRGGBB`` toward black for SGR-2 faint text.
    private func dimmed(_ rgb: UInt32) -> UInt32 {
        let r = UInt32(Double((rgb >> 16) & 0xFF) * 0.6)
        let g = UInt32(Double((rgb >> 8) & 0xFF) * 0.6)
        let b = UInt32(Double(rgb & 0xFF) * 0.6)
        return (r << 16) | (g << 8) | b
    }

    override func draw(_ dirtyRect: NSRect) {
        guard handle != 0, let context = NSGraphicsContext.current?.cgContext else { return }
        refreshFontIfNeeded()
        refreshPaletteIfNeeded()
        // The VGA fonts are pixel fonts — render them crisp (no anti-aliasing
        // / font smoothing) or the glyphs come out blurred. Cells are on
        // integer pixel boundaries so hard-edged rasterization is exact.
        // Vector fonts (Settings ▸ Font) want the opposite: hard-edged
        // rasterization makes them jagged, so antialias those.
        let aa = !cellFontRendersCrisp(backingScale: window?.backingScaleFactor ?? 1)
        context.setShouldAntialias(aa)
        context.setShouldSmoothFonts(aa)
        context.setAllowsAntialiasing(aa)
        context.setAllowsFontSmoothing(aa)
        NSGraphicsContext.current?.shouldAntialias = aa
        let c = cols(), r = rows()
        ensureBuf(c * r)
        let n: Int
        if framePending && frameCols == c && frameRows == r {
            // The timer's pollFrame just laid this exact frame out — reuse it
            // rather than ticking + laying out a second time.
            n = frameN
        } else {
            tickSurface(c, r)
            n = layoutSurface(c, r, c * r)
            // Keep the change detector in sync with what we actually present so
            // the next pollFrame compares against this frame.
            frameCols = c; frameRows = r; frameN = n
            lastFrameHash = hashBuf(n * CELL_WORDS) ^ layoutAndHashSubGrids()
        }
        framePending = false

        // Clear to default background once.
        context.setFillColor(cgcolor(palette[0]))
        context.fill(bounds)

        drawCells(context, buf, n, c, originX: 0, originY: 0, overBase: true)
        // Smooth scroll: when the focused editor rests (or is being dragged)
        // at a sub-line offset, overdraw its body translated by the fraction.
        if surface == .main { compositeSmoothScroll(context, mainN: n, mainCols: c) }
        // Panes whose font has a size of its own, in grids of their own.
        if surface == .main || surface == .panels { drawSubGrids(context, mainN: n, mainCols: c) }
        // Editor body popups (minimap tooltip / LSP hover) carry a translucent
        // drop shadow drawn here, after the main draw + smooth composite, so it
        // lands on the final (smooth-scrolled) body instead of a baked cell
        // shadow torn off the un-shifted frame. Runs at rest too (the composite
        // early-returns when not scrolling).
        if surface == .main { drawPopupShadow(context) }
        // The macOS-style and Mac OS 9 looks re-typeset the bottom (status) row.
        if surface == .main && r > 1 {
            if tk_desktop_native_ui(handle) != 0 {
                drawNativeStatusBar(buf, n, c, r)
            } else if tk_desktop_platinum_ui(handle) != 0 {
                drawPlatinumStatusBar(buf, n, c, r)
            }
        }
        // First main-surface frame is now on screen. Kick the deferred
        // startup work (PATH recovery, font-family scan) on the next runloop
        // turn so it runs *after* this draw flushes — not inside it. One-shot
        // across all windows; async so the heavy work doesn't extend this draw.
        if surface == .main && !CellView.didFirstMainPaint {
            CellView.didFirstMainPaint = true
            DispatchQueue.main.async { AppController.shared?.afterFirstFrame() }
        }
    }
    static var didFirstMainPaint = false

    /// The status bar's parts, from `tk_desktop_status_layout`: cell
    /// column spans on the bottom row.
    private struct StatusLayout {
        var git = 0..<0, message = 0..<0
        var targets: [(cols: Range<Int>, active: Bool)] = []
    }
    private var statusLayoutBuf = [UInt8](repeating: 0, count: 1024)

    private func statusLayout() -> StatusLayout {
        var out = StatusLayout()
        let handle = handle
        guard let data = readCoreData(&statusLayoutBuf, { tk_desktop_status_layout(handle, $0, $1) }),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return out }
        func span(_ v: Any?) -> Range<Int> {
            guard let a = v as? [Any], a.count >= 2, let lo = a[0] as? Int, let hi = a[1] as? Int, hi > lo
            else { return 0..<0 }
            return lo..<hi
        }
        out.git = span(o["git"])
        out.message = span(o["message"])
        for t in o["targets"] as? [[Any]] ?? [] {
            let r = span(t)
            if !r.isEmpty { out.targets.append((r, t.count > 2 && (t[2] as? Bool ?? false))) }
        }
        return out
    }

    /// One run of same-colored cells on the status row: its columns, its
    /// text trimmed (`lead` blank cells cut from the front), its colors.
    private struct StatusRun { let cols: Range<Int>; let text: String; let lead: Int; let fg: UInt32; let bg: UInt32 }

    /// The status row (`start`, `c` cells) as runs, leaving out blank ones
    /// and the cells in `skip`. Also the bar's own colors: the most common
    /// background, and the most common color of a non-blank cell.
    private func statusRuns(_ p: UnsafeMutablePointer<UInt32>, _ start: Int, _ c: Int,
                            skip: [Range<Int>]) -> (runs: [StatusRun], barFg: UInt32, barBg: UInt32) {
        var bgCount: [UInt32: Int] = [:], fgCount: [UInt32: Int] = [:]
        for cell in start..<(start + c) {
            let (fg, bg, _) = cellColors(p, cell)
            bgCount[bg, default: 0] += 1
            if p[cell * CELL_WORDS] & 0x1FFFFF > 0x20 { fgCount[fg, default: 0] += 1 }
        }
        let barBg = bgCount.max { $0.value < $1.value }?.key ?? 0
        let barFg = fgCount.max { $0.value < $1.value }?.key ?? 0
        let skipped = { (col: Int) in skip.contains { $0.contains(col) } }
        var runs: [StatusRun] = []
        var runStart = 0
        while runStart < c {
            if skipped(runStart) { runStart += 1; continue }
            let (fg, bg, _) = cellColors(p, start + runStart)
            var runEnd = runStart
            var text = ""
            while runEnd < c && !skipped(runEnd) {
                let (f2, b2, _) = cellColors(p, start + runEnd)
                if f2 != fg || b2 != bg { break }
                let cp = p[(start + runEnd) * CELL_WORDS] & 0x1FFFFF
                text.unicodeScalars.append(Unicode.Scalar(cp > 0 ? cp : 0x20) ?? " ")
                runEnd += 1
            }
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                runs.append(StatusRun(cols: runStart..<runEnd, text: trimmed, lead: text.prefix { $0 == " " }.count,
                                      fg: fg, bg: bg))
            }
            runStart = runEnd
        }
        return (runs, barFg, barBg)
    }

    /// The text of the status row's cells in `cols`, trimmed.
    private func statusText(_ p: UnsafeMutablePointer<UInt32>, _ start: Int, _ cols: Range<Int>) -> String {
        var text = ""
        for col in cols {
            let cp = p[(start + col) * CELL_WORDS] & 0x1FFFFF
            text.unicodeScalars.append(Unicode.Scalar(cp > 0 ? cp : 0x20) ?? " ")
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// The status row in system type on a window-colored bar. Every part is
    /// redrawn inside its own cell columns, so each click target (git area,
    /// run targets, LSP status) stays exactly where the core hit-tests it —
    /// this is presentation only. The run targets become a row of rounded
    /// buttons, the chosen one in the accent color; the message is set
    /// flush right; other runs in a non-default color keep it (the green
    /// "uncommitted" dot, a red LSP error).
    private func drawNativeStatusBar(_ p: UnsafeMutablePointer<UInt32>, _ n: Int, _ c: Int, _ r: Int) {
        let row = r - 1
        let start = row * c
        guard start + c <= n else { return }
        let lay = statusLayout()
        let (runs, barFg, _) = statusRuns(p, start, c, skip: lay.targets.map { $0.cols } + [lay.message])
        let y = CGFloat(row) * CELL_H
        // The cell pass turned anti-aliasing off for the pixel font; system
        // type needs it back on.
        if let context = NSGraphicsContext.current?.cgContext {
            context.setShouldAntialias(true)
            context.setAllowsAntialiasing(true)
            context.setShouldSmoothFonts(true)
            context.setAllowsFontSmoothing(true)
        }
        NSGraphicsContext.current?.shouldAntialias = true
        let bar = NSRect(x: 0, y: y, width: bounds.width, height: bounds.height - y)
        NSColor.windowBackgroundColor.setFill()
        bar.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: y, width: bounds.width, height: 1).fill()
        let font = NSFont.systemFont(ofSize: min(12, max(10, CELL_H * 0.68)))
        func draw(_ text: String, x: CGFloat, _ attrs: [NSAttributedString.Key: Any]) {
            let size = (text as NSString).size(withAttributes: attrs)
            (text as NSString).draw(at: NSPoint(x: x, y: y + (CELL_H - size.height) / 2 + 0.5), withAttributes: attrs)
        }
        for run in runs {
            let color: NSColor = run.fg == barFg ? .secondaryLabelColor : nscolor(run.fg)
            draw(run.text, x: CGFloat(run.cols.lowerBound + run.lead) * CELL_W,
                 [.font: font, .foregroundColor: color])
        }
        for t in lay.targets {
            let pr = NSRect(x: CGFloat(t.cols.lowerBound) * CELL_W + 1, y: y + 2,
                            width: CGFloat(t.cols.count) * CELL_W - 2, height: CELL_H - 3)
            let path = NSBezierPath(roundedRect: pr, xRadius: 4, yRadius: 4)
            if t.active {
                NSColor.controlAccentColor.setFill()
                path.fill()
            } else {
                NSColor.labelColor.withAlphaComponent(0.06).setFill()
                path.fill()
                NSColor.separatorColor.setStroke()
                path.lineWidth = 1
                NSBezierPath(roundedRect: pr.insetBy(dx: 0.5, dy: 0.5), xRadius: 3.5, yRadius: 3.5).stroke()
            }
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: font.pointSize, weight: .medium),
                .foregroundColor: t.active ? NSColor.white : NSColor.labelColor,
            ]
            let s = statusText(p, start, t.cols)
            let w = (s as NSString).size(withAttributes: attrs).width
            draw(s, x: pr.midX - w / 2, attrs)
        }
        if !lay.message.isEmpty {
            let (fg, _, _) = cellColors(p, start + lay.message.lowerBound)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: fg == barFg ? NSColor.secondaryLabelColor : nscolor(fg),
            ]
            let s = statusText(p, start, lay.message)
            let w = (s as NSString).size(withAttributes: attrs).width
            draw(s, x: CGFloat(lay.message.upperBound) * CELL_W - w, attrs)
        }
    }

    /// The status row as a Mac OS 9 window's information bar: Platinum
    /// face under a black rule, Geneva, the run targets as bevel buttons
    /// (the chosen one pushed in), the message flush right. Like the
    /// macOS-style bar, every part stays inside its own cell columns.
    private func drawPlatinumStatusBar(_ p: UnsafeMutablePointer<UInt32>, _ n: Int, _ c: Int, _ r: Int) {
        let row = r - 1
        let start = row * c
        guard start + c <= n else { return }
        let lay = statusLayout()
        let (runs, barFg, _) = statusRuns(p, start, c, skip: lay.targets.map { $0.cols } + [lay.message])
        let active = Platinum.active(self)
        let y = CGFloat(row) * CELL_H
        let bar = NSRect(x: 0, y: y, width: bounds.width, height: bounds.height - y)
        Platinum.fill(bar, Platinum.face)
        Platinum.fill(NSRect(x: 0, y: y, width: bar.width, height: 1), Platinum.black)
        Platinum.fill(NSRect(x: 0, y: y + 1, width: bar.width, height: 1), Platinum.light)
        let line = NSRect(x: 0, y: y + 1, width: 0, height: CELL_H - 1)
        func color(_ fg: UInt32) -> NSColor {
            !active ? Platinum.disabled : fg == barFg ? Platinum.black : nscolor(fg)
        }
        for run in runs {
            var tr = line
            tr.origin.x = CGFloat(run.cols.lowerBound + run.lead) * CELL_W
            tr.size.width = CGFloat(run.cols.upperBound) * CELL_W - tr.minX
            Platinum.text(run.text, in: tr, font: Platinum.app, color: color(run.fg))
        }
        for t in lay.targets {
            let br = NSRect(x: CGFloat(t.cols.lowerBound) * CELL_W, y: y + 2,
                            width: CGFloat(t.cols.count) * CELL_W, height: CELL_H - 2)
            Platinum.raisedBox(br, pressed: t.active, active: active)
            Platinum.text(statusText(p, start, t.cols), in: br.insetBy(dx: 3, dy: 0), font: Platinum.app,
                          color: active ? Platinum.black : Platinum.disabled, center: true)
        }
        if !lay.message.isEmpty {
            let (fg, _, _) = cellColors(p, start + lay.message.lowerBound)
            let s = statusText(p, start, lay.message)
            let right = CGFloat(lay.message.upperBound) * CELL_W
            let w = min(Platinum.width(s, Platinum.app), right)
            var tr = line
            tr.origin.x = right - w
            tr.size.width = w
            Platinum.text(s, in: tr, font: Platinum.app, color: color(fg))
        }
    }

    private func setAntialias(_ context: CGContext, _ on: Bool) {
        context.setShouldAntialias(on)
        context.setShouldSmoothFonts(on)
        context.setAllowsAntialiasing(on)
        context.setAllowsFontSmoothing(on)
        NSGraphicsContext.current?.shouldAntialias = on
    }

    /// One glyph of a proportional cell font in its cell: centered on whole
    /// points when it fits, squeezed to the cell's width when it doesn't
    /// (Chicago's m, w, M, W, @ …), so it never runs into its neighbors.
    private func drawFitted(_ context: CGContext, _ text: NSString, _ cp: UInt32,
                            _ a: [NSAttributedString.Key: Any], cellX x: CGFloat, cellY y: CGFloat) {
        let adv = cellFontAdvance(cp)
        if adv <= CELL_W {
            text.draw(at: NSPoint(x: x + floor((CELL_W - adv) / 2), y: y + cellFontBaselineShift),
                   withAttributes: a)
            return
        }
        context.saveGState()
        context.translateBy(x: x, y: 0)
        context.scaleBy(x: CELL_W / adv, y: 1)
        text.draw(at: NSPoint(x: 0, y: y + cellFontBaselineShift), withAttributes: a)
        context.restoreGState()
    }

    /// Paint `n` packed cells from buffer `p` (`c` columns) at pixel origin
    /// (`originX`, `originY`). Two passes — all backgrounds, then glyphs +
    /// underlines — so a wide emoji painted across two cells isn't clipped
    /// by the next cell's background fill. Shared by the full-frame draw
    /// (origin 0,0) and the smooth-scroll region composite (origin offset by
    /// the sub-line pixel fraction).
    ///
    /// Glyphs come out of `sharedGlyphs`: typesetting one character per call
    /// through `NSString.draw` cost 2-3 µs a cell, so a full redraw of a big
    /// window took tens of ms and a smooth scroll ran at 15-50 fps. Each
    /// distinct glyph is drawn once (by `drawGlyph`, the same code as
    /// before) and blitted from then on.
    ///
    /// A sub-grid passes its area's `face` (every glyph is drawn in it, at
    /// the CELL_W/CELL_H `withCellMetrics` set) and a `cacheKey` of its
    /// own. `only` limits the draw to the cells it accepts — the cells
    /// painted over a sub-grid, redrawn on top of it.
    ///
    /// `overBase` says the area was just cleared to `palette[0]`, so cells
    /// of that background need no fill. Only the full-frame pass can say
    /// so: anything drawn over other pixels (a sub-grid, the cells put back
    /// on top of one, the smooth-scroll composite) has to fill them, or
    /// what's underneath shows through.
    private func drawCells(_ context: CGContext,
                           _ p: UnsafeMutablePointer<UInt32>,
                           _ n: Int, _ c: Int,
                           originX: CGFloat, originY: CGFloat,
                           face: SlotFace? = nil, cacheKey: String = "",
                           overBase: Bool = false,
                           only: ((Int) -> Bool)? = nil) {
        // Backgrounds, one fill per run of equal color along a row.
        let base = palette[0]
        var runStart = 0
        while runStart < n {
            if let only = only, !only(runStart) { runStart += 1; continue }
            let bg = cellColors(p, runStart).bg
            let rowEnd = (runStart / c + 1) * c
            var runEnd = runStart + 1
            while runEnd < min(n, rowEnd) && cellColors(p, runEnd).bg == bg
                && (only.map { $0(runEnd) } ?? true) { runEnd += 1 }
            if !overBase || bg != base {
                context.setFillColor(cgcolor(bg))
                context.fill(CGRect(x: originX + CGFloat(runStart % c) * CELL_W,
                                y: originY + CGFloat(runStart / c) * CELL_H,
                                width: CGFloat(runEnd - runStart) * CELL_W, height: CELL_H))
            }
            runStart = runEnd
        }
        let scale = window?.backingScaleFactor ?? 1
        let aa = face.map { !$0.crisp(backingScale: scale) }
            ?? !cellFontRendersCrisp(backingScale: scale)
        if Self.sharedGlyphGen != fontGeneration {
            Self.sharedGlyphs.removeAll()
            Self.sharedGlyphGen = fontGeneration
        }
        // Take the cache out while drawing, so adding to it doesn't copy it.
        let storeKey = "\(cacheKey)@\(scale)"
        var cache = Self.sharedGlyphs.removeValue(forKey: storeKey) ?? GlyphStore()
        defer { Self.sharedGlyphs[storeKey] = cache }
        // Blit in an unflipped space (y' = -y), where a CGImage draws upright.
        context.saveGState()
        context.scaleBy(x: 1, y: -1)
        var crispBlit = false
        context.interpolationQuality = .default
        for cell in 0..<n {
            if let only = only, !only(cell) { continue }
            // Word 0 is the codepoint, with the core's cell width (0 / 1 / 2)
            // in bits 24..25 — we never recompute it from the codepoint.
            let w0 = p[cell * CELL_WORDS]
            let cp = w0 & 0x1FFFFF
            let wide = ((w0 >> 24) & 0x3) == 2
            let (fg, _, style) = cellColors(p, cell)
            let x = originX + CGFloat(cell % c) * CELL_W
            let y = originY + CGFloat(cell / c) * CELL_H
            if cp != 0x20 && cp != 0 {
                let slot = Int((w0 >> 21) & 0x7)
                let key = UInt64(cp) | UInt64(slot) << 21 | (wide ? 1 << 24 : 0) | UInt64(fg) << 32
                let g: CachedGlyph
                if let hit = cache.get(key) {
                    g = hit
                } else {
                    g = renderGlyph(cp, slot: slot, wide: wide, fg: fg, scale: scale, aa: aa,
                                    face: face)
                    cache.put(key, g)
                }
                if let img = g.image {
                    // A crisp (bitmap) face snaps to whole pixels, as its
                    // unsmoothed text drawing did, even mid smooth-scroll.
                    if g.crisp != crispBlit {
                        crispBlit = g.crisp
                        context.interpolationQuality = crispBlit ? .none : .default
                    }
                    context.draw(img, in: CGRect(x: x - g.pad.width, y: -(y - g.pad.height + g.size.height),
                                             width: g.size.width, height: g.size.height))
                }
            }
            if style & STYLE_UNDERLINE != 0 {
                let underlineWord = p[cell * CELL_WORDS + 2]
                let underlineColor = underlineWord == 0xFFFFFFFF ? fg : palette[Int(underlineWord & 0xFF)]
                context.setFillColor(cgcolor(underlineColor))
                context.fill(CGRect(x: x, y: -(y + CELL_H - 1), width: CELL_W, height: 1))
            }
        }
        context.restoreGState()
    }

    /// One rendered glyph: its image (nil when it draws nothing), the image's
    /// size in points, the margin around the cell it carries (room for a
    /// glyph's overhang), and whether it's a crisp bitmap rendering.
    private struct CachedGlyph {
        var image: CGImage?
        var size: CGSize
        var pad: CGSize
        var crisp: Bool
        /// The image's pixel bytes, for `GlyphStore`'s budget.
        var bytes: Int { image.map { $0.bytesPerRow * $0.height } ?? 0 }
    }

    /// One store of rendered glyphs, bounded by bytes rather than entries
    /// (a glyph at 2x is ~6 KB, and a count cap let a store reach ~100 MB).
    /// Two generations make it an approximate LRU with no per-hit
    /// bookkeeping: new glyphs go into `current`; when `current` reaches the budget
    /// it becomes `old` (the previous `old` is dropped), and a hit in `old`
    /// moves back into `current`. So whatever is on screen survives a turnover,
    /// instead of every glyph re-rendering at once as a full flush did.
    private struct GlyphStore {
        static let budget = 24 << 20
        var current: [UInt64: CachedGlyph] = [:]
        var old: [UInt64: CachedGlyph] = [:]
        var currentBytes = 0

        mutating func get(_ key: UInt64) -> CachedGlyph? {
            if let g = current[key] { return g }
            guard let g = old.removeValue(forKey: key) else { return nil }
            put(key, g)
            return g
        }

        mutating func put(_ key: UInt64, _ g: CachedGlyph) {
            if currentBytes >= Self.budget {
                old = current
                current = [:]
                currentBytes = 0
            }
            current[key] = g
            currentBytes += g.bytes
        }
    }


    /// Draw one glyph into a transparent image at the screen's scale, through
    /// the same `drawGlyph` path as an uncached draw, in a flipped context
    /// like the view's.
    private func renderGlyph(_ cp: UInt32, slot: Int, wide: Bool, fg: UInt32,
                             scale: CGFloat, aa: Bool, face forced: SlotFace? = nil) -> CachedGlyph {
        // Margins in whole pixels, so a pixel-aligned cell stays aligned.
        let padX = ceil(CELL_W * scale / 2) / scale
        let padY = ceil(CELL_H * scale / 4) / scale
        let pixelWidth = Int(ceil(((wide ? 2 : 1) * CELL_W + 2 * padX) * scale))
        let pixelHeight = Int(ceil((CELL_H + 2 * padY) * scale))
        let size = CGSize(width: CGFloat(pixelWidth) / scale, height: CGFloat(pixelHeight) / scale)
        let pad = CGSize(width: padX, height: padY)
        var crisp = !aa
        if let face = forced ?? (slot < slotFaces.count ? slotFaces[slot] : nil), face.hasGlyph(cp) {
            crisp = face.crisp(backingScale: scale)
        }
        guard let bitmapContext = CGContext(
            data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return CachedGlyph(image: nil, size: size, pad: pad, crisp: crisp) }
        bitmapContext.scaleBy(x: scale, y: scale)
        bitmapContext.translateBy(x: 0, y: size.height)
        bitmapContext.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmapContext, flipped: true)
        setAntialias(bitmapContext, aa)
        drawGlyph(bitmapContext, cp, slot: slot, wide: wide, fg: fg, x: padX, y: padY,
                  scale: scale, aa: aa, face: forced)
        NSGraphicsContext.restoreGraphicsState()
        return CachedGlyph(image: bitmapContext.makeImage(), size: size, pad: pad, crisp: crisp)
    }

    /// Draw one glyph with its cell's top-left at (`x`, `y`).
    private func drawGlyph(_ context: CGContext, _ cp: UInt32, slot: Int, wide: Bool,
                           fg: UInt32, x: CGFloat, y: CGFloat,
                           scale: CGFloat, aa: Bool, face forced: SlotFace? = nil) {
        guard let scalar = Unicode.Scalar(cp) else { return }
        let s = String(scalar) as NSString
        if wide {
            drawWide(s, fg: fg, cellX: x, cellY: y, cellW: CELL_W * 2)
        } else if let face = forced ?? (slot < slotFaces.count ? slotFaces[slot] : nil) {
            if face.hasGlyph(cp) {
                // A slot face drawn unlike the cell font (smoothed or not)
                // flips the context's antialiasing around its glyph.
                let crisp = face.crisp(backingScale: scale)
                if crisp == aa { setAntialias(context, !crisp) }
                face.draw(context, s, cp, color: nscolor(fg), cellX: x, cellY: y)
                if crisp == aa { setAntialias(context, aa) }
            } else {
                drawFallbackGlyph(context, s, fg: fg, cellX: x, cellY: y)
            }
        } else if cellFontHasGlyph(cp) {
            let a: [NSAttributedString.Key: Any] = [.font: cellFont, .foregroundColor: nscolor(fg)]
            if cellFontIsProportional {
                drawFitted(context, s, cp, a, cellX: x, cellY: y)
            } else {
                s.draw(at: NSPoint(x: x, y: y), withAttributes: a)
            }
        } else {
            drawFallbackGlyph(context, s, fg: fg, cellX: x, cellY: y)
        }
    }

    // MARK: - Smooth (pixel-level) scrolling

    /// One editor scroll region as reported by `tk_editor_scroll_regions`.
    /// `sub` + `frac` are in *visual rows*: the overdraw render is shifted up
    /// by `(sub + frac) * CELL_H` and clipped to the interior rect.
    private struct SmoothRegion {
        var windowIndex: Int, x: Int, y: Int, w: Int, h: Int
        var sub: Int, frac: CGFloat
        // Sticky-scroll header rows pinned at the interior top, and the
        // right-edge minimap gutter — both fixed (scrollbar-like). The
        // compositor leaves them to the main paint and only translates the
        // scrolling body between them.
        var nSticky: Int, rightGutter: Int
    }

    /// Query the focused editor's smooth-scroll region (phase one reports at
    /// most one — the focused, frontmost editor). nil when nothing is
    /// eligible (non-editor focus, an overlay is up, or the completion popup
    /// is open). Works for wrapped and non-wrapped editors alike.
    private func focusedSmoothRegion() -> SmoothRegion? {
        guard handle != 0, surface == .main else { return nil }
        var record = [Int32](repeating: 0, count: 9)
        let n = record.withUnsafeMutableBufferPointer { b in
            Int(tk_editor_scroll_regions(handle, Int64(cols()), Int64(rows()),
                Int64(Int(bitPattern: b.baseAddress)), 1))
        }
        guard n >= 1 else { return nil }
        return SmoothRegion(
            windowIndex: Int(record[0]), x: Int(record[1]), y: Int(record[2]),
            w: Int(record[3]), h: Int(record[4]), sub: Int(record[5]),
            frac: CGFloat(record[6]) / 1000.0, nSticky: Int(record[7]),
            rightGutter: Int(record[8]))
    }

    private func ensureRegionBuf(_ cells: Int) {
        Self.growCells(&regionBuf, &regionBufCells, cells)
    }

    /// After the full-frame draw, overdraw the focused editor's body shifted
    /// up by `(sub + frac)` visual rows. The core renders the body taller by
    /// `sub + 2` rows (`tk_editor_region_layout`) so the segments shifted off
    /// the top, the partially-visible bottom line, and a rubber-band gap all
    /// have content to slide into the clip.
    private func compositeSmoothScroll(_ context: CGContext, mainN: Int, mainCols: Int) {
        guard let r = focusedSmoothRegion(),
              (r.frac != 0 || r.sub != 0), r.w > 0, r.h > 0 else { return }
        let regionRows = r.sub + r.h + 2
        ensureRegionBuf(r.w * regionRows)
        let cells = Int(tk_editor_region_layout(
            handle, Int64(r.windowIndex), Int64(r.w), Int64(regionRows),
            Int64(Int(bitPattern: regionBuf)), Int64(r.w * regionRows)))
        // Clip to the scrolling body only — between the fixed regions the
        // main paint owns: below the pinned sticky-scroll band (top) and left
        // of the minimap gutter (right). The overdraw render suppressed its
        // own band, and the minimap columns are simply excluded, so the body
        // (text + left line-number/debug gutters) slides cleanly between them.
        let bodyTop = CGFloat(r.y + r.nSticky) * CELL_H
        let clip = CGRect(x: CGFloat(r.x) * CELL_W, y: bodyTop,
                          width: CGFloat(r.w - r.rightGutter) * CELL_W,
                          height: CGFloat(r.h - r.nSticky) * CELL_H)
        context.saveGState()
        context.clip(to: clip)
        // Fill the clip with editor background so a rubber-band gap past the
        // first / last line reads as empty editor space, not desktop bg.
        context.setFillColor(cgcolor(palette[EDITOR_BG_INDEX]))
        context.fill(clip)
        drawCells(context, regionBuf, cells, r.w,
                  originX: CGFloat(r.x) * CELL_W,
                  originY: CGFloat(r.y) * CELL_H
                      - (CGFloat(r.sub) + r.frac) * CELL_H)
        context.restoreGState()
        // The overdraw above suppressed the editor's screen-anchored overlays
        // (minimap/diagnostic/spell tooltip, LSP hover popup) and just painted
        // over them — they don't scroll with the body. The main frame already
        // rendered the popup box into `buf` (shadow excluded — host_owns_shadows;
        // drawPopupShadow paints it later as a translucent layer), so re-blit
        // just that box on top, untranslated. (Clip + redraw the whole main
        // buffer: only the overlay box cells land.)
        if let overlay = overlayBounds() {
            let overlayClip = CGRect(x: CGFloat(overlay[0]) * CELL_W, y: CGFloat(overlay[1]) * CELL_H,
                               width: CGFloat(overlay[2]) * CELL_W,
                               height: CGFloat(overlay[3]) * CELL_H)
            context.saveGState()
            context.clip(to: overlayClip)
            drawCells(context, buf, mainN, mainCols, originX: 0, originY: 0)
            context.restoreGState()
        }
    }

    /// Draw the frame's sub-grids — panes laid out in an area's own cells
    /// (`AreaGrid`) — each over the rect of screen cells it shows through,
    /// then put back on top whatever was painted over those cells after
    /// it (a popup or a menu clears a cell's `sub` tag).
    private func drawSubGrids(_ context: CGContext, mainN: Int, mainCols: Int) {
        guard subGridCount > 0, mainCols > 0 else { return }
        for gridIndex in 0..<subGridCount {
            let subGrid = subGrids[gridIndex]
            guard subGrid.n > 0 else { continue }
            let info = subGrid.info
            let slot = Int(info[0])
            guard slot >= 0, slot < areaGrids.count, let g = areaGrids[slot] else { continue }
            let gridX = Int(info[1]), gridY = Int(info[2]), gridWidth = Int(info[3]), gridHeight = Int(info[4])
            let cols = Int(info[5])
            let n = subGrid.n, subBuf = subGrid.buf
            let rect
 = CGRect(x: CGFloat(gridX) * CELL_W, y: CGFloat(gridY) * CELL_H,
                              width: CGFloat(gridWidth) * CELL_W, height: CGFloat(gridHeight) * CELL_H)
            context.saveGState()
            context.clip(to: rect)
            withCellMetrics(g.cw, g.ch) {
                drawCells(context, subBuf, n, cols, originX: rect.minX, originY: rect.minY,
                          face: g.face, cacheKey: g.key)
            }
            let tag = UInt32(gridIndex + 1)
            let p = buf
            drawCells(context, buf, mainN, mainCols, originX: 0, originY: 0, only: { cell in
                let col = cell % mainCols, row = cell / mainCols
                return col >= gridX && col < gridX + gridWidth && row >= gridY && row < gridY + gridHeight
                    && ((p[cell * CELL_WORDS] >> 26) & 0x3F) != tag
            })
            context.restoreGState()
        }
    }

    /// The focused editor's body popup box `[x, y, w, h]` in cells, or nil
    /// when no popup is up.
    private func overlayBounds() -> [Int32]? {
        var overlay = [Int32](repeating: 0, count: 4)
        let has = overlay.withUnsafeMutableBufferPointer { b in
            Int(tk_editor_overlay_bounds(handle, Int64(cols()), Int64(rows()),
                Int64(Int(bitPattern: b.baseAddress))))
        }
        return has == 1 ? overlay : nil
    }

    /// Translucent drop shadow under the focused editor's body popup (minimap
    /// tooltip / LSP hover). With `host_owns_shadows` the core paints the popup
    /// box only and `tk_editor_overlay_bounds` reports that box; we darken the
    /// classic Turbo Vision L-strips (2 cells right from one row down, 1 row
    /// below shifted right 2 — matching `paint_drop_shadow`) as a real alpha
    /// layer over whatever the body composited beneath. Because it darkens the
    /// live pixels, it tracks the sub-cell smooth scroll instead of tearing.
    /// The strips sit outside the box, so drawing last never covers it.
    private func drawPopupShadow(_ context: CGContext) {
        guard handle != 0, surface == .main else { return }
        guard let overlay = overlayBounds(), overlay[2] > 0, overlay[3] > 0 else { return }
        // Clip to the editor interior so the shadow can't bleed past the popup's
        // reserved right margin onto chrome / the next pane. No region (a rare
        // edge: completion popup open over a lingering minimap tooltip) → skip
        // the shadow rather than draw it unclipped.
        guard let r = focusedSmoothRegion() else { return }
        let boxX = CGFloat(overlay[0]), boxY = CGFloat(overlay[1])
        let boxWidth = CGFloat(overlay[2]), boxHeight = CGFloat(overlay[3])
        context.saveGState()
        context.clip(to: CGRect(x: CGFloat(r.x) * CELL_W, y: CGFloat(r.y) * CELL_H,
                            width: CGFloat(r.w) * CELL_W,
                            height: CGFloat(r.h) * CELL_H))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.5))
        // Right strip: 2 cells wide, from one row below the top to the bottom.
        if boxHeight > 1 {
            context.fill(CGRect(x: (boxX + boxWidth) * CELL_W, y: (boxY + 1) * CELL_H,
                            width: 2 * CELL_W, height: (boxHeight - 1) * CELL_H))
        }
        // Bottom strip: 1 row tall, shifted right by 2 for the diagonal lift.
        context.fill(CGRect(x: (boxX + 2) * CELL_W, y: (boxY + boxHeight) * CELL_H,
                        width: boxWidth * CELL_W, height: CELL_H))
        context.restoreGState()
    }

    /// Damped overscroll distance (in visual rows) for a raw overshoot past
    /// an edge — the classic rubber-band curve, asymptotic to `dim` rows.
    private func rubberBand(_ x: CGFloat) -> CGFloat {
        let dim: CGFloat = 4.0, c: CGFloat = 0.55
        return (1 - 1 / (x / dim * c + 1)) * dim
    }

    /// Push the current continuous position (`smoothVisualRow`, in visual rows)
    /// into the core: damp any overshoot past the [0, max] range, then store
    /// the absolute visual-row coordinate (the core maps it to a buffer-line
    /// + sub-row anchor) and request a repaint.
    private func applySmooth() {
        guard smoothWindowIndex >= 0 else { return }
        let maxV = CGFloat(smoothMax)
        var displayed = smoothVisualRow
        if smoothVisualRow < 0 {
            displayed = -rubberBand(-smoothVisualRow)
        } else if smoothVisualRow > maxV {
            displayed = maxV + rubberBand(smoothVisualRow - maxV)
        }
        tk_editor_smooth_set(handle, Int64(smoothWindowIndex),
                             Int64(cols()), Int64(rows()),
                             Int64(displayed * 1000))
        needsDisplay = true
    }

    private var springRunning: Bool { springTimer != nil || springLink != nil }

    /// Stop what would keep a closed window's view alive: a display link
    /// retains its target, and stops firing (so never finishes and lets
    /// go) once its window is off screen.
    func stopAnimations() { cancelSpring() }

    private func cancelSpring() {
        springTimer?.invalidate(); springTimer = nil
        if #available(macOS 14.0, *) { (springLink as? CADisplayLink)?.invalidate() }
        springLink = nil
    }

    /// Ease `smoothVisualRow` toward `target` over a few frames (exponential),
    /// applying each step to the core. Drives both the post-gesture
    /// rubber-band release and discrete mouse-wheel notches (which retarget
    /// mid-flight — calling this again just updates `springTarget`, the
    /// running animation keeps converging). Stepped by the display's vsync
    /// (macOS 14+): a free-running 120 Hz timer beats against the refresh
    /// rate, so frames land on one step, then two, then none — a judder
    /// that reads as "not smooth". Runs in `.common` mode so it keeps
    /// ticking during tracking.
    private func easeTo(_ target: CGFloat, speed: CGFloat = 0.30) {
        springTarget = target
        springSpeed = speed
        var stalled = false
        if springRunning {
            if CACurrentMediaTime() - springLastStep < 0.25 { return }
            cancelSpring()      // stalled: restart it below
            stalled = true
        }
        springLastStep = CACurrentMediaTime()
        // A display link that stopped firing for this view would likely stall
        // again, so a restart runs on the run-loop timer, which always fires.
        if #available(macOS 14.0, *), !stalled {
            let link = displayLink(target: self, selector: #selector(springFrame(_:)))
            link.add(to: .main, forMode: .common)
            springLink = link
            springLastTime = 0
            return
        }
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] tm in
            guard let self = self else { tm.invalidate(); return }
            self.springStep(1.0 / 120.0)
        }
        RunLoop.main.add(timer, forMode: .common)
        springTimer = timer
    }

    @available(macOS 14.0, *)
    @objc private func springFrame(_ link: CADisplayLink) {
        // Step to where the view should be when this frame hits the screen.
        let now = link.targetTimestamp
        var elapsed = springLastTime == 0 ? link.duration : now - springLastTime
        springLastTime = now
        // A frame always advances: a target time that didn't move (or went
        // back, the link re-homed to another display) would step by zero —
        // and a zero step forever is a stuck ease that still looks alive to
        // `easeTo`'s stall check, so the wheel never moved again.
        if !(elapsed > 0) { elapsed = link.duration > 0 ? link.duration : 1.0 / 120.0 }
        springStep(min(elapsed, 0.1))
    }

    /// Advance the ease by `dt` seconds. `springSpeed` is tuned as the
    /// fraction of the remaining distance closed per 1/120 s, so the feel is
    /// the same at any refresh rate.
    private func springStep(_ elapsed: CFTimeInterval) {
        springLastStep = CACurrentMediaTime()
        let a = 1 - pow(1 - springSpeed, CGFloat(elapsed * 120))
        smoothVisualRow += (springTarget - smoothVisualRow) * a
        if abs(smoothVisualRow - springTarget) < 0.01 {
            smoothVisualRow = springTarget
            applySmooth()
            cancelSpring()
        } else {
            applySmooth()
        }
    }

    /// Draw a wide (two-cell) glyph — an emoji or a CJK character — shrunk to
    /// fit a `cellW`×`CELL_H` box, centered. The bitmap cell font has neither,
    /// so this is the system font's fallback. Apple Color Emoji at the
    /// cell-font point size massively overflows the cell; glyph metrics scale
    /// linearly with point size, so we measure at a reference size and pick
    /// the size whose rendered glyph fits within (cellW, CELL_H). Reserving two
    /// cells (cellW = 2·CELL_W) gives the glyph a near-square box. `fg` colors
    /// text glyphs; color emoji ignore it.
    private func drawWide(_ text: NSString, fg: UInt32, cellX x: CGFloat,
                          cellY y: CGFloat, cellW: CGFloat) {
        let ref: CGFloat = CELL_H
        let probe = text.size(withAttributes: [.font: NSFont.systemFont(ofSize: ref)])
        guard probe.width > 0, probe.height > 0 else { return }
        let scale = min(cellW / probe.width, CELL_H / probe.height)
        let font = NSFont.systemFont(ofSize: max(1, ref * scale))
        let glyph = text.size(withAttributes: [.font: font])
        text.draw(at: NSPoint(x: x + (cellW - glyph.width) / 2,
                           y: y + (CELL_H - glyph.height) / 2),
               withAttributes: [.font: font, .foregroundColor: nscolor(fg)])
    }

    /// Draw a single-width codepoint the cell font has no glyph for. Letting
    /// `NSString.draw` pick its own Core Text fallback renders it with foreign
    /// metrics that overflow the cell and overdraw the neighbor (so the same
    /// codepoint looks different depending on what's beside it — the symptom on
    /// `m³`, U+00B3, which is absent from the CP437 bitmap font). Render it via
    /// a monospaced fallback scaled to fit, centered, and clipped to the one
    /// cell so it stays put regardless of context.
    private func drawFallbackGlyph(_ context: CGContext, _ text: NSString, fg: UInt32,
                                   cellX x: CGFloat, cellY y: CGFloat) {
        let ref: CGFloat = CELL_H
        let baseFont = NSFont.monospacedSystemFont(ofSize: ref, weight: .regular)
        let probe = text.size(withAttributes: [.font: baseFont])
        guard probe.width > 0, probe.height > 0 else { return }
        let scale = min(1, min(CELL_W / probe.width, CELL_H / probe.height))
        let font = NSFont.monospacedSystemFont(
            ofSize: max(1, ref * scale), weight: .regular)
        let g = text.size(withAttributes: [.font: font])
        context.saveGState()
        context.clip(to: CGRect(x: x, y: y, width: CELL_W, height: CELL_H))
        text.draw(at: NSPoint(x: x + (CELL_W - g.width) / 2,
                           y: y + (CELL_H - g.height) / 2),
               withAttributes: [.font: font, .foregroundColor: nscolor(fg)])
        context.restoreGState()
    }

    // MARK: input

    private func mods(_ event: NSEvent) -> UInt8 {
        var m: UInt8 = 0
        let flags = event.modifierFlags
        if flags.contains(.shift) { m |= MOD_SHIFT }
        if flags.contains(.option) { m |= MOD_ALT }
        if flags.contains(.control) { m |= MOD_CTRL }
        if flags.contains(.command) { m |= MOD_META }
        return m
    }

    private func specialKey(_ code: UInt16) -> UInt32? {
        switch code {
        case 36, 76: return KEY_ENTER
        case 48: return KEY_TAB
        case 51: return KEY_BACKSPACE
        case 53: return KEY_ESC
        case 123: return KEY_LEFT
        case 124: return KEY_RIGHT
        case 125: return KEY_DOWN
        case 126: return KEY_UP
        case 115: return KEY_HOME
        case 119: return KEY_END
        case 116: return KEY_PAGEUP
        case 121: return KEY_PAGEDOWN
        case 117: return KEY_DELETE
        case 114: return KEY_INSERT
        case 122: return KEY_F1
        case 120: return KEY_F1 + 1
        case 99:  return KEY_F1 + 2
        case 118: return KEY_F1 + 3
        case 96:  return KEY_F1 + 4
        case 97:  return KEY_F1 + 5
        case 98:  return KEY_F1 + 6
        case 100: return KEY_F1 + 7
        case 101: return KEY_F1 + 8
        case 109: return KEY_F1 + 9
        case 103: return KEY_F1 + 10
        case 111: return KEY_F1 + 11
        default: return nil
        }
    }

    override func keyDown(with event: NSEvent) {
        // Capture runs are scripted via env (TK_OPEN / TK_CAPTURE_ACTIONS);
        // the window briefly steals focus on the user's desktop, so any
        // typing mid-run would land in the staged buffer — and autosave
        // would write it to the real file on disk. Drop keyboard input
        // entirely while capturing.
        if isCapturing { return }
        var key: UInt32 = 0
        if let sp = specialKey(event.keyCode) {
            key = sp
        } else if let ch = event.charactersIgnoringModifiers, let sc = ch.unicodeScalars.first {
            key = sc.value
        }
        if key == 0 { return }
        let action = keySurface(key, mods(event), cols(), rows())
        handleAction(action)
        redraw()
    }

    /// Forward inserted text — emoji palette / Character Viewer (which deliver
    /// via NSTextInputClient.insertText, never keyDown) — to the Mojo core one
    /// Unicode scalar at a time. The core's key path takes a single codepoint
    /// per call and the editor buffer is byte-addressed, so feeding each scalar
    /// in order reconstructs multi-scalar sequences (ZWJ emoji, flags) byte for
    /// byte. mods=0: palette text carries no modifier semantics.
    func insertScalars(_ text: String) {
        if isCapturing { return }
        if text.isEmpty { return }
        for scalar in text.unicodeScalars {
            handleAction(keySurface(scalar.value, 0, cols(), rows()))
        }
        redraw()
    }

    override func flagsChanged(with event: NSEvent) {
        // See keyDown — scripted capture runs ignore live input.
        if isCapturing { return }
        // flagsChanged fires for *every* modifier transition; isolate
        // Option's own up/down edges by diffing against the last state.
        let nowDown = event.modifierFlags.contains(.option)
        if nowDown == optionDown { return }   // some other modifier moved
        optionDown = nowDown
        let action = modKeySurface(MOD_KEY_ALT, nowDown ? 1 : 0)
        handleAction(action)
        redraw()
    }

    /// `quiet` dispatches the event into the core but skips the cursor-shape
    /// query and the change detection. `detectChange` lays out and hashes the
    /// whole surface — 5 ms with a real editor open — so a caller emitting a
    /// run of events in one gesture (see `legacyNotchScroll`) must pass it and
    /// settle up once at the end, not per event.
    private func sendMouse(_ event: NSEvent, button: UInt8, pressed: UInt8, motion: UInt8,
                           passive: Bool = false, quiet: Bool = false) {
        // See keyDown — scripted capture runs ignore live input.
        if isCapturing || surface == .frame { return }
        let point = convert(event.locationInWindow, from: nil)
        // Window-border vertical scrollbar thumb drag: while one is in flight
        // (started by the press hit-test in the core), route motion through
        // the sub-cell path with the raw pointer Y so a long file scrolls
        // line-by-line instead of ~150 lines per (cell-quantized) thumb cell.
        if surface == .main && button == 1 && motion == 1 && scrollBarDragging {
            _ = tk_desktop_vscroll_drag(handle, Int64((point.y / CELL_H) * 1000))
            needsDisplay = true
            return
        }
        // Minimap gutter: a plain click jumps to the item under it — we let
        // the press fall through to the normal dispatch so the core's
        // _try_minimap_click moves the cursor there and golden-reveals it.
        // A left-*drag* that began on the gutter instead scrubs the scroll
        // proportionally from the raw (sub-cell) pointer Y, bypassing the
        // cell-quantized core hit-test (without which the minimap maps one
        // whole cell row to lines/height lines — ~100+ on a 10k-line file —
        // so the smallest drag step jumps that far).
        if surface == .main && button == 1 {
            if pressed == 1 && motion == 0 {
                // Fresh press: arm a potential scrub-drag if it landed on the
                // gutter, but do NOT scroll yet — fall through so the core
                // handles the click as a jump. Only later motion scrubs.
                minimapDragging = false
                if let region = focusedSmoothRegion(), region.rightGutter > 0 {
                    let c = Int(max(0, point.x) / CELL_W), r = Int(max(0, point.y) / CELL_H)
                    if c >= region.x + region.w - region.rightGutter && c < region.x + region.w
                        && r >= region.y && r < region.y + region.h {
                        minimapDragging = true
                    }
                }
            } else if minimapDragging {
                // In-flight scrub: motion scrolls proportionally, release ends it.
                if pressed == 0 {
                    minimapDragging = false      // released — fall through so
                    // the core sees the release and clears the drag latch its
                    // matching press armed (via _handle_press).
                } else if let region = focusedSmoothRegion() {
                    let top = CGFloat(region.y) * CELL_H
                    let height = max(1, CGFloat(region.h) * CELL_H)
                    var f = (point.y - top) / height
                    if f < 0 { f = 0 }; if f > 1 { f = 1 }
                    // Micro precision: a 1000-step (milli) fraction quantizes
                    // a 10k-row file to ~10-row stops; micro maps at pointer
                    // (sub-pixel on Retina) resolution so the drag glides.
                    tk_editor_minimap_to(handle, Int64(region.windowIndex),
                                         Int64(f * 1_000_000))
                    needsDisplay = true
                    return
                } else {
                    return
                }
            }
        }
        let col = Int64(max(0, point.x) / CELL_W)
        var pointerY = max(0, point.y)
        // When the focused editor rests at a smooth-scroll offset its body is
        // drawn shifted up by (sub + frac)*CELL_H; nudge a click/drag's
        // pixel-Y by the same amount so the cell row maps to the line that's
        // visually under the pointer (passive hover doesn't need precision).
        if !passive && surface == .main, let region = focusedSmoothRegion(),
           region.sub != 0 || region.frac != 0 {
            let pressedCol = Int(max(0, point.x) / CELL_W), pressedRow = Int(pointerY / CELL_H)
            // Only within the scrolling body — not the fixed sticky band
            // (top) or minimap gutter (right), where a click maps straight
            // through (jump to header / scroll-to-here).
            if pressedCol >= region.x && pressedCol < region.x + region.w - region.rightGutter
                && pressedRow >= region.y + region.nSticky && pressedRow < region.y + region.h {
                pointerY = max(0, pointerY + (CGFloat(region.sub) + region.frac) * CELL_H)
            }
        }
        let row = Int64(pointerY / CELL_H)
        if passive {
            // Coalesce bare motion to cell granularity — see lastPassiveCol.
            if col == lastPassiveCol && row == lastPassiveRow { return }
            lastPassiveCol = col; lastPassiveRow = row
        } else {
            // A button event can change hover/shape without a position change
            // (e.g. release ending a drag); don't let the passive cache stale
            // it out. Reset so the next bare move always re-dispatches.
            lastPassiveCol = -1; lastPassiveRow = -1
        }
        // Consecutive-press count for double-click detection. AppKit already
        // tracks this against the system double-click speed; the Mojo core
        // expects it stamped only on genuine button presses (0 for motion /
        // release / wheel), matching the terminal frontend's contract. Read
        // e.clickCount only for real mouse buttons (1–3) — AppKit raises if
        // it's read on a scroll-wheel event (which reaches here as button 4/5).
        let clickCount: UInt8 = (pressed == 1 && motion == 0 && button >= 1 && button <= 3)
            ? UInt8(min(255, max(0, event.clickCount))) : 0
        // Where in its cell the pointer is, for a pane on a grid of another
        // cell size (an area font with a size of its own).
        if surface == .main || surface == .panels {
            tk_desktop_set_mouse_fine(handle, Int64(max(0, point.x) / CELL_W * 1000),
                                      Int64(pointerY / CELL_H * 1000))
        }
        let action = mouseSurface(col, row, button, pressed, motion,
                                  mods(event), cols(), rows(), clickCount)
        handleAction(action)
        // A left press that landed on the v-scrollbar thumb starts a drag in
        // the core; latch it so subsequent motion takes the sub-cell path
        // above. Any release ends it.
        if surface == .main && button == 1 {
            if pressed == 1 && motion == 0 {
                scrollBarDragging = tk_desktop_vscroll_active(handle) != 0
            } else if pressed == 0 {
                scrollBarDragging = false
            }
        }
        if quiet { return }
        // Cursor hint.
        applyCursorShape(pointerShapeSurface(col, row, cols(), rows()))
        if passive {
            // Bare mouse motion (no button). macOS delivers these at the
            // display refresh rate; laying out + repainting the whole Desktop
            // on each one is what pegs a core when you jiggle the mouse. The
            // Mojo side has been told the new position (hover state) and the
            // cursor shape is set — that's all that must happen synchronously.
            // Any resulting visual change is caught by the timer's pollFrame
            // at its gated cadence; noteActivity keeps that out of deep idle
            // (the ~10 Hz tier) while the mouse is moving so hover feedback
            // stays prompt.
            AppController.shared?.noteActivity()
        } else if detectChange() {
            // Clicks / drags / scroll: repaint only if the event actually
            // changed what's on screen.
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        if let f = onChromeMouse, f(event) { return }
        sendMouse(event, button: 1, pressed: 1, motion: 0)
    }
    override func mouseDragged(with event: NSEvent) { sendMouse(event, button: 1, pressed: 1, motion: 1) }
    override func mouseUp(with event: NSEvent) { sendMouse(event, button: 1, pressed: 0, motion: 0) }
    override func rightMouseDown(with event: NSEvent) { sendMouse(event, button: 3, pressed: 1, motion: 0) }
    override func rightMouseUp(with event: NSEvent) { sendMouse(event, button: 3, pressed: 0, motion: 0) }
    override func mouseMoved(with event: NSEvent) { sendMouse(event, button: 0, pressed: 0, motion: 1, passive: true) }
    override func scrollWheel(with event: NSEvent) {
        // Scripted capture runs ignore live input (matches sendMouse).
        if isCapturing || surface == .frame { return }
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        // Shift+scroll is horizontal. A scroll event's own modifierFlags may
        // not carry Shift (depending on device / momentum), so also ask for
        // the keyboard's live state. Not a Shift tracked from flagsChanged:
        // that only reaches the key view, so a Shift released after focus
        // moved elsewhere stayed "down" forever and turned every wheel turn
        // in the window into a sideways scroll.
        let shift = event.modifierFlags.contains(.shift)
            || NSEvent.modifierFlags.contains(.shift)
        if isScrollDebug {
            FileHandle.standardError.write("DBGSCROLL dx=\(dx) dy=\(dy) shift=\(shift) precise=\(event.hasPreciseScrollingDeltas) phase=\(event.phase.rawValue) mom=\(event.momentumPhase.rawValue)\n".data(using: .utf8)!)
        }
        // A zero-delta event still matters at gesture/momentum end — that's
        // when an out-of-range smooth scroll starts its rubber-band spring.
        if dx == 0 && dy == 0 && event.phase != .ended && event.phase != .cancelled
            && event.momentumPhase != .ended { return }

        // Horizontal scroll: an explicit horizontal swipe, or Shift+wheel (the
        // GUI convention — macOS reports the held-Shift scroll on either axis
        // depending on the device). Scrolls the focused editor's scroll_x
        // directly (never the vertical smooth-scroll path).
        if shift || abs(dx) > abs(dy) {
            // With Shift held the intended magnitude is the wheel's natural
            // axis (dy) unless macOS already swapped it onto dx.
            let amount = abs(dx) > abs(dy) ? dx : dy
            if amount != 0 { horizontalScroll(event, delta: amount) }
            return
        }

        // Smooth pixel scrolling: a precise device (trackpad / Magic Mouse)
        // over the focused editor body. Everything else — legacy wheels, or
        // the pointer over a terminal / output pane or a non-focused editor —
        // falls back to discrete notch scrolling, which the core routes by
        // pointer position.
        if surface == .main, let r = focusedSmoothRegion() {
            let point = convert(event.locationInWindow, from: nil)
            let col = Int(max(0, point.x) / CELL_W), row = Int(max(0, point.y) / CELL_H)
            if col >= r.x && col < r.x + r.w && row >= r.y && row < r.y + r.h {
                if event.hasPreciseScrollingDeltas {
                    smoothScroll(event, region: r)      // trackpad: continuous 1:1
                } else {
                    wheelScroll(event, region: r)        // mouse wheel: eased notches
                }
                return
            }
        }
        // End any in-flight smooth gesture cleanly before handing off so the
        // next precise event over the editor re-seeds from the core.
        smoothActive = false
        legacyNotchScroll(event)
    }

    /// Load the continuous scroll position + clamp for region `r` from the
    /// core (O(lines) for a wrapped editor; trivial otherwise).
    private func seedSmooth(_ r: SmoothRegion) {
        var m = [Int32](repeating: 0, count: 2)
        m.withUnsafeMutableBufferPointer { b in
            _ = tk_editor_smooth_begin(handle, Int64(r.windowIndex),
                Int64(cols()), Int64(rows()),
                Int64(Int(bitPattern: b.baseAddress)))
        }
        smoothWindowIndex = r.windowIndex
        smoothVisualRow = CGFloat(m[0]) / 1000.0
        smoothMax = Int(m[1]) / 1000
    }

    /// Mouse-wheel (non-precise) scroll of the focused editor. Each detent
    /// moves the OS-reported line delta (typically ~1 line, scaled by the
    /// system scroll-speed setting) — not the core's fixed 3-line notch — and
    /// the move is *eased* so it glides sub-line rather than snapping. The
    /// target accumulates across detents so a fast spin stays responsive.
    private func wheelScroll(_ event: NSEvent, region r: SmoothRegion) {
        if event.scrollingDeltaY == 0 { return }
        // Re-read the position, range and window from the core on every
        // detent, not only when nothing is in flight. Seeding only "when
        // fresh" left the wheel driving stale state whenever that test lied:
        // a trackpad gesture whose end never reached this view leaves
        // `smoothActive` set, and an ease in flight across a tab switch keeps
        // the old window — the wheel then scrolled a hidden editor, clamped
        // to its range, and the visible one sat still. Mid-ease the core's
        // position is the one we last applied, so a running ease keeps its
        // target; anything else (another window, the core scrolled under us)
        // starts over from where the editor really is.
        let previousWindowIndex = smoothWindowIndex, previousVisualRow = smoothVisualRow
        let wasRunning = springRunning
        seedSmooth(r)
        smoothActive = false
        if !wasRunning || previousWindowIndex != r.windowIndex || abs(previousVisualRow - smoothVisualRow) > 0.01 {
            cancelSpring()
            springTarget = smoothVisualRow
        }
        if isScrollDebug {
            FileHandle.standardError.write("DBGWHEEL win=\(r.windowIndex) previousWindowIndex=\(previousWindowIndex) lines=\(smoothVisualRow) prev=\(previousVisualRow) max=\(smoothMax) target=\(springTarget) running=\(wasRunning) sinceStep=\(CACurrentMediaTime() - springLastStep)\n".data(using: .utf8)!)
        }
        // One line per unit of line-based delta (positive = up). The core's
        // old path forced 3 lines a notch; this honors the OS granularity.
        var t = springTarget - event.scrollingDeltaY
        if t < 0 { t = 0 }
        if t > CGFloat(smoothMax) { t = CGFloat(smoothMax) }
        easeTo(t)
    }

    /// Continuous trackpad scroll of the focused editor: track the gesture
    /// 1:1 in fractional visual rows, push the absolute visual-row position
    /// into the core, and spring back from any rubber-band overshoot at the
    /// end. Works for wrapped and non-wrapped editors — the core resolves the
    /// visual-row coordinate to a buffer-line + sub-row anchor.
    private func smoothScroll(_ event: NSEvent, region r: SmoothRegion) {
        // A fresh finger-down pre-empts any in-flight rubber-band release.
        if event.phase == .began { smoothReleasing = false }
        // Once a release is latched, swallow the whole momentum tail — letting
        // any of it through would re-seed past the edge and bounce again. The
        // latch is held until the inertia stream ends (or a new gesture), NOT
        // until the spring settles, since the spring finishes long before
        // momentum decays.
        if smoothReleasing {
            if event.momentumPhase == .ended { smoothReleasing = false }
            return
        }
        cancelSpring()
        if event.phase == .began || !smoothActive {
            seedSmooth(r)   // once per gesture
            smoothActive = true
        }
        // Positive scrollingDeltaY scrolls up (toward the top), matching the
        // legacy notch path's button-4/5 sign convention.
        smoothVisualRow -= event.scrollingDeltaY / CELL_H
        // Bound the raw overshoot (see `smoothOvershootCap`) so a hard flick's
        // momentum can't strand the spring-back behind a long flat dwell.
        let maxV = CGFloat(smoothMax)
        if smoothVisualRow < -smoothOvershootCap {
            smoothVisualRow = -smoothOvershootCap
        } else if smoothVisualRow > maxV + smoothOvershootCap {
            smoothVisualRow = maxV + smoothOvershootCap
        }
        applySmooth()
        // Bounce back the moment fingers are up (post-lift *or* momentum) and
        // we're past an edge — don't wait for momentum to fully decay. Latch
        // `smoothReleasing` so the remaining momentum tail can't re-pin us.
        let dragging = event.phase == .began || event.phase == .changed
        if !dragging && (smoothVisualRow < 0 || smoothVisualRow > maxV) {
            smoothActive = false
            smoothReleasing = true
            easeTo(smoothVisualRow < 0 ? 0 : maxV, speed: 0.45)
        } else if event.phase == .ended || event.phase == .cancelled
            || event.momentumPhase == .ended {
            // In range at gesture end: rest at the sub-line offset.
            smoothActive = false
        }
    }

    /// Discrete notch scrolling — the original behavior. Each emitted notch
    /// scrolls 3 lines in the core (editor.mojo). Precise deltas are
    /// integrated and emitted one notch per ~2 cell-rows of travel so speed
    /// tracks the gesture; legacy wheels report line detents (one per click).
    private func legacyNotchScroll(_ event: NSEvent) {
        // Drop the fractional carry at the start of a fresh gesture so
        // leftover momentum from a previous flick can't bleed into this one.
        if event.phase == .began { scrollAccumulatorY = 0 }
        let dy = event.scrollingDeltaY
        if dy == 0 { return }
        let perNotch: CGFloat = event.hasPreciseScrollingDeltas ? CELL_H * 2 : 1
        scrollAccumulatorY += dy
        // One trackpad event carries enough delta for several notches, and a
        // flick's momentum keeps them coming at the display rate. Each notch
        // used to go through the full `sendMouse` tail — cursor-shape query
        // plus `detectChange`, which lays out and hashes the entire surface at
        // ~5 ms a call with an editor open. A big swipe therefore asked for
        // tens of full layouts per event, arriving every 8-16 ms: the app
        // couldn't keep up, the event queue backed up, and a core pegged
        // while it drained long after the fingers were off the glass. The
        // notches go in quiet and the surface is settled once, here.
        var sent = 0
        while abs(scrollAccumulatorY) >= perNotch {
            let up = scrollAccumulatorY > 0
            sendMouse(event, button: up ? 4 : 5, pressed: 1, motion: 0, quiet: true)
            scrollAccumulatorY += up ? -perNotch : perNotch
            sent += 1
        }
        if sent == 0 { return }
        // Content moved under a stationary pointer, so the hover shape can
        // have changed even though the position didn't.
        let point = convert(event.locationInWindow, from: nil)
        applyCursorShape(pointerShapeSurface(Int64(max(0, point.x) / CELL_W),
                                             Int64(max(0, point.y) / CELL_H),
                                             cols(), rows()))
        if detectChange() { needsDisplay = true }
    }

    /// Horizontal scroll of the *focused* editor (not the pointer's window —
    /// matches the vertical smooth-scroll target). `delta > 0` (content/finger
    /// moving right) scrolls the view left; `delta < 0` scrolls right, matching
    /// AppKit's scroll-axis sign. A precise device integrates pixels into whole
    /// columns (1 column per cell-width of travel); a legacy wheel moves a few
    /// columns per line detent.
    private func horizontalScroll(_ event: NSEvent, delta: CGFloat) {
        if event.phase == .began { scrollAccumulatorX = 0 }
        var cols = 0
        if event.hasPreciseScrollingDeltas {
            scrollAccumulatorX += delta
            let perCol = max(1, CELL_W)
            while abs(scrollAccumulatorX) >= perCol {
                cols += scrollAccumulatorX > 0 ? -1 : 1   // delta>0 → scroll left
                scrollAccumulatorX += scrollAccumulatorX > 0 ? -perCol : perCol
            }
        } else {
            // Legacy wheel: each line detent is ~3 columns, like the 3-line
            // vertical notch.
            cols = delta > 0 ? -3 : 3
        }
        if cols == 0 { return }
        // Over the in-grid tab bar the swipe scrolls the tabs, not the editor.
        let point = convert(event.locationInWindow, from: nil)
        if surface == .main, tk_desktop_tab_bar_hscroll(handle, Int64(cols),
                                      Int64(max(0, point.x) / CELL_W), Int64(max(0, point.y) / CELL_H),
                                      Int64(self.cols()), Int64(rows())) != 0 {
            needsDisplay = true
            return
        }
        if tk_desktop_hscroll_by(handle, Int64(cols),
                                 Int64(self.cols()), Int64(rows())) != 0 {
            needsDisplay = true
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for ta in trackingAreas { removeTrackingArea(ta) }
        addTrackingArea(NSTrackingArea(rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .inVisibleRect], owner: self))
    }

    // --- Drag-and-drop -----------------------------------------------------
    // Dropping file(s) inserts their path(s) where they land. Over a *terminal
    // pane* the paths go in shell-escaped, as a bracketed paste — the gesture a
    // terminal emulator supports, so a shell / Claude session receives them as
    // if typed. Over an *editor body* a small menu offers full path / filename
    // / project-relative path, and the chosen form is inserted verbatim at the
    // drop point. The Mojo core owns the hit-test (tk_desktop_surface_drop_target); the
    // host just routes by its answer. Settings windows don't accept drops.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.useCompactBackingStores()
        if window != nil && (surface == .main || surface == .panels) {
            registerForDraggedTypes([.fileURL])
        }
    }

    /// Drop cell under the drag/drop location, mapped the same way as sendMouse.
    private func dropCell(_ sender: NSDraggingInfo) -> (Int64, Int64) {
        let point = convert(sender.draggingLocation, from: nil)
        return (Int64(max(0, point.x) / CELL_W), Int64(max(0, point.y) / CELL_H))
    }

    private func droppedURLs(_ sender: NSDraggingInfo) -> [URL] {
        return (sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    /// 0 = nothing droppable, 1 = terminal pane, 2 = editor body.
    private func dropTargetSurface(_ col: Int64, _ row: Int64) -> Int32 {
        if surface == .frame { return 0 }
        return tk_desktop_surface_drop_target(handle, surface.code, col, row,
                                              Int64(cols()), Int64(rows()))
    }

    // Show the copy cursor only over a real target (terminal pane or editor) so
    // dragging over the file tree / chrome reads as "no drop", not a false +.
    private func dragOperation(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard handle != 0, !droppedURLs(sender).isEmpty else { return [] }
        let (col, row) = dropCell(sender)
        return dropTargetSurface(col, row) != 0 ? .copy : []
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        return dragOperation(sender)
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        return dragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard handle != 0 else { return false }
        let urls = droppedURLs(sender)
        guard !urls.isEmpty else { return false }
        let (col, row) = dropCell(sender)
        let consumed: Bool
        switch dropTargetSurface(col, row) {
        case 1:  consumed = dropOnTerminal(urls, col, row)
        case 2:  consumed = dropOnEditor(urls, col, row, at: sender.draggingLocation)
        default: return false
        }
        guard consumed else { return false }
        redraw()
        return true
    }

    /// Terminal pane: hand the raw paths to the core, which shell-escapes and
    /// pastes them (full path, the terminal drag convention — no menu).
    private func dropOnTerminal(_ urls: [URL], _ col: Int64, _ row: Int64) -> Bool {
        let paths = urls.map { $0.path }.joined(separator: "\n")
        if surface == .frame { return false }
        let r = withUTF8Arg(paths) { ptr, len -> Int32 in
            tk_desktop_surface_drop_paths(handle, surface.code, col, row, ptr, len,
                                          Int64(cols()), Int64(rows()))
        }
        return r != 0
    }

    // The editor format-choice menu: dropChoice is stamped by the menu action
    // (which fires synchronously inside NSMenu.popUp) and read back after.
    private var dropChoice: Int32 = -1
    @objc private func chooseDropFormat(_ sender: NSMenuItem) { dropChoice = Int32(sender.tag) }

    /// Pop the path-format menu at `point` (view coords) and return the chosen
    /// tag (0 = full path, 1 = filename, 2 = project-relative) or -1 if the
    /// user dismissed it. popUp is modal, so chooseDropFormat has fired by the
    /// time it returns. Shared by drag-drop and file-paste into editors.
    private func choosePathFormat(at point: NSPoint) -> Int32 {
        let menu = NSMenu()
        for (title, tag) in [("Insert full path", 0), ("Insert filename", 1)] {
            let mi = NSMenuItem(title: title, action: #selector(chooseDropFormat(_:)), keyEquivalent: "")
            mi.target = self; mi.tag = tag; menu.addItem(mi)
        }
        // Relative path only makes sense with a project open; otherwise it
        // would just duplicate "full path".
        if project != nil {
            let mi = NSMenuItem(title: "Insert path relative to project",
                                action: #selector(chooseDropFormat(_:)), keyEquivalent: "")
            mi.target = self; mi.tag = 2; menu.addItem(mi)
        }
        dropChoice = -1
        menu.popUp(positioning: nil, at: point, in: self)
        return dropChoice
    }

    /// Editor body: pick a format and insert the result verbatim at the drop
    /// point (the core moves the caret there first).
    private func dropOnEditor(_ urls: [URL], _ col: Int64, _ row: Int64,
                              at location: NSPoint) -> Bool {
        let format = choosePathFormat(at: convert(location, from: nil))
        guard format >= 0 else { return false }   // dismissed without choosing
        let text = urls.map { formatPath($0, format) }.joined(separator: " ")
        let r = withUTF8Arg(text) { ptr, len in
            tk_desktop_insert_text(handle, col, row, ptr, len,
                                   Int64(cols()), Int64(rows()))
        }
        return r != 0
    }

    /// Cmd+V / Edit▸Paste of file(s) on the clipboard (e.g. copied in Finder):
    /// offer the same format menu as a drop and insert the chosen form at the
    /// caret. Returns true when it handled the paste (including a cancelled
    /// menu); false to let the normal text paste proceed — no file on the
    /// clipboard, or the focus isn't an editor.
    func pasteFilesWithMenu() -> Bool {
        guard surface == .main, handle != 0,
              tk_desktop_paste_target_is_editor(handle) != 0 else { return false }
        guard let urls = NSPasteboard.general.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return false }
        // No caret rect is exposed, so anchor the menu at the pointer.
        let anchor: NSPoint = window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) }
            ?? NSPoint(x: bounds.midX, y: bounds.midY)
        let format = choosePathFormat(at: anchor)
        guard format >= 0 else { return true }   // cancelled — swallow, don't text-paste
        let text = urls.map { formatPath($0, format) }.joined(separator: " ")
        _ = withUTF8Arg(text) { ptr, len in tk_desktop_paste_text(handle, ptr, len) }
        redraw()
        return true
    }

    /// Normal text paste (Cmd+V / Edit▸Paste): read the pasteboard as a string
    /// and normalize to NFC before handing it to the core. macOS routinely
    /// stores text decomposed (e.g. "a" + U+030A combining ring for "å"); the
    /// bitmap font has no glyph for a lone combining mark, so an unnormalized
    /// paste renders as "?". `precomposedStringWithCanonicalMapping` is
    /// Foundation's complete, correct NFC. Returns true when the core consumed
    /// the paste; false (no string on the pasteboard / nothing focused) lets
    /// the caller fall back to the in-core clipboard path.
    func pasteTextNormalized() -> Bool {
        guard handle != 0,
              let s = NSPasteboard.general.string(forType: .string) else { return false }
        let text = s.precomposedStringWithCanonicalMapping
        let consumed = withUTF8Arg(text) { ptr, len in
            tk_desktop_paste_clipboard_text(handle, ptr, len)
        }
        return consumed != 0
    }

    private func formatPath(_ url: URL, _ format: Int32) -> String {
        switch format {
        case 1: return url.lastPathComponent
        case 2:
            if let p = project {
                let base = p.hasSuffix("/") ? p : p + "/"
                if url.path.hasPrefix(base) { return String(url.path.dropFirst(base.count)) }
            }
            return url.path   // no project, or file outside it → full path
        default: return url.path
        }
    }

    // AppKit may only invalidate the newly-exposed strip during a live resize,
    // leaving the rest of the view with stale (stretched) content. Force a
    // full redraw on every size change so the Desktop reflows live.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    func handleAction(_ code: Int32) {
        // Actions from the panel surface route to the project window's view so
        // an open-file (etc.) lands there, not in the panel window.
        AppController.shared?.handleAction(code, view: mainPeer ?? self)
        // The input may have closed the dialog this window shows: hide the
        // window now, before it draws the core's just-closed blank surface
        // (a flash of light gray) for a frame.
        if surface == .dialog || surface == .settings, let main = mainPeer {
            AppController.shared?.syncDialogWindows(main)
        } else if surface == .git, let main = mainPeer, main.handle != 0 {
            _ = AppController.shared?.pollGit(main)
        }
    }

    func capturePNG(to path: String) {
        // Render the grab into an explicitly hi-DPI bitmap rather than
        // `bitmapImageRepForCachingDisplay`, whose 1× point-resolution grab
        // leaves the 8×16 pixel font soft once a viewer scales the PNG. We
        // allocate `scale`× the pixels (2× by default; TK_CAPTURE_SCALE
        // overrides), then drive the normal `draw(_:)` through a CTM scaled +
        // flipped to match the view — so the no-AA pixel font lands on integer
        // pixel boundaries and each glyph pixel becomes a crisp scale×scale block.
        let scale = max(1, Int(ProcessInfo.processInfo.environment["TK_CAPTURE_SCALE"]
                                ?? "2") ?? 2)
        let pixelWidth = Int((bounds.width * CGFloat(scale)).rounded())
        let pixelHeight = Int((bounds.height * CGFloat(scale)).rounded())
        guard pixelWidth > 0, pixelHeight > 0,
              let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: pixelWidth, pixelsHigh: pixelHeight,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0),
              let base = NSGraphicsContext(bitmapImageRep: rep) else { return }
        // 1 unit == 1 pixel in the rep's context; our CTM does points→pixels.
        rep.size = NSSize(width: pixelWidth, height: pixelHeight)
        let cgContext = base.cgContext
        cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))   // points → pixels
        cgContext.translateBy(x: 0, y: bounds.height)             // flip y to match
        cgContext.scaleBy(x: 1, y: -1)                            // the flipped view
        // Wrap the y-flipped CG context as a *flipped* NSGraphicsContext so
        // NSString.draw() lays glyphs out right-side-up (text honors the NS
        // context's flippedness, not just the raw CTM).
        let graphics = NSGraphicsContext(cgContext: cgContext, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        draw(bounds)
        graphics.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }
}

// Text-input client conformance exists solely so the macOS emoji palette /
// Character Viewer have a valid client to deliver into — without it the palette
// targets nothing and a double-clicked emoji is silently dropped. Regular keys
// keep flowing through keyDown directly (we never call interpretKeyEvents), so
// there's no double-insertion. We don't implement marked-text/IME composition;
// the stubs report "no marked text" so AppKit treats every insertText as final.
extension CellView: NSTextInputClient {
    func insertText(_ string: Any, replacementRange: NSRange) {
        if let attr = string as? NSAttributedString { insertScalars(attr.string) }
        else if let s = string as? String { insertScalars(s) }
    }
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {}
    func unmarkText() {}
    func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    func markedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    func hasMarkedText() -> Bool { false }
    func attributedSubstring(forProposedRange range: NSRange,
                             actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func firstRect(forCharacterRange range: NSRange,
                   actualRange: NSRangePointer?) -> NSRect {
        // Best-effort caret anchor for any IME candidate window; the emoji
        // palette positions itself and ignores this.
        guard let window else { return .zero }
        return window.convertToScreen(convert(NSRect(x: 0, y: 0, width: 1, height: CELL_H),
                                           to: nil))
    }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }
}

// NSWindow that honors a programmatically-restored frame verbatim, even on a
// secondary display. AppKit's default `constrainFrameRect(_:to:)` keeps the
// title bar on the "current" screen, which yanks a window saved on a secondary
// monitor back onto the primary one as it's positioned/ordered at launch. The
// floating-panels window is always placed from saved per-display-config
// geometry that's been visibility-checked against the attached screens
// (`frameIsVisible`), so the constraint only does harm here — opt out of it.
final class UnconstrainedWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        return frameRect
    }
    // Borderless in the Mac OS 9 look (its frame is a `PlatinumMainFrame`),
    // where a window neither becomes key nor main on its own.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// MARK: - App controller: windows + Mojo desktops + render timer

/// One sub-grid of a frame as laid out: `tk_desktop_sub_grid_info`'s
/// `[slot, x, y, w, h, cols, rows]` and its `n` packed cells.
final class SubGridFrame {
    var info = [Int32](repeating: 0, count: 7)
    var buf = UnsafeMutablePointer<UInt32>.allocate(capacity: CELL_WORDS)
    var cells = 1
    var n = 0
    deinit { buf.deallocate() }
}

/// What the host lays over or beside one `CellView` in its look — sheets,
/// frames, bars, overlays — kept together so the view's window closing
/// drops it in one go (`AppController.dropOverlays`). Fields are per look;
/// most are nil at any time.
final class ViewChrome {

    /// macOS-style UI: the native sheet showing the view's core dialog (see
    /// the "native dialogs" extension at the bottom of the file).
    var nativeSheet: NSWindow?
    /// macOS-style UI: the native tab strip (a titlebar accessory).
    var tabStrip: (accessory: NSTitlebarAccessoryViewController, strip: TabStripView)?
    /// macOS-style UI with View ▸ Projects as Tabs: the project tab strip,
    /// a titlebar accessory over the file tabs (docs/project-tabs.md).
    var projectStrip: (accessory: NSTitlebarAccessoryViewController, strip: TabStripView)?
    /// Mac OS 9 look: the Platinum frame (with its tab strip) and the
    /// editor's scroll bar; a floating-panels window's frame.
    var platinumFrame: PlatinumMainFrame?
    var platinumScroller: PlatinumScroller?
    var platinumPanelFrame: PlatinumMainFrame?
    /// Turbo Vision look: the frame, and the dialog window (pickers, …);
    /// a floating-panels window's shadow, there while the window is
    /// borderless (its frame is the core's cells, `pollTVPanelChrome`).
    var tvFrame: TVMainFrame?
    var tvDialog: TVDialogWindow?
    var tvPanelShadow: RetroShadow?
    /// macOS-style UI: the NSMenu standing in for a core popup.
    var popup: PopupMenu?
    /// The git view's window, in each look.
    var gitSurface: GitSurface?
    /// macOS-style UI: the find bar (a titlebar accessory), and the native
    /// file tree laid over the tree cells.
    var findBar: (accessory: NSTitlebarAccessoryViewController, bar: FindBar)?
    var tree: FileTreeOverlay?
    /// Declarative dialogs (ui_tree.mojo) projected natively, as sheets…
    var declarative: [DeclarativeSurface]?
    /// …and Settings in its own window, with what it opened as sheets on it.
    var declarativeWindows: [DeclarativeSurface]?
    /// Mac OS 9 look: the confirm, prompts and choices shown as a Platinum
    /// alert; Find / Replace as a Platinum window, and what's in its fields
    /// and checkboxes (kept across reopenings).
    var platinumAlert: PlatinumDialog?
    var platinumFind: PlatinumDialog?
    var platinumFindValues: [String: String]?
    /// macOS-style UI: Git history and the on-disk-change merge as sheets;
    /// review mode's picker sheet, and the native bar laid over the toolbar
    /// row while reviewing.
    var historySheet: HistoryController?
    var mergeSheet: MergeController?
    var reviewPicker: ReviewPickerController?
    var reviewBar: ReviewBar?
    /// macOS-style UI: native headers over the docked tool panes, keyed
    /// "kind:index"; the debug pane's native tables; an overlay scroller on
    /// the focused editor.
    var paneHeaders: [String: PaneHeaderView]?
    var debugInspector: DebugInspectOverlay?
    var scroller: EditorScroller?
    /// The fading outlines around the panes a ping came from, keyed
    /// "look:kind:index" (`pollAttentionFlashes`).
    var attentionFlashes: [String: AttentionFlashView]?
    /// Framework chrome drawn in the look (`tk_desktop_host_items`), keyed
    /// "look:kind:index" (`pollHostItems`).
    var hostItems: [String: HostItemView]?
    /// Test results views drawn natively, keyed "look:tag".
    var testHosts: [String: TestResultsHost]?
    /// Tool panes' declarative bodies (`HOST_UI`), keyed "look:tag".
    var paneUIs: [String: PaneUIHost]?
    /// Claude chats' bodies (`HOST_CHAT`), keyed "look:dir".
    var chats: [String: ChatHost]?
    /// The last `tk_desktop_ui` payload, and whether reconciling it left
    /// every dialog it lists up (else a level waits on a busy window and
    /// the next poll has to retry even when the payload is the same).
    var uiData: Data?
    var uiSettled = false
    /// The last `tk_desktop_review` payload, decoded.
    var reviewData: Data?
    var reviewState: [String: Any]?

    /// The field's value, cleared.
    func take<T>(_ field: ReferenceWritableKeyPath<ViewChrome, T?>) -> T? {
        let v = self[keyPath: field]
        self[keyPath: field] = nil
        return v
    }

    /// Take down what has to be dismissed rather than just dropped.
    func close() {
        platinumFrame?.retroShadow?.detach()
        platinumPanelFrame?.retroShadow?.detach()
        tvFrame?.retroShadow?.detach()
        tvPanelShadow?.detach()
        tvDialog?.dismiss()
        gitSurface?.dismiss()
        MainActor.assumeIsolated { for chat in (chats ?? [:]).values { chat.remove() } }
        chats = nil
        for controller in (declarativeWindows ?? []).reversed() { controller.dismiss() }
        for controller in (declarative ?? []).reversed() { controller.dismiss() }
        platinumAlert?.dismiss()
        platinumFind?.dismiss()
    }
}

final class AppController: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    static var shared: AppController?
    var windows: [NSWindow] = []
    var views: [CellView] = []
    var timer: Timer?
    var persistSession = false   // off for one-off file opens, on for sessions/projects
    var isTerminating = false    // suppress per-window session saves during quit
    // Filesystem paths handed to us via application(_:open:) — Dock
    // drag-and-drop and "Open With". They can arrive before launch
    // finishes (delegate is wired before app.run()), so we buffer them
    // here and either drain them or use them in place of session restore
    // once applicationDidFinishLaunching runs. `didFinishLaunchingDone`
    // flips true at the end of launch so later drops open immediately.
    private var pendingOpenPaths: [String] = []
    // turbokod://open?file=X&line=N URLs that arrived before launch
    // finished (e.g. a click on a link is what cold-launched the app).
    // Unlike dropped paths, these do NOT suppress session restore — we
    // want the restored project windows to exist so the URL's file can
    // route into the right one. Drained after restore in didFinishLaunching.
    private var pendingOpenURLs: [URL] = []
    private var didFinishLaunchingDone = false
    /// The focused file offered to the phone (`Handoff`), and what it says.
    private var handoffActivity: NSUserActivity?
    private var handoffShown: (path: String, row: Int)?
    private var handoffBuf = [UInt8](repeating: 0, count: 4096)
    private let claudePush = ClaudePush()
    // Debouncer for windowDidResize/windowDidMove — AppKit fires these every
    // frame during a live resize; debouncing keeps us from rewriting the
    // per-project JSON hundreds of times per drag. Keyed by NSWindow identity
    // so two windows resized simultaneously don't share a timer.
    private var frameSaveTimers: [ObjectIdentifier: Timer] = [:]
    // Floating panels: the separate tool-panel window for a project window,
    // keyed by ObjectIdentifier(mainView). Its CellView is `.panels` and
    // shares the main view's Desktop handle. Absent ⇒ panels are docked.
    // See docs/floating-panels.md.
    private var panels: [ObjectIdentifier: (window: NSWindow, view: CellView)] = [:]
    // Desktop views that render in their own native window (Settings),
    // one per project window per surface, keyed by the
    // main view like `panels`. Opened/closed by polling the surface's active
    // flag each tick — the Mojo side opens them via a menu action and closes
    // them via Esc / their Close button, so the host can't know without asking.
    private struct DialogSurface {
        let surface: CellSurface
        let title: String
        let cols: CGFloat, rows: CGFloat   // default size, in cells
        let isActive: (Int64) -> Int32
        let close: (Int64) -> Void
    }
    private let dialogSurfaces: [DialogSurface] = [
        // Sized for the settings layout (left rail + right pane) without
        // dwarfing the editor behind it — the whole point of the separate
        // window is watching a theme change retint the workspace live.
        DialogSurface(surface: .settings, title: "Settings", cols: 110, rows: 34,
                      isActive: tk_desktop_settings_active,
                      close: tk_desktop_settings_close),
    ]
    private var dialogWins: [CellSurface: [ObjectIdentifier: (window: NSWindow, view: CellView)]] = [:]
    /// The Turbo Vision look's drop shadow under a Settings window, by window.
    private var tvSettingsShadows: [ObjectIdentifier: RetroShadow] = [:]
    /// What each view has laid over or beside it in its look (`ViewChrome`),
    /// by `ObjectIdentifier(view)`.
    var chromes: [ObjectIdentifier: ViewChrome] = [:]
    func chrome(_ id: ObjectIdentifier) -> ViewChrome {
        if let c = chromes[id] { return c }
        let c = ViewChrome()
        chromes[id] = c
        return c
    }
    var scratchBuffer = [UInt8](repeating: 0, count: 4096)
    var tabsBuf = [UInt8](repeating: 0, count: 4096)
    var projectTabsBuf = [UInt8](repeating: 0, count: 4096)
    /// Projects as tabs: whether the last tick had the mode on, and the
    /// tick each project window was last key in — which one comes forward
    /// when the one on screen closes.
    var projectTabsWasOn = false
    var lastKeyTick: [ObjectIdentifier: Int] = [:]
    var tvDialogBuf = [UInt8](repeating: 0, count: 1024)
    var frameInfoBuf = [UInt8](repeating: 0, count: 1024)
    var welcome: WelcomeController?
    var treeBuf = [UInt8](repeating: 0, count: 1 << 16)
    var debugInspectBuf = [UInt8](repeating: 0, count: 1 << 16)
    // Menu mirror: the snapshot from Mojo's menu_bar, hashed so we only
    // rebuild NSMenu when something actually changed (focus/visibility/
    // checkmark/edit-extras flips). `menuTracking` is set while AppKit is
    // displaying an open NSMenu — pausing rebuilds then so the dropdown
    // doesn't get yanked out from under the user mid-click.
    private var menuBuf: [UInt8] = [UInt8](repeating: 0, count: 8192)
    private var lastMenuHash: UInt64 = 0
    private var menuTracking = false
    // Idle backoff for the redraw timer. With no cursor blink, a still Desktop
    // needs no repaint at all, so once frames have been identical for ~1 s we
    // poll at ~10 Hz, and from ~5 s on at ~4 Hz, instead of 20 Hz (the tiers
    // are in the timer body). Any visible change resets `idleTicks` to 0 →
    // full rate.
    private var idleTicks = 0
    private var tickSeq = 0
    // The Dock badge: pings (a Claude session in a terminal pane finishing
    // its turn, the debugger hitting a stop) the user hasn't seen yet,
    // summed over the project Desktops. A ping is seen once its project's
    // window (main or floating panels) is key in the active app — at once
    // if it already was, else when the user switches to it, which also
    // outlines the pane it came from (`attentionWindowBecameKey`). So
    // activating the app on another project leaves the badge up.
    private var attentionBadge = 0

    private func drainAttention() {
        var fresh = 0, unseen = 0
        let key = NSApp.isActive ? NSApp.keyWindow : nil
        for v in views where v.handle != 0 {
            fresh += Int(tk_desktop_take_attention(v.handle))
            if let key, isProjectWindow(key, of: v) {
                tk_desktop_attention_seen(v.handle, 0)
            }
            unseen += Int(tk_desktop_attention_unseen(v.handle))
        }
        if fresh > 0 && !NSApp.isActive {
            NSApp.requestUserAttention(.informationalRequest)
        }
        if unseen != attentionBadge {
            attentionBadge = unseen
            NSApp.dockTile.badgeLabel = unseen > 0 ? String(unseen) : nil
        }
    }

    /// `w` became key: if it's a project's floating-panels window, send
    /// the *other* projects' windows that are in front of its project's
    /// window to just behind that window, so the panels aren't seen over
    /// another project's code. The project's own window is never moved:
    /// raising it would bring it over other applications' windows, which
    /// focusing a panel has no business doing.
    private func sendOtherProjectsBehind(panels w: NSWindow) {
        guard let entry = panels.first(where: { $0.value.window === w }),
              let main = mainViewByObjectId(entry.key)?.window else { return }
        // Front to back, the windows on screen in this space; a project
        // window that's hidden, minimized or in another space isn't there.
        let order = (NSWindow.windowNumbers(options: []) ?? []).map { $0.intValue }
        guard let at = order.firstIndex(of: main.windowNumber) else { return }
        let others = windows.filter { $0 !== main && !$0.styleMask.contains(.fullScreen) }
        // Back to front, each to directly under `main`, which keeps their
        // order among themselves.
        for n in order[..<at].reversed() {
            guard let other = others.first(where: { $0.windowNumber == n }) else { continue }
            other.order(.below, relativeTo: main.windowNumber)
        }
    }

    /// Whether `w` is one of `v`'s project's windows: its own, or its
    /// floating tool panels'.
    private func isProjectWindow(_ window: NSWindow, of view: CellView) -> Bool {
        window === view.window || window === panels[ObjectIdentifier(view)]?.window
    }

    /// A window became key: if it's a project's, the user is now looking at
    /// that project, so its unseen pings are seen — each with an outline
    /// around its pane that fades out over a second.
    private func attentionWindowBecameKey(_ window: NSWindow) {
        for v in views where v.handle != 0 && isProjectWindow(window, of: v) {
            guard tk_desktop_attention_unseen(v.handle) > 0 else { continue }
            tk_desktop_attention_seen(v.handle, 1)
            idleTicks = 0   // full rate while the outline fades
            v.redraw()
            if let panelView = panels[ObjectIdentifier(v)]?.view {
                panelView.redraw()
            }
        }
        drainAttention()
    }

    /// Lay (or lift) the attention outlines the core reports over `v`'s
    /// panes, in the macOS and Mac OS 9 looks (the Turbo Vision look's are
    /// in its cells).
    func pollAttentionFlashes(_ view: CellView, panels: Bool = false) -> Bool {
        let id = ObjectIdentifier(view)
        let cols = Int64(view.cols()), rows = Int64(view.rows())
        let data = readCoreData(&scratchBuffer, {
            tk_desktop_attention_flashes(view.handle, panels ? 1 : 0, cols, rows, $0, $1)
        })
        let list = jsonList(data)
        var current = chromes[id]?.attentionFlashes ?? [:]
        if list.isEmpty && current.isEmpty { return false }
        let platinum = tk_desktop_platinum_ui(view.handle) != 0
        _ = reconcileViews(&current, list, key: { paneKey($0, platinum) }, make: { _ in
            let f = AttentionFlashView(platinum: platinum)
            view.addSubview(f, positioned: .above, relativeTo: nil)
            return f
        }, update: { f, p in f.update(p); return true }, remove: { $0.removeFromSuperview() })
        chrome(id).attentionFlashes = current
        // Keep the timer at full rate until the core retires the outline.
        return true
    }

    /// Nudge the redraw timer out of deep idle on activity that doesn't
    /// itself trigger a redraw — notably bare mouse motion.
    ///
    /// It deliberately does NOT force full 20 Hz. Profiling showed that
    /// pinning 20 Hz during continuous mouse movement spent ~6% of a core
    /// laying out + hashing the whole Desktop every tick purely to detect
    /// change — and `draw` almost never fired, i.e. the frame rarely
    /// actually changed. Hover hints are dwell-based and don't need 20 Hz,
    /// and the cursor *shape* is set synchronously in `sendMouse`, not by
    /// this timer. So we clamp into the medium (~10 Hz) tier: prompt enough
    /// for hover, half the repaint cost. A frame that genuinely changes
    /// still resets `idleTicks` to 0 (full rate) via the timer body below.
    func noteActivity() { if idleTicks > 30 { idleTicks = 30 } }

    // Pty output wake. The redraw timer alone showed a child's output on its
    // next tick — up to 50 ms late at full rate, 250 ms from idle — which is
    // what a full-screen program scrolled with the wheel (every step a round
    // trip through the child) or an echoed keystroke waited out. The core
    // now says when a pty turns readable and the owning window is ticked
    // right then, at most once per `ptyFrame`; the timer still does
    // everything else. A child that keeps writing faster than a tick drains
    // (`cat` of a big file) is paced at the timer's own rate, as before:
    // `ptyBehind` counts the ticks in a row that left output unread, and a
    // redraw arriving in two pieces must not count as a flood.
    private static let ptyFrame: CFTimeInterval = 1.0 / 60.0
    private static let ptyFloodFrame: CFTimeInterval = 0.05
    private static let ptyFloodTicks = 12
    private var ptyPolledAt: CFTimeInterval = 0
    private var ptyPollQueued = false
    private var ptyBehind = 0

    /// A remote client asked something: answer from every window's Desktop,
    /// ordered-out task windows included (docs/remote.md).
    func remoteWake() {
        // The windows' Desktops, then the menu bar's: with no window open
        // it still answers what the Project menu lists.
        var handles = views.map { $0.handle }.filter { $0 != 0 }
        if chromeDesktop != 0 { handles.append(chromeDesktop) }
        handles.withUnsafeBufferPointer { buf in
            _ = tk_remote_poll(Int64(Int(bitPattern: buf.baseAddress)), Int64(buf.count))
        }
        // Projects a client asked to open, as `tk <path>` opens them.
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = buf.withUnsafeMutableBufferPointer { tk_remote_take_open($0.baseAddress, 4096) }
            if n < 0 { break }
            openDroppedPath(String(decoding: buf[0..<Int(n)], as: UTF8.self))
        }
        // Projects a client asked to close, as their close boxes close them:
        // the ones out of sight first, so the one on screen hands its frame
        // to a window that's staying (as `closeProjectTab` does).
        var closing: [CellView] = []
        while true {
            let n = buf.withUnsafeMutableBufferPointer { tk_remote_take_close($0.baseAddress, 4096) }
            if n < 0 { break }
            if let view = viewForTask(String(decoding: buf[0..<Int(n)], as: UTF8.self)),
               !closing.contains(where: { $0 === view }) {
                closing.append(view)
            }
        }
        for view in closing.filter({ isHiddenTask($0) }) + closing.filter({ !isHiddenTask($0) }) {
            if let window = view.window { _ = windowShouldClose(window) }
        }
    }

    /// A pty has output (main queue, from the wake callback), or the last
    /// tick left some behind.
    func ptyWake() {
        if ptyPollQueued { return }
        let frame = ptyBehind >= Self.ptyFloodTicks ? Self.ptyFloodFrame : Self.ptyFrame
        let wait = ptyPolledAt + frame - CACurrentMediaTime()
        if wait <= 0 { ptyPoll(); return }
        ptyPollQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            self?.ptyPollQueued = false
            self?.ptyPoll()
        }
    }

    private func ptyPoll() {
        // Ack before draining, so output arriving mid-tick wakes us again.
        tk_pty_wake_ack()
        ptyPolledAt = CACurrentMediaTime()
        var more = false
        if !NSApp.isHidden {
            for v in views where v.handle != 0 && tk_desktop_pty_pending(v.handle) != 0 {
                let pair = panels[ObjectIdentifier(v)]
                let shown = Self.paintable(v.window)
                let panelShown = Self.paintable(pair?.window)
                // A buried window's output waits for the timer's bare tick:
                // nothing to show, and that cadence is the idle CPU budget.
                if !shown && !panelShown { continue }
                if shown {
                    if v.pollFrame() { v.needsDisplay = true; idleTicks = 0 }
                } else {
                    v.tickOnly()
                }
                // Floating panels share the Desktop the main view just ticked.
                if panelShown, let panelView = pair?.view, panelView.pollFrame() {
                    panelView.needsDisplay = true; idleTicks = 0
                }
                if tk_desktop_pty_pending(v.handle) != 0 { more = true }
            }
        }
        ptyBehind = more ? ptyBehind + 1 : 0
        // Edge-triggered: bytes a tick left behind raise no wake of their own.
        if more { ptyWake() }
    }

    // Frame-sliced work in the core (`tk_desktop_busy`): a big file's syntax
    // coloring past the first screen, mostly. Each frame does about 10 ms
    // of it, so the frames are run back to back — with a gap for input —
    // rather than at the timer's 20 Hz, where a second of work took five.
    private static let busyGap: CFTimeInterval = 0.004
    private var busyPollQueued = false

    func busyWake() {
        if busyPollQueued { return }
        busyPollQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.busyGap) { [weak self] in
            guard let self else { return }
            self.busyPollQueued = false
            if NSApp.isHidden { return }
            var more = false
            for v in self.views where v.handle != 0 && tk_desktop_busy(v.handle) != 0 {
                // A buried window's work waits until it can be seen.
                guard Self.paintable(v.window) else { continue }
                if v.pollFrame() { v.needsDisplay = true }
                self.idleTicks = 0
                if tk_desktop_busy(v.handle) != 0 { more = true }
            }
            if more { self.busyWake() }
        }
    }

    private static func paintable(_ w: NSWindow?) -> Bool {
        guard let w else { return false }
        return w.isVisible && w.occlusionState.contains(.visible)
    }

    // Always-alive Mojo Desktop used to drive the menu bar when no window
    // is open. Without it, closing the last window (or starting with an
    // empty session) leaves NSApp.mainMenu pointing at items wired to
    // `menuActionFired`, which used to bail when `views` was empty —
    // turning Cmd+Q + Project ▸ Recent into no-ops. The chrome desktop
    // is created in applicationDidFinishLaunching, has host_owns_menu
    // set, and loads config so its menu snapshot reflects the real
    // recent-projects list.
    private var chromeDesktop: Int64 = 0

    // MENU_MARK_OPEN in menu.mojo: "open, but not the current one".
    static let menuMarkOpen = 1

    /// Diamond for the menu's state column, standing in for the checkmark
    /// on a project that's open in another window (see MENU_MARK_OPEN).
    /// Template-rendered so it tints with the menu's text color, and sized
    /// down from the default state-image metrics so it reads as a marker
    /// rather than competing with the checkmark. nil on a system without
    /// the symbol, in which case the row just goes unmarked.
    static let openElsewhereStateImage: NSImage? = {
        let config = NSImage.SymbolConfiguration(pointSize: 8, weight: .semibold)
        guard let img = NSImage(systemSymbolName: "diamond.fill",
                                accessibilityDescription: "open in another window")?
                .withSymbolConfiguration(config) else { return nil }
        img.isTemplate = true
        return img
    }()

    /// Menu-item icons: an SF Symbol from the snapshot's `icon` field, drawn
    /// centered in one fixed box. Symbols differ in width, and macOS 15
    /// doesn't reserve an image column for the rows without one, so a mixed
    /// menu would otherwise start every title at a different x. `""` is the
    /// blank spacer the imageless rows of an iconed menu get for the same
    /// reason. Template images, so they tint with the menu highlight.
    private static var menuIconCache: [String: NSImage] = [:]
    static func menuIcon(_ name: String) -> NSImage {
        if let img = menuIconCache[name] { return img }
        let box = NSSize(width: 18, height: 16)
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        let symbolImage = name.isEmpty ? nil
            : NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
        let img = NSImage(size: box, flipped: false) { rect in
            guard let symbolImage = symbolImage else { return true }
            let s = symbolImage.size
            let k = min(1, rect.width / s.width, rect.height / s.height)
            let w = s.width * k, h = s.height * k
            symbolImage.draw(in: NSRect(x: (rect.width - w) / 2, y: (rect.height - h) / 2,
                                width: w, height: h))
            return true
        }
        img.isTemplate = true
        menuIconCache[name] = img
        return img
    }

    // Memo for pushOpenProjects: the raw per-window project paths the
    // canonicalized payload was last built from, and that payload.
    private var openProjectsRaw: [String] = []
    private var openProjectsPayload = ""

    // The font-family scan (FontCatalog) only feeds the
    // Settings ▸ Font picker, so newWindow defers it past the first frame
    // (see afterFirstFrame). This flips true once the scan has run; windows
    // opened after that apply the (now-cached) list inline.
    private var fontOptionsReady = false

    // Launch-time window/project opening, deferred until the app first becomes
    // active so it lands *with* the menu install (in the didBecomeActive
    // handler) rather than before it. One-shot: cleared the first time it runs.
    private var pendingLaunchOpen: (() -> Void)?

    private func runPendingLaunchOpen() {
        guard let work = pendingLaunchOpen else { return }
        pendingLaunchOpen = nil
        work()
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        AppController.shared = self
        // Disable macOS window/state restoration ("Resume"). We persist and
        // restore our own session (per-project, in the Mojo core), so the
        // system's restoration is redundant — and after an abnormal exit it
        // pops the "reopen windows?" alert, which does nothing useful here and
        // blocks startup. Turning it off means macOS never saves restorable
        // state and never shows that dialog. Paired with isRestorable=false on
        // each window (newWindow) so no per-window state is written either.
        UserDefaults.standard.register(defaults: ["NSQuitAlwaysKeepsWindows": false])
        chdirToResourceRoot()
        if !isCapturing { installCliHelperIfNeeded() }
        buildMenu()
        // Before any Desktop spawns a pty: only later ones are watched. The
        // callback runs on the core's watcher thread, so it only hands off.
        tk_pty_wake_install {
            DispatchQueue.main.async { AppController.shared?.ptyWake() }
        }
        // Remote clients (docs/remote.md): `tk --remote`, which the iOS app
        // runs over SSH. Same hand-off as the pty wake.
        if tk_remote_listen({
            DispatchQueue.main.async { AppController.shared?.remoteWake() }
        }) == -2 {
            NSLog("[remote] another TurboKod already answers remote clients")
        }
        // Initialize the chrome Desktop before any session restore so its
        // menu snapshot is ready to drive NSApp.mainMenu the moment we
        // have zero windows (empty session, or last window closed).
        chromeDesktop = tk_desktop_new()
        // The slow startup work — the user's interactive $PATH recovery
        // (~100 ms login shell) and the monospace-family scan (~140 ms) — is
        // deferred until the first frame is on screen (afterFirstFrame), so
        // the project window paints (syntax-colored) before either runs.
        // tk_desktop_new already did the cheap synchronous PATH prepend, so an
        // LSP server in a standard location still resolves even if a spawn
        // somehow beats the full recovery. The first-frame hook lives at the
        // end of CellView.draw.
        if chromeDesktop != 0 {
            tk_desktop_set_host_owns_menu(chromeDesktop, 1)
            tk_desktop_set_host_owns_shadows(chromeDesktop, 1)
            // The chrome Desktop loaded the user config — apply the saved
            // cell font + size now so the first window opens with the right
            // grid metrics instead of reflowing one frame in.
            applyCellFont(fetchFontName(chromeDesktop),
                          size: CGFloat(tk_font_size(chromeDesktop)))
        }

        let args = CommandLine.arguments
        // Everything that creates a window (opening a project / file / drop /
        // restoring the session) is deferred to the next runloop turn. Ordering
        // a window front *during* launch makes the window server composite it
        // before it repaints the menu bar, so the macOS menu visibly lags the
        // window. The no-project path feels instant precisely because it opens
        // no window here — so we mimic it: install the (chrome) menu and return
        // now, letting the bar draw immediately, then open the project a beat
        // later. The menu updates to its project form once the window exists.
        let openWork: () -> Void = { [weak self] in
            guard let self else { return }
            if args.count > 1 {
                // CLI ``./run_swift.sh <project-or-file>``: same as a Dock
                // drop, except a path that doesn't exist yet still opens
                // as a new file buffer.
                let p = args[1]
                if FileManager.default.fileExists(atPath: p) {
                    self.openDroppedPath(p)
                } else {
                    self.openFile(self.newWindow(), p)
                }
            } else if !self.pendingOpenPaths.isEmpty {
                // Launched by dropping folders/files on the Dock icon (or
                // "Open With"). Open those instead of restoring the previous
                // session — the drop is the explicit intent.
                self.persistSession = true
                let dropped = self.pendingOpenPaths
                self.pendingOpenPaths.removeAll()
                for p in dropped { self.openDroppedPath(p) }
            } else {
                self.persistSession = true
                let saved = self.loadSession()
                // Empty session: leave zero windows. The macOS menu bar stays
                // up (sourced from chromeDesktop) so the user can quit, open
                // a project, or pick a recent project.
                for entry in saved {
                    // Per-project file wins; ``native_session.txt``'s frame
                    // is the legacy fallback for projects that haven't yet
                    // written the new file (first launch after upgrade).
                    let frame = entry.hidden ? entry.frame
                        : self.loadProjectFrame(entry.project) ?? entry.frame
                    let v = self.newWindow(frame: frame)
                    self.openProject(v, entry.project)
                    if entry.hidden { self.hideTaskWindow(v) }
                }
            }
            // From here on, drops open immediately rather than buffering.
            // Drain anything that raced in during launch setup.
            self.didFinishLaunchingDone = true
            let late = self.pendingOpenPaths
            self.pendingOpenPaths.removeAll()
            for p in late { self.openDroppedPath(p) }
            // Drain turbokod:// URLs after session restore so they can route
            // into restored project windows.
            let lateURLs = self.pendingOpenURLs
            self.pendingOpenURLs.removeAll()
            for u in lateURLs { self.openTurbokodURL(u) }
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                self?.updateHandoff()
                self?.pushClaude()
            }
            // The project window now exists — update the menu to reflect it
            // (in-place submenu swap when titles match; a full rebuild when the
            // editor-dependent Edit/View/Git/Debug menus appear).
            self.refreshMenu()
        }

        // Run the window/project work the first time the app becomes active —
        // from the didBecomeActive handler, right after the menu installs — so
        // the menu (drawn with the now-resolved appearance, correct colors) and
        // the window land together. Doing it as a plain async instead lets the
        // window beat didBecomeActive, so it appears well ahead of the menu;
        // doing it pre-active draws the menu bar with inverted colors. A short
        // fallback covers launches that never activate (e.g. headless capture),
        // so the window always opens.
        pendingLaunchOpen = openWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.runPendingLaunchOpen()
        }

        // Schedule in .common mode (not just default) so the timer also fires
        // during the modal event-tracking run loop AppKit uses for live
        // resize, window dragging, menus, etc. Without this, async-driven
        // redraws (LSP/terminal output, external file changes) would freeze
        // during those operations.
        //
        // The body is gated on visibility so an idle, hidden, or fully
        // occluded app doesn't burn CPU at 20 Hz. Concretely:
        //   - When NSApp is hidden (Cmd+H), do nothing — no menu, no
        //     windows, nothing to paint.
        //   - When NSApp is not active (another app is frontmost), skip
        //     refreshMenu — our menu isn't being shown anyway; it'll
        //     refresh on the next tick after we regain focus (≤50 ms).
        //   - Only set ``needsDisplay = true`` for views whose window is
        //     visible AND not fully covered by other windows. Hidden /
        //     occluded views would otherwise drive a full ``tk_desktop_tick``
        //     + ``tk_desktop_layout`` + canvas repaint every 50 ms even
        //     though nothing visible would change.
        // The user observed high idle CPU when the app was buried behind
        // other windows; this is what closes that.
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.tickSeq &+= 1
            if NSApp.isHidden {
                // Hidden (Cmd+H): no menu, no windows, nothing to paint —
                // but keep the Mojo state machines advancing at the deep-
                // idle rate so attention events (a Claude turn finishing,
                // a debugger stop) still bounce + badge the Dock.
                if self.tickSeq % 5 == 0 {
                    for v in self.views { v.tickOnly() }
                    self.drainAttention()
                }
                return
            }
            // Three-tier backoff. The work below — tick + layout + the menu
            // snapshot — is what costs CPU; running it less often when nothing
            // is visibly changing is the whole game. Any frame that actually
            // changes resets idleTicks to 0 (full rate); `noteActivity`
            // (bare mouse motion) clamps into the medium tier rather than
            // forcing full rate, since hover hints don't need 20 Hz.
            //   idleTicks 0–20  : full 20 Hz (something is visibly changing)
            //   idleTicks 21–60 : ~10 Hz     (mouse moving, frame steady)
            //   idleTicks >60   : ~4 Hz      (deep idle)
            // Async work (LSP, terminal, external edits) still surfaces within
            // ~100–250 ms at the lower tiers.
            if self.idleTicks > 60 {
                if self.tickSeq % 5 != 0 { return }
            } else if self.idleTicks > 20 {
                if self.tickSeq % 2 != 0 { return }
            }

            var changed = false
            if NSApp.isActive && self.refreshMenu() { changed = true }
            // Scripted captures (TK_CAPTURE) must keep ticking even when the
            // window is occluded or the display is asleep — the DAP/LSP state
            // machines only advance inside tk_desktop_tick, and a capture
            // waiting on TK_CAPTURE_WHEN=debug-stopped would otherwise stall
            // until the watchdog kills the session.
            let capturing = isCapturing
            // Only the key window's Desktop should animate its caret — with
            // several projects open each runs its own Desktop, and a blink
            // in a background window reads as a second live cursor. Stamp
            // every view's focus state so background editors fall back to a
            // steady caret.
            let keyWin = NSApp.isActive ? NSApp.keyWindow : nil
            for v in self.views where v.handle != 0 {
                tk_desktop_set_host_focused(v.handle, (v.window === keyWin) ? 1 : 0)
                if v.window === keyWin { self.lastKeyTick[ObjectIdentifier(v)] = self.tickSeq }
                let panelWin = self.panels[ObjectIdentifier(v)]?.window
                tk_desktop_set_panels_focused(v.handle, (panelWin != nil && panelWin === keyWin) ? 1 : 0)
                let req = tk_desktop_take_window_requests(
                    v.handle, Int64(WindowRequest.panelFocus | WindowRequest.panelFront
                        | WindowRequest.mainFocus | WindowRequest.panelsFloat))
                // A panel was just floated and this project has no panel
                // window: open one (before the focus request below, which
                // the same float raised, so that can make it key).
                if req & WindowRequest.panelsFloat != 0 {
                    openPanelWindow(v); changed = true
                }
                // The user just explicitly opened a new terminal pane. When the
                // tool panels float on their own window, in-process focus isn't
                // enough — make that window key so the shell is typeable without
                // a click. Always drain (even when docked, where focus already
                // works in-core) so the one-shot flag can't fire stale later.
                if req & WindowRequest.panelFocus != 0 {
                    if let pair = self.panels[ObjectIdentifier(v)] {
                        pair.window.makeKeyAndOrderFront(nil); changed = true
                    }
                }
                // A target run / test / debug just (re)started. Raise the
                // floating panel window so the output is visible even when it's
                // buried behind other windows — orderFront, not makeKey, so
                // keyboard focus stays in the editor (the auto-show poll only
                // fires on the empty→non-empty transition, missing restarts).
                // Always drain so the one-shot can't fire stale later.
                if req & WindowRequest.panelFront != 0 {
                    if let pair = self.panels[ObjectIdentifier(v)] {
                        pair.window.orderFront(nil); changed = true
                    }
                }
                // A link click / command-line open just jumped to a line in
                // this view's editor. Raise the main window to the front +
                // key — the click may have come from the floating panels
                // window sitting on top of it. Always drain so the one-shot
                // flag can't fire stale later (no-op when docked + frontmost).
                if req & WindowRequest.mainFocus != 0 {
                    // A docked git window covers the project window: step
                    // it aside (Git ▸ Local changes brings it back).
                    self.chromes[ObjectIdentifier(v)]?.gitSurface?.gitPlacement?.stepAside()
                    NSApp.activate(ignoringOtherApps: true)
                    v.window?.makeKeyAndOrderFront(nil); changed = true
                }
            }
            for v in self.views {
                guard let window = v.window, window.isVisible,
                      capturing || window.occlusionState.contains(.visible) else {
                    // Not paintable (miniaturized / fully covered) — bare-
                    // tick so background work keeps advancing and attention
                    // events still fire while the window is buried.
                    v.tickOnly()
                    continue
                }
                // Only mark for redraw when the laid-out frame actually
                // differs from what's on screen — no cursor blink means an
                // idle frame is identical and needs no Core Text repaint.
                if v.pollFrame() { v.needsDisplay = true; changed = true }
                // Work the core does a slice of per frame: don't idle down
                // under it, and don't make it wait for the next tick.
                if tk_desktop_busy(v.handle) != 0 { changed = true; self.busyWake() }
            }
            // Panel windows share the main Desktop and don't tick (pollFrame on
            // a `.panels` view only re-lays-out), so the main window's tick
            // above already advanced the shared state — here we just detect
            // whether the panel surface needs a repaint.
            for (key, pair) in self.panels {
                let panelView = pair.view
                // A task window stepped out of the way takes its floating
                // panels with it.
                if let main = self.mainViewByObjectId(key), self.isHiddenTask(main) {
                    if pair.window.isVisible { pair.window.orderOut(nil) }
                    continue
                }
                // Auto-hide: with no tool panels open the floating window has
                // nothing to show, so order it out (the Desktop stays detached
                // — floating mode is still on). Show it again the moment a
                // panel reopens. orderFront, not makeKey, to avoid yanking
                // focus off the editor. See docs/floating-panels.md.
                let hasPanels = panelView.handle != 0
                    && tk_desktop_panels_visible_count(panelView.handle) > 0
                if hasPanels {
                    if !pair.window.isVisible { pair.window.orderFront(nil); changed = true }
                } else if pair.window.isVisible {
                    pair.window.orderOut(nil); changed = true; continue
                }
                if self.pollTVPanelChrome(pair.window, panelView) { changed = true }
                if self.pollPlatinumPanelChrome(pair.window, panelView) { changed = true }
                // The native header and debug tables track the core even
                // while the window is covered.
                if self.pollPaneHeaders(panelView, panels: true) { changed = true }
                if self.pollHostItems(panelView, panels: true) { changed = true }
                if self.pollDebugInspect(panelView, panels: true) { changed = true }
                if self.pollAttentionFlashes(panelView, panels: true) { changed = true }
                guard let w = panelView.window, w.isVisible,
                      w.occlusionState.contains(.visible) else { continue }
                if panelView.pollFrame() { panelView.needsDisplay = true; changed = true }
            }
            // Dialog-window lifecycle (Settings): poll each
            // surface's active flag and open/close the NSWindow on transitions.
            for v in self.views where v.handle != 0 {
                if self.syncSurfaceWindows(v) { changed = true }
            }
            for d in self.dialogSurfaces {
                // Like the panel views, dialog views share the main Desktop and
                // don't tick — just detect whether the surface needs a repaint.
                for pair in (self.dialogWins[d.surface] ?? [:]).values {
                    let settingsView = pair.view
                    guard let w = settingsView.window, w.isVisible,
                          w.occlusionState.contains(.visible) else { continue }
                    if settingsView.pollFrame() { settingsView.needsDisplay = true; changed = true }
                    if self.pollHostItems(settingsView) { changed = true }
                }
            }
            for v in self.views where v.handle != 0 {
                if self.pollNativeDialog(v) { changed = true }
                if self.pollDeclarative(v) { changed = true }
                if self.pollTVChrome(v) { changed = true }
                if self.pollTVDialog(v) { changed = true }
                if self.pollPlatinumChrome(v) { changed = true }
                if self.pollTabStrip(v) { changed = true }
                if self.pollProjectStrip(v) { changed = true }
                if self.pollPopup(v) { changed = true }
                if self.pollGit(v) { changed = true }
                if self.pollFindBar(v) { changed = true }
                if self.pollTree(v) { changed = true }
                if self.pollHistory(v) { changed = true }
                if self.pollMerge(v) { changed = true }
                if self.pollReview(v) { changed = true }
                if self.pollPaneHeaders(v) { changed = true }
                if self.pollHostItems(v) { changed = true }
                if self.pollDebugInspect(v) { changed = true }
                if self.pollScroller(v) { changed = true }
                if self.pollAttentionFlashes(v) { changed = true }
            }
            self.drainAttention()
            if self.drainTaskRequests() { changed = true }
            if self.pollProjectTabsMode() { changed = true }
            self.idleTicks = changed ? 0 : self.idleTicks &+ 1
        }
        RunLoop.current.add(t, forMode: .common)
        timer = t

        // When the app regains focus or a window emerges from occlusion,
        // refresh immediately rather than waiting up to 50 ms for the
        // next tick. Without this the menu / cursor briefly show stale
        // state on Cmd+Tab back to TurboKod.
        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.didBecomeKeyNotification,
                       object: nil, queue: .main) { [weak self] n in
            guard let self, let w = n.object as? NSWindow else { return }
            self.attentionWindowBecameKey(w)
            self.sendOtherProjectsBehind(panels: w)
        }
        center.addObserver(forName: NSApplication.didBecomeActiveNotification,
                       object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.idleTicks = 0   // run full-rate after refocus
            // Install/refresh the menu FIRST (app is active now, so it draws
            // with correct colors — no pre-active inverted-color blink).
            self.refreshMenu()
            // THEN, once the menu bar has had a moment to actually draw, load
            // the saved projects. This is the order the app must boot in:
            // stabilize with a menu, *then* open windows. Opening a window in
            // the same runloop turn as the menu install lets the window server
            // composite the window before it repaints the menu bar, so the menu
            // appears to pop in only after the project loads. The short gap
            // sequences it correctly. One-shot (pendingLaunchOpen self-clears);
            // a no-op on later Cmd+Tab-back activations.
            if self.pendingLaunchOpen != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.runPendingLaunchOpen()
                }
            }
            // The user may have committed / checked out / edited files in
            // another app while we were backgrounded; force the git change
            // gutters to re-diff against HEAD instead of waiting on the 1 Hz
            // mtime poll (which a worktree-only edit doesn't even trip).
            for v in self.views { tk_desktop_refresh_git(v.handle) }
            for v in self.views { v.redraw() }
        }
        center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                       object: nil, queue: .main) { [weak self] note in
            guard let self,
                  let w = note.object as? NSWindow,
                  w.occlusionState.contains(.visible),
                  let view = w.cellView else { return }
            self.idleTicks = 0
            view.redraw()
        }
        // Display connect/disconnect / resolution change: re-evaluate every
        // open project against the now-current configuration, floating or
        // docking its panels per the saved per-config layout. This is what
        // makes unplugging the external display fall back to docked.
        center.addObserver(self, selector: #selector(screenParametersChanged(_:)),
                       name: NSApplication.didChangeScreenParametersNotification,
                       object: nil)

        if let cap = ProcessInfo.processInfo.environment["TK_CAPTURE"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                self.runCaptureScene(to: cap)
            }
        }
    }

    // MARK: scripted screenshot capture (TK_CAPTURE)

    // Drive a scene before the TK_CAPTURE grab, all via env vars so
    // scripts/screenshots.sh can stage README shots without poking at
    // saved sessions:
    //   TK_OPEN="path[:line]"      open a file (absolute path; 1-based
    //                              line) in the first window's Desktop.
    //   TK_CAPTURE_ACTIONS="a,b"   menu actions invoked in order, 0.3 s
    //                              apart, through the same
    //                              tk_desktop_menu_invoke path a click
    //                              would take (e.g. "debug:toggle_bp,
    //                              debug:start_or_continue").
    //   TK_QUICK_OPEN              legacy alias for
    //                              TK_CAPTURE_ACTIONS=file:quick_open.
    //   TK_CAPTURE_WHEN=debug-stopped
    //                              poll tk_desktop_debug_stopped until the
    //                              debugger pauses (breakpoint hit), then
    //                              settle 1 s so the stack/variables panes
    //                              populate before the grab.
    //   TK_CAPTURE_TIMEOUT=secs    give up on the WHEN condition after
    //                              this long (default 30) — capture
    //                              anyway with a warning so the script
    //                              still produces an inspectable PNG.
    //   TK_CAPTURE_DELAY=secs      extra settle before the grab (async
    //                              indexers, LSP, etc.).
    //   TK_QUIT_VIA=close          quit via red-button close instead of
    //                              NSApp.terminate.
    //   TK_CAPTURE_PROJECTS="a,b"  open these projects in windows of their
    //                              own first (tabs, with View ▸ Projects
    //                              as Tabs); never saved to the session.
    private func runCaptureScene(to cap: String) {
        let env = ProcessInfo.processInfo.environment
        for p in (env["TK_CAPTURE_PROJECTS"] ?? "").split(separator: ",").map(String.init) {
            openProject(newWindow(), p)
        }
        // TK_OPEN takes a comma-separated list; the last one ends up focused.
        for spec in (env["TK_OPEN"] ?? "").split(separator: ",").map(String.init) {
            guard let view = views.first else { break }
            // "path[:line]" — only treat the suffix as a line number when
            // it parses, so plain paths containing ':' still open.
            var path = spec
            var line0 = 0
            if let index = spec.lastIndex(of: ":"),
               let n = Int(spec[spec.index(after: index)...]), n > 0 {
                path = String(spec[..<index])
                line0 = n - 1
            }
            openFileAt(view, path, line0, 0)
        }
        var actions = (env["TK_CAPTURE_ACTIONS"] ?? "")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if env["TK_QUICK_OPEN"] != nil { actions.insert("file:quick_open", at: 0) }
        invokeCaptureActions(actions, then: {
            // TK_CAPTURE_UI='{"<dialog>": [[is_action, key, value], …]}' drives
            // the declarative dialogs the actions opened — grid or native
            // alike — base dialogs before the ones they open on top.
            if let js = env["TK_CAPTURE_UI"], let handle = self.views.first?.handle, handle != 0,
               let o = (try? JSONSerialization.jsonObject(with: Data(js.utf8))) as? [String: Any] {
                let order = ["settings", "project_settings", "fill", "breakpoint",
                             "breakpoint_error", "language_editor", "action_editor"]
                for name in order {
                    if let evs = o[name] as? [[Any]] { _ = sendUIEvents(handle, name, evs) }
                }
                self.views.first?.invalidateFrame()
            }
            let timeout = env["TK_CAPTURE_TIMEOUT"].flatMap(Double.init) ?? 30.0
            self.awaitCaptureCondition(env["TK_CAPTURE_WHEN"], timeout: timeout) {
                let extra = env["TK_CAPTURE_DELAY"].flatMap(Double.init) ?? 0.0
                DispatchQueue.main.asyncAfter(deadline: .now() + extra) {
                    // TK_CAPTURE_WINDOW=1 grabs the whole window — titlebar,
                    // tab strip, and an attached sheet composited on top —
                    // instead of just the cell grid (macOS-style UI shots).
                    if let title = env["TK_CAPTURE_TITLE"],
                       let w = NSApp.windows.first(where: { $0.title == title && $0.isVisible }) {
                        captureWindowPNG(w, to: cap)
                    } else if env["TK_WELCOME"] != nil, let w = self.welcome?.window {
                        captureWindowPNG(w, to: cap)
                    } else if env["TK_CAPTURE_WINDOW"] != nil,
                              let w = self.frontProjectView()?.window ?? self.windows.first {
                        captureWindowPNG(w, to: cap)
                    } else {
                        (self.frontProjectView() ?? self.views.first)?.capturePNG(to: cap)
                    }
                    let keyboard = (self.frontProjectView()?.window?.firstResponder).map { "\(type(of: $0))" } ?? "nothing"
                    print("captured to \(cap) (keyboard: \(keyboard))")
                    // TK_QUIT_VIA=close simulates the red-button close on the
                    // last window (exercises the session-save-before-remove
                    // path). Default: NSApp.terminate (the Cmd+Q path).
                    if env["TK_QUIT_VIA"] == "close" {
                        self.windows.first?.performClose(nil)
                    } else {
                        NSApp.terminate(nil)
                    }
                }
            }
        })
    }

    // Fire each action 0.3 s after the previous so the 20 Hz tick runs
    // between them — debug:start_or_continue must see the breakpoint
    // debug:toggle_bp just registered.
    private func invokeCaptureActions(_ actions: [String], then done: @escaping () -> Void) {
        guard let action = actions.first, let view = views.first else { done(); return }
        _ = withUTF8Arg(action) { ptr, len in
            tk_desktop_menu_invoke(view.handle, ptr, len, Int64(view.cols()), Int64(view.rows()))
        }
        view.needsDisplay = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            self.invokeCaptureActions(Array(actions.dropFirst()), then: done)
        }
    }

    private func awaitCaptureCondition(_ cond: String?, timeout: Double,
                                       _ done: @escaping () -> Void) {
        guard cond == "debug-stopped", let view = views.first else { done(); return }
        if tk_desktop_debug_stopped(view.handle) != 0 {
            // Paused — give the stack / variables / debug pane a beat to
            // fetch and paint before the grab.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: done)
            return
        }
        if timeout <= 0 {
            print("warning: TK_CAPTURE_WHEN=debug-stopped never satisfied; capturing anyway")
            done()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            self.awaitCaptureCondition(cond, timeout: timeout - 0.25, done)
        }
    }

    // MARK: native menu

    // The native NSMenu mirrors Mojo's `menu_bar`. We snapshot it via
    // `tk_desktop_menu_snapshot` (TSV) and rebuild whenever the snapshot's
    // content hash changes. Items dispatch through `menuActionFired`, which
    // calls `tk_desktop_menu_invoke` — the same `dispatch_action` path the
    // in-grid menu would have taken — and routes any leftover host-level
    // action code through `handleAction`.
    func buildMenu() {
        // Stub the menu bar so `applicationDidFinishLaunching` has a chrome
        // surface even before any Desktop is created. The real content is
        // installed by the first `refreshMenu()` once we have a handle.
        let mainMenu = NSMenu()
        let appItem = NSMenuItem(); mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About TurboKod",
                        action: #selector(aboutAction), keyEquivalent: "")
        appMenu.addItem(withTitle: "Welcome to TurboKod…",
                        action: #selector(welcomeAction), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit TurboKod",
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        NSApp.mainMenu = mainMenu
    }

    // Whichever Mojo Desktop should source the macOS menu bar right now —
    // the key window's view's Desktop when one is focused, otherwise any
    // open window's view, and finally the always-alive chrome Desktop when
    // no windows exist. Returns 0 only if even the chrome Desktop failed
    // to allocate.
    private func menuHandle() -> Int64 {
        if let view = NSApp.keyWindow?.cellView, view.handle != 0 {
            return view.handle
        }
        if let view = views.first, view.handle != 0 { return view.handle }
        return chromeDesktop
    }

    /// Push the set of project roots open across the app onto `h`, so its
    /// Project menu can mark an entry as already open in another window. A
    /// Desktop only knows its own project; this is the only channel for the
    /// rest. Cheap enough to do every frame — the core compares the list and
    /// early-outs when it hasn't moved.
    private func pushOpenProjects(to handle: Int64) {
        // The push itself has to happen every frame (`h` follows the key
        // window), but canonicalizing is a filesystem resolution per
        // window — so only redo it when the raw project list moves.
        let raw = views.filter { $0.surface == .main }.compactMap { $0.project }
        if raw != openProjectsRaw {
            openProjectsRaw = raw
            openProjectsPayload = raw.map { canonicalPath($0) }
                                     .joined(separator: "\n")
        }
        withUTF8Arg(openProjectsPayload) { ptr, len in
            tk_desktop_set_open_projects(handle, ptr, len)
        }
    }

    /// Pull the latest snapshot from Mojo and rebuild NSMenu when it changes.
    /// Called from the per-frame timer; cheap on the steady state (one
    /// snapshot + fingerprint compare). Skipped while AppKit is tracking an
    /// open NSMenu so the dropdown isn't ripped out mid-click.
    @discardableResult
    func refreshMenu() -> Bool {
        let handle = menuHandle()
        // Before the snapshot, so the Project menu's open-elsewhere markers
        // are built from the current window set. Unguarded by menuTracking:
        // the core only rebuilds the menu when the list actually changes,
        // and a change while a dropdown is open should still land.
        if handle != 0 { pushOpenProjects(to: handle) }
        // Only touch NSApp.mainMenu while the app is active. The menu bar is
        // only visible then, and installing it pre-active (during launch,
        // before the appearance is resolved) draws the bar with the wrong
        // label color until activation repaints it — the white-on-white /
        // black-on-black blink. didBecomeActive does the first install.
        guard !menuTracking, handle != 0, NSApp.isActive else { return false }
        // The chrome Desktop never gets drawn (its draw cycle is what
        // ticks per-window Desktops via tk_desktop_tick), so its menu
        // visibility flags would otherwise never update — Edit / View
        // would stay visible with no editor. Tick it manually right
        // before snapshotting so the snapshot reflects "no editor
        // focused" state.
        if handle == chromeDesktop { tk_desktop_tick(handle, 80, 24) }
        let data = readCoreData(&menuBuf, { tk_desktop_menu_snapshot(handle, $0, $1) }) ?? Data()
        let hash = data.withUnsafeBytes { fingerprint($0) }
        if hash == lastMenuHash { return false }
        lastMenuHash = hash
        let text = String(decoding: data, as: UTF8.self)

        installMenu(from: text)
        return true
    }

    /// Parse a TSV snapshot into NSMenus, replacing the current mainMenu.
    ///
    /// The snapshot is already in painted display order (Mojo's
    /// `MenuBar._display_order_indices`), so we just iterate: the system
    /// (`≡`) menu lands first, where macOS expects the app-menu slot and
    /// renames it after the bundle ("TurboKod"); rank-sorted left-aligned
    /// menus follow (File, Edit, View, Git, Debug, Window); right-aligned
    /// menus (Project) come last, which puts them on the right of the bar.
    /// If Mojo emitted no system menu we synthesize one so macOS still
    /// has an app-menu slot with About + Quit.
    private func installMenu(from text: String) {
        let mainMenu = NSMenu()
        var sawSystem = false
        // Cleared up front so a rebuild that omits Help can't leave a
        // dangling reference to the previous menu's submenu.
        NSApp.helpMenu = nil

        var currentSubmenu: NSMenu? = nil
        var currentIsSystem = false

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let parts = rawLine.split(separator: "\t", omittingEmptySubsequences: false)
            if parts.isEmpty { continue }
            switch parts[0] {
            case "M":
                // M\t<label>\t<visible>\t<is_system>\t<right_aligned>
                guard parts.count >= 5 else { continue }
                let label = String(parts[1])
                // The snapshot only emits visible menus, but defensively
                // honor the flag in case that ever changes.
                guard parts[2] == "1" else { currentSubmenu = nil; continue }
                currentIsSystem = parts[3] == "1"
                let title = currentIsSystem ? "TurboKod" : label
                let submenu = NSMenu(title: title)
                submenu.delegate = self
                submenu.autoenablesItems = false
                if currentIsSystem {
                    sawSystem = true
                    // macOS app-menu conventions on top of Mojo's items.
                    addAboutItem(to: submenu)
                }
                let item = NSMenuItem()
                item.title = title
                item.submenu = submenu
                mainMenu.addItem(item)
                currentSubmenu = submenu
                // Designating the "Help" submenu as the app's help menu is
                // what makes AppKit add its built-in search field (which
                // searches every menu item across the bar). The Mojo core
                // places Help rightmost via `_menu_rank`.
                if !currentIsSystem && label == "Help" {
                    NSApp.helpMenu = submenu
                }
            case "I":
                // I\t<label>\t<action>\t<is_separator>\t<checkable>\t<checked>\t<shortcut>\t<mark>\t<icon>
                guard let menu = currentSubmenu, parts.count >= 7 else { continue }
                let label = String(parts[1])
                let action = String(parts[2])
                let isSep = parts[3] == "1"
                let checkable = parts[4] == "1"
                let checked = parts[5] == "1"
                let shortcut = String(parts[6])
                // MENU_MARK_* (menu.mojo): the alternate glyph for the
                // check column. Tolerates an older snapshot without it.
                let mark = parts.count >= 8 ? Int(parts[7]) ?? 0 : 0
                let icon = parts.count >= 9 ? String(parts[8]) : ""
                if isSep {
                    menu.addItem(.separator())
                    continue
                }
                // A few app-level actions need to use AppKit's native
                // selectors so their key equivalents still dispatch when
                // the app has no key window (Cmd+Q with no windows open
                // otherwise doesn't reach a custom `menuActionFired:`
                // because AppKit walks mainMenu via the responder chain
                // and our AppController-as-NSObject isn't on it). Mouse
                // clicks happen to work either way, but a uniform path
                // for both is cleaner.
                let nativeSelector: Selector?
                switch action {
                case "quit":           nativeSelector = #selector(NSApplication.terminate(_:))
                case "app.new_window": nativeSelector = #selector(newWindowAction)
                case "project:open":   nativeSelector = #selector(openProjectAction)
                case "file:open":      nativeSelector = #selector(openAction)
                default:               nativeSelector = nil
                }
                let item: NSMenuItem
                if let selected = nativeSelector {
                    item = NSMenuItem(title: label, action: selected, keyEquivalent: "")
                    // Native selectors go to the application via the
                    // responder chain (target=nil) so AppKit's standard
                    // dispatch picks them up regardless of key-window state.
                } else {
                    item = NSMenuItem(
                        title: label,
                        action: #selector(menuActionFired(_:)),
                        keyEquivalent: ""
                    )
                    item.target = self
                    item.representedObject = action
                }
                item.isEnabled = true
                if checkable { item.state = checked ? .on : .off }
                // A mark shows in the same column a checkmark would, by
                // swapping the on-state image rather than the title —
                // AppKit's own Window menu marks a non-frontmost window
                // the same way.
                if !checked, mark == Self.menuMarkOpen,
                   let img = Self.openElsewhereStateImage {
                    item.onStateImage = img
                    item.state = .on
                }
                if !icon.isEmpty { item.image = Self.menuIcon(icon) }
                applyShortcut(shortcut, to: item)
                menu.addItem(item)
            default: continue
            }
        }

        // Line up titles in menus that carry any icon (see `menuIcon`).
        for top in mainMenu.items {
            guard let sub = top.submenu,
                  sub.items.contains(where: { $0.image != nil }) else { continue }
            for it in sub.items where !it.isSeparatorItem && it.image == nil {
                it.image = Self.menuIcon("")
            }
        }

        // Fallback: if Mojo emitted no system menu (shouldn't happen, but
        // defensive — snapshot could be empty during a race), synthesize
        // one so macOS has an app-menu slot to label.
        if !sawSystem {
            let appSub = NSMenu(title: "TurboKod")
            addAboutItem(to: appSub)
            appSub.addItem(NSMenuItem(
                title: "Quit TurboKod",
                action: #selector(NSApplication.terminate(_:)),
                keyEquivalent: "q"))
            let app = NSMenuItem(); app.title = "TurboKod"; app.submenu = appSub
            mainMenu.insertItem(app, at: 0)
        }
        // Diff-and-modify rather than replace the menu wholesale. The menu bar
        // displays only the top-level titles; when those are unchanged — the
        // common case, where only submenu *contents* changed (the Window menu
        // populating, shortcuts getting stamped after restore) — we keep the
        // existing top-level items AND their submenu objects and move the
        // freshly-built items into the existing submenus. Reassigning
        // NSApp.mainMenu, or even swapping the submenu *objects*
        // (`old.submenu = new.submenu`), makes AppKit redraw the bar titles —
        // and during the launch/activation transition that redraw flashes them
        // with the wrong contrast (the white-on-white blink). Touching only the
        // (closed) dropdown contents leaves the bar itself alone. Only a
        // structural change (a top-level menu shown/hidden) reassigns mainMenu.
        if let existing = NSApp.mainMenu,
           existing.items.count == mainMenu.items.count,
           zip(existing.items, mainMenu.items).allSatisfy({ $0.title == $1.title }) {
            for (old, new) in zip(existing.items, mainMenu.items) {
                guard let oldSub = old.submenu, let newSub = new.submenu else {
                    let sub = new.submenu; new.submenu = nil; old.submenu = sub
                    continue
                }
                // NSMenuItems belong to one menu only — detach from the freshly
                // built submenu before re-homing them into the existing one.
                let moved = newSub.items
                newSub.removeAllItems()
                oldSub.removeAllItems()
                for it in moved { oldSub.addItem(it) }
                // The build pointed NSApp.helpMenu at the now-emptied freshly
                // built Help submenu; re-point it at the one we kept.
                if old.title == "Help" { NSApp.helpMenu = oldSub }
            }
        } else {
            NSApp.mainMenu = mainMenu
        }
    }

    /// Map Mojo's `"Cmd+Shift+S"`-style shortcut strings onto an NSMenuItem.
    /// Unknown tokens leave the item with no shortcut (still clickable).
    private func applyShortcut(_ text: String, to item: NSMenuItem) {
        if text.isEmpty { return }
        var mask: NSEvent.ModifierFlags = []
        let toks = text.split(separator: "+").map(String.init)
        guard !toks.isEmpty else { return }
        for mod in toks.dropLast() {
            switch mod {
            case "Cmd":   mask.insert(.command)
            case "Ctrl":  mask.insert(.control)
            case "Alt":   mask.insert(.option)
            case "Shift": mask.insert(.shift)
            default:      return    // unrecognized modifier — bail
            }
        }
        let key = toks.last!
        let equivalent: String
        switch key {
        case "Up":    equivalent = String(Character(UnicodeScalar(NSUpArrowFunctionKey)!))
        case "Down":  equivalent = String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))
        case "Left":  equivalent = String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!))
        case "Right": equivalent = String(Character(UnicodeScalar(NSRightArrowFunctionKey)!))
        case "Home":  equivalent = String(Character(UnicodeScalar(NSHomeFunctionKey)!))
        case "End":   equivalent = String(Character(UnicodeScalar(NSEndFunctionKey)!))
        case "PgUp":  equivalent = String(Character(UnicodeScalar(NSPageUpFunctionKey)!))
        case "PgDn":  equivalent = String(Character(UnicodeScalar(NSPageDownFunctionKey)!))
        case "Tab":   equivalent = "\t"
        case "Enter": equivalent = "\r"
        case "Esc":   equivalent = "\u{1b}"
        case "Space": equivalent = " "
        case "BkSp":  equivalent = String(Character(UnicodeScalar(NSBackspaceCharacter)!))
        case "Del":   equivalent = String(Character(UnicodeScalar(NSDeleteCharacter)!))
        case "F1":    equivalent = String(Character(UnicodeScalar(NSF1FunctionKey)!))
        case "F2":    equivalent = String(Character(UnicodeScalar(NSF2FunctionKey)!))
        case "F3":    equivalent = String(Character(UnicodeScalar(NSF3FunctionKey)!))
        case "F4":    equivalent = String(Character(UnicodeScalar(NSF4FunctionKey)!))
        case "F5":    equivalent = String(Character(UnicodeScalar(NSF5FunctionKey)!))
        case "F6":    equivalent = String(Character(UnicodeScalar(NSF6FunctionKey)!))
        case "F7":    equivalent = String(Character(UnicodeScalar(NSF7FunctionKey)!))
        case "F8":    equivalent = String(Character(UnicodeScalar(NSF8FunctionKey)!))
        case "F9":    equivalent = String(Character(UnicodeScalar(NSF9FunctionKey)!))
        case "F10":   equivalent = String(Character(UnicodeScalar(NSF10FunctionKey)!))
        case "F11":   equivalent = String(Character(UnicodeScalar(NSF11FunctionKey)!))
        case "F12":   equivalent = String(Character(UnicodeScalar(NSF12FunctionKey)!))
        default:
            // Mojo emits letters as uppercase. NSMenuItem expects lowercase
            // (with .shift in the modifier mask to mean "with Shift") — so
            // lowercase the letter unless Shift was explicitly present.
            equivalent = mask.contains(.shift) ? key : key.lowercased()
        }
        item.keyEquivalent = equivalent
        item.keyEquivalentModifierMask = mask
    }

    /// Dispatch a menu pick by forwarding its action string into Mojo's
    /// dispatch_action, then routing any host-level action code through the
    /// existing handler (Open/Quit/etc.).
    @objc func menuActionFired(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? String else { return }
        // A native text field has focus (a macOS-style UI sheet, a save
        // panel): the Edit menu's key equivalents belong to it, not to the
        // editor behind it.
        if NSApp.keyWindow?.firstResponder is NSText || Self.inChat(NSApp.keyWindow?.firstResponder),
           let selected = Self.textFieldEditActions[action] {
            NSApp.sendAction(selected, to: nil, from: sender)
            return
        }
        // ⌘W in the git window closes the git window, not an editor of
        // the project behind it.
        if action == "window:close", let w = NSApp.keyWindow, let v = gitWindowOwner(w) {
            chromes[ObjectIdentifier(v)]?.gitSurface?.closeClicked()
            return
        }
        let view = keyView() ?? views.first
        // Find / Replace and Settings stay open in windows of their own while
        // the project window is used: tell the core which has the keyboard,
        // or an Edit-menu action (Paste, Undo, …) typed in the project window
        // lands in that dialog's field instead of the editor or terminal.
        if let view, view.handle != 0 {
            let s = NSApp.keyWindow?.cellView?.surface
            tk_desktop_set_key_surface(view.handle, s == .main || s == .panels ? s!.code : -1)
        }
        // Paste of a file (e.g. copied in Finder) offers the same full-path /
        // filename / relative menu as a drop, inserting the chosen form at the
        // caret. Only kicks in for an editor with a file on the clipboard;
        // otherwise falls through to the normal text paste below.
        if action == "edit:paste", let view {
            // File(s) on the clipboard → the path-format menu.
            if view.pasteFilesWithMenu() { return }
            // Plain text → NFC-normalize in the host (macOS hands out
            // decomposed text that the bitmap font can't render) then paste.
            if view.pasteTextNormalized() {
                view.redraw()
                return
            }
        }
        // Dispatch through whatever Desktop is currently driving the menu
        // (key window's, any open window's, or the chrome desktop when no
        // windows exist) — same handle `refreshMenu` snapshotted from, so
        // the action's source-Desktop state (e.g. the recent-project
        // pending-path stash) is read back from the right place.
        let handle = view?.handle ?? chromeDesktop
        guard handle != 0 else { return }
        let cols = Int64(view?.cols() ?? 80)
        let rows = Int64(view?.rows() ?? 24)
        let code = withUTF8Arg(action) { ptr, len in
            tk_desktop_menu_invoke(handle, ptr, len, cols, rows)
        }
        handleHostAction(code, sourceHandle: handle, view: view)
        view?.redraw()
    }

    // NSMenuDelegate — pause refreshMenu while AppKit is tracking an open
    // dropdown so a rebuild can't pull it out from under the user. Both the
    // top-level menus and their submenus call back here because we set
    // `submenu.delegate = self` in `installMenu`.
    func menuWillOpen(_ menu: NSMenu) { menuTracking = true }
    func menuDidClose(_ menu: NSMenu) { menuTracking = false }

    // The Mojo side loads grammars/wordlists via paths relative to cwd
    // (src/turbokod/grammars, src/turbokod/data). run_swift.sh bundles those
    // under Contents/Resources/src/turbokod, so chdir to Resources makes them
    // resolve regardless of how the app was launched (Dock, moved .app, no
    // repo present). Nothing else depends on cwd: git uses `git -C <root>`,
    // and the LSP spawn saves/restores cwd around its own chdir.
    private func chdirToResourceRoot() {
        guard let res = Bundle.main.resourcePath else { return }
        FileManager.default.changeCurrentDirectoryPath(res)
    }

    // Install the `tk` CLI helper to ~/.local/bin on first run (and re-point it
    // if the .app later moves). The helper opens this app for a path, or — over
    // SSH / when `--tui` is passed — runs the bundled terminal frontend
    // (Contents/MacOS/tk-tui). All best-effort and headless: no dialog, no sudo;
    // failures log to stderr and are otherwise ignored. We never clobber a `tk`
    // the user wrote themselves (only one carrying our marker line is replaced).
    private func installCliHelperIfNeeded() {
        let files = FileManager.default
        let home = NSHomeDirectory()
        let binDir = home + "/.local/bin"
        let tkPath = binDir + "/tk"
        let markerDir = home + "/.config/turbokod"
        let markerPath = markerDir + "/.tk-cli-installed"
        let bundlePath = Bundle.main.bundlePath
        // Identifies a script we generated — both the overwrite guard and the
        // generated banner reference it, so they can't drift.
        let scriptMarker = "# turbokod-cli-helper"

        func log(_ msg: String) {
            FileHandle.standardError.write(Data(("[tk-cli] " + msg + "\n").utf8))
        }

        if let existing = try? String(contentsOfFile: tkPath, encoding: .utf8) {
            if !existing.contains(scriptMarker) {
                log("\(tkPath) exists and is not ours; leaving it alone")
                return
            }
            // Ours already — rewrite it when this version generates something
            // else: the bundle moved, or the script learned something new
            // (`--remote`).
            if existing == Self.tkScript(bundlePath: bundlePath) { return }
            log("tk is out of date; rewriting it for \(bundlePath)")
        }

        do {
            try files.createDirectory(atPath: binDir, withIntermediateDirectories: true)
        } catch {
            log("cannot create \(binDir): \(error.localizedDescription); skipping install")
            return
        }

        let script = Self.tkScript(bundlePath: bundlePath)
        do {
            try script.write(toFile: tkPath, atomically: true, encoding: .utf8)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tkPath)
        } catch {
            log("failed to write \(tkPath): \(error.localizedDescription)")
            return
        }

        // Record the bundle path last, so an interrupted write isn't recorded
        // as "installed for this path".
        do {
            try files.createDirectory(atPath: markerDir, withIntermediateDirectories: true)
            try bundlePath.write(toFile: markerPath, atomically: true, encoding: .utf8)
        } catch {
            log("installed tk but failed to write marker \(markerPath): \(error.localizedDescription)")
        }
        log("installed \(tkPath) -> \(bundlePath)")
    }

    // The `tk` script body, with this bundle's path baked in. Kept as a static
    // string so the marker line and the install guard stay in lockstep.
    private static func tkScript(bundlePath: String) -> String {
        // Single-quote the path for the shell; escape any embedded quote.
        let q = bundlePath.replacingOccurrences(of: "'", with: "'\\''")
        return """
        #!/usr/bin/env bash
        # turbokod-cli-helper — auto-generated by TurboKod.app. Do not edit;
        # it is regenerated on launch (and re-pointed if the app moves).
        set -euo pipefail

        APP_BUNDLE='\(q)'
        BUNDLE_ID="net.kodare.turbokod.native"
        TUI="$APP_BUNDLE/Contents/MacOS/tk-tui"

        # If the baked bundle path is gone (app moved/renamed), relocate by id.
        if [ ! -d "$APP_BUNDLE" ]; then
          found="$(mdfind "kMDItemCFBundleIdentifier == '$BUNDLE_ID'" 2>/dev/null | head -1)"
          if [ -n "$found" ]; then
            APP_BUNDLE="$found"
            TUI="$APP_BUNDLE/Contents/MacOS/tk-tui"
          fi
        fi

        # `tk --remote`: relay stdin / stdout to the running app's remote
        # socket (docs/remote.md) — how the iOS app talks to it over SSH.
        if [ "${1:-}" = "--remote" ]; then
          sock="$HOME/.config/turbokod/remote/remote.sock"
          if [ -S "$sock" ] && /usr/bin/nc -U "$sock"; then
            exit 0
          fi
          echo '{"id":-1,"ok":false,"error":"TurboKod is not running"}'
          exit 3
        fi

        # `tk --claude join <dir>`: a Claude chat's relay (docs/claude-relay.md),
        # how the iOS app reads and writes one over SSH.
        if [ "${1:-}" = "--claude" ]; then
          shift
          exec "$APP_BUNDLE/Contents/MacOS/tk-claude" "$@"
        fi

        # Strip a --tui flag (force the terminal frontend); collect the rest.
        force_tui=0
        args=()
        for a in "$@"; do
          if [ "$a" = "--tui" ]; then force_tui=1; else args+=("$a"); fi
        done

        # Use the terminal frontend when asked, or when there's no GUI session
        # (e.g. connected over SSH).
        use_tui=0
        if [ "$force_tui" -eq 1 ]; then
          use_tui=1
        elif [ -n "${SSH_CONNECTION:-}" ] || [ -n "${SSH_TTY:-}" ] || [ -n "${SSH_CLIENT:-}" ]; then
          use_tui=1
        fi

        if [ "$use_tui" -eq 1 ]; then
          if [ ! -x "$TUI" ]; then
            echo "tk: terminal frontend not found at: $TUI" >&2
            echo "tk: relaunch TurboKod.app to repair the install." >&2
            exit 1
          fi
          exec "$TUI" ${args[@]+"${args[@]}"}
        fi

        # Native path: absolutize relative paths (the app's cwd is its Resources
        # dir, so a relative path would otherwise misresolve), then reuse the
        # running instance via `open -b`.
        abs=()
        for a in ${args[@]+"${args[@]}"}; do
          case "$a" in
            -*|/*) abs+=("$a") ;;
            *)
              d="$(cd "$(dirname -- "$a")" 2>/dev/null && pwd || true)"
              if [ -n "$d" ]; then abs+=("$d/$(basename -- "$a")"); else abs+=("$a"); fi
              ;;
          esac
        done

        if [ "${#abs[@]}" -eq 0 ]; then
          exec open -b "$BUNDLE_ID"
        fi

        # `open` errors on a path that doesn't exist, so split existing paths
        # (delivered to the running app via application(_:open:)) from new ones
        # (handed to a cold launch as argv so a brand-new file opens as an empty
        # buffer). New files while the app is already running may not open — a
        # known limitation; not worth a URL-scheme bridge here.
        existing=()
        missing=()
        for p in "${abs[@]}"; do
          case "$p" in
            -*) existing+=("$p") ;;
            *) if [ -e "$p" ]; then existing+=("$p"); else missing+=("$p"); fi ;;
          esac
        done

        rc=0
        if [ "${#existing[@]}" -gt 0 ]; then
          open -b "$BUNDLE_ID" "${existing[@]}" || rc=$?
        fi
        if [ "$rc" -eq 0 ] && [ "${#missing[@]}" -gt 0 ]; then
          open -b "$BUNDLE_ID" --args "${missing[@]}" || rc=$?
        fi

        if [ "$rc" -ne 0 ]; then
          # No GUI session we could open into — fall back to the terminal.
          if [ -x "$TUI" ]; then exec "$TUI" ${args[@]+"${args[@]}"}; fi
          echo "tk: could not open TurboKod.app (rc=$rc) and no terminal frontend available." >&2
          exit "$rc"
        fi
        """
    }

    private func keyView() -> CellView? {
        // The git window acts for its project window (a chord the menu
        // replays lands in it through the core: `git_window_key`).
        if let w = NSApp.keyWindow, let v = gitWindowOwner(w) { return v }
        // The Turbo Vision look's dialog window acts for its project window
        // (a chord the menu replays lands in the dialog through the core).
        guard let view = NSApp.keyWindow?.cellView else { return nil }
        return view.surface == .dialog ? (view.mainPeer ?? view) : view
    }

    /// The project window's view whose git window `w` is.
    func gitWindowOwner(_ window: NSWindow) -> CellView? {
        guard let id = chromes.first(where: { $0.value.gitSurface?.gitWindow === window })?.key else { return nil }
        return views.first { ObjectIdentifier($0) == id }
    }

    @objc func newWindowAction() { _ = newWindow() }
    @objc func openAction() { openFilePanel(keyView()) }
    @objc func openProjectAction() { openProjectPanel(keyView()) }

    // The macOS app-menu convention on top of Mojo's items: "About"
    // followed by a separator.
    private func addAboutItem(to menu: NSMenu) {
        menu.addItem(NSMenuItem(title: "About TurboKod",
                                action: #selector(aboutAction),
                                keyEquivalent: ""))
        // Reopens the first-launch look / theme / font chooser any time.
        menu.addItem(NSMenuItem(title: "Welcome to TurboKod…",
                                action: #selector(welcomeAction),
                                keyEquivalent: ""))
        menu.addItem(.separator())
    }

    @objc func welcomeAction() { showWelcome(force: true) }

    // macOS "About TurboKod" — a small panel with a link to the project
    // on GitHub. Handled entirely in the Swift host (the item is a macOS
    // app-menu convention, not part of Mojo's shared menu).
    @objc func aboutAction() {
        let repoURL = "https://github.com/boxed/TurboKod"
        let alert = NSAlert()
        alert.messageText = "TurboKod"
        alert.informativeText = "Experimental IDE inspired by TurboC++ 3.\n\n\(repoURL)"
        if let icon = NSApp.applicationIconImage { alert.icon = icon }
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "View on GitHub")
        if alert.runModal() == .alertSecondButtonReturn,
           let url = URL(string: repoURL) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: action codes from Mojo (in-grid menu / Ctrl shortcuts)

    // CellView's keyDown / mouse handlers go through this one — they
    // always have a real view, so the source Desktop is that view's handle.
    func handleAction(_ code: Int32, view: CellView) {
        handleHostAction(code, sourceHandle: view.handle, view: view)
    }

    // Action codes the Mojo core bubbles up when an action can't be
    // handled below the frontend boundary — mirrors the ACT_* constants
    // in host_abi.mojo (kept in sync by hand; the C ABI is plain Int32).
    enum HostAction: Int32 {
        case none        = 0   // ACT_NONE — handled inside Desktop
        case quit        = 1   // ACT_QUIT
        case openFile    = 2   // ACT_OPEN_FILE
        case quickOpen   = 3   // ACT_QUICK_OPEN
        case openProject = 4   // ACT_OPEN_PROJECT
        case newWindow   = 5   // ACT_NEW_WINDOW (also Project ▸ recent)
        case closeWindow = 6   // ACT_CLOSE_WINDOW (Close project)
        // 7 was ACT_TOGGLE_FLOATING_PANELS: floating is a panel's dock
        // edge now (the core's View ▸ Float Panel), reserved.
        case toggleFloatingGit = 8     // ACT_TOGGLE_FLOATING_GIT
    }

    // Generalized action-code dispatch. The source `sourceHandle` is the
    // Mojo Desktop that produced this action (a real window's, or the
    // chrome desktop when a menu pick fired without a window). `view` is
    // the window the action came from (when one exists) so file/project
    // dialogs can land back in it — when nil we open a fresh window for
    // those, since dropping the user's pick on the floor is worse.
    func handleHostAction(_ code: Int32, sourceHandle: Int64, view: CellView?) {
        guard let action = HostAction(rawValue: code) else { return }
        switch action {
        case .none: break   // handled inside Desktop; nothing for the host
        case .quit: NSApp.terminate(nil)
        case .openFile, .quickOpen: openFilePanel(view)
        case .openProject: openProjectPanel(view)
        case .newWindow:
            // Two paths share this code: a plain File ▸ New window (no
            // payload) and a Project ▸ <recent> pick (path queued on the
            // source Desktop). We drain the pending project off the
            // *source* Desktop — that may be the chrome desktop when the
            // pick came from a no-window menu. If there's a path, spawn the
            // window at its remembered frame and load the project.
            let pending = takePendingNewWindowProject(sourceHandle)
            if let path = pending {
                // If this project is already open in a window, just bring
                // that window to the front instead of opening a duplicate.
                // Recents paths are realpath-canonical from the Mojo side,
                // so canonicalize the window's path the same way to match.
                let want = canonicalPath(path)
                if let existing = views.first(where: {
                    ($0.project).map { canonicalPath($0) == want } ?? false
                }) {
                    existing.window?.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                } else {
                    let v = newWindow(frame: loadProjectFrame(path))
                    openProject(v, path)
                }
            } else {
                _ = newWindow()
            }
        case .closeWindow:
            // "Close project". The window is the project on macOS, so close
            // it (same path as the red close button). The Project menu only
            // offers this when a project is open, so `view` is its window.
            if let view { closeWindow(view) }
        case .toggleFloatingGit:
            if let view { toggleFloatingGit(view.surface == .panels ? (view.mainPeer ?? view) : view) }
        }
    }

    // Dock drag-and-drop and "Open With": macOS hands us the dropped
    // folders/files here (folders are accepted because Info.plist
    // declares the public.folder document type). Before launch finishes
    // we buffer them — applicationDidFinishLaunching opens them in place
    // of restoring the session; after launch we open them immediately.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.isFileURL {
                if didFinishLaunchingDone { openDroppedPath(url.path) }
                else { pendingOpenPaths.append(url.path) }
            } else if url.scheme == "turbokod" {
                if didFinishLaunchingDone { openTurbokodURL(url) }
                else { pendingOpenURLs.append(url) }
            }
        }
    }

    // Handoff, both ways (`Handoff.type`; the phone app, app/ios, offers
    // and takes the same activity). It needs both apps signed by the same
    // team: a release build, not the ad-hoc signed one run_swift.sh makes.

    /// Offer the key window's focused file and line to the phone, kept up
    /// to date once a second; nothing while no editor has a file.
    func updateHandoff() {
        let view = NSApp.keyWindow?.cellView
        var shown: (path: String, row: Int)?
        if let handle = view?.handle,
           let data = readCoreData(&handoffBuf, { tk_desktop_focused_file(handle, $0, $1) }),
           let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let path = o["path"] as? String {
            shown = (path, o["row"] as? Int ?? 0)
        }
        guard shown?.path != handoffShown?.path || shown?.row != handoffShown?.row else { return }
        handoffShown = shown
        guard let shown else {
            handoffActivity?.invalidate()
            handoffActivity = nil
            return
        }
        let a: NSUserActivity
        if let existing = handoffActivity, existing.title == (shown.path as NSString).lastPathComponent {
            a = existing
        } else {
            handoffActivity?.invalidate()
            a = NSUserActivity(activityType: Handoff.type)
            a.title = (shown.path as NSString).lastPathComponent
            a.isEligibleForHandoff = true
            handoffActivity = a
        }
        a.addUserInfoEntries(from: ["file": shown.path, "line": shown.row + 1, "host": Handoff.hostname])
        a.becomeCurrent()
        a.needsSave = true
    }

    /// Tell the phones when a Claude session starts waiting (`ClaudePush`).
    func pushClaude() {
        // A capture has a home of its own, but `NSHomeDirectory` ignores
        // that: it would find the user's key and wake their real phone.
        guard !isCapturing else { return }
        var handles = views.map { $0.handle }.filter { $0 != 0 }
        if chromeDesktop != 0 { handles.append(chromeDesktop) }
        claudePush.tick { request in
            var req = Array(request.utf8)
            var out = [UInt8](repeating: 0, count: 1 << 16)
            let n = handles.withUnsafeBufferPointer { hb in
                req.withUnsafeMutableBufferPointer { rb in
                    out.withUnsafeMutableBufferPointer { ob in
                        tk_remote_ask(Int64(Int(bitPattern: hb.baseAddress)), Int64(hb.count),
                                      Int64(Int(bitPattern: rb.baseAddress)), Int64(rb.count),
                                      Int64(Int(bitPattern: ob.baseAddress)), Int64(ob.count))
                    }
                }
            }
            return n > 0 && Int(n) <= out.count ? Data(out[0..<Int(n)]) : nil
        }
    }

    func application(_ application: NSApplication, willContinueUserActivityWithType type: String) -> Bool {
        type == Handoff.type
    }

    /// The phone's file and line: opened as a `turbokod://open` link is,
    /// if the file is on this Mac (another Mac on the account may be the
    /// one the phone is reading from).
    func application(_ application: NSApplication, continue userActivity: NSUserActivity,
                     restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        guard userActivity.activityType == Handoff.type,
              let file = userActivity.userInfo?["file"] as? String,
              FileManager.default.fileExists(atPath: file),
              var components = URLComponents(string: "turbokod://open")
        else { return false }
        components.queryItems = [URLQueryItem(name: "file", value: file)]
        if let line = userActivity.userInfo?["line"] as? Int {
            components.queryItems?.append(URLQueryItem(name: "line", value: String(line)))
        }
        guard let url = components.url else { return false }
        if didFinishLaunchingDone { openTurbokodURL(url) } else { pendingOpenURLs.append(url) }
        return true
    }

    // Handle a turbokod://open?file=X&line=N URL: open the file (1-based
    // `line`, optional) and jump the cursor there. Route into an already-open
    // project window whose project contains the file when there is one, so a
    // link to a file in an open project lands in that project's window rather
    // than spawning a bare file window.
    func openTurbokodURL(_ url: URL) {
        guard url.host == "open" || url.path == "open" || url.host == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems,
              let file = items.first(where: { $0.name == "file" })?.value,
              !file.isEmpty
        else { return }
        // URL line is 1-based (matching editor line numbers); the Mojo
        // side wants 0-based. Absent/malformed → open at the top.
        var line0 = 0
        if let lineValue = items.first(where: { $0.name == "line" })?.value,
           let n = Int(lineValue), n > 0 { line0 = n - 1 }

        let host = projectWindow(containing: file)
        let v = host ?? newWindow()
        if let host { focusWindow(host) }
        openFileAt(v, file, line0, 0)
    }

    /// The open project window whose project is `path` or holds it — the
    /// innermost one when projects nest.
    func projectWindow(containing path: String) -> CellView? {
        let target = canonicalPath(path)
        var best: CellView?
        var bestLen = -1
        for v in views where v.surface == .main {
            guard let p = v.project else { continue }
            let project = canonicalPath(p)
            if (target == project || target.hasPrefix(project + "/")) && project.count > bestLen {
                best = v
                bestLen = project.count
            }
        }
        return best
    }

    /// Bring a project window forward (out of the Dock if minimized).
    func focusWindow(_ view: CellView) {
        guard let window = view.window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func openFileAt(_ view: CellView, _ path: String, _ line: Int, _ character: Int) {
        withUTF8Arg(path) { ptr, len in
            tk_desktop_open_file_at(view.handle, ptr, len, Int64(line), Int64(character),
                                    Int64(view.cols()), Int64(view.rows()))
        }
        if view.project == nil { setWindowPath(view, path) }
        view.needsDisplay = true
    }

    // Open one forwarded filesystem path (`tk <path>`, a Dock drop, Open
    // With). A project that's already open just comes forward; a file
    // inside an open project opens in that project's window. Otherwise it gets a
    // fresh window: a directory becomes a project at its remembered frame
    // (the Mojo core records it into the recent-projects list via
    // open_project → _set_project); anything else opens as a file buffer.
    func openDroppedPath(_ path: String) {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
        else { return }
        if let host = projectWindow(containing: path) {
            if !isDir.boolValue {
                focusWindow(host)
                openFile(host, path)
                return
            }
            // A subfolder of an open project is a project of its own.
            if canonicalPath(host.project ?? "") == canonicalPath(path) {
                focusWindow(host)
                return
            }
        }
        if isDir.boolValue {
            persistSession = true
            let v = newWindow(frame: loadProjectFrame(path))
            openProject(v, path)
        } else {
            let v = newWindow()
            openFile(v, path)
        }
    }

    // Resolve symlinks + normalize so two spellings of the same project
    // path compare equal. Mirrors the Mojo side's realpath() (which is
    // how paths land in the recent-projects list).
    private func canonicalPath(_ p: String) -> String {
        return URL(fileURLWithPath: p).resolvingSymlinksInPath().path
    }

    // MARK: tasks (docs/tasks.md)

    private func coreText(_ fn: (Int64, Int64) -> Int64) -> String? {
        var buf = [UInt8](repeating: 0, count: 4096)
        return readCoreData(&buf, fn).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// The task group (main checkout) of the window's repository; nil with
    /// no project.
    func taskGroup(_ view: CellView) -> String? {
        guard view.handle != 0 else { return nil }
        return coreText { tk_desktop_task_group(view.handle, $0, $1) }
    }

    func viewForTask(_ path: String) -> CellView? {
        // A window with no project, named by its project tab (`#<owner>`).
        if path.hasPrefix("#") {
            return views.first { $0.handle != 0 && projectTabKey($0) == path }
        }
        return views.first { v in
            v.handle != 0 && coreText { tk_desktop_project(v.handle, $0, $1) } == path
        }
    }

    /// Act on the task requests the Desktops queued: show a task — its
    /// window, opened in the frame of the one on screen if it has none —
    /// hiding the repository's other task windows; or close one being
    /// removed.
    func drainTaskRequests() -> Bool {
        var changed = false
        while let req = coreText({ tk_task_registry_take(SharedTasks.registry, $0, $1) }) {
            guard let newline = req.firstIndex(of: "\n") else { continue }
            let op = String(req[..<newline])
            let path = String(req[req.index(after: newline)...])
            if op == "show" {
                showTask(path)
            } else if op == "close", let v = viewForTask(path) {
                closeWindow(v)
            }
            changed = true
        }
        return changed
    }

    func showTask(_ path: String) {
        let from = views.first { $0.window?.isKeyWindow == true }
            ?? frontProjectView()
        let target: CellView
        if let v = viewForTask(path) {
            target = v
        } else {
            // A window with no project that has closed since: nothing to show.
            guard !path.hasPrefix("#") else { return }
            target = newWindow(frame: from?.window?.frame)
            openProject(target, path)
        }
        guard let window = target.window else { return }
        if let f = from?.window, f !== window {
            window.setFrame(f.frame, display: false)
        }
        // The other task windows of the repository step out of the way —
        // with projects as tabs, every other project window.
        let unified = projectTabsOn
        let group = taskGroup(target)
        for v in views where v !== target && v.window?.isVisible == true
            && (unified || (group != nil && taskGroup(v) == group)) {
            hideTaskWindow(v)
        }
        window.makeKeyAndOrderFront(nil)
        if let pair = panels[ObjectIdentifier(target)],
           tk_desktop_panels_visible_count(target.handle) > 0 {
            pair.window.orderFront(nil)
        }
        target.redraw()
        saveSession()
    }

    // MARK: projects as tabs (docs/project-tabs.md)

    /// View ▸ Projects as Tabs. The setting is global, so any window's
    /// Desktop answers.
    var projectTabsOn: Bool {
        guard let view = views.first(where: { $0.handle != 0 }) else { return false }
        return tk_desktop_project_tabs_on(view.handle) != 0
    }

    /// The project tab `v` is on: its repository, its project, or
    /// `#<owner>` with no project.
    func projectTabKey(_ view: CellView) -> String? {
        guard view.handle != 0 else { return nil }
        return coreText { tk_desktop_project_tab_key(view.handle, $0, $1) }
    }

    /// The frontmost project window on screen.
    func frontProjectView() -> CellView? {
        for w in NSApp.orderedWindows where w.isVisible {
            if let index = windows.firstIndex(of: w), views[index].handle != 0 { return views[index] }
        }
        return nil
    }

    /// The window stepped out of the way that should come forward: one on
    /// tab `key` if any, else the one most recently key.
    func mostRecentHidden(preferring key: String?) -> CellView? {
        let hidden = views.filter { $0.handle != 0 && isHiddenTask($0) }
        let recency = { (v: CellView) in self.lastKeyTick[ObjectIdentifier(v)] ?? -1 }
        if let key = key {
            let same = hidden.filter { projectTabKey($0) == key }
            if let v = same.max(by: { recency($0) < recency($1) }) { return v }
        }
        return hidden.max(by: { recency($0) < recency($1) })
    }

    /// Keep the mode's one rule each tick: while it's on, one project
    /// window on screen — the frontmost — and the others ordered out in its
    /// frame (a new one, or one brought back from the Dock, takes over).
    /// Turned off, the windows come back, one per repository (its tasks
    /// still share one), cascaded from the one on screen. True when
    /// anything changed.
    func pollProjectTabsMode() -> Bool {
        let on = projectTabsOn
        let was = projectTabsWasOn
        projectTabsWasOn = on
        if on {
            let shown = views.filter { $0.handle != 0 && $0.window?.isVisible == true }
            guard shown.count > 1, let keep = frontProjectView(),
                  let f = keep.window?.frame else { return false }
            for v in shown where v !== keep {
                v.window?.setFrame(f, display: false)
                hideTaskWindow(v)
            }
            saveSession()
            return true
        }
        guard was else { return false }
        let groupOf = { (v: CellView) in self.taskGroup(v) ?? self.projectTabKey(v) ?? "" }
        var groups = Set(views.filter { $0.handle != 0 && $0.window?.isVisible == true }.map(groupOf))
        let front = frontProjectView()?.window?.frame
        var topLeft = front.map { NSPoint(x: $0.minX, y: $0.maxY) } ?? NSPoint(x: 40, y: 40)
        let recency = { (v: CellView) in self.lastKeyTick[ObjectIdentifier(v)] ?? -1 }
        var changed = false
        for v in views.filter({ $0.handle != 0 && isHiddenTask($0) }).sorted(by: { recency($0) > recency($1) }) {
            let g = groupOf(v)
            guard !groups.contains(g), let window = v.window else { continue }
            groups.insert(g)
            topLeft = window.cascadeTopLeft(from: topLeft)
            window.orderFront(nil)
            fitWindowToScreen(window)
            changed = true
        }
        if changed { saveSession() }
        return changed
    }

    /// A click on one of `v`'s project tabs (native or Platinum).
    func selectProjectTab(_ view: CellView, _ index: Int) {
        guard view.handle != 0 else { return }
        tk_desktop_project_tab_select(view.handle, Int64(index))
        _ = drainTaskRequests()
    }

    /// A project tab's close button: close every window on that tab — the
    /// ones out of sight first, so the one on screen hands the frame on
    /// to another tab's as it goes.
    func closeProjectTab(_ path: String) {
        guard let v = viewForTask(path), let key = projectTabKey(v) else { return }
        let members = views.filter { $0.handle != 0 && projectTabKey($0) == key }
        for m in members.filter({ isHiddenTask($0) }) + members.filter({ !isHiddenTask($0) }) {
            if let w = m.window { _ = windowShouldClose(w) }
        }
    }

    /// Show / hide / refresh `v`'s project tab strip in the macOS-style
    /// look: a titlebar accessory over the file tabs. True when it changed.
    func pollProjectStrip(_ view: CellView) -> Bool {
        guard let window = view.window else { return false }
        let id = ObjectIdentifier(view)
        let data = tk_desktop_native_ui(view.handle) != 0
            ? readCoreData(&projectTabsBuf, { tk_desktop_project_tabs(view.handle, $0, $1) }) : nil
        if chromes[id]?.projectStrip == nil {
            guard data != nil else { return false }
            let strip = TabStripView(frame: NSRect(x: 0, y: 0, width: 400, height: TabStripView.height))
            let acc = NSTitlebarAccessoryViewController()
            acc.layoutAttribute = .bottom
            acc.view = strip
            strip.onSelect = { [weak self, weak view] i in if let view { self?.selectProjectTab(view, i) } }
            strip.onClose = { [weak self, weak strip] i in
                guard let strip = strip, i < strip.tabs.count else { return }
                self?.closeProjectTab(strip.tabs[i].path)
            }
            // Above the file tabs.
            window.insertTitlebarAccessoryViewController(acc, at: 0)
            chrome(id).projectStrip = (acc, strip)
        }
        guard let entry = chromes[id]?.projectStrip else { return false }
        var changed = false
        if let data = data { changed = entry.strip.update(from: data) }
        let hidden = data == nil || entry.strip.tabs.isEmpty
        if entry.accessory.isHidden != hidden {
            entry.accessory.isHidden = hidden
            changed = true
        }
        return changed
    }

    /// Order a task window out with its floating panels; it keeps ticking
    /// (`tickOnly`), so its Claude sessions still ping.
    func hideTaskWindow(_ view: CellView) {
        panels[ObjectIdentifier(view)]?.window.orderOut(nil)
        view.window?.orderOut(nil)
    }

    /// Whether a window is a task window stepped out of the way, rather
    /// than closed or minimized.
    func isHiddenTask(_ view: CellView) -> Bool {
        guard let window = view.window else { return false }
        return !window.isVisible && !window.isMiniaturized
    }

    // Pull the path the Mojo Desktop queued when the user picked a
    // recent project from the right-aligned Project menu. Returns nil
    // when no path is queued (the usual case for File ▸ New window).
    private func takePendingNewWindowProject(_ handle: Int64) -> String? {
        var buf = [UInt8](repeating: 0, count: 1024)
        return readCoreData(&buf, { tk_desktop_take_pending_new_window_project(handle, $0, $1) })
            .flatMap { String(data: $0, encoding: .utf8) }
    }

    // MARK: windows + desktops

    /// Push the system font-family list onto a Desktop so its Settings ▸
    /// Font pickers are populated. First call pays the FontCatalog scan;
    /// the result is a cached static, so later calls are cheap.
    func applyFontOptions(to handle: Int64) {
        let families = FontCatalog.families.joined(separator: "\n")
        withUTF8Arg(families) { ptr, len in tk_desktop_set_font_options(handle, ptr, len) }
    }

    /// Run once, right after the first frame is on screen. This is where the
    /// deferred startup work lands so it never delays the window appearing:
    /// the user's interactive $PATH recovery (slow login shell) and the
    /// monospace-family scan (applied to every open Desktop). Both are
    /// idempotent, so a stray second call is harmless.
    func afterFirstFrame() {
        tk_recover_user_shell_path()
        fontOptionsReady = true
        for v in views where v.handle != 0 { applyFontOptions(to: v.handle) }
        if chromeDesktop != 0 { applyFontOptions(to: chromeDesktop) }
        showWelcomeIfNeeded()
        // The first frame ran session restore, so the focused editor now
        // exists — refresh the menu to pick up its editor-dependent items
        // (Edit / View). Doing it here, off the first paint, means the menu
        // tracks the window instead of waiting for NSApp.isActive (which can
        // lag a Dock launch by hundreds of ms — the visible stale-menu bug).
        refreshMenu()
    }

    @discardableResult
    func newWindow(frame: NSRect? = nil) -> CellView {
        let h = tk_desktop_new()
        // Every window shares one language-server pool, so a server that
        // supports multi-root runs once for all open projects instead of
        // once per window. TK_LSP_PRIVATE=1 gives each window its own.
        if ProcessInfo.processInfo.environment["TK_LSP_PRIVATE"] == nil {
            tk_desktop_set_lsp_pool(h, SharedLsp.pool)
        }
        // ...and one copy of the spelling dictionary.
        tk_desktop_set_spell_base(h, SharedSpelling.base)
        // ...and one compiled copy of each language's grammar.
        tk_desktop_set_grammar_store(h, SharedGrammars.store)
        // ...and one task registry, so each window's Tasks panel sees what
        // the other tasks are doing.
        tk_desktop_set_task_registry(h, SharedTasks.registry)
        // Tell the Desktop the host owns the menu surface — it stops painting
        // the in-grid menu bar and stops routing top-row mouse / Alt-letter
        // mnemonic events to it. We mirror the menu via tk_desktop_menu_snapshot.
        // TK_MENU_INGRID=1 skips the handoff so the classic in-grid menu bar
        // stays visible — scripts/screenshots.sh uses it for the terminal-style
        // README hero shot.
        if ProcessInfo.processInfo.environment["TK_MENU_INGRID"] == nil {
            tk_desktop_set_host_owns_menu(h, 1)
        }
        // The host draws the editor body popups' drop shadows as a real
        // translucent layer (drawPopupShadow) so they composite correctly over
        // the sub-cell smooth-scroll body instead of tearing. The core stops
        // baking the cell shadow under those popups.
        tk_desktop_set_host_owns_shadows(h, 1)
        // Likewise the Settings view renders in its own native window (see
        // dialogWins) — the main surface skips the in-grid overlay and
        // stays interactive while Settings is open.
        tk_desktop_set_settings_detached(h, 1)
        // Register the system's monospace families so the Settings view grows
        // its Font section (the terminal frontend never does this). The scan
        // is ~140 ms and only feeds the Settings picker — which can't be open
        // before the first frame — so defer it until afterFirstFrame on the
        // launch window. Windows opened later (fontOptionsReady already true)
        // apply the cached list inline.
        if fontOptionsReady { applyFontOptions(to: h) }
        let view = CellView()
        view.handle = h
        // With projects as tabs a new project opens in the frame of the
        // one on screen, as a tab of it.
        var frame = frame
        if projectTabsOn, let f = frontProjectView()?.window?.frame { frame = f }
        let initial = frame ?? NSRect(x: 0, y: 0, width: 1000, height: 640)
        let window = MainWindow(contentRect: initial,
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
        // We own session persistence; opt out of macOS window restoration so
        // no per-window state is saved and no post-crash "reopen windows?"
        // dialog appears. See NSQuitAlwaysKeepsWindows in didFinishLaunching.
        window.isRestorable = false
        window.title = "TurboKod"
        window.delegate = self
        window.contentView = view
        window.makeFirstResponder(view)
        window.acceptsMouseMovedEvents = true
        if let f = frame {
            // Restored: place at the saved screen-coord frame.
            window.setFrame(f, display: false)
        } else {
            // Fresh: cascade so multiple New Window clicks don't stack.
            window.cascadeTopLeft(from: NSPoint(x: 40, y: 40))
        }
        fitWindowToScreen(window)
        // Put on the look's own frame before the window first shows, so it
        // doesn't open with a title bar and swap on the first tick.
        _ = pollTVChrome(view)
        _ = pollPlatinumChrome(view)
        window.makeKeyAndOrderFront(nil)
        windows.append(window)
        views.append(view)
        let openedFrame = window.frame
        print("window opened — total open: \(views.count)"
            + " frame: \(Int(openedFrame.origin.x)),\(Int(openedFrame.origin.y))"
            + " \(Int(openedFrame.size.width))x\(Int(openedFrame.size.height))")
        // With projects as tabs the next tick orders the others out: not
        // here, where a session restore is still putting windows back.
        return view
    }

    // Title the window after `path` and give it that path's proxy icon.
    private func setWindowPath(_ view: CellView, _ path: String) {
        guard let window = view.window else { return }
        let url = URL(fileURLWithPath: path)
        window.title = url.lastPathComponent
        window.representedURL = url
    }

    func openFile(_ view: CellView, _ path: String) {
        withUTF8Arg(path) { ptr, len in
            tk_desktop_open_file(view.handle, ptr, len, Int64(view.cols()), Int64(view.rows()))
        }
        // File-only windows (no project loaded): title + proxy track the
        // file itself. When a project is loaded the title is the project
        // name and stays put even as additional files are opened — the
        // window represents the project, not the active buffer.
        if view.project == nil { setWindowPath(view, path) }
        view.needsDisplay = true
    }

    func openProject(_ view: CellView, _ path: String) {
        withUTF8Arg(path) { ptr, len in tk_desktop_open_project(view.handle, ptr, len) }
        view.project = path
        // Title + proxy icon: macOS convention is for project/document
        // windows to show the project name with a draggable folder proxy
        // icon next to it. `representedURL` is what makes the proxy appear;
        // AppKit picks up the icon from the URL itself (the OS folder icon
        // for a directory, the file's icon for a file). Cmd-click the title
        // for the path popover; drag the icon to other apps.
        setWindowPath(view, path)
        // Apply the per-display-config layout: size the window and float or
        // dock the tool panels per what was saved for the current set of
        // screens. New-window-at-launch paths pre-apply the main frame via
        // newWindow(frame:) so there's no visible resize flash; this also
        // restores the floating panel window when the config calls for it.
        applyGeometryForCurrentConfig(view)
        saveSession()
        view.needsDisplay = true
    }

    // One NSOpenPanel for files (multi-select) or a directory (single).
    // nil when the user cancels.
    private func runOpenPanel(directories: Bool) -> [URL]? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !directories
        panel.canChooseDirectories = directories
        panel.allowsMultipleSelection = !directories
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return nil }
        return panel.urls
    }

    // File ▸ Open…: load the picks into `v`, or into a fresh window when
    // no window is open (dropping the user's pick on the floor is worse).
    func openFilePanel(_ view: CellView?) {
        guard let urls = runOpenPanel(directories: false) else { return }
        let target = view ?? newWindow()
        for url in urls { openFile(target, url.path) }
    }

    func openProjectPanel(_ view: CellView?) {
        guard let url = runOpenPanel(directories: true)?.first else { return }
        // Already open: bring that window forward, as Project ▸ <recent>
        // does. Two windows on one project write over each other's
        // per-project state — the untitled drafts among it.
        let want = canonicalPath(url.path)
        if let existing = views.first(where: {
            ($0.project).map { canonicalPath($0) == want } ?? false
        }) {
            existing.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        // A window already showing a project can't swap its root in
        // place — the Mojo Desktop is one-project-per-window and
        // open_project no-ops once a project is set (so the pick
        // would silently do nothing and never reach the recents
        // list). Open it in a fresh window instead, matching how
        // Project ▸ <recent> behaves. An empty/file-only window
        // adopts the project directly.
        if let view, view.project == nil {
            openProject(view, url.path)
        } else {
            openProject(newWindow(frame: loadProjectFrame(url.path)), url.path)
        }
    }

    func closeWindow(_ view: CellView) {
        if let index = views.firstIndex(where: { $0 === view }) {
            // performClose routes through `windowShouldClose` (our safe path).
            // NSWindow.close() bypasses it and tears down via `windowWillClose`,
            // which lands in a Sequoia AppKit regression (see windowShouldClose).
            windows[index].performClose(nil)
        }
    }

    // macOS Sequoia (Darwin 24.x) AppKit regression: the standard close
    // cascade — `performClose` (or `close`) → `windowWillClose` → AppKit
    // window teardown — segfaults inside `objc_autoreleasePoolPop` on the
    // next runloop turn (`AutoreleasePoolPage::releaseUntil` releasing an
    // object at ~0x20). Reproducible in a stub Swift app with a single
    // empty NSWindow and no delegate or custom view — i.e. the bug is in
    // AppKit's own teardown, not user code.
    //
    // Workaround: intercept at `windowShouldClose` (which runs *before*
    // AppKit starts the broken cascade), do all our cleanup + `orderOut`,
    // and return `false` so AppKit skips the teardown entirely. The window
    // object is technically leaked (still owned by AppKit's NSApp.windows),
    // but it's hidden and our handle/Desktop are freed — a small price for
    // not segfaulting. `windowWillClose` is intentionally not implemented;
    // returning false here means it never fires.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Closing a panel window closes every panel in it — the Desktop
        // lives on the project window, which stays open. The window isn't
        // torn down: the tick's auto-hide orders it out once the panels are
        // gone (ordering it out here would flash it back for the frame
        // before the debug / test panes hide), and as the kinds still
        // float, the next panel opened brings it back where it was.
        if let entry = panels.first(where: { $0.value.window === sender }) {
            if let main = mainViewByObjectId(entry.key) {
                tk_desktop_close_floating_panels(main.handle)
                main.redraw()
            }
            return false
        }
        // Closing a dialog window (Settings) via the red
        // button closes the view on the Mojo side too (the reverse of the
        // active-flag poll that opened the window).
        for d in dialogSurfaces {
            if let entry = dialogWins[d.surface]?.first(where: { $0.value.window === sender }) {
                if let main = mainViewByObjectId(entry.key) {
                    d.close(main.handle)
                    closeDialogWindow(d.surface, for: main)
                }
                return false
            }
        }
        guard let index = windows.firstIndex(of: sender) else { return false }
        let v = views[index]
        // Capture the final geometry (including floating state + panel frame)
        // before teardown so the next open restores it, then drop the panel
        // window — without double-freeing the shared Desktop handle.
        if !isTerminating { saveGeometryFor(v) }
        // A task window closing while it's the one on screen hands the
        // frame to another of the repository's task windows, which would
        // otherwise stay out of sight with nothing to bring them back.
        let group = isTerminating || isHiddenTask(v) ? nil : taskGroup(v)
        // With projects as tabs, any project window takes over the frame:
        // the closing tab's next, else the one most recently in front.
        let unified = !isTerminating && !isHiddenTask(v) && projectTabsOn
        let tabKey = unified ? projectTabKey(v) : nil
        lastKeyTick[ObjectIdentifier(v)] = nil
        closePanelWindow(for: v, save: false)
        for d in dialogSurfaces { closeDialogWindow(d.surface, for: v, focusMain: false) }
        let handle = v.handle
        v.handle = 0
        windows.remove(at: index)
        views.remove(at: index)
        dropOverlays(for: v)
        // Close is instant; the language servers get their goodbye in the
        // background. `begin_close` terminates every child except the LSP
        // transports and sends each server `shutdown`, then we poll off the
        // runloop and free once they've answered. Blocking here instead
        // would stall the close by however long the slowest server takes.
        //
        // During a Cmd+Q cascade there is no "later" to drain on — the
        // process exits as soon as applicationShouldTerminate returns — so
        // that path takes the blocking teardown.
        if isTerminating {
            tk_desktop_free(handle)
        } else {
            tk_desktop_begin_close(handle)
            drainClosingDesktop(handle, deadline: Date().addingTimeInterval(2.0))
        }
        // Save the session each time a window closes so the on-disk state
        // matches what's open. `isTerminating` (set by applicationShould
        // Terminate during Cmd+Q) suppresses these mid-quit saves so they
        // don't rewrite the file as windows drop one-by-one.
        if !isTerminating { saveSession() }
        sender.orderOut(nil)
        let next = unified
            ? mostRecentHidden(preferring: tabKey)
            : group.flatMap { g in views.first(where: { isHiddenTask($0) && taskGroup($0) == g }) }
        if let next = next, let nextWindow = next.window {
            nextWindow.setFrame(sender.frame, display: false)
            nextWindow.makeKeyAndOrderFront(nil)
            saveSession()
        }
        return false
    }

    /// Poll a closing Desktop until its language servers have finished the
    /// LSP `shutdown` → `exit` handshake, then free it.
    ///
    /// Re-arms itself every 25 ms rather than looping, so the runloop stays
    /// responsive — the whole point is that the window is already gone. The
    /// `deadline` is the backstop: a server that never answers gets SIGTERM
    /// from `tk_desktop_free`, which is exactly what happened unconditionally
    /// before this path existed. Freeing is therefore guaranteed on both
    /// branches, which matters because the handle owns child processes.
    func drainClosingDesktop(_ handle: Int64, deadline: Date) {
        if handle == 0 { return }
        if tk_desktop_close_poll(handle) == 1 || Date() >= deadline {
            tk_desktop_free(handle)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
            guard let self = self else {
                // The app is going away; don't strand the children.
                tk_desktop_free(handle)
                return
            }
            self.drainClosingDesktop(handle, deadline: deadline)
        }
    }

    // App stays alive with no windows open (Finder/Safari-style). The user
    // re-opens via the menu (File ▸ New Window / Open Project…). Quitting
    // requires explicit Cmd+Q (NSApp.terminate).
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ s: NSApplication) -> NSApplication.TerminateReply {
        // Snapshot the open windows + projects before exit so the next launch
        // restores them. `isTerminating` is checked by windowShouldClose to
        // suppress per-window saves during a Cmd+Q cascade (windows close one
        // by one; without the guard, each would rewrite the file with an
        // emptying list and the final state would be `no windows`).
        if !isTerminating {
            saveSession()
            isTerminating = true
        }
        // Hide every window (project windows, the floating panels, the git
        // and dialog windows) before the teardown below, so the app looks
        // gone the moment Cmd+Q lands however long the auto-saves and child
        // shutdown take. After `saveSession`, which records the frames.
        // Hiding the app too hands the menu bar to the next app; the flush
        // makes the window server act on both before the main thread is busy.
        for w in NSApp.windows where w.isVisible { w.orderOut(nil) }
        NSApp.hide(nil)
        CATransaction.flush()
        // AppKit doesn't ask the windows to close on terminate (no
        // `windowShouldClose`), so each Desktop's quit work is started
        // here: auto-save, and the drafts that keep what's still unsaved.
        // Skipped, the edits since the last save were gone. The handle is
        // zeroed first, as for a close: no tick may follow.
        for v in views where v.handle != 0 {
            let handle = v.handle
            v.handle = 0
            tk_desktop_begin_close(handle)
        }
        // Free the chrome Desktop so a clean leaks(1) run reports zero
        // hangers. The per-window Desktops are started on their close above
        // and go with the process; this is the one freed outright.
        if chromeDesktop != 0 {
            tk_desktop_free(chromeDesktop)
            chromeDesktop = 0
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ note: Notification) {
        // SIGTERM every spawned child (run target, LSP servers, pty
        // shells). The Rust shim has a dyld-terminator backstop for
        // this, but NSApp.terminate exits via _exit(), which skips
        // static terminators — without this explicit call a process
        // running in the Run pane would survive Cmd+Q.
        tk_terminate_all()
        tk_remote_close()
    }

    // MARK: app-level session (which windows + their projects)

    private func sessionPath() -> String { NSHomeDirectory() + "/.turbokod/native_session.txt" }

    // Per-line format: ``project\tx\ty\tw\th`` (TSV). Lines without tabs are
    // accepted as legacy project-only entries — they restore with a default
    // frame so old sessions still work.
    func loadSession() -> [(project: String, frame: NSRect?, hidden: Bool)] {
        guard let content = try? String(contentsOfFile: sessionPath(), encoding: .utf8)
        else { return [] }
        var out: [(String, NSRect?, Bool)] = []
        for line in content.split(separator: "\n") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            let project = String(parts[0])
            if project.isEmpty { continue }
            if parts.count >= 5,
               let x = Double(parts[1]), let y = Double(parts[2]),
               let w = Double(parts[3]), let h = Double(parts[4]),
               w > 0, h > 0 {
                let hidden = parts.count >= 6 && parts[5] == "hidden"
                out.append((project, NSRect(x: x, y: y, width: w, height: h), hidden))
            } else {
                out.append((project, nil, false))
            }
        }
        return out
    }

    func saveSession() {
        // The file is the user's own, whatever `HOME` a capture was given.
        guard persistSession, !isCapturing else { return }
        let dir = NSHomeDirectory() + "/.turbokod"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var lines: [String] = []
        for (view, window) in zip(views, windows) {
            guard let p = view.project else { continue }
            let frame = window.frame
            // A sixth column marks a task window stepped out of the way.
            lines.append("\(p)\t\(Int(frame.origin.x))\t\(Int(frame.origin.y))"
                       + "\t\(Int(frame.size.width))\t\(Int(frame.size.height))"
                       + (isHiddenTask(view) ? "\thidden" : ""))
        }
        let text = lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
        try? text.write(toFile: sessionPath(), atomically: true, encoding: .utf8)
    }

    // MARK: per-project NSWindow frame
    //
    // Lives at <project>/.turbokod/per_user/<USER>/native_window.json, matching
    // the existing session.json / view_states.json / breakpoints.json layout
    // the Mojo side uses for its own per-project state. Storing the frame
    // here (rather than only in ~/.turbokod/native_session.txt) means a
    // project remembers its window size/position even when:
    //   - opened in a fresh window mid-session (Open Project…),
    //   - opened from the CLI on a project not in the previous session,
    //   - moved to another machine that shares the project directory.
    // native_session.txt still records which projects to auto-open at next
    // launch; the per-project file is the source of truth for geometry.

    private func nativeWindowDir(_ project: String) -> String {
        return project + "/.turbokod/per_user/" + NSUserName()
    }

    private func nativeWindowPath(_ project: String) -> String {
        return nativeWindowDir(project) + "/native_window.json"
    }

    // Per-display-configuration geometry. The window size/position AND the
    // floating-vs-docked choice are remembered per display configuration, so a
    // roaming setup (laptop ± external display) restores the layout that
    // matched the screens it was last used with — and falls back to docked
    // when it meets a configuration it hasn't floated under. See
    // docs/floating-panels.md.
    struct PanelConfigEntry {
        var main: NSRect?       // project window frame for this config
        var floating: Bool      // were panels floated under this config?
        var panel: NSRect?      // panel window frame (when floating)
        var git: NSRect? = nil  // the git window's frame (when floating)
        var gitDocked: Bool? = nil  // git window over the project window?
    }
    struct ProjectGeometry {
        var last: NSRect?                       // fallback size for a new config
        var configs: [String: PanelConfigEntry] // keyed by displayConfigKey()
    }

    // A stable key for the current set of attached displays: each screen's
    // CGDisplay UUID (stable across disconnect/reconnect and reboot) plus its
    // pixel resolution, sorted so the key is order-independent. Distinct
    // setups (laptop-only vs laptop+4K vs laptop+ultrawide) get distinct keys.
    func displayConfigKey() -> String {
        var parts: [String] = []
        for screen in NSScreen.screens {
            var identity = "?"
            if let num = (screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value {
                let did = CGDirectDisplayID(num)
                if let uuid = CGDisplayCreateUUIDFromDisplayID(did) {
                    identity = CFUUIDCreateString(nil, uuid.takeRetainedValue()) as String
                } else {
                    identity = String(num)
                }
            }
            let f = screen.frame, s = screen.backingScaleFactor
            parts.append("\(identity)@\(Int(f.width * s))x\(Int(f.height * s))")
        }
        return parts.isEmpty ? "none" : parts.sorted().joined(separator: "|")
    }

    private func rectFromJSON(_ any: Any?) -> NSRect? {
        guard let arr = any as? [Any] else { return nil }
        let nums = arr.compactMap { ($0 as? NSNumber)?.doubleValue }
        guard nums.count == 4, nums[2] > 0, nums[3] > 0 else { return nil }
        return NSRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
    }

    private func jsonFromRect(_ rect: NSRect) -> [Int] {
        [Int(rect.origin.x), Int(rect.origin.y), Int(rect.size.width), Int(rect.size.height)]
    }

    func loadProjectGeometry(_ project: String) -> ProjectGeometry {
        var geom = ProjectGeometry(last: nil, configs: [:])
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: nativeWindowPath(project))),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return geom }
        // Legacy single-frame form ({"frame":[…]}) seeds `last` so existing
        // projects open at their remembered size (docked) and start recording
        // per-config state from there.
        if let legacy = rectFromJSON(obj["frame"]) { geom.last = legacy }
        if let last = rectFromJSON(obj["last"]) { geom.last = last }
        if let savedConfigs = obj["configs"] as? [String: Any] {
            for (k, v) in savedConfigs {
                guard let d = v as? [String: Any] else { continue }
                geom.configs[k] = PanelConfigEntry(
                    main: rectFromJSON(d["main"]),
                    floating: (d["floating"] as? Bool) ?? false,
                    panel: rectFromJSON(d["panel"]),
                    git: rectFromJSON(d["git"]),
                    gitDocked: d["gitDocked"] as? Bool)
            }
        }
        return geom
    }

    func saveProjectGeometry(_ project: String, _ geom: ProjectGeometry) {
        try? FileManager.default.createDirectory(
            atPath: nativeWindowDir(project), withIntermediateDirectories: true)
        var obj: [String: Any] = [:]
        if let last = geom.last { obj["last"] = jsonFromRect(last) }
        var savedConfigs: [String: Any] = [:]
        for (k, e) in geom.configs {
            var d: [String: Any] = ["floating": e.floating]
            if let m = e.main { d["main"] = jsonFromRect(m) }
            if let p = e.panel { d["panel"] = jsonFromRect(p) }
            if let g = e.git { d["git"] = jsonFromRect(g) }
            if let g = e.gitDocked { d["gitDocked"] = g }
            savedConfigs[k] = d
        }
        obj["configs"] = savedConfigs
        guard let data = try? JSONSerialization.data(
            withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: URL(fileURLWithPath: nativeWindowPath(project)), options: .atomic)
    }

    // Back-compat shim for the many call sites that just want a main-window
    // frame to open at: the current config's saved frame, else the last-used
    // size (else nil → caller's default).
    func loadProjectFrame(_ project: String) -> NSRect? {
        let geom = loadProjectGeometry(project)
        if let e = geom.configs[displayConfigKey()], let m = e.main { return m }
        return geom.last
    }

    // Read/modify/write the current config's entry, preserving every other
    // config's saved layout. A docked save keeps the last-known panel frame so
    // re-floating returns to the remembered size.
    private func recordProjectGeometry(
        _ project: String, main: NSRect, floating: Bool, panel: NSRect?) {
        updateGeometry(project, last: main) { e in
            e.main = main
            e.floating = floating
            if floating { e.panel = panel }
        }
    }

    /// Change the project's entry for the current display configuration in
    /// place, so every field `change` doesn't touch keeps its saved value.
    private func updateGeometry(
        _ project: String, last: NSRect? = nil, _ change: (inout PanelConfigEntry) -> Void) {
        var geom = loadProjectGeometry(project)
        if let last { geom.last = last }
        let key = displayConfigKey()
        var e = geom.configs[key] ?? PanelConfigEntry(main: nil, floating: false, panel: nil)
        change(&e)
        geom.configs[key] = e
        saveProjectGeometry(project, geom)
    }

    /// The project's git window frame under the current display
    /// configuration, if one was saved.
    func savedGitFrame(_ project: String) -> NSRect? {
        loadProjectGeometry(project).configs[displayConfigKey()]?.git
    }

    /// Whether the project's git window is docked over the project window
    /// (the default) under the current display configuration.
    func savedGitDocked(_ project: String) -> Bool {
        loadProjectGeometry(project).configs[displayConfigKey()]?.gitDocked ?? true
    }

    func recordGitDocked(_ project: String, _ docked: Bool) {
        updateGeometry(project) { $0.gitDocked = docked }
    }

    func recordGitFrame(_ project: String, _ frame: NSRect) {
        updateGeometry(project) { $0.git = frame }
    }

    // Capture a project window's full geometry — main frame, whether its
    // panels are currently floating, and the panel window frame — under the
    // current display config.
    private func saveGeometryFor(_ mainView: CellView) {
        guard let project = mainView.project, let mainWin = mainView.window else { return }
        let id = ObjectIdentifier(mainView)
        let floating = panels[id] != nil
        let panelWin = panels[id]?.window
        let panelFrame = panelWin.map { (($0.contentView as? PlatinumMainFrame)?.restingFrame) ?? $0.frame }
        recordProjectGeometry(project, main: chromes[id]?.platinumFrame?.restingFrame ?? mainWin.frame,
                              floating: floating, panel: panelFrame)
    }

    private func mainViewByObjectId(_ id: ObjectIdentifier) -> CellView? {
        return views.first { ObjectIdentifier($0) == id }
    }

    // MARK: live resize/move persistence

    // Snap interactive resizes to whole cells. cols()/rows() floor the content
    // area by CELL_W/CELL_H, so any leftover fractional-cell strip along the
    // right/bottom edge stays unpainted and reads as blank desktop background.
    // Flooring the content size to an exact multiple here makes the grid always
    // fill the window. Works off contentRect so the title-bar (and any side
    // chrome) is excluded; all our windows are CellView grids and share this
    // delegate, so every window snaps uniformly.
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let content = sender.contentRect(forFrameRect: sender.frame)
        let chromeW = sender.frame.width - content.width
        let chromeH = sender.frame.height - content.height
        let contentW = frameSize.width - chromeW
        let contentH = frameSize.height - chromeH
        let snapW = snapCells(contentW, CELL_W, min: 1)
        let snapH = snapCells(contentH, CELL_H, min: 1)

        return NSSize(width: snapW + chromeW, height: snapH + chromeH)
    }

    func windowDidResize(_ note: Notification) { scheduleFrameSave(note) }
    func windowDidMove(_ note: Notification)   { scheduleFrameSave(note) }

    // AppKit fires didResize/didMove on every frame of a live drag — debounce
    // to ~150 ms after the last event so we write once per gesture instead of
    // dozens of times. Cancelled-and-rescheduled rather than throttled so the
    // *final* frame is what lands on disk. Both the project window and its
    // panel window route here; either resolves to the project's main view, and
    // we snapshot the whole geometry (so moving the panel window records the
    // panel frame, moving the main window records the main frame).
    private func scheduleFrameSave(_ note: Notification) {
        guard let window = note.object as? NSWindow else { return }
        var mainView: CellView?
        if let index = windows.firstIndex(of: window) {
            mainView = views[index]
        } else {
            for (id, pair) in panels where pair.window === window {
                mainView = mainViewByObjectId(id)
            }
        }
        guard let main = mainView, main.project != nil else { return }
        let key = ObjectIdentifier(window)
        frameSaveTimers[key]?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) {
            [weak self, weak main] _ in
            if let main = main { self?.saveGeometryFor(main) }
            self?.frameSaveTimers.removeValue(forKey: key)
        }
        frameSaveTimers[key] = timer
    }

    // MARK: floating panels — window, toggle, restore, fallback

    // A second CellView over the project window's Desktop handle, rendering
    // one secondary surface (the tool panels, Settings, …).
    private func makeSurfaceView(for mainView: CellView, surface: CellSurface) -> CellView {
        let v = CellView()
        v.handle = mainView.handle    // shared Desktop, second surface
        v.surface = surface
        v.mainPeer = mainView
        return v
    }

    // Place the panel window beside the main window by default — to the right,
    // overflowing onto an external display when there is one, since that's the
    // common roaming target. Used only when no per-config panel frame is saved.
    private func defaultPanelFrame(beside mainWin: NSWindow) -> NSRect {
        let mainFrame = mainWin.frame
        let screen = mainWin.screen ?? NSScreen.main
        let w: CGFloat = 720, h = mainFrame.height
        var x = mainFrame.maxX + 20
        var y = mainFrame.origin.y
        if let other = NSScreen.screens.first(where: { $0 !== screen }) {
            // Prefer the secondary display's left edge.
            x = other.frame.origin.x + 40
            y = other.frame.origin.y + 40
        }
        return NSRect(x: x, y: y, width: w, height: h)
    }

    /// Shrink a project or panel window that doesn't fit its display
    /// (`frameFittedToScreen`), its grid kept to whole cells as a resize
    /// would (`windowWillResize`), top-left staying put.
    func fitWindowToScreen(_ window: NSWindow, fallback: NSScreen? = nil) {
        guard !window.styleMask.contains(.fullScreen) else { return }
        let frame = window.frame
        var g = frameFittedToScreen(frame, fallback: fallback ?? window.screen)
        if g.size != frame.size {
            let s = windowWillResize(window, to: g.size)
            g = NSRect(x: g.minX, y: g.maxY - s.height, width: s.width, height: s.height)
        }
        if g != frame { window.setFrame(g, display: window.isVisible) }
    }

    // True when `frame` is at least partly on some currently-attached screen —
    // the test that makes a vanished display fall back to docked.
    private func frameIsVisible(_ frame: NSRect) -> Bool {
        for s in NSScreen.screens where s.frame.intersects(frame) { return true }
        return false
    }

    // Open (or reposition) the panel window for a project window and let its
    // Desktop float panels there (the panels whose dock edge is Floating).
    private func showPanelWindow(for mainView: CellView, frame: NSRect?) {
        guard let mainWin = mainView.window else { return }
        let id = ObjectIdentifier(mainView)
        let panelView: CellView
        let window: NSWindow
        if let existing = panels[id] {
            panelView = existing.view; window = existing.window
        } else {
            panelView = makeSurfaceView(for: mainView, surface: .panels)
            window = UnconstrainedWindow(
                contentRect: frame ?? defaultPanelFrame(beside: mainWin),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false)
            window.delegate = self
            window.contentView = panelView
            window.makeFirstResponder(panelView)
            window.acceptsMouseMovedEvents = true
            window.title = (mainView.project.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "TurboKod") + " — Panels"
            panels[id] = (window: window, view: panelView)
        }
        if let f = frame { window.setFrame(f, display: false) }
        fitWindowToScreen(window, fallback: mainWin.screen)
        tk_desktop_set_float_allowed(mainView.handle, 1)
        // In its look's frame before it shows, not a tick after.
        _ = pollTVPanelChrome(window, panelView)
        _ = pollPlatinumPanelChrome(window, panelView)
        // orderFront (not makeKey): toggling panels on shouldn't yank keyboard
        // focus off the editor. The user clicks into the panel window when
        // they want to drive the terminal/debugger there. Skip the show when
        // there are no panels yet — the tick-loop auto-hide owns visibility,
        // and ordering an empty window front here would flash it for one tick.
        if tk_desktop_panels_visible_count(mainView.handle) > 0 {
            window.orderFront(nil)
        }
        mainView.redraw()
        panelView.redraw()
    }

    // Tear the panel window down. Its floating panels dock on their home
    // edges while it's gone (they keep floating as their choice: a display
    // configuration that has the window again shows them there).
    private func closePanelWindow(for mainView: CellView, save: Bool = true) {
        let id = ObjectIdentifier(mainView)
        guard let pair = panels[id] else {
            tk_desktop_set_float_allowed(mainView.handle, 0)
            return
        }
        panels.removeValue(forKey: id)
        dropOverlays(for: pair.view)
        pair.view.handle = 0          // shared handle is owned by the main view
        tk_desktop_set_float_allowed(mainView.handle, 0)
        pair.window.orderOut(nil)     // see windowShouldClose (Sequoia teardown)
        mainView.redraw()
        if save && !isTerminating { saveGeometryFor(mainView) }
    }

    // A panel was floated (View ▸ Float Panel, a pane's dock menu) while the
    // project had no panel window: open one at the frame saved for this
    // display configuration, if any, and record that it floats here.
    func openPanelWindow(_ mainView: CellView) {
        if panels[ObjectIdentifier(mainView)] != nil { return }
        let saved = mainView.project.flatMap {
            loadProjectGeometry($0).configs[displayConfigKey()]?.panel
        }
        showPanelWindow(for: mainView, frame: saved)
        saveGeometryFor(mainView)
    }

    // View ▸ Floating git window — the git window's dock box from the menu.
    // Open, it floats or docks now (and comes forward, so the change shows);
    // closed, the choice is remembered for the next time it opens.
    func toggleFloatingGit(_ mainView: CellView) {
        if let git = chromes[ObjectIdentifier(mainView)]?.gitSurface, let p = git.gitPlacement {
            p.toggle()
            git.raise()
            return
        }
        guard let project = mainView.project else { return }
        let docked = !savedGitDocked(project)
        recordGitDocked(project, docked)
        tk_desktop_set_git_docked(mainView.handle, docked ? 1 : 0)
    }

    // MARK: standalone dialog windows (Settings)

    /// Open or close `v`'s dialog-surface windows (Settings) to match the
    /// core. True when one changed.
    private func syncSurfaceWindows(_ view: CellView) -> Bool {
        var changed = false
        let id = ObjectIdentifier(view)
        for d in dialogSurfaces {
            let open = dialogWins[d.surface]?[id] != nil
            let active = d.isActive(view.handle) != 0
            if active && !open {
                showDialogWindow(d, for: view); changed = true
            } else if !active && open {
                closeDialogWindow(d.surface, for: view); changed = true
            }
        }
        return changed
    }

    /// Right after input to one of `v`'s dialog windows: close whichever
    /// the input closed in the core, without waiting for the next tick.
    func syncDialogWindows(_ view: CellView) {
        guard view.handle != 0 else { return }
        _ = syncSurfaceWindows(view)
        _ = pollTVDialog(view)
    }

    private func showDialogWindow(_ d: DialogSurface, for mainView: CellView) {
        guard let mainWin = mainView.window else { return }
        let id = ObjectIdentifier(mainView)
        let dialogView: CellView
        let window: NSWindow
        if let existing = dialogWins[d.surface]?[id] {
            dialogView = existing.view; window = existing.window
        } else {
            dialogView = makeSurfaceView(for: mainView, surface: d.surface)
            // Centered over the project window.
            let w = d.cols * CELL_W, h = d.rows * CELL_H
            let mainFrame = mainWin.frame
            let rect = NSRect(x: mainFrame.midX - w / 2, y: mainFrame.midY - h / 2, width: w, height: h)
            if tk_desktop_tv_frame(mainView.handle) != 0 {
                // The Turbo Vision look: no macOS title bar. The core paints
                // the frame, title and close box in the cells, like the
                // look's dialog windows (`TVDialogWindow`).
                window = TVCellWindow.make(rect, .resizable, view: dialogView, deferred: false)
                dialogView.onChromeMouse = { [weak dialogView] e in
                    guard let dialogView = dialogView else { return false }
                    return TVDialogWindow.chromeMouse(e, view: dialogView, resizable: true)
                }
                tvSettingsShadows[ObjectIdentifier(window)] = RetroShadow(under: window)
            } else {
                window = UnconstrainedWindow(
                    contentRect: rect, styleMask: [.titled, .closable, .resizable],
                    backing: .buffered, defer: false)
            }
            window.delegate = self
            window.contentView = dialogView
            window.makeFirstResponder(dialogView)
            window.acceptsMouseMovedEvents = true
            window.title = d.title
            dialogWins[d.surface, default: [:]][id] = (window: window, view: dialogView)
        }
        window.makeKeyAndOrderFront(nil)
        dialogView.redraw()
    }

    /// The view's window is going: take down everything laid over it. The
    /// chrome is keyed by `ObjectIdentifier`, so one left behind would be
    /// inherited by the next view allocated at that address.
    private func dropOverlays(for view: CellView) {
        chromes.removeValue(forKey: ObjectIdentifier(view))?.close()
        view.stopAnimations()
    }

    private func closeDialogWindow(_ surface: CellSurface, for mainView: CellView,
                                   focusMain: Bool = true) {
        let id = ObjectIdentifier(mainView)
        guard let pair = dialogWins[surface]?[id] else { return }
        dialogWins[surface]?.removeValue(forKey: id)
        tvSettingsShadows.removeValue(forKey: ObjectIdentifier(pair.window))?.detach()
        pair.view.onChromeMouse = nil
        dropOverlays(for: pair.view)
        pair.view.handle = 0          // shared handle is owned by the main view
        pair.window.orderOut(nil)     // Sequoia-safe (see windowShouldClose)
        // Hand focus back to the project window so Esc-closing the dialog
        // drops the user straight back into the editor. Skipped when the
        // project window itself is the one going away.
        if focusMain { mainView.window?.makeKeyAndOrderFront(nil) }
    }

    // Apply the saved layout for the current display config to a project
    // window: size the main window, and float or dock the panels. Called when
    // a project opens and whenever the screen configuration changes. Falls back
    // to docked whenever the current config has no floating entry, or the saved
    // panel frame is no longer visible on any attached screen.
    func applyGeometryForCurrentConfig(_ mainView: CellView) {
        guard let project = mainView.project, let mainWin = mainView.window else { return }
        let geom = loadProjectGeometry(project)
        let entry = geom.configs[displayConfigKey()]
        if let m = entry?.main ?? geom.last, !NSEqualRects(mainWin.frame, m) {
            mainWin.setFrame(m, display: true)
        }
        fitWindowToScreen(mainWin)
        // The View ▸ Floating git window checkmark, before the git window
        // has opened (once open, its placement reports changes itself).
        tk_desktop_set_git_docked(mainView.handle, (entry?.gitDocked ?? true) ? 1 : 0)
        // Capture runs grab a single window — keep the panels docked so a
        // staged debug/terminal pane is actually in the shot, regardless of
        // the layout saved for this display config. Read-only: the saved
        // floating entry survives for the next interactive launch.
        let wantFloat = (entry?.floating ?? false)
            && (entry?.panel.map { frameIsVisible($0) } ?? false)
            && ProcessInfo.processInfo.environment["TK_CAPTURE"] == nil
        if wantFloat {
            showPanelWindow(for: mainView, frame: entry?.panel)
        } else {
            // Unknown config or the panel's display is gone → dock. Don't
            // re-save here: the floating entry for the *other* config must
            // survive so re-plugging restores it.
            closePanelWindow(for: mainView, save: false)
        }
    }

    // React to display connect/disconnect / resolution changes: re-evaluate
    // every open project window against the now-current configuration.
    @objc func screenParametersChanged(_ note: Notification) {
        for v in views { applyGeometryForCurrentConfig(v) }
    }
}

setvbuf(stdout, nil, _IONBF, 0)   // unbuffered so logs survive a SIGTERM
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let controller = AppController()
app.delegate = controller
app.activate(ignoringOtherApps: true)
app.run()


// MARK: - macOS-style UI: native dialogs
//
// With View ▸ macOS-style UI on, the core stops painting its confirm / prompt /
// save-as dialogs and describes them over `tk_desktop_native_dialog` instead.
// Each tick polls every window; a newly reported dialog is shown as a sheet,
// and the sheet's answer goes back through `tk_desktop_native_*_answer`, which
// runs the same submit handler as the in-grid dialog. If the core drops the
// dialog itself while the sheet is up, the sheet is ended without answering.

extension AppController {
    static let textFieldEditActions: [String: Selector] = [
        "edit:cut": #selector(NSText.cut(_:)),
        "edit:copy": #selector(NSText.copy(_:)),
        "edit:paste": #selector(NSText.paste(_:)),
        "edit:select-all": #selector(NSText.selectAll(_:)),
        "edit:undo": Selector(("undo:")),
        "edit:redo": Selector(("redo:")),
    ]

    /// Whether `responder` is in a native Claude chat: selected text there
    /// isn't always an NSText.
    static func inChat(_ responder: NSResponder?) -> Bool {
        var view = responder as? NSView
        while let at = view, !(at is ChatContainer) { view = at.superview }
        return view != nil
    }

    private func nativeDialogJSON(_ handle: Int64) -> [String: Any]? {
        guard let data = readCoreData(&scratchBuffer, { tk_desktop_native_dialog(handle, $0, $1) })
        else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Keep the focused editor's overlay scroller in step with its position.
    func pollScroller(_ view: CellView) -> Bool {
        let id = ObjectIdentifier(view)
        let cols = Int64(view.cols()), rows = Int64(view.rows())
        let o = readCoreData(&scratchBuffer, { tk_desktop_editor_scroller(view.handle, cols, rows, $0, $1) })
            .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        // The Mac OS 9 look: a Platinum scroll bar in the editor's gutter,
        // there (disabled) even when there's nothing to scroll.
        if tk_desktop_platinum_ui(view.handle) != 0, let o = o {
            if let scroller = chromes[id]?.take(\.scroller) { scroller.removeFromSuperview() }
            let scroller = chromes[id]?.platinumScroller ?? {
                let s = PlatinumScroller(view: view)
                view.addSubview(s)
                chrome(id).platinumScroller = s
                return s
            }()
            let changed = scroller.update(o)
            chromes[id]?.platinumFrame?.growUnder = scroller.frame
            return changed
        }
        chromes[id]?.platinumFrame?.growUnder = nil
        if let scroller = chromes[id]?.take(\.platinumScroller) {
            scroller.removeFromSuperview()
            return true
        }
        guard let o = o, (o["max"] as? Int ?? 0) > 0 else {
            if let scroller = chromes[id]?.take(\.scroller) { scroller.removeFromSuperview(); return true }
            return false
        }
        let scroller = chromes[id]?.scroller ?? {
            let s = EditorScroller(view: view)
            view.addSubview(s)
            chrome(id).scroller = s
            return s
        }()
        return scroller.update(o)
    }

    /// Lay the look's views over the framework chrome the core left to the
    /// host this frame (a split's divider, …). They only draw; the cells
    /// under them keep the mouse, so dragging and the cursor are the
    /// core's in every look.
    func pollHostItems(_ view: CellView, panels: Bool = false) -> Bool {
        let id = ObjectIdentifier(view)
        // The frame ring has no host items (its code is the main surface's).
        guard panels || view.surface != .frame else { return false }
        let surface = (panels ? CellSurface.panels : view.surface).code
        let data = readCoreData(&scratchBuffer, {
            tk_desktop_host_items(view.handle, surface, $0, $1)
        })
        let list = jsonList(data)
        var current = chromes[id]?.hostItems ?? [:]
        var changed = false
        let platinum = tk_desktop_platinum_ui(view.handle) != 0
        // The test results views' regions, by pane.
        var tests: [Int: [String: NSRect]] = [:]
        for o in list {
            guard let kind = o["kind"] as? String, kind.hasPrefix("test_") else { continue }
            tests[o["tag"] as? Int ?? 0, default: [:]][kind] = hostItemFrame(o)
        }
        if pollTestHosts(view, tests, platinum: platinum) { changed = true }
        // Tool panes' declarative bodies, by pane.
        var bodies: [Int: NSRect] = [:]
        for o in list where (o["kind"] as? String) == "ui" {
            bodies[o["tag"] as? Int ?? 0] = hostItemFrame(o)
        }
        if pollPaneUIs(view, bodies, platinum: platinum) { changed = true }
        var chats = chromes[id]?.chats ?? [:]
        if reconcileViews(&chats, list.filter { $0["kind"] as? String == "chat" }, key: {
            "\(platinum ? "p" : "n"):\($0["label"] as? String ?? "")"
        }, make: {
            let dir = $0["label"] as? String ?? ""
            return MainActor.assumeIsolated { ChatHost(view: view, dir: dir, platinum: platinum) }
        }, update: { host, item in
            let rect = hostItemFrame(item), active = item["active"] as? Bool ?? false
            return MainActor.assumeIsolated { host.update(rect, active: active) }
        }, remove: { host in MainActor.assumeIsolated { host.remove() } }) { changed = true }
        chrome(id).chats = chats
        let barItems = list.enumerated().filter {
            ["split", "vscroll", "hscroll", "dock_tab", "image"].contains($0.element["kind"] as? String ?? "")
        }
        func family(_ kind: String) -> String {
            kind == "split" || kind == "dock_tab" || kind == "image" ? kind : "bar"
        }
        if reconcileViews(&current, barItems, key: { e in
            "\(platinum ? "p" : "n"):\(family(e.element["kind"] as? String ?? "")):\(e.offset)"
        }, make: { e in
            let h: HostItemView
            switch (platinum, family(e.element["kind"] as? String ?? "")) {
            case (_, "dock_tab"): h = DockTab(platinum: platinum)
            case (_, "image"): h = HostImage()
            case (true, "bar"): h = PlatinumHostScrollBar()
            case (true, _): h = PlatinumSplitDivider()
            case (false, "bar"): h = HostScrollBar()
            default: h = SplitDivider()
            }
            view.addSubview(h)
            return h
        }, update: { h, e in h.update(e.element) }, remove: { $0.removeFromSuperview() }) {
            changed = true
        }
        chrome(id).hostItems = current
        return changed
    }

    /// Keep one native test results view per pane that has regions this
    /// frame, in the window's look.
    func pollTestHosts(_ view: CellView, _ regions: [Int: [String: NSRect]], platinum: Bool) -> Bool {
        let id = ObjectIdentifier(view)
        var current = chromes[id]?.testHosts ?? [:]
        let changed = reconcileViews(&current, Array(regions), key: {
            "\(platinum ? "p" : "n"):\($0.key)"
        }, make: {
            TestResultsHost(view: view, tag: $0.key, platinum: platinum)
        }, update: { host, e in
            host.update(header: e.value["test_header"], list: e.value["test_list"],
                        detail: e.value["test_detail"])
        }, remove: { $0.remove() })
        chrome(id).testHosts = current
        return changed
    }

    /// Keep one native projection per tool pane body on screen, in the
    /// window's look.
    func pollPaneUIs(_ view: CellView, _ bodies: [Int: NSRect], platinum: Bool) -> Bool {
        let id = ObjectIdentifier(view)
        var current = chromes[id]?.paneUIs ?? [:]
        let changed = reconcileViews(&current, Array(bodies), key: {
            "\(platinum ? "p" : "n"):\($0.key)"
        }, make: {
            PaneUIHost(view: view, tag: $0.key, platinum: platinum)
        }, update: { host, e in host.update(e.value) }, remove: { $0.remove() })
        chrome(id).paneUIs = current
        return changed
    }

    /// Lay native headers over the docked tool panes' header rows.
    /// `panels`: `v` is a floating-panels window's view.
    func pollPaneHeaders(_ view: CellView, panels: Bool = false) -> Bool {
        let id = ObjectIdentifier(view)
        let cols = Int64(view.cols()), rows = Int64(view.rows())
        let data = readCoreData(&scratchBuffer, {
            panels ? tk_desktop_panels_panes(view.handle, cols, rows, $0, $1)
                   : tk_desktop_panes(view.handle, cols, rows, $0, $1)
        })
        let list = jsonList(data)
        var current = chromes[id]?.paneHeaders ?? [:]
        // Keyed by look too, so switching looks swaps every header.
        let platinum = tk_desktop_platinum_ui(view.handle) != 0
        let changed = reconcileViews(&current, list, key: { paneKey($0, platinum) }, make: { _ in
            let h: PaneHeaderView = platinum ? PlatinumPaneHeader(view: view) : PaneHeader(view: view)
            view.addSubview(h)
            return h
        }, update: { h, p in h.update(p) }, remove: { $0.removeFromSuperview() })
        chrome(id).paneHeaders = current
        return changed
    }

    /// Lay (or lift) the native Stack / Locals / Watches tables over the
    /// debug pane's inspect cells.
    func pollDebugInspect(_ view: CellView, panels: Bool = false) -> Bool {
        let id = ObjectIdentifier(view)
        let cols = Int64(view.cols()), rows = Int64(view.rows())
        guard let data = readCoreData(&debugInspectBuf, {
            tk_desktop_debug_inspect(view.handle, panels ? 1 : 0, cols, rows, $0, $1)
        }) else {
            if let d = chromes[id]?.debugInspector {
                d.removeFromSuperview()
                chromes[id]?.debugInspector = nil
                return true
            }
            return false
        }
        let d = chromes[id]?.debugInspector ?? {
            let d = DebugInspectOverlay(view: view)
            view.addSubview(d)
            chrome(id).debugInspector = d
            return d
        }()
        return d.update(data)
    }

    /// Review mode: the picker sheet while choosing, the native bar while
    /// reviewing, neither otherwise.
    func pollReview(_ view: CellView) -> Bool {
        let id = ObjectIdentifier(view)
        let cols = Int64(view.cols()), rows = Int64(view.rows())
        let data = readCoreData(&scratchBuffer, { tk_desktop_review(view.handle, cols, rows, $0, $1) })
        let c = chromes[id]
        if data == nil, c?.reviewPicker == nil, c?.reviewBar == nil { return false }
        let o: [String: Any]?
        if let c = c, data != nil, data == c.reviewData {
            o = c.reviewState
        } else {
            o = jsonObject(data)
            chrome(id).reviewData = data
            chrome(id).reviewState = o
        }
        let mode = o?["mode"] as? String ?? ""
        var changed = false
        // Picker sheet. It steps aside while the core asks a question of
        // its own (check out the branch?) — a window shows one sheet.
        let asking = tk_desktop_native_dialog_up(view.handle) != 0
        if let picker = chromes[id]?.reviewPicker, mode != "picker" || asking {
            chromes[id]?.reviewPicker = nil
            picker.dismiss()
            changed = true
        }
        if mode == "picker", !asking, let o = o {
            if let picker = chromes[id]?.reviewPicker {
                picker.update(o)
            } else if let window = view.window, window.isVisible, window.attachedSheet == nil {
                let picker = ReviewPickerController(view: view)
                chrome(id).reviewPicker = picker
                picker.update(o)
                picker.present(in: window)
                changed = true
                // Scripted screenshots: pick a row to show the review bar.
                if isCapturing, let n = Int(ProcessInfo.processInfo.environment["TK_CAPTURE_REVIEW_PICK"] ?? "") {
                    tk_desktop_review_act(view.handle, 1, Int64(n))
                }
            }
        }
        // Reviewing bar.
        if mode == "reviewing", let o = o {
            let bar = chromes[id]?.reviewBar ?? {
                let b = ReviewBar(view: view)
                view.addSubview(b)
                chrome(id).reviewBar = b
                return b
            }()
            if bar.update(o) { changed = true }
        } else if let bar = chromes[id]?.take(\.reviewBar) {
            bar.removeFromSuperview()
            changed = true
        }
        return changed
    }

    /// Show, refresh or retract `v`'s merge sheet.
    func pollMerge(_ view: CellView) -> Bool {
        pollSheet(view, \.mergeSheet, fetch: tk_desktop_merge) { mc in
            mc.onAfterAction = { [weak view] in view?.redraw() }
        }
    }

    /// Show, refresh or retract `v`'s Git history sheet.
    func pollHistory(_ view: CellView) -> Bool {
        pollSheet(view, \.historySheet, fetch: tk_desktop_history)
    }

    /// Show a core-fed sheet while `fetch` has JSON for it, refresh it as
    /// that changes, and retract it once the core stops asking.
    private func pollSheet<S: CoreSheet>(
        _ view: CellView, _ slot: ReferenceWritableKeyPath<ViewChrome, S?>,
        fetch: (Int64, Int64, Int64) -> Int64,
        setUp: (S) -> Void = { _ in }) -> Bool {
        let id = ObjectIdentifier(view)
        let data = readCoreData(&scratchBuffer, { fetch(view.handle, $0, $1) })
        if let sheet = chromes[id]?[keyPath: slot] {
            guard let data = data else {
                chromes[id]?[keyPath: slot] = nil
                sheet.dismiss()
                return true
            }
            return sheet.update(data)
        }
        guard let data = data, let window = view.window, window.isVisible, window.attachedSheet == nil
        else { return false }
        let sheet = S(view: view)
        setUp(sheet)
        chrome(id)[keyPath: slot] = sheet
        _ = sheet.update(data)
        sheet.present(in: window)
        return true
    }

    /// Lay (or lift) the native source list over the file tree's cells.
    func pollTree(_ view: CellView) -> Bool {
        let id = ObjectIdentifier(view)
        let cols = Int64(view.cols()), rows = Int64(view.rows())
        // The stamp changes whenever the payload would: skip the fetch (and
        // the core's JSON build) on the frames where nothing did.
        let stamp = tk_desktop_tree_stamp(view.handle, cols, rows)
        if stamp != 0, let t = chromes[id]?.tree, t.stamp == stamp { return false }
        guard stamp != 0,
              let data = readCoreData(&treeBuf, { tk_desktop_tree(view.handle, cols, rows, $0, $1) }) else {
            if let t = chromes[id]?.tree {
                t.removeFromSuperview()
                chromes[id]?.tree = nil
                return true
            }
            return false
        }
        let t = chromes[id]?.tree ?? {
            let t = FileTreeOverlay(view: view)
            view.addSubview(t)
            chrome(id).tree = t
            return t
        }()
        t.stamp = stamp
        return t.update(data)
    }

    /// Show the find bar (the Platinum find window in the Mac OS 9 look)
    /// when the core asked for Find / Replace; hide it when its look is
    /// switched off.
    func pollFindBar(_ view: CellView) -> Bool {
        let id = ObjectIdentifier(view)
        let native = tk_desktop_native_ui(view.handle) != 0
        let platinum = tk_desktop_platinum_ui(view.handle) != 0
        var changed = false
        if !platinum, let f = chromes[id]?.take(\.platinumFind) {
            f.dismiss()
            changed = true
        }
        if !native, let findBar = chromes[id]?.findBar, !findBar.accessory.isHidden {
            findBar.accessory.isHidden = true
            changed = true
        }
        guard native || platinum,
              let data = readCoreData(&scratchBuffer, { tk_desktop_take_find_request(view.handle, $0, $1) }),
              let req = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let window = view.window
        else { return changed }
        if platinum {
            showPlatinumFind(req, for: view, in: window)
            return true
        }
        if chromes[id]?.findBar == nil {
            let bar = FindBar(frame: NSRect(x: 0, y: 0, width: 600, height: 34))
            let acc = NSTitlebarAccessoryViewController()
            acc.layoutAttribute = .bottom
            acc.view = bar
            bar.onOp = { [weak view] json in
                guard let view, view.handle != 0 else { return }
                withUTF8Arg(json) { p, l in tk_desktop_find(view.handle, p, l) }
                view.redraw()
            }
            bar.onClose = { [weak view] in
                guard let view else { return }
                if let findBar = self.chromes[ObjectIdentifier(view)]?.findBar { findBar.accessory.isHidden = true }
                view.window?.makeFirstResponder(view)
            }
            window.addTitlebarAccessoryViewController(acc)
            chrome(id).findBar = (acc, bar)
        }
        guard let findBar = chromes[id]?.findBar else { return false }
        findBar.accessory.isHidden = false
        findBar.bar.show(req)
        return true
    }

    /// Find / Replace in the Mac OS 9 look: a Platinum window over the
    /// project window that stays open while stepping through matches, its
    /// buttons the find bar's `tk_desktop_find` ops. A new request reopens
    /// it seeded afresh, as the find bar re-seeds.
    private func showPlatinumFind(_ req: [String: Any], for view: CellView, in window: NSWindow) {
        let id = ObjectIdentifier(view)
        var values = chromes[id]?.platinumFindValues ?? [:]
        let seed = req["seed"] as? String ?? ""
        if !seed.isEmpty { values["find"] = seed }
        for k in ["case", "word", "regex"] { values[k] = (req[k] as? Bool ?? false) ? "1" : "0" }
        chrome(id).platinumFindValues = values
        chromes[id]?.take(\.platinumFind)?.dismiss()
        let replacing = req["mode"] as? String == "replace"
        func field(_ label: String, _ key: String) -> [String: Any] {
            ["k": "row", "text": label, "kids": [["k": "text", "key": key, "value": values[key] ?? "", "n": 36]]]
        }
        func check(_ key: String, _ label: String) -> [String: Any] {
            ["k": "check", "key": key, "text": label, "n": values[key] == "1" ? 1 : 0]
        }
        func button(_ key: String, _ label: String, _ f: Int = 0) -> [String: Any] {
            ["k": "button", "key": key, "text": label, "f": f]
        }
        var rows = [field("Find", "find")]
        var buttons = [button("done", "Done", UIFlag.CANCEL), button("mark", "Mark All"),
                       button("prev", "Previous")]
        if replacing {
            rows.append(field("Replace", "replace"))
            buttons += [button("replace", "Replace"), button("replace_all", "Replace All")]
        }
        buttons.append(button("next", "Next", UIFlag.DEFAULT))
        let body: [String: Any] = ["k": "vstack", "n": 1, "kids": [
            ["k": "form", "n": 1, "kids": rows],
            ["k": "hstack", "n": 1, "kids": [check("case", "Match case"), check("word", "Whole word"),
                                             check("regex", "Regular expression")]],
            ["k": "hstack", "n": 1, "f": Platinum.RIGHT, "kids": buttons],
        ]]
        let dialog = PlatinumDialog(name: "find", view: view, asWindow: true) { [weak self, weak view] events in
            guard let self = self, let view else { return }
            for e in events {
                let key = e.count > 1 ? e[1] as? String ?? "" : ""
                guard e.first as? Bool == true else {
                    self.chromes[id]?.platinumFindValues?[key] = e.count > 2 ? e[2] as? String ?? "" : ""
                    continue
                }
                if key == "done" {
                    self.chromes[id]?.take(\.platinumFind)?.dismiss()
                    view.window?.makeKeyAndOrderFront(nil)
                    view.window?.makeFirstResponder(view)
                    return
                }
                let vals = self.chromes[id]?.platinumFindValues ?? [:]
                let o: [String: Any] = [
                    "op": key, "find": vals["find"] ?? "", "replace": vals["replace"] ?? "",
                    "case": vals["case"] == "1", "word": vals["word"] == "1", "regex": vals["regex"] == "1",
                ]
                guard view.handle != 0, let d = try? JSONSerialization.data(withJSONObject: o),
                      let json = String(data: d, encoding: .utf8) else { return }
                withUTF8Arg(json) { p, l in tk_desktop_find(view.handle, p, l) }
                view.redraw()
            }
        }
        _ = dialog.update(["k": "dialog", "text": replacing ? "Replace" : "Find", "key": "done", "kids": [body]])
        chrome(id).platinumFind = dialog
        dialog.present(in: window)
    }

    /// Show, refresh or retract `v`'s git view: the native window, or the
    /// Platinum one in the Mac OS 9 look.
    func pollGit(_ view: CellView) -> Bool {
        let id = ObjectIdentifier(view)
        var data = readCoreData(&scratchBuffer, { tk_desktop_git(view.handle, $0, $1) })
        // The payload's `look`, without decoding it: the view decodes it
        // itself, and only when it changed.
        var look = tk_desktop_platinum_ui(view.handle) != 0 ? "platinum" : "macos"
        if data == nil {
            // The Turbo Vision look's: the core paints it in cells.
            data = readCoreData(&tvDialogBuf, { tk_desktop_git_window(view.handle, $0, $1) })
            look = "tv"
        }
        // Git ▸ Local changes while it's up: bring its window forward.
        let raise = tk_desktop_take_window_requests(view.handle, Int64(WindowRequest.gitFront)) != 0
        if let gitSurface = chromes[id]?.gitSurface {
            guard let data = data else {
                chromes[id]?.gitSurface = nil
                let wasKey = gitSurface.gitWindow.isKeyWindow
                gitSurface.dismiss()
                tk_desktop_set_git_window_key(view.handle, 0)
                if wasKey { view.window?.makeKeyAndOrderFront(nil) }
                return true
            }
            if gitSurface.look == look {
                if raise { gitSurface.raise() }
                tk_desktop_set_git_window_key(view.handle, gitSurface.gitWindow.isKeyWindow ? 1 : 0)
                let changed = gitSurface.update(data)
                return gitSurface.pollTests() || changed
            }
            // The look changed under it: show it in the other projector.
            chromes[id]?.gitSurface = nil
            gitSurface.dismiss()
        }
        guard let data = data, let window = view.window, window.isVisible else { return false }
        let gitSurface: GitSurface = look == "platinum" ? PlatinumGitView(view: view)
            : look == "tv" ? TVGitWindow(mainView: view, view: makeSurfaceView(for: view, surface: .git))
            : GitController(view: view)
        gitSurface.onAfterAction = { [weak view] in
            view?.redraw()
        }
        chrome(id).gitSurface = gitSurface
        _ = gitSurface.update(data)
        gitSurface.present(in: window)
        return true
    }

    /// Pop the core's anchored popup up as an NSMenu, or refresh the one
    /// that's open (quick fixes land while it's tracking).
    func pollPopup(_ view: CellView) -> Bool {
        let id = ObjectIdentifier(view)
        let data = readCoreData(&scratchBuffer, { tk_desktop_popup(view.handle, $0, $1) })
        if let open = chromes[id]?.popup {
            if let data = data { open.refresh(data) }
            return false
        }
        guard let data = data else { return false }
        // A dock menu opened from the floating panels' window is anchored
        // in that window's cells: pop it up over that view, not this one.
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let host = o?["surface"] as? String == "panels" ? (panels[id]?.view ?? view) : view
        guard let window = host.window, window.isVisible, window.attachedSheet == nil
        else { return false }
        let popup = PopupMenu(view: host)
        chrome(id).popup = popup
        popup.refresh(data)
        // Pop up outside the timer callback: NSMenu tracking is a nested
        // run loop, and the tick has to keep running (common modes) under it.
        DispatchQueue.main.async { [weak self, weak view, weak host] in
            guard let self = self, let view else { return }
            let code = popup.track()
            self.chromes[id]?.popup = nil
            guard view.handle != 0 else { return }
            let act = tk_desktop_popup_choose(view.handle, Int64(code))
            self.handleHostAction(act, sourceHandle: view.handle, view: view)
            view.redraw()
            if let host = host, host !== view { host.redraw() }
        }
        return true
    }

    /// A click on one of `v`'s tabs (native or Platinum).
    func selectTab(_ view: CellView, _ index: Int) {
        guard view.handle != 0 else { return }
        let code = tk_desktop_tab_select(view.handle, Int64(index), Int64(view.cols()), Int64(view.rows()))
        handleHostAction(code, sourceHandle: view.handle, view: view)
        view.window?.makeFirstResponder(view)
        view.redraw()
    }

    /// A tab's close button.
    func closeTab(_ view: CellView, _ index: Int) {
        guard view.handle != 0 else { return }
        tk_desktop_tab_close(view.handle, Int64(index))
        view.redraw()
    }

    /// Put `v`'s window into the Mac OS 9 look's frame or back into the
    /// system's as the look changes, and keep its title and tabs current.
    /// True when anything changed.
    func pollPlatinumChrome(_ view: CellView) -> Bool {
        guard let window = view.window as? MainWindow else { return false }
        let id = ObjectIdentifier(view)
        let on = tk_desktop_platinum_ui(view.handle) != 0
        if let lookFrame = chromes[id]?.platinumFrame {
            if !on {
                chromes[id]?.platinumFrame = nil
                removeLookFrame(window, lookFrame, cell: view, at: lookFrame.restingFrame ?? window.frame)
                return true
            }
            lookFrame.retroShadow?.ensureAttached()
            lookFrame.title = window.title
            let data = readCoreData(&tabsBuf, { tk_desktop_tabs(view.handle, $0, $1) })
            var changed = data.map { lookFrame.tabs.update(from: $0) } ?? false
            // No payload means "no strip" (e.g. during review).
            if lookFrame.showTabs(data != nil && !lookFrame.tabs.tabs.isEmpty) { changed = true }
            let projects = readCoreData(&projectTabsBuf, { tk_desktop_project_tabs(view.handle, $0, $1) })
            if let p = projects, lookFrame.projectTabs.update(from: p) { changed = true }
            if lookFrame.showProjectTabs(projects != nil && !lookFrame.projectTabs.tabs.isEmpty) { changed = true }
            return changed
        }
        // Wait for the Turbo Vision frame to come off first.
        guard on, chromes[id]?.tvFrame == nil else { return false }
        let frame = window.frame
        let lookFrame = PlatinumMainFrame(cell: view)
        lookFrame.title = window.title
        lookFrame.onClose = { [weak window] in window?.performClose(nil) }
        lookFrame.onZoom = { [weak window] in window?.performZoom(nil) }
        lookFrame.onCollapse = { [weak lookFrame] in lookFrame?.toggleShade() }
        lookFrame.tabs.onSelect = { [weak self, weak view] i in if let view { self?.selectTab(view, i) } }
        lookFrame.tabs.onClose = { [weak self, weak view] i in if let view { self?.closeTab(view, i) } }
        lookFrame.projectTabs.onSelect = { [weak self, weak view] i in if let view { self?.selectProjectTab(view, i) } }
        lookFrame.projectTabs.onClose = { [weak self, weak lookFrame] i in
            guard let lookFrame = lookFrame, i < lookFrame.projectTabs.tabs.count else { return }
            self?.closeProjectTab(lookFrame.projectTabs.tabs[i].path)
        }
        installLookFrame(window, lookFrame, cell: view, at: frame, background: Platinum.face,
                         shadow: Platinum.castShadow(under:))
        chrome(id).platinumFrame = lookFrame
        _ = pollPlatinumChrome(view)
        return true
    }

    /// The floating-panels window in the Mac OS 9 look: borderless in a
    /// Platinum frame, as the project window is; back in the system's when
    /// the look changes. True when anything changed.
    func pollPlatinumPanelChrome(_ window: NSWindow, _ panelView: CellView) -> Bool {
        let id = ObjectIdentifier(panelView)
        let on = panelView.handle != 0 && tk_desktop_platinum_ui(panelView.handle) != 0
        if let lookFrame = chromes[id]?.platinumPanelFrame {
            if on {
                lookFrame.retroShadow?.ensureAttached()
                lookFrame.title = window.title
                return false
            }
            chromes[id]?.platinumPanelFrame = nil
            removeLookFrame(window, lookFrame, cell: panelView, at: lookFrame.restingFrame ?? window.frame)
            return true
        }
        // Wait for the Turbo Vision frame to come off first.
        guard on, chromes[id]?.tvPanelShadow == nil else { return false }
        let frame = window.frame
        let lookFrame = PlatinumMainFrame(cell: panelView)
        lookFrame.title = window.title
        // The close box closes the panels, as the red button does.
        lookFrame.onClose = { [weak self, weak window] in
            if let self = self, let window { _ = self.windowShouldClose(window) }
        }
        // Zoom fills the screen and back, as `MainWindow.performZoom` does.
        var unzoomed: NSRect?
        lookFrame.onZoom = { [weak window] in
            if let window { MainWindow.toggleFill(window, &unzoomed) }
        }
        lookFrame.onCollapse = { [weak lookFrame] in lookFrame?.toggleShade() }
        installLookFrame(window, lookFrame, cell: panelView, at: frame, background: Platinum.face,
                         shadow: Platinum.castShadow(under:))
        chrome(id).platinumPanelFrame = lookFrame
        return true
    }

    /// The floating-panels window in the Turbo Vision look: borderless, as
    /// the project window is, with no macOS title bar. Its frame is cells
    /// the core paints around the panel stack in the window's own grid
    /// (`Desktop._paint_panels_frame`), so the window keeps `pv` as its
    /// content and this only hit-tests that ring: the close box docks the
    /// panels, the zoom box (or a double click on the title row) fills the
    /// screen and back, the title row drags the window, and the sides and
    /// bottom corners resize it in whole cells. Back in the system's frame
    /// when the look changes. True when anything changed.
    func pollTVPanelChrome(_ window: NSWindow, _ panelView: CellView) -> Bool {
        let id = ObjectIdentifier(panelView)
        let on = panelView.handle != 0 && tk_desktop_tv_frame(panelView.handle) != 0
        if let shadow = chromes[id]?.tvPanelShadow {
            if on {
                shadow.ensureAttached()
                return false
            }
            chromes[id]?.tvPanelShadow = nil
            shadow.detach(restoreSystemShadow: true)
            panelView.onChromeMouse = nil
            let frame = window.frame
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setFrame(frame, display: true)
            window.makeFirstResponder(panelView)
            panelView.redraw()
            return true
        }
        // Wait for the Mac OS 9 frame to come off first.
        guard on, chromes[id]?.platinumPanelFrame == nil else { return false }
        // Whole cells, top-left staying put, so the ring meets the edges.
        let f0 = window.frame
        let w = snapCells(f0.width, CELL_W, min: 20), h = snapCells(f0.height, CELL_H, min: 6)
        window.styleMask = [.borderless, .miniaturizable, .resizable]
        window.backgroundColor = .black
        window.setFrame(NSRect(x: f0.minX, y: f0.maxY - h, width: w, height: h), display: false)
        chrome(id).tvPanelShadow = RetroShadow(under: window)
        var unzoomed: NSRect?
        panelView.onChromeMouse = { [weak self, weak panelView] e in
            guard let self = self, let panelView = panelView, let window = panelView.window else { return false }
            let p = panelView.convert(e.locationInWindow, from: nil)
            let x = Int(p.x / CELL_W), y = Int(p.y / CELL_H)
            let c = panelView.cols(), r = panelView.rows()
            // Too small for a frame: the core paints none.
            guard c >= 12 && r >= 6 else { return false }
            if y == 0 {
                if (1...3).contains(x) {
                    // The close box closes the panels, as the red button does.
                    if AppController.pressReleased(in: panelView, cellsFrom: 1, to: 3) { _ = self.windowShouldClose(window) }
                } else if (c - 4...c - 2).contains(x) {
                    if AppController.pressReleased(in: panelView, cellsFrom: c - 4, to: c - 2) {
                        MainWindow.toggleFill(window, &unzoomed)
                    }
                } else if e.clickCount == 2 {
                    MainWindow.toggleFill(window, &unzoomed)
                } else {
                    window.performDrag(with: e)
                }
                return true
            }
            guard x == 0 || x >= c - 1 else { return false }
            trackCellResize(window, left: x == 0, down: y >= r - 1, minCols: 20, minRows: 6) { panelView.redraw() }
            return true
        }
        window.makeFirstResponder(panelView)
        panelView.redraw()
        return true
    }

    /// Track a press on `view`'s top-row cells `a...b` until the button
    /// comes up: true when it's released over them.
    static func pressReleased(in view: NSView, cellsFrom a: Int, to b: Int) -> Bool {
        guard let window = view.window else { return false }
        let box = NSRect(x: CGFloat(a) * CELL_W, y: 0, width: CGFloat(b - a + 1) * CELL_W, height: CELL_H)
        while let ev = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if ev.type == .leftMouseUp { return box.contains(view.convert(ev.locationInWindow, from: nil)) }
        }
        return false
    }

    /// Put `v`'s window into the Turbo Vision look's frame (`TVMainFrame`)
    /// or back into the system's as the look changes, and keep the ring
    /// and its proxy icon current. True when anything changed.
    func pollTVChrome(_ view: CellView) -> Bool {
        guard let window = view.window as? MainWindow else { return false }
        let id = ObjectIdentifier(view)
        let on = tk_desktop_tv_frame(view.handle) != 0
        if let lookFrame = chromes[id]?.tvFrame {
            if on {
                lookFrame.retroShadow?.ensureAttached()
                let info = readCoreData(&frameInfoBuf, { tk_desktop_frame_info(view.handle, Int64(lookFrame.cols), $0, $1) })
                return lookFrame.poll(info: info)
            }
            chromes[id]?.tvFrame = nil
            removeLookFrame(window, lookFrame, cell: view, at: window.frame)
            return true
        }
        // Wait for the Mac OS 9 frame to come off first.
        guard on, chromes[id]?.platinumFrame == nil else { return false }
        // Whole cells, top-left staying put, so the ring meets the edges.
        var frame = window.frame
        if !window.styleMask.contains(.fullScreen) {
            let w = (frame.width / CELL_W).rounded(.down) * CELL_W
            let h = (frame.height / CELL_H).rounded(.down) * CELL_H
            frame = NSRect(x: frame.minX, y: frame.maxY - h, width: w, height: h)
        }
        let lookFrame = TVMainFrame(cell: view)
        window.collectionBehavior.insert(.fullScreenPrimary)
        installLookFrame(window, lookFrame, cell: view, at: frame, background: .black,
                         shadow: { RetroShadow(under: $0) })
        chrome(id).tvFrame = lookFrame
        _ = pollTVChrome(view)
        return true
    }

    /// Show / hide / refresh the Turbo Vision look's dialog window over `v`
    /// (`tk_desktop_dialog_window`). True when anything changed.
    func pollTVDialog(_ view: CellView) -> Bool {
        let id = ObjectIdentifier(view)
        let data = readCoreData(&tvDialogBuf, {
            tk_desktop_dialog_window(view.handle, Int64(view.cols()), Int64(view.rows()), $0, $1)
        })
        let spec = jsonObject(data)
        guard let spec = spec else {
            guard let dialog = chromes[id]?.take(\.tvDialog) else { return false }
            dialog.dismiss()
            view.window?.makeKeyAndOrderFront(nil)
            return true
        }
        if let dialog = chromes[id]?.tvDialog { return dialog.update(spec) }
        guard let window = view.window, window.isVisible else { return false }
        let dialog = TVDialogWindow(mainView: view, view: makeSurfaceView(for: view, surface: .dialog))
        chrome(id).tvDialog = dialog
        _ = dialog.update(spec)
        dialog.present(in: window)
        return true
    }

    /// Show / hide / refresh `v`'s native tab strip. True when it changed.
    func pollTabStrip(_ view: CellView) -> Bool {
        guard let window = view.window else { return false }
        let id = ObjectIdentifier(view)
        let on = tk_desktop_native_ui(view.handle) != 0
        if chromes[id]?.tabStrip == nil {
            guard on else { return false }
            let strip = TabStripView(frame: NSRect(x: 0, y: 0, width: 400, height: TabStripView.height))
            let acc = NSTitlebarAccessoryViewController()
            acc.layoutAttribute = .bottom
            acc.view = strip
            strip.onSelect = { [weak self, weak view] i in if let view { self?.selectTab(view, i) } }
            strip.onClose = { [weak self, weak view] i in if let view { self?.closeTab(view, i) } }
            window.addTitlebarAccessoryViewController(acc)
            chrome(id).tabStrip = (acc, strip)
        }
        guard let entry = chromes[id]?.tabStrip else { return false }
        var changed = false
        let data = on ? readCoreData(&tabsBuf, { tk_desktop_tabs(view.handle, $0, $1) }) : nil
        if let data = data { changed = entry.strip.update(from: data) }
        // No payload means "no strip" (e.g. during review), not "unchanged".
        let hidden = !on || data == nil || entry.strip.tabs.isEmpty
        if entry.accessory.isHidden != hidden {
            entry.accessory.isHidden = hidden
            changed = true
        }
        return changed
    }

    /// First launch: ask for the look (macOS-style or retro), theme and font.
    /// Scripted captures skip it unless TK_WELCOME asks for it.
    func showWelcomeIfNeeded() { showWelcome(force: false) }

    /// `force`: from TurboKod ▸ Welcome to TurboKod…, regardless of whether
    /// it was answered before.
    func showWelcome(force: Bool) {
        let env = ProcessInfo.processInfo.environment
        if let w = welcome { w.window.makeKeyAndOrderFront(nil); return }
        guard force || !isCapturing || env["TK_WELCOME"] != nil else { return }
        let h = views.first?.handle ?? chromeDesktop
        guard h != 0, force || tk_desktop_welcome_needed(h) != 0 || env["TK_WELCOME"] != nil,
              let data = readCoreData(&scratchBuffer, { tk_desktop_welcome_options(h, $0, $1) }),
              let opts = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return }
        let w = WelcomeController(options: opts, palette: { [weak self] in
            themePalette(self?.views.first?.handle ?? self?.chromeDesktop ?? 0)
        }) { [weak self] json, done in
            guard let self = self else { return }
            let handle = self.views.first?.handle ?? self.chromeDesktop
            guard handle != 0 else { return }
            withUTF8Arg(json) { p, l in tk_desktop_welcome_apply(handle, p, l, done ? 1 : 0) }
            for v in self.views { v.redraw() }
            if done { self.welcome = nil }
        }
        welcome = w
        w.show()
    }

    /// Project the open declarative dialog (`tk_desktop_ui`) as a sheet.
    func pollDeclarative(_ view: CellView) -> Bool {
        let id = ObjectIdentifier(view)
        let data = readCoreData(&scratchBuffer, { tk_desktop_ui(view.handle, $0, $1) })
        // Unchanged payload, every dialog in it up: nothing to reconcile
        // (skips the decode and the per-level tree compares).
        if let c = chromes[id], c.uiSettled, data == c.uiData {
            (c.declarative?.last as? PlatinumDialog)?.reclaimKey()
            return false
        }
        if data == nil, chromes[id] == nil { return false }
        let o = jsonObject(data)
        var live = chromes[id]?.declarative ?? []
        var windowed = chromes[id]?.declarativeWindows ?? []
        let look = o?["look"] as? String ?? "macos"
        let stack = o?["stack"] as? [[String: Any]] ?? []
        let window = o?["window"] as? [[String: Any]] ?? []
        let a = reconcile(&live, stack, for: view, asWindow: false, look: look)
        let b = reconcile(&windowed, window, for: view, asWindow: true, look: look)
        let c = chrome(id)
        c.declarative = live.isEmpty ? nil : live
        c.declarativeWindows = windowed.isEmpty ? nil : windowed
        c.uiData = data
        c.uiSettled = live.count == stack.count && windowed.count == window.count

        // A Platinum dialog is a child window, not a sheet: a click on the
        // workspace behind it mustn't keep the keyboard.
        (live.last as? PlatinumDialog)?.reclaimKey()
        return a || b
    }

    /// Bring `live` in line with the core's `stack` of dialogs (bottom
    /// first). Level 0 is a sheet on `v`'s window — or, `asWindow`, a window
    /// of its own; every level above is a sheet on the one below it.
    private func reconcile(_ live: inout [DeclarativeSurface], _ stack: [[String: Any]],
                           for view: CellView, asWindow: Bool, look: String) -> Bool {
        var changed = false
        // Retire every level from the first whose dialog changed, top down.
        var keep = 0
        while keep < live.count, keep < stack.count,
              live[keep].name == stack[keep]["name"] as? String,
              live[keep].look == look { keep += 1 }
        if keep < live.count {
            for controller in live[keep...].reversed() { controller.dismiss() }
            live.removeSubrange(keep...)
            changed = true
        }
        for (level, entry) in stack.enumerated() {
            guard let name = entry["name"] as? String,
                  let tree = entry["tree"] as? [String: Any] else { break }
            if level < live.count {
                if live[level].update(tree) { changed = true }
                continue
            }
            let controller: DeclarativeSurface = look == "platinum"
                ? PlatinumDialog(name: name, view: view, asWindow: asWindow && level == 0)
                : DeclarativeController(name: name, view: view, asWindow: asWindow && level == 0)
            controller.onAction = { [weak self, weak view] code in
                guard let self = self, let view, view.handle != 0 else { return }
                self.handleHostAction(code, sourceHandle: view.handle, view: view)
            }
            if name == "picker", isCapturing,
               let q = ProcessInfo.processInfo.environment["TK_CAPTURE_PICKER_QUERY"] {
                // Scripted screenshots: show real results, and then
                // (TK_CAPTURE_PICKER_ACT) run an action on them, once the
                // search has had a moment ("send_to_panel").
                _ = sendUIEvents(view.handle, name, [[false, "query", q]])
                if let act = ProcessInfo.processInfo.environment["TK_CAPTURE_PICKER_ACT"] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak view] in
                        guard let view, view.handle != 0 else { return }
                        self.handleHostAction(sendUIEvents(view.handle, name, [[true, act, ""]]),
                                              sourceHandle: view.handle, view: view)
                        view.invalidateFrame()
                    }
                }
            }
            if asWindow && level == 0 {
                _ = controller.update(tree)
                controller.show()
            } else {
                // A dialog opened by another goes on top of that one's sheet.
                guard let window = level == 0 ? view.window : live[level - 1].window,
                      window.isVisible, window.attachedSheet == nil else { break }
                _ = controller.update(tree)
                controller.present(in: window)
            }
            live.append(controller)
            changed = true
        }
        return changed
    }

    /// Where a sheet for `v` goes: on its window, or over the declarative
    /// dialog showing there (a confirm that dialog raised).
    func sheetHost(_ view: CellView) -> NSWindow? {
        chromes[ObjectIdentifier(view)]?.declarative?.last?.window ?? view.window
    }

    /// Show, or retract, `v`'s native dialog. True when anything changed.
    func pollNativeDialog(_ view: CellView) -> Bool {
        let id = ObjectIdentifier(view)
        let dialog = nativeDialogJSON(view.handle)
        if let alert = chromes[id]?.platinumAlert {
            if dialog == nil {
                chromes[id]?.platinumAlert = nil
                alert.dismiss()
                return true
            }
            return false
        }
        if let sheet = chromes[id]?.nativeSheet {
            if dialog == nil {
                chromes[id]?.nativeSheet = nil
                sheet.sheetParent?.endSheet(sheet, returnCode: .abort)
                return true
            }
            return false
        }
        guard let dialog = dialog, let kind = dialog["kind"] as? String,
              let window = sheetHost(view), window.isVisible, window.attachedSheet == nil
        else { return false }
        if tk_desktop_platinum_ui(view.handle) != 0 {
            switch kind {
            case "confirm": showPlatinumConfirm(dialog, for: view, in: window)
            case "prompt": showPlatinumPrompt(dialog, for: view, in: window)
            case "choice": showPlatinumChoice(dialog, for: view, in: window)
            default: return false
            }
            return true
        }
        switch kind {
        case "confirm": showConfirmSheet(dialog, for: view, in: window)
        case "prompt": showPromptSheet(dialog, for: view, in: window)
        case "save_as": showSavePanel(dialog, for: view, in: window)
        case "choice": showChoiceSheet(dialog, for: view, in: window)
        case "color": showColorSheet(dialog, for: view, in: window)
        default: return false
        }
        return true
    }

    /// Common tail for every sheet: forget it, run the answer, and act on
    /// whatever host action the core's submit handler handed back.
    private func finishNativeSheet(_ view: CellView, _ answer: () -> Int32) {
        chromes[ObjectIdentifier(view)]?.nativeSheet = nil
        guard view.handle != 0 else { return }
        let code = answer()
        handleHostAction(code, sourceHandle: view.handle, view: view)
        view.redraw()
    }

    /// The Mac OS 9 look's confirm: a Platinum alert, the core's buttons
    /// right-aligned in its own order, each answering to its first letter.
    private func showPlatinumConfirm(_ d: [String: Any], for view: CellView, in window: NSWindow) {
        let labels = d["buttons"] as? [String] ?? []
        guard !labels.isEmpty else { return }
        let def = min(max(d["default"] as? Int ?? 0, 0), labels.count - 1)
        let destructive = d["destructive"] as? Int ?? -1
        let buttons: [[String: Any]] = labels.enumerated().map { labelIndex, l in
            var f = UIFlag.HOTKEY
            if labelIndex == def { f |= UIFlag.DEFAULT }
            if l == "Cancel" { f |= UIFlag.CANCEL }
            if labelIndex == destructive { f |= UIFlag.DESTRUCTIVE }
            return ["k": "button", "key": "\(labelIndex)", "text": l, "f": f]
        }
        let tree = Platinum.alertTree(icon: destructive >= 0 ? "caution" : "note",
                                      message: d["message"] as? String ?? "", buttons: buttons,
                                      cancelKey: labels.firstIndex(of: "Cancel").map { "\($0)" } ?? "")
        showPlatinumAlert(tree, for: view, in: window, name: "confirm") { key, _ in
            tk_desktop_native_confirm_answer(view.handle, Int64(Int(key) ?? -1))
        }
    }

    /// Show a host-built Platinum alert for `v`. `answer` gets the pressed
    /// button's key and the fields' values by key, runs the core's answer
    /// and returns its host action.
    private func showPlatinumAlert(_ tree: [String: Any], for view: CellView, in window: NSWindow,
                                   titled: Bool = false, name: String = "alert",
                                   answer: @escaping (String, [String: String]) -> Int32) {
        let id = ObjectIdentifier(view)
        let alert = PlatinumDialog(name: name, view: view, titled: titled,
                                   onEvents: Platinum.alertEvents { [weak self, weak view] key, values in
            guard let self = self, let view else { return }
            self.chromes[id]?.take(\.platinumAlert)?.dismiss()
            guard view.handle != 0 else { return }
            let code = answer(key, values)
            self.handleHostAction(code, sourceHandle: view.handle, view: view)
            view.redraw()
        })
        _ = alert.update(tree)
        chrome(id).platinumAlert = alert
        alert.present(in: window)
    }

    /// A one-field prompt (Go to Line, Rename, …) as a Platinum dialog: the
    /// field under its label, Cancel and the action named for what it does.
    private func showPlatinumPrompt(_ d: [String: Any], for view: CellView, in window: NSWindow) {
        var label = (d["label"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        if label.hasSuffix(":") { label.removeLast() }
        let text = d["text"] as? String ?? ""
        let tree = Platinum.alertTree(
            icon: nil, message: label, extra: [["k": "text", "key": "text", "value": text, "n": 40]],
            buttons: [["k": "button", "key": "cancel", "text": "Cancel", "f": UIFlag.CANCEL],
                      ["k": "button", "key": "ok", "text": d["action"] as? String ?? "OK", "f": UIFlag.DEFAULT]],
            cancelKey: "cancel")
        showPlatinumAlert(tree, for: view, in: window) {
            key, values in
            withUTF8Arg(values["text"] ?? text) { p, l in
                tk_desktop_native_prompt_answer(view.handle, p, l, key == "ok" ? 1 : 0)
            }
        }
    }

    /// A language server's list of actions (or a color's presentations) as
    /// a Platinum alert: one button per action, plus Dismiss.
    private func showPlatinumChoice(_ d: [String: Any], for view: CellView, in window: NSWindow) {
        let actions = d["actions"] as? [String] ?? []
        var buttons: [[String: Any]] = [["k": "button", "key": "-1", "text": actions.isEmpty ? "OK" : "Dismiss",
                                         "f": actions.isEmpty ? UIFlag.DEFAULT : UIFlag.CANCEL]]
        for (actionIndex, a) in actions.enumerated() {
            buttons.append(["k": "button", "key": "\(actionIndex)", "text": a,
                            "f": actionIndex == actions.count - 1 ? UIFlag.DEFAULT : 0])
        }
        let tree = Platinum.alertTree(icon: "note", message: d["message"] as? String ?? "",
                                      buttons: buttons, cancelKey: "-1")
        showPlatinumAlert(tree, for: view, in: window) {
            key, _ in
            tk_desktop_native_choice_answer(view.handle, Int64(Int(key) ?? -1))
            return 0
        }
    }

    private func showConfirmSheet(_ d: [String: Any], for view: CellView, in window: NSWindow) {
        let labels = d["buttons"] as? [String] ?? []
        guard !labels.isEmpty else { return }
        let def = min(max(d["default"] as? Int ?? 0, 0), labels.count - 1)
        let destructive = d["destructive"] as? Int ?? -1
        let alert = NSAlert()
        alert.messageText = d["message"] as? String ?? ""
        alert.alertStyle = destructive >= 0 ? .warning : .informational
        // NSAlert lays buttons out right to left and gives the first one
        // Return: add the default, then the rest from the right, so the row
        // reads in the core's left-to-right order with the default rightmost.
        var order = [def]
        for labelIndex in stride(from: labels.count - 1, through: 0, by: -1) where labelIndex != def {
            order.append(labelIndex)
        }
        for (pos, labelIndex) in order.enumerated() {
            let b = alert.addButton(withTitle: labels[labelIndex])
            if labelIndex == destructive { b.hasDestructiveAction = true }
            if labels[labelIndex] == "Cancel" {
                b.keyEquivalent = "\u{1b}"
            } else if pos > 0, let c = labels[labelIndex].lowercased().first {
                // The in-grid dialog answers to each label's first letter;
                // natively that's the ⌘-letter convention (⌘D, Don't Save).
                b.keyEquivalent = String(c)
                b.keyEquivalentModifierMask = .command
            }
        }
        chrome(ObjectIdentifier(view)).nativeSheet = alert.window
        alert.beginSheetModal(for: window) { [weak self, weak view] response in
            guard let self = self, let view, response != .abort else { return }
            let pos = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            let choice = pos >= 0 && pos < order.count ? order[pos] : -1
            self.finishNativeSheet(view) { tk_desktop_native_confirm_answer(view.handle, Int64(choice)) }
        }
    }

    private func showPromptSheet(_ d: [String: Any], for view: CellView, in window: NSWindow) {
        let alert = NSAlert()
        var label = (d["label"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        if label.hasSuffix(":") { label.removeLast() }
        alert.messageText = label
        alert.addButton(withTitle: d["action"] as? String ?? "OK")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 22))
        field.stringValue = d["text"] as? String ?? ""
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        chrome(ObjectIdentifier(view)).nativeSheet = alert.window
        alert.beginSheetModal(for: window) { [weak self, weak view] response in
            guard let self = self, let view, response != .abort else { return }
            let ok = response == .alertFirstButtonReturn
            let text = field.stringValue
            self.finishNativeSheet(view) {
                withUTF8Arg(text) { ptr, len in
                    tk_desktop_native_prompt_answer(view.handle, ptr, len, ok ? 1 : 0)
                }
            }
        }
    }

    /// A list of named actions from a language server (or the color
    /// presentations of a color): one button per action, plus Dismiss.
    private func showChoiceSheet(_ d: [String: Any], for view: CellView, in window: NSWindow) {
        let actions = d["actions"] as? [String] ?? []
        let alert = NSAlert()
        alert.messageText = d["message"] as? String ?? ""
        for a in actions { alert.addButton(withTitle: a) }
        alert.addButton(withTitle: actions.isEmpty ? "OK" : "Dismiss").keyEquivalent = "\u{1b}"
        chrome(ObjectIdentifier(view)).nativeSheet = alert.window
        alert.beginSheetModal(for: window) { [weak self, weak view] response in
            guard let self = self, let view, response != .abort else { return }
            let i = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            let index = i >= 0 && i < actions.count ? i : -1
            self.finishNativeSheet(view) { tk_desktop_native_choice_answer(view.handle, Int64(index)); return 0 }
        }
    }

    /// The color under the swatch: a system color well (it opens the macOS
    /// color panel) and the notation to write it back in.
    private func showColorSheet(_ d: [String: Any], for view: CellView, in window: NSWindow) {
        let rgb = d["rgb"] as? Int ?? 0
        let well = NSColorWell(frame: NSRect(x: 0, y: 34, width: 280, height: 44))
        if #available(macOS 13.0, *) { well.colorWellStyle = .expanded }
        well.color = NSColor.rgb(rgb)
        let format = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 280, height: 26))
        format.addItems(withTitles: ["OkLab", "RGB", "HSL"])
        format.selectItem(at: d["mode"] as? Int ?? 0)
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 80))
        box.addSubview(well)
        box.addSubview(format)
        let alert = NSAlert()
        alert.messageText = "Color"
        alert.informativeText = "Pick a color; it's written back in the notation below."
        alert.accessoryView = box
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        chrome(ObjectIdentifier(view)).nativeSheet = alert.window
        alert.beginSheetModal(for: window) { [weak self, weak view] response in
            guard let self = self, let view, response != .abort else { return }
            NSColorPanel.shared.orderOut(nil)
            let c = well.color.usingColorSpace(.sRGB) ?? well.color
            let packed = (Int((c.redComponent * 255).rounded()) << 16)
                | (Int((c.greenComponent * 255).rounded()) << 8)
                | Int((c.blueComponent * 255).rounded())
            let ok = response == .alertFirstButtonReturn
            let mode = format.indexOfSelectedItem
            self.finishNativeSheet(view) {
                tk_desktop_native_color_answer(view.handle, Int64(packed), Int64(mode), ok ? 1 : 0)
                return 0
            }
        }
    }

    private func showSavePanel(_ d: [String: Any], for view: CellView, in window: NSWindow) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        let dir = d["dir"] as? String ?? ""
        if !dir.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: dir, isDirectory: true)
        }
        panel.nameFieldStringValue = d["name"] as? String ?? ""
        chrome(ObjectIdentifier(view)).nativeSheet = panel
        panel.beginSheetModal(for: window) { [weak self, weak view] response in
            guard let self = self, let view, response != .abort else { return }
            let path = response == .OK ? (panel.url?.path ?? "") : ""
            self.finishNativeSheet(view) {
                withUTF8Arg(path) { ptr, len in
                    tk_desktop_native_save_as_answer(view.handle, ptr, len)
                }
                return 0
            }
        }
    }
}


// MARK: - macOS-style UI: tab strip
//
// One tab per core window (index order, so an index goes straight back to
// `tk_desktop_tab_select` / `_tab_close`), drawn with system colors so it
// follows light / dark appearance. Close button on the left, Safari-style;
// an unsaved tab shows a dot there until hovered.

struct TabInfo: Equatable {
    var title: String
    var path: String
    var dirty: Bool

    /// A `tk_desktop_tabs` payload: the focused index and the tabs.
    static func decode(_ data: Data) -> (focused: Int, tabs: [TabInfo])? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        let tabs = (obj["tabs"] as? [[String: Any]] ?? []).map {
            TabInfo(title: $0["title"] as? String ?? "",
                    path: $0["path"] as? String ?? "",
                    dirty: $0["dirty"] as? Bool ?? false)
        }
        return (obj["focused"] as? Int ?? -1, tabs)
    }
}

/// Horizontal scrolling for a tab strip whose tabs don't fit (each tab
/// is as wide as its whole file name): the wheel (either axis) scrolls it, and the focused tab is
/// scrolled into view whenever focus moves, a tab opens or closes, or
/// the strip is resized — between those the user's scroll stands. The
/// strip lays tabs out in content coordinates, draws translated by `-x`
/// and hit-tests at `x + point.x`.
struct TabStripScroll {
    private(set) var x: CGFloat = 0
    private var lastFocused = -2
    private var lastCount = -1
    private var lastWidth: CGFloat = -1
    /// The tabs' extent, end margin included.
    private var content: CGFloat = 0

    /// After a layout: keep `x` in range and, if focus, the tab count or
    /// the width changed, bring `frames[focused]` into view (clear of
    /// the strip's `margin` at either end).
    mutating func settle(frames: [NSRect], focused: Int, width: CGFloat, margin: CGFloat) {
        let content = (frames.map { $0.maxX }.max() ?? 0) + margin
        if focused != lastFocused || frames.count != lastCount || width != lastWidth {
            lastFocused = focused
            lastCount = frames.count
            lastWidth = width
            if focused >= 0 && focused < frames.count {
                let r = frames[focused]
                if r.minX - margin < x { x = r.minX - margin }
                else if r.maxX + margin > x + width { x = r.maxX + margin - width }
            }
        }
        x = min(max(0, x), max(0, content - width))
        self.content = content
    }

    /// Whether the tabs overflow a strip `width` wide.
    func overflows(_ width: CGFloat) -> Bool { content > width + 0.5 }

    /// Scroll by a wheel event; true when it moved. A vertical wheel
    /// scrolls sideways too — the strip has no other axis.
    mutating func scroll(_ event: NSEvent, width: CGFloat) -> Bool {
        let d = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        let before = x
        x = min(max(0, x - (event.hasPreciseScrollingDeltas ? d : d * 16)), max(0, content - width))
        return x != before
    }
}

final class TabStripView: NSView {
    static let height: CGFloat = 30
    private static let minTabW: CGFloat = 64
    private static let closeSize: CGFloat = 16
    // Close button 5pt in, the title right after it, 8pt of air on the
    // right.
    private static let pad: CGFloat = 8
    private static let closeSlot: CGFloat = 5 + closeSize

    private(set) var tabs: [TabInfo] = []
    private(set) var focused = -1
    private var lastData = Data()
    private var hover = -1
    private var hoverClose = false
    private var frames: [NSRect] = []
    private var layoutWidth: CGFloat = -1
    private var scroll = TabStripScroll()
    var onSelect: ((Int) -> Void)?
    var onClose: ((Int) -> Void)?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        // Since macOS 14 a view draws past its bounds by default: a tab
        // scrolled to the edge would paint outside the strip.
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Adopt a `tk_desktop_tabs` payload; true when it changed anything.
    func update(from data: Data) -> Bool {
        if data == lastData { return false }
        lastData = data
        guard let d = TabInfo.decode(data) else { return false }
        focused = d.focused
        tabs = d.tabs
        if hover >= tabs.count { hover = -1 }
        layoutWidth = -1
        needsDisplay = true
        return true
    }

    private static func font(selected: Bool) -> NSFont {
        .systemFont(ofSize: 12, weight: selected ? .semibold : .regular)
    }

    /// The band the inactive tabs sit in: a shade off the title bar, so
    /// the selected tab reads as raised out of it.
    private static let band = NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 0, alpha: 0.22) : NSColor(white: 0, alpha: 0.07)
    }
    /// The selected tab: white in light mode, a light gray well above the
    /// band in dark mode (the text background would sit *below* it).
    private static let selectedFill = NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 0.36, alpha: 1) : .white
    }

    private func titleWidth(_ text: String, selected: Bool) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: Self.font(selected: selected)]).width)
    }

    /// Every tab is as wide as its whole title; when they don't all fit
    /// the strip scrolls.
    private func layoutTabs() {
        guard layoutWidth != bounds.width else { return }
        layoutWidth = bounds.width
        var x: CGFloat = 8
        frames = tabs.indices.map { naturalWidth($0) }.map { w in
            defer { x += w }
            return NSRect(x: x, y: 3, width: w, height: bounds.height - 6)
        }
        scroll.settle(frames: frames, focused: focused, width: bounds.width, margin: 8)
    }

    /// An event's location in the (scrolled) tab layout.
    private func local(_ event: NSEvent) -> NSPoint {
        layoutTabs()
        var point = convert(event.locationInWindow, from: nil)
        point.x += scroll.x
        return point
    }

    override func scrollWheel(with event: NSEvent) {
        layoutTabs()
        guard scroll.overflows(bounds.width) else { return super.scrollWheel(with: event) }
        if scroll.scroll(event, width: bounds.width) {
            setHover(local(event))
            needsDisplay = true
        }
    }

    private func naturalWidth(_ index: Int) -> CGFloat {
        max(Self.minTabW, titleWidth(tabs[index].title, selected: true) + Self.closeSlot + 2 * Self.pad)
    }

    private func tabRect(_ index: Int) -> NSRect {
        layoutTabs()
        return index < frames.count ? frames[index] : .zero
    }

    private func closeRect(_ index: Int) -> NSRect {
        let rect = tabRect(index)
        return NSRect(x: rect.minX + 5, y: rect.midY - Self.closeSize / 2,
                      width: Self.closeSize, height: Self.closeSize)
    }

    private func index(at point: NSPoint) -> Int {
        for tabIndex in tabs.indices where tabRect(tabIndex).contains(point) { return tabIndex }
        return -1
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutWidth = -1
    }

    override func draw(_ dirtyRect: NSRect) {
        Self.band.setFill()
        bounds.fill(using: .sourceOver)
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
        layoutTabs()
        NSGraphicsContext.current?.cgContext.translateBy(x: -scroll.x, y: 0)
        for tabIndex in tabs.indices {
            let rect = tabRect(tabIndex)
            let selected = tabIndex == focused
            if selected {
                let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
                shadow.shadowBlurRadius = 2
                shadow.shadowOffset = NSSize(width: 0, height: -0.5)
                shadow.set()
                Self.selectedFill.setFill()
                path.fill()
                NSGraphicsContext.restoreGraphicsState()
                NSColor.separatorColor.setStroke()
                path.lineWidth = 0.5
                path.stroke()
            } else {
                if tabIndex == hover {
                    NSColor.labelColor.withAlphaComponent(0.08).setFill()
                    NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
                }
                // Hairline divider, skipped next to the selected tab.
                if tabIndex + 1 < tabs.count && tabIndex + 1 != focused && tabIndex + 1 != hover && tabIndex != hover {
                    NSColor.separatorColor.setFill()
                    NSRect(x: rect.maxX - 0.5, y: rect.minY + 6, width: 1, height: rect.height - 12).fill()
                }
            }
            let font = Self.font(selected: selected)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: selected ? NSColor.labelColor : NSColor.secondaryLabelColor,
            ]
            let left = Self.pad + Self.closeSlot - 4
            let textH = font.ascender - font.descender + font.leading
            (tabs[tabIndex].title as NSString).draw(at: NSPoint(x: rect.minX + left, y: rect.midY - textH / 2),
                                    withAttributes: attrs)
            drawCloseOrDot(tabIndex, selected: selected)
        }
    }

    private func drawCloseOrDot(_ index: Int, selected: Bool) {
        let c = closeRect(index)
        if index == hover {
            if hoverClose {
                NSColor.labelColor.withAlphaComponent(0.1).setFill()
                NSBezierPath(roundedRect: c, xRadius: 4, yRadius: 4).fill()
            }
            let config = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
            if let img = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close tab")?
                .withSymbolConfiguration(config) {
                let tinted = img.copy() as! NSImage
                tinted.lockFocus()
                NSColor.secondaryLabelColor.set()
                NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
                tinted.unlockFocus()
                let s = tinted.size
                tinted.draw(in: NSRect(x: c.midX - s.width / 2, y: c.midY - s.height / 2,
                                       width: s.width, height: s.height),
                            from: .zero, operation: .sourceOver, fraction: 1,
                            respectFlipped: true, hints: nil)
            }
        } else if tabs[index].dirty {
            (selected ? NSColor.labelColor : NSColor.secondaryLabelColor).setFill()
            NSBezierPath(ovalIn: NSRect(x: c.midX - 3.5, y: c.midY - 3.5, width: 7, height: 7)).fill()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil))
    }

    private func setHover(_ point: NSPoint?) {
        let i = point.map { index(at: $0) } ?? -1
        let onClose = i >= 0 && point.map { closeRect(i).contains($0) } == true
        if i != hover || onClose != hoverClose {
            hover = i
            hoverClose = onClose
            needsDisplay = true
        }
    }

    override func mouseMoved(with event: NSEvent) { setHover(local(event)) }
    override func mouseExited(with event: NSEvent) { setHover(nil) }

    override func mouseDown(with event: NSEvent) {
        let p = local(event)
        let index = index(at: p)
        guard index >= 0 else { return }
        if closeRect(index).contains(p) { onClose?(index) } else { onSelect?(index) }
    }

    override func otherMouseDown(with event: NSEvent) {
        // Middle click closes, as in every browser.
        let index = index(at: local(event))
        if index >= 0 && event.buttonNumber == 2 { onClose?(index) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let index = index(at: local(event))
        guard index >= 0 else { return nil }
        let menu = NSMenu()
        menu.addItem(TabMenuItem("Close Tab") { [weak self] in self?.onClose?(index) })
        let path = tabs[index].path
        if !path.isEmpty {
            menu.addItem(.separator())
            menu.addItem(TabMenuItem("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(path, forType: .string)
            })
            menu.addItem(TabMenuItem("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            })
        }
        return menu
    }
}

/// An NSMenuItem that runs a closure — the tab strip's context menu.
final class TabMenuItem: NSMenuItem {
    private let run: () -> Void
    init(_ title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }
    @objc private func fire() { run() }
}


// MARK: - list rows

extension NSColor {
    /// A 0xRRGGBB value from the core.
    static func rgb(_ v: Int) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
}

/// How a `UI_LIST` row's two cells sit, in every look: the primary text
/// in a column as wide as the widest one in the rows sent, but at most
/// half the list, then the detail. The grid does the same in cells
/// (`_paint_list` in ui_grid.mojo).
enum ListColumns {
    /// Where the detail column starts, from the list's left: past the
    /// `inset`, the primary column and a `gap`.
    static func detailX(primary: CGFloat, body: CGFloat, inset: CGFloat, gap: CGFloat) -> CGFloat {
        inset + max(0, min(primary, body / 2 - inset - gap)) + gap
    }
}


extension NSWindow {
    /// Give the window's views 4-byte pixels rather than 8.
    ///
    /// A window takes its screen's color space, and on a wide-gamut screen
    /// (every recent MacBook's) the system then backs each view with 16-bit
    /// float components: 53 MB for a full-screen grid at 2x where 8-bit
    /// ones are 26. The window's color space is the only thing that decides
    /// it; `depthLimit` and the layer's `contentsFormat` change nothing.
    /// Every color the app draws is sRGB (the theme palette, `cgcolor`), so
    /// this loses none.
    func useCompactBackingStores() {
        if colorSpace != .sRGB { colorSpace = .sRGB }
    }

    /// A project window's grid: its content view, or inside the Mac OS 9
    /// look's frame.
    var cellView: CellView? {
        contentView as? CellView ?? (contentView as? PlatinumMainFrame)?.cell
            ?? (contentView as? TVMainFrame)?.cell
    }
}

/// Render `window` (frame view: titlebar + accessories + content) and its
/// attached sheet into one PNG, entirely offscreen — works with the display
/// asleep, unlike `screencapture`.
func captureWindowPNG(_ window: NSWindow, to path: String) {
    // A borderless window (the Turbo Vision and Mac OS 9 frames) can keep a
    // frame view sized for its old title bar; its content view is the window.
    let borderless = !window.styleMask.contains(.titled)
    guard let frameView = borderless ? window.contentView : window.contentView?.superview,
          let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds)
    else { return }
    frameView.cacheDisplay(in: frameView.bounds, to: rep)
    let size = frameView.bounds.size
    let img = NSImage(size: size)
    img.addRepresentation(rep)
    let out = NSImage(size: size)
    out.lockFocus()
    // The titlebar material renders transparent offscreen: back it with the
    // window color so the PNG isn't see-through (in a dark viewer the tab
    // titles otherwise read black on black).
    window.effectiveAppearance.performAsCurrentDrawingAppearance {
        NSColor.windowBackgroundColor.setFill()
        NSRect(origin: .zero, size: size).fill()
    }
    img.draw(in: NSRect(origin: .zero, size: size))
    // Sheets hang from the bottom of the titlebar, centered — and a sheet's
    // own sheet from the top of that one.
    var parent = window
    var midX = size.width / 2
    var top = size.height - (window.frame.height - window.contentLayoutRect.height)
    while let sheet = parent.attachedSheet, let sheetView = sheet.contentView?.superview,
          let sheetImage = sheetView.bitmapImageRepForCachingDisplay(in: sheetView.bounds) {
        sheetView.cacheDisplay(in: sheetView.bounds, to: sheetImage)
        let sheetSize = sheetView.bounds.size
        let rect = NSRect(x: midX - sheetSize.width / 2, y: top - sheetSize.height,
                       width: sheetSize.width, height: sheetSize.height)
        NSColor.black.withAlphaComponent(0.25).setFill()
        NSBezierPath(rect: rect.insetBy(dx: -1, dy: -1)).fill()
        sheetImage.draw(in: rect)
        parent = sheet
        midX = rect.midX
        top = rect.maxY
    }
    // Child windows (the Mac OS 9 look's dialogs and alerts) where they sit
    // over the window, and theirs over them.
    func shadows(of w: NSWindow) {
        // A retro drop shadow goes under its owner, and drawn, not cached:
        // its cached bitmap comes out opaque.
        for c in w.childWindows ?? [] where c.isVisible {
            guard let sheetView = c.contentView as? RetroShadowView else { continue }
            NSGraphicsContext.saveGraphicsState()
            let transform = NSAffineTransform()
            transform.translateX(by: c.frame.minX - window.frame.minX, yBy: c.frame.minY - window.frame.minY)
            transform.concat()
            sheetView.draw(sheetView.bounds)
            NSGraphicsContext.restoreGraphicsState()
        }
    }
    func children(of w: NSWindow) {
        for c in w.childWindows ?? [] where c.isVisible && !(c.contentView is RetroShadowView) {
            guard let childView = c.contentView,
                  let childImage = childView.bitmapImageRepForCachingDisplay(in: childView.bounds) else { continue }
            shadows(of: c)
            childView.cacheDisplay(in: childView.bounds, to: childImage)
            childImage.draw(in: NSRect(x: c.frame.minX - window.frame.minX, y: c.frame.minY - window.frame.minY,
                                 width: c.frame.width, height: c.frame.height))
            children(of: c)
        }
    }
    children(of: window)
    out.unlockFocus()
    guard let tiff = out.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
          let png = bitmap.representation(using: .png, properties: [:]) else { return }
    try? png.write(to: URL(fileURLWithPath: path))
}


// MARK: - first-launch welcome window
//
// Picks the look — the macOS-style UI, the classic Turbo Vision one or the
// Mac OS 9 one — plus
// theme, font and size, applying each choice live to the window behind it
// (`tk_desktop_welcome_apply`). Choosing a look also picks sensible defaults
// for the other three, which the user can then override.

final class WelcomeController: NSObject, NSWindowDelegate {
    let window: NSWindow
    private let apply: (String, Bool) -> Void
    private let modernCard: LookCard
    private let retroCard: LookCard
    private let platinumCard: LookCard
    private let themePopup = NSPopUpButton()
    private let fontPopup = NSPopUpButton()
    private let sizePopup = NSPopUpButton()
    private let builtinFonts: [String]
    private var look: LookCard.Kind
    private var finished = false
    private let palette: () -> [UInt32]
    private let preview = CodePreview()
    private static let sizes = CodePreview.sizes

    init(options o: [String: Any], palette: @escaping () -> [UInt32],
         apply: @escaping (String, Bool) -> Void) {
        self.apply = apply
        self.palette = palette
        builtinFonts = o["builtin_fonts"] as? [String] ?? []
        look = o["native_ui"] as? Bool ?? false ? .modern
            : o["platinum_ui"] as? Bool ?? false ? .platinum : .retro
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 600),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        modernCard = LookCard(title: "Modern macOS",
                              detail: "Native tabs, sheets and pickers.\nSystem fonts around your code.",
                              kind: .modern)
        retroCard = LookCard(title: "Retro",
                             detail: "The full Turbo Vision experience:\nDOS windows, menus and dialogs.",
                             kind: .retro)
        platinumCard = LookCard(title: "Mac OS 9",
                                detail: "Platinum windows, tabs and dialogs\naround the classic editor.",
                                kind: .platinum)
        super.init()
        window.title = "Welcome to TurboKod"
        window.isReleasedWhenClosed = false
        window.delegate = self

        let heading = NSTextField(labelWithString: "Welcome to TurboKod")
        heading.font = .systemFont(ofSize: 26, weight: .bold)
        let sub = NSTextField(wrappingLabelWithString:
            "Choose how it should look. You can change all of this later in Settings and the View menu.")
        sub.textColor = .secondaryLabelColor
        sub.font = .systemFont(ofSize: 13)

        for card in [modernCard, retroCard, platinumCard] {
            card.onPick = { [weak self, unowned card] in self?.pickLook(card.kind) }
        }
        let cards = NSStackView(views: [modernCard, retroCard, platinumCard])
        cards.distribution = .fillEqually
        cards.spacing = 16

        themePopup.addItems(withTitles: o["themes"] as? [String] ?? [])
        fontPopup.addItems(withTitles: builtinFonts + FontCatalog.families)
        sizePopup.addItems(withTitles: Self.sizes.map { $0 == 0 ? "Default" : "\($0) pt" })
        themePopup.selectItem(withTitle: o["theme"] as? String ?? "")
        fontPopup.selectItem(withTitle: o["font"] as? String ?? "")
        sizePopup.selectItem(at: Self.sizes.firstIndex(of: o["font_size"] as? Int ?? 0) ?? 0)
        for p in [themePopup, fontPopup, sizePopup] {
            p.target = self
            p.action = #selector(controlChanged)
        }
        let grid = NSGridView(views: [
            [label("Theme:"), themePopup],
            [label("Font:"), fontPopup],
            [label("Size:"), sizePopup],
        ])
        grid.rowSpacing = 10
        grid.columnSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        themePopup.widthAnchor.constraint(equalToConstant: 280).isActive = true
        fontPopup.widthAnchor.constraint(equalToConstant: 280).isActive = true

        let start = NSButton(title: "Get Started", target: self, action: #selector(getStarted))
        start.keyEquivalent = "\r"
        start.bezelColor = .controlAccentColor
        start.controlSize = .large

        // The pickers apply to every look: center them under all the cards,
        // not wherever the grid's own width would push them.
        let gridBox = NSView()
        grid.translatesAutoresizingMaskIntoConstraints = false
        gridBox.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.centerXAnchor.constraint(equalTo: gridBox.centerXAnchor),
            grid.topAnchor.constraint(equalTo: gridBox.topAnchor),
            grid.bottomAnchor.constraint(equalTo: gridBox.bottomAnchor),
            grid.leadingAnchor.constraint(greaterThanOrEqualTo: gridBox.leadingAnchor),
        ])
        preview.heightAnchor.constraint(equalToConstant: 150).isActive = true
        let stack = NSStackView(views: [heading, sub, cards, gridBox, preview, start])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 18
        stack.edgeInsets = NSEdgeInsets(top: 28, left: 32, bottom: 26, right: 32)
        stack.setCustomSpacing(6, after: heading)
        stack.setCustomSpacing(24, after: cards)
        stack.translatesAutoresizingMaskIntoConstraints = false
        cards.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -64).isActive = true
        cards.heightAnchor.constraint(equalToConstant: 260).isActive = true
        gridBox.widthAnchor.constraint(equalTo: cards.widthAnchor).isActive = true
        preview.widthAnchor.constraint(equalTo: cards.widthAnchor).isActive = true
        sub.widthAnchor.constraint(equalTo: cards.widthAnchor).isActive = true
        sub.alignment = .center
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        window.contentView = content
        // Size the window to its content rather than stretching the rows.
        grid.setContentHuggingPriority(.required, for: .vertical)
        grid.setContentHuggingPriority(.required, for: .horizontal)
        stack.setHuggingPriority(.required, for: .vertical)
        content.layoutSubtreeIfNeeded()
        window.setContentSize(NSSize(width: Self.width, height: stack.fittingSize.height))
        refreshCards()
        renderPreview()
    }

    private static let width: CGFloat = 900

    private func label(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.textColor = .secondaryLabelColor
        return label
    }

    func show() {
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    private func refreshCards() {
        for card in [modernCard, retroCard, platinumCard] { card.selected = card.kind == look }
    }

    // MARK: live preview

    private func renderPreview() {
        let size = Self.sizes[max(0, sizePopup.indexOfSelectedItem)]
        preview.render(palette: palette(),
                       font: CodePreview.font(label: fontPopup.titleOfSelectedItem ?? "",
                                              size: size, builtins: builtinFonts))
    }

    /// A look comes with its natural theme and font; the popups stay
    /// editable afterwards.
    private func pickLook(_ kind: LookCard.Kind) {
        look = kind
        refreshCards()
        let fonts = FontCatalog.families
        switch kind {
        case .modern:
            let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            themePopup.selectItem(withTitle: dark ? "One Dark" : "GitHub Light")
            if let f = ["SF Mono", "Menlo", "Monaco"].first(where: fonts.contains) {
                fontPopup.selectItem(withTitle: f)
            }
            sizePopup.selectItem(at: Self.sizes.firstIndex(of: 13) ?? 0)
        case .retro:
            themePopup.selectItem(withTitle: "Turbo C++ 3.0")
            if let f = builtinFonts.first { fontPopup.selectItem(withTitle: f) }
            sizePopup.selectItem(at: 0)
        case .platinum:
            // Black on white in Chicago, the system font of the dialogs
            // around it.
            themePopup.selectItem(withTitle: "GitHub Light")
            if builtinFonts.count > 2 { fontPopup.selectItem(withTitle: builtinFonts[2]) }
            sizePopup.selectItem(at: 0)
        }
        push(done: false)
    }

    @objc private func controlChanged() { push(done: false) }

    private func push(done: Bool) {
        let size = Self.sizes[max(0, sizePopup.indexOfSelectedItem)]
        let o: [String: Any] = [
            "native_ui": look == .modern,
            "platinum_ui": look == .platinum,
            "theme": themePopup.titleOfSelectedItem ?? "",
            "font": fontPopup.titleOfSelectedItem ?? "",
            "font_size": size,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: o),
              let json = String(data: data, encoding: .utf8) else { return }
        apply(json, done)
        renderPreview()   // the core has the new theme now
    }

    @objc private func getStarted() { window.close() }

    func windowWillClose(_ notification: Notification) {
        guard !finished else { return }
        finished = true
        push(done: true)
    }
}

/// One clickable look in the welcome window: a drawn miniature of the UI
/// over a title and a line of description.
final class LookCard: NSView {
    enum Kind { case modern, retro, platinum }
    var onPick: (() -> Void)?
    var selected = false { didSet { needsDisplay = true } }
    let kind: Kind
    private let title: String
    private let detail: String

    init(title: String, detail: String, kind: Kind) {
        self.title = title
        self.detail = detail
        self.kind = kind
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    override func mouseDown(with event: NSEvent) { onPick?() }

    override func draw(_ dirtyRect: NSRect) {
        let card = bounds.insetBy(dx: 2, dy: 2)
        let path = NSBezierPath(roundedRect: card, xRadius: 12, yRadius: 12)
        NSColor.controlBackgroundColor.setFill()
        path.fill()
        (selected ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
        path.lineWidth = selected ? 3 : 1
        path.stroke()
        let shot = NSRect(x: card.minX + 16, y: card.minY + 16,
                          width: card.width - 32, height: card.height - 100)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: shot, xRadius: 6, yRadius: 6).addClip()
        switch kind {
        case .modern: drawModern(shot)
        case .retro: drawRetro(shot)
        case .platinum: drawPlatinum(shot)
        }
        NSGraphicsContext.restoreGraphicsState()
        NSColor.separatorColor.setStroke()
        NSBezierPath(roundedRect: shot, xRadius: 6, yRadius: 6).stroke()
        let t = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
            .foregroundColor: NSColor.labelColor])
        t.draw(at: NSPoint(x: shot.minX, y: shot.maxY + 12))
        let d = NSAttributedString(string: detail, attributes: [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: NSColor.secondaryLabelColor])
        d.draw(in: NSRect(x: shot.minX, y: shot.maxY + 34, width: shot.width, height: 40))
    }

    private func fill(_ color: NSColor, _ rect: NSRect, radius: CGFloat = 0) {
        color.setFill()
        radius > 0 ? NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill() : rect.fill()
    }

    private func codeLines(_ rect: NSRect, colors: [NSColor], step: CGFloat, height: CGFloat) {
        let widths: [CGFloat] = [0.55, 0.7, 0.4, 0.8, 0.3, 0.65, 0.5, 0.75, 0.45, 0.6]
        var y = rect.minY + 8
        var lineIndex = 0
        while y + height < rect.maxY - 4 {
            let indent: CGFloat = (lineIndex % 4 == 1 || lineIndex % 4 == 2) ? 14 : 0
            fill(colors[lineIndex % colors.count],
                 NSRect(x: rect.minX + 10 + indent, y: y, width: (rect.width - 30) * widths[lineIndex % widths.count], height: height),
                 radius: height / 2)
            y += step
            lineIndex += 1
        }
    }

    private func drawModern(_ rect: NSRect) {
        fill(NSColor(white: 0.93, alpha: 1), rect)
        // Title bar + traffic lights, tab strip, editor, sheet.
        for (lightIndex, c) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
            fill(c, NSRect(x: rect.minX + 8 + CGFloat(lightIndex) * 11, y: rect.minY + 7, width: 7, height: 7), radius: 3.5)
        }
        let tabs = NSRect(x: rect.minX, y: rect.minY + 20, width: rect.width, height: 16)
        for tabIndex in 0..<3 {
            let tr = NSRect(x: tabs.minX + 6 + CGFloat(tabIndex) * 54, y: tabs.minY + 2, width: 50, height: 12)
            fill(tabIndex == 0 ? .white : NSColor(white: 0.87, alpha: 1), tr, radius: 3)
        }
        let editor = NSRect(x: rect.minX, y: tabs.maxY, width: rect.width, height: rect.maxY - tabs.maxY)
        fill(.white, editor)
        codeLines(editor, colors: [.systemPurple.withAlphaComponent(0.6), .systemBlue.withAlphaComponent(0.5),
                                   .systemGreen.withAlphaComponent(0.55), NSColor(white: 0.75, alpha: 1)],
                  step: 11, height: 5)
        let sheet = NSRect(x: rect.midX - rect.width * 0.3, y: tabs.maxY, width: rect.width * 0.6, height: rect.height * 0.42)
        NSShadow().set()
        let sh = NSShadow()
        sh.shadowBlurRadius = 8
        sh.shadowColor = NSColor.black.withAlphaComponent(0.25)
        NSGraphicsContext.saveGraphicsState()
        sh.set()
        fill(NSColor(white: 0.97, alpha: 1), sheet, radius: 6)
        NSGraphicsContext.restoreGraphicsState()
        fill(.white, NSRect(x: sheet.minX + 8, y: sheet.minY + 10, width: sheet.width - 16, height: 12), radius: 4)
        for rowIndex in 0..<3 {
            fill(rowIndex == 0 ? NSColor.controlAccentColor.withAlphaComponent(0.25) : NSColor(white: 0.9, alpha: 1),
                 NSRect(x: sheet.minX + 8, y: sheet.minY + 28 + CGFloat(rowIndex) * 12, width: sheet.width - 16, height: 10),
                 radius: 3)
        }
    }

    private func drawPlatinum(_ rect: NSRect) {
        let P = Platinum.self
        P.fill(rect, NSColor(srgbRed: 0.40, green: 0.40, blue: 0.60, alpha: 1))   // the desktop
        // The window: frame, pinstriped title bar with its boxes, tabs, a
        // white editor and its scroll bar.
        let window = NSRect(x: rect.minX + 8, y: rect.minY + 8, width: rect.width - 16, height: rect.height - 12)
        P.fill(window, P.face)
        P.outline(window, .black)
        P.bevel(window.insetBy(dx: 1, dy: 1), P.light, P.shadow)
        var y = window.minY + 4
        while y + 1 < window.minY + 14 {
            P.fill(NSRect(x: window.minX + 18, y: y, width: window.width - 50, height: 1), P.shadow)
            P.fill(NSRect(x: window.minX + 19, y: y + 1, width: window.width - 50, height: 1), P.light)
            y += 2
        }
        for x in [window.minX + 6, window.maxX - 28, window.maxX - 15] {
            let b = NSRect(x: x, y: window.minY + 4, width: 9, height: 9)
            P.fill(b.insetBy(dx: -2, dy: -2), P.face)
            P.outline(b, P.dark)
            P.bevel(b.insetBy(dx: 1, dy: 1), P.light, P.shadow)
        }
        let content = NSRect(x: window.minX + 5, y: window.minY + 18, width: window.width - 10, height: window.height - 23)
        let tabH: CGFloat = 13
        P.fill(NSRect(x: content.minX, y: content.minY + tabH - 1, width: content.width, height: 1), P.dark)
        for (tabIndex, w) in [CGFloat(48), 56, 40].enumerated().reversed() {
            let x = content.minX + 4 + [0, 47, 102][tabIndex]
            let selected = tabIndex == 0
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: NSRect(x: x, y: content.minY, width: w, height: tabH)).addClip()
            P.fill(NSRect(x: x, y: content.minY + (selected ? 0 : 2), width: w, height: tabH), P.dark)
            P.fill(NSRect(x: x + 1, y: content.minY + (selected ? 1 : 3), width: w - 2, height: tabH),
                   selected ? P.face : P.mid)
            P.fill(NSRect(x: x + 8, y: content.minY + (selected ? 5 : 7), width: w - 16, height: 3),
                   selected ? .black : P.dark)
            NSGraphicsContext.restoreGraphicsState()
        }
        let editor = NSRect(x: content.minX, y: content.minY + tabH, width: content.width - 10,
                            height: content.height - tabH)
        P.fill(editor, .white)
        codeLines(editor, colors: [NSColor(srgbRed: 0.6, green: 0.1, blue: 0.4, alpha: 0.7),
                                   NSColor(white: 0.25, alpha: 1),
                                   NSColor(srgbRed: 0.1, green: 0.3, blue: 0.7, alpha: 0.7),
                                   NSColor(white: 0.55, alpha: 1)],
                  step: 11, height: 4)
        let scrollBar = NSRect(x: editor.maxX, y: editor.minY, width: 10, height: editor.height)
        P.fill(scrollBar, P.mid)
        P.fill(NSRect(x: scrollBar.minX, y: scrollBar.minY, width: 1, height: scrollBar.height), .black)
        P.fill(NSRect(x: scrollBar.minX, y: scrollBar.minY + 22, width: 10, height: 10), P.lavender)
        P.outline(NSRect(x: scrollBar.minX, y: scrollBar.minY + 22, width: 10, height: 10), .black)
        // A movable modal dialog with its default button.
        let dialog = NSRect(x: rect.midX - rect.width * 0.28, y: rect.midY - 10, width: rect.width * 0.56, height: 50)
        P.fill(dialog, P.face)
        P.outline(dialog, .black)
        P.bevel(dialog.insetBy(dx: 1, dy: 1), P.light, P.shadow)
        P.fill(NSRect(x: dialog.minX + 12, y: dialog.minY + 12, width: dialog.width * 0.6, height: 3), .black)
        let ok = NSRect(x: dialog.maxX - 46, y: dialog.maxY - 20, width: 36, height: 12)
        NSGraphicsContext.current?.shouldAntialias = false
        NSColor.black.setStroke()
        let ring = NSBezierPath(roundedRect: ok.insetBy(dx: -2.5, dy: -2.5), xRadius: 4, yRadius: 4)
        ring.lineWidth = 2
        ring.stroke()
        P.fill(ok, P.face)
        P.outline(ok, .black)
        P.bevel(ok.insetBy(dx: 1, dy: 1), P.light, P.shadow)
    }

    private func drawRetro(_ rect: NSRect) {
        let blue = NSColor(srgbRed: 0, green: 0, blue: 0.67, alpha: 1)
        let gray = NSColor(srgbRed: 0.67, green: 0.67, blue: 0.67, alpha: 1)
        let cyan = NSColor(srgbRed: 0.33, green: 1, blue: 1, alpha: 1)
        let yellow = NSColor(srgbRed: 1, green: 1, blue: 0.33, alpha: 1)
        fill(blue, rect)
        fill(gray, NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: 12))
        for menuIndex in 0..<5 {
            fill(.black, NSRect(x: rect.minX + 10 + CGFloat(menuIndex) * 34, y: rect.minY + 4, width: 22, height: 4))
        }
        // Editor window: double-line frame, code in VGA colors.
        let window = NSRect(x: rect.minX + 6, y: rect.minY + 18, width: rect.width - 12, height: rect.height - 36)
        NSColor.white.setStroke()
        for inset in [CGFloat(0), 3] {
            let path = NSBezierPath(rect: window.insetBy(dx: inset + 0.5, dy: inset + 0.5))
            path.lineWidth = 1
            path.stroke()
        }
        codeLines(window.insetBy(dx: 6, dy: 6), colors: [yellow, cyan, .white, cyan], step: 11, height: 4)
        // A gray dialog with its black drop shadow.
        let dialog = NSRect(x: rect.midX - rect.width * 0.28, y: rect.midY - 18, width: rect.width * 0.56, height: 46)
        fill(.black, dialog.offsetBy(dx: 6, dy: 5))
        fill(gray, dialog)
        NSColor.white.setStroke()
        NSBezierPath(rect: dialog.insetBy(dx: 3.5, dy: 3.5)).stroke()
        fill(.black, NSRect(x: dialog.minX + 12, y: dialog.minY + 12, width: dialog.width * 0.6, height: 4))
        fill(NSColor(srgbRed: 0, green: 0.67, blue: 0, alpha: 1),
             NSRect(x: dialog.midX - 20, y: dialog.maxY - 17, width: 40, height: 9))
        fill(.black, NSRect(x: rect.minX, y: rect.maxY - 10, width: rect.width, height: 10))
        fill(gray, NSRect(x: rect.minX, y: rect.maxY - 10, width: rect.width, height: 10))
    }
}


// MARK: - macOS-style UI: popup menus
//
// The core's anchored popups (context menus, spelling, test gutter,
// diagnostics, LSP status) as a real NSMenu at the anchor cell. The answer
// is the picked item's code, 0 when dismissed; the core runs the menu's own
// submit handler either way.

final class PopupMenu: NSObject {
    private weak var view: CellView?
    private let menu = NSMenu()
    private var last = Data()
    private var anchor = NSPoint.zero
    private var chosen = 0
    /// The items as `(label, code, enabled, separator)`, for the Platinum menu.
    private var items: [(String, Int, Bool, Bool)] = []

    init(view: CellView) {
        self.view = view
        super.init()
        menu.autoenablesItems = false
    }

    func refresh(_ data: Data) {
        guard data != last,
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return }
        last = data
        anchor = NSPoint(x: CGFloat(o["x"] as? Int ?? 0) * CELL_W,
                         y: CGFloat((o["y"] as? Int ?? 0) + 1) * CELL_H)
        menu.removeAllItems()
        items = (o["items"] as? [[String: Any]] ?? []).map {
            ($0["label"] as? String ?? "", $0["code"] as? Int ?? 0, $0["enabled"] as? Bool ?? true,
             $0["separator"] as? Bool ?? false)
        }
        for it in o["items"] as? [[String: Any]] ?? [] {
            if it["separator"] as? Bool ?? false {
                menu.addItem(.separator())
                continue
            }
            let mi = NSMenuItem(title: it["label"] as? String ?? "",
                                action: #selector(pick(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = it["code"] as? Int ?? 0
            mi.isEnabled = it["enabled"] as? Bool ?? true
            if let icon = it["icon"] as? String, !icon.isEmpty {
                mi.image = AppController.menuIcon(icon)
            }
            menu.addItem(mi)
        }
        // Line the titles up when some rows carry an icon (`menuIcon`).
        if menu.items.contains(where: { $0.image != nil }) {
            for mi in menu.items where !mi.isSeparatorItem && mi.image == nil {
                mi.image = AppController.menuIcon("")
            }
        }
    }

    /// Runs the menu (blocking, nested run loop); the picked code or 0.
    /// A Platinum menu in the Mac OS 9 look, an `NSMenu` otherwise.
    func track() -> Int {
        guard let view else { return 0 }
        chosen = 0
        if view.handle != 0, tk_desktop_platinum_ui(view.handle) != 0, let window = view.window, !items.isEmpty {
            let p = window.convertPoint(toScreen: view.convert(anchor, to: nil))
            let popup = items.map { PMItem(title: $0.0, enabled: $0.2, separator: $0.3) }
            let first = items.firstIndex { $0.2 } ?? 0
            guard let i = PlatinumMenuSession.popUp(popup, selected: first,
                                                   over: NSRect(x: p.x, y: p.y - 18, width: 1, height: 18)),
                  i >= 0, i < items.count, items[i].2 else { return 0 }
            return items[i].1
        }
        menu.popUp(positioning: nil, at: anchor, in: view)
        return chosen
    }

    @objc private func pick(_ sender: NSMenuItem) { chosen = sender.tag }
}


// MARK: - macOS-style UI: git window
//
// The git view (LocalChanges) as a native window in the style of a Mac
// source-control client. Nothing git-shaped lives here: selection and focus
// are pushed into the core, operations are the view's own keys
// (`tk_desktop_git_key`), and every in-grid overlay (confirm, merge-or-
// rebase, reword, remote choice, typed delete, output) is shown as an alert
// whose answer goes back through `tk_desktop_git_answer`.

// Panes and LocalChanges' _LINE_* row kinds. Static members, not top-level
// lets: this is the app's main file, where a top-level global is initialized
// only when execution reaches its declaration — and these sit after the code
// that starts the run loop, so as plain globals they read 0.
private enum GitPane {
    static let files = 0, branches = 1, commits = 2
    static let unstaged = 3, staged = 4, info = 5
}
private enum GitLine {
    static let fileHeader = 1, info = 2, ctx = 3, add = 4, rem = 5, sep = 7
    static let reindent = 8   // whitespace-only change: one row for the -/+ pair
}

/// A table that reports Space / Return / Delete / Esc instead of beeping.
final class GitTable: NSTableView {
    var onKey: ((String) -> Bool)?
    override func keyDown(with event: NSEvent) {
        let key: String
        switch event.keyCode {
        case 49: key = "space"
        case 36, 76: key = "enter"
        case 51, 117: key = "delete"
        case 53: key = "esc"
        default: key = ""
        }
        if !key.isEmpty, onKey?(key) == true { return }
        super.keyDown(with: event)
    }
}

/// The diff view: Space acts on the line under the cursor.
final class GitDiffView: NSTextView {
    var onKey: ((String) -> Bool)?
    override func keyDown(with event: NSEvent) {
        let key = event.keyCode == 49 ? "space" : event.keyCode == 53 ? "esc"
              : (event.keyCode == 36 || event.keyCode == 76) ? "enter" : ""
        if !key.isEmpty, onKey?(key) == true { return }
        super.keyDown(with: event)
    }
}

/// One diff / info pane of the git window: its text view plus the map from
/// each displayed line back to the core panel row it shows.
final class GitDiffPane {
    let pane: Int
    let view = GitDiffView()
    let scroll = NSScrollView()
    var lineMap: [Int?] = []
    var lineStarts: [Int] = []
    var cursorLine = -1

    init(pane: Int) {
        self.pane = pane
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = true
        view.textContainerInset = NSSize(width: 4, height: 4)
        view.isHorizontallyResizable = true
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                   height: CGFloat.greatestFiniteMagnitude)
        view.menu = NSMenu()
        scroll.documentView = view
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
    }

    func lineIndex(at loc: Int) -> Int {
        var lo = 0, hi = lineStarts.count - 1, ans = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lineStarts[mid] <= loc { ans = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return ans
    }

    /// The core row under the cursor.
    var cursorRow: Int? {
        guard cursorLine >= 0, cursorLine < lineMap.count else { return nil }
        return lineMap[cursorLine]
    }

    func markCursor() {
        guard let layoutManager = view.layoutManager else { return }
        layoutManager.removeTemporaryAttribute(.underlineStyle,
                                    forCharacterRange: NSRange(location: 0, length: view.textStorage?.length ?? 0))
        guard cursorLine >= 0, cursorLine < lineStarts.count else { return }
        let end = cursorLine + 1 < lineStarts.count ? lineStarts[cursorLine + 1] - 1 : (view.textStorage?.length ?? 0)
        layoutManager.addTemporaryAttribute(.underlineStyle, value: NSUnderlineStyle.thick.rawValue,
                                 forCharacterRange: NSRange(location: lineStarts[cursorLine],
                                                            length: max(0, end - lineStarts[cursorLine])))
    }
}

/// What the macOS-style and Mac OS 9 git views share: the core's git state
/// as last decoded, and the calls that drive the core. Each view lays the
/// state out in its own controls.
class GitViewBase: NSObject {
    weak var view: CellView?
    var onAfterAction: (() -> Void)?

    fileprivate var state: [String: Any] = [:]
    fileprivate var lastData = Data()
    fileprivate var lastPanels = Data()
    fileprivate var panelsBuf = [UInt8](repeating: 0, count: 1 << 16)
    fileprivate var lastHints: [[Any]] = []
    fileprivate var files: [[String: Any]] = []
    /// The files list as a tree: a directory row (file index nil) or a file.
    fileprivate var fileRows: [(depth: Int, name: String, file: Int?)] = []
    fileprivate var branches: [[String: Any]] = []
    fileprivate var commits: [[String: Any]] = []
    fileprivate var focus = GitPane.files
    fileprivate var infoTitle = "Log"

    init(view: CellView) {
        self.view = view
        super.init()
    }

    /// Take a `tk_desktop_git` payload: the decoded state, or nil when it's
    /// the one already shown (or unreadable).
    fileprivate func decode(_ data: Data) -> [String: Any]? {
        if data == lastData { return nil }
        lastData = data
        guard let st = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        state = st
        files = st["files"] as? [[String: Any]] ?? []
        fileRows = Self.tree(files)
        branches = st["branches"] as? [[String: Any]] ?? []
        commits = st["commits"] as? [[String: Any]] ?? []
        focus = st["focus"] as? Int ?? GitPane.files
        return st
    }

    /// The line under the header: what's running, else the core's status
    /// or flash message.
    fileprivate func noteText(_ st: [String: Any]) -> String {
        let status = st["status"] as? String ?? ""
        return (st["busy"] as? Bool ?? false) ? (st["busy_label"] as? String ?? "Working…")
            : !status.isEmpty ? status : (st["flash"] as? String ?? "")
    }

    /// The files as a tree, in the core's order: a directory row each time
    /// the path enters a new directory, files indented under it.
    static func tree(_ files: [[String: Any]]) -> [(depth: Int, name: String, file: Int?)] {
        var out: [(depth: Int, name: String, file: Int?)] = []
        var open: [String] = []
        for (fileIndex, f) in files.enumerated() {
            let parts = (f["path"] as? String ?? "").split(separator: "/").map(String.init)
            let dirs = Array(parts.dropLast())
            var common = 0
            while common < open.count, common < dirs.count, open[common] == dirs[common] { common += 1 }
            open = Array(open.prefix(common))
            for d in dirs[common...] {
                out.append((open.count, d + "/", nil))
                open.append(d)
            }
            out.append((dirs.count, parts.last ?? "", fileIndex))
        }
        return out
    }

    // MARK: operations

    fileprivate func select(_ pane: Int, _ index: Int) {
        guard let view, view.handle != 0 else { return }
        tk_desktop_git_select(view.handle, Int64(pane), Int64(index), Int64(view.cols()), Int64(view.rows()))
        lastData = Data()   // force the next poll to re-render
        onAfterAction?()
    }

    /// One of the view's own keys; pane -1 is the focused one.
    fileprivate func key(_ pane: Int, _ k: UInt32, mods: UInt8 = 0) {
        guard let view, view.handle != 0 else { return }
        _ = tk_desktop_git_key(view.handle, Int64(pane), Int64(k), Int64(mods),
                               Int64(view.cols()), Int64(view.rows()))
        lastData = Data()
        onAfterAction?()
    }

    fileprivate func ch(_ c: Character) -> UInt32 { c.unicodeScalars.first!.value }

    /// The core's index for row `row` of a sidebar list: a file row's file
    /// (nil for a directory row), else the row itself.
    fileprivate func coreIndex(_ pane: Int, _ row: Int) -> Int? {
        guard row >= 0 else { return nil }
        if pane == GitPane.files { return row < fileRows.count ? fileRows[row].file : nil }
        return row
    }

    /// The selected row of a sidebar list (-1: none).
    fileprivate func selection(_ pane: Int) -> Int {
        switch pane {
        case GitPane.files:
            let selected = state["sel_file"] as? Int ?? -1
            return fileRows.firstIndex { $0.file == selected } ?? -1
        case GitPane.branches: return state["sel_branch"] as? Int ?? -1
        default: return state["sel_commit"] as? Int ?? -1
        }
    }

    /// Double-click / Return on a sidebar row: open the file, check out the
    /// branch, open the commit.
    fileprivate func activate(_ pane: Int, _ row: Int) {
        guard let index = coreIndex(pane, row) else { return }
        switch pane {
        case GitPane.files: openFile(index)
        case GitPane.branches: key(GitPane.branches, 0x20)
        default: key(GitPane.commits, 0x0D)
        }
    }

    /// Open what diff / info row `row` of `pane` points at.
    fileprivate func openRow(_ pane: Int, _ row: Int) {
        guard let view, view.handle != 0 else { return }
        tk_desktop_git_open(view.handle, Int64(pane), Int64(row), Int64(view.cols()), Int64(view.rows()))
        onAfterAction?()
    }

    /// Put `pane`'s diff cursor on its row `row` (the user's click).
    fileprivate func moveCursor(_ pane: Int, _ row: Int) {
        guard let view, view.handle != 0 else { return }
        tk_desktop_git_cursor(view.handle, Int64(pane), Int64(row))
        lastData = Data()
        onAfterAction?()
    }

    /// The close box / ⌘W / Esc: close the view, unless a git op still runs.
    @objc func closeClicked() {
        if !closeCore() { showNote("Wait for the running git operation to finish.") }
        afterClose()
    }

    /// A one-line note under the header, in the look.
    fileprivate func showNote(_ text: String) {}

    // MARK: the op's tests

    fileprivate var testsLayer: GitTestsLayer?

    /// Show the git op's tests over `container` at `frame` while the core
    /// says so (`tests`: 1 the hooks run them, 2 the output overlay's
    /// results page), and drop the layer when it doesn't.
    fileprivate func syncTests(_ st: [String: Any], over container: NSView, frame: NSRect, platinum: Bool) {
        let mode = st["tests"] as? Int ?? 0
        guard mode != 0, let view else {
            testsLayer?.removeFromSuperview()
            testsLayer = nil
            return
        }
        let layer: GitTestsLayer
        if let l = testsLayer {
            layer = l
        } else {
            layer = GitTestsLayer(view: view, platinum: platinum)
            layer.onOutput = { [weak self] in self?.key(-1, KEY_TAB) }
            layer.onClose = { [weak self] in
                self?.answerOverlay("ok", "")
                self?.onAfterAction?()
            }
            layer.frame = frame
            container.addSubview(layer)
            testsLayer = layer
        }
        layer.show(title: st["tests_title"] as? String ?? "", buttons: mode == 2)
        _ = layer.poll()
    }

    /// Refresh the tests layer's results (a selection, a new result) even
    /// when the git state itself didn't change.
    func pollTests() -> Bool { testsLayer?.poll() ?? false }

    /// The output overlay is the tests layer's page, not an alert.
    fileprivate var overlayIsTests: Bool { (state["tests"] as? Int ?? 0) == 2 }

    // MARK: overlays (each view shows them as an alert in its look)

    /// The core's open overlay (a confirm, the commit message, the
    /// remote picker, …) as an alert, whatever the look.
    struct AlertSpec {
        enum Icon { case none, note, caution }
        enum Field {
            case none
            /// Read-only output, scrolled to its end.
            case output(String)
            /// An editable message, answered as the text.
            case message(String)
            /// A pick among `opts`, answered as the index.
            case choice([String], Int)
            /// A one-line field the user types into, answered as the text.
            case typed
        }
        struct Button {
            var key: String
            var title: String
            var destructive = false
        }
        /// A heading over `message` (the NSAlert's message text); nil
        /// when the message is the heading.
        var title: String?
        var message = ""
        var detail = ""
        var icon = Icon.note
        /// The red stop of an irreversible, typed confirmation.
        var critical = false
        var field = Field.none
        /// Default first; the answer is the clicked one's key. The last is
        /// what Esc picks.
        var buttons: [Button] = []
        var cancelKey: String { buttons.last?.key ?? "cancel" }
    }

    /// The alert for overlay `ov`, or nil when none is open.
    fileprivate static func alertSpec(_ overlay: [String: Any]) -> (kind: String, spec: AlertSpec)? {
        let kind = overlay["kind"] as? String ?? ""
        if kind.isEmpty { return nil }
        let message = (overlay["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let action = (overlay["action"] as? String ?? "").capitalized
        let cancel = AlertSpec.Button(key: "cancel", title: "Cancel")
        var s = AlertSpec()
        switch kind {
        case "status":
            s.title = "Git"
            s.message = message
            s.icon = .caution
            s.buttons = [.init(key: "ok", title: "Close")]
        case "output":
            s.title = "Git output"
            s.icon = .none
            s.field = .output(overlay["output"] as? String ?? "")
            s.buttons = [.init(key: "ok", title: "Close")]
            if overlay["tests"] as? Bool ?? false {
                // Back to the hooks' test results (the tests layer).
                s.buttons = [.init(key: "tests", title: "Test Results"), .init(key: "ok", title: "Close")]
            }
        case "merge_choice":
            s.message = message.isEmpty ? "Bring the branch in" : message
            s.detail = "A merge commit keeps both histories; a rebase replays the branch's commits for straight history."
            s.buttons = [.init(key: "merge", title: "Merge Commit"), .init(key: "rebase", title: "Rebase"), cancel]
        case "edit_message", "commit":
            s.title = kind == "commit" ? "Commit" : "Reword commit"
            s.icon = .none
            s.field = .message(overlay["text"] as? String ?? "")
            s.buttons = [.init(key: "ok", title: kind == "commit" ? "Commit" : "Reword"), cancel]
        case "remote_pick":
            s.title = "Push to which remote?"
            s.field = .choice(overlay["remotes"] as? [String] ?? [], overlay["remote_sel"] as? Int ?? 0)
            s.buttons = [.init(key: "ok", title: "Push"), cancel]
        case "delete_remote_typed":
            let prefix = overlay["prefix"] as? String ?? ""
            s.message = message
            s.detail = "Its work isn't on the main line. Type “\(prefix)” to delete it on the remote."
            s.icon = .caution
            s.critical = true
            s.field = .typed
            s.buttons = [.init(key: "ok", title: "Delete", destructive: true), cancel]
        default:   // amend / revert / discard_line / delete_branch
            s.message = message.isEmpty ? "Are you sure?" : message
            s.icon = kind == "amend" ? .note : .caution
            s.buttons = [.init(key: "ok", title: action.isEmpty ? "Continue" : action,
                               destructive: kind != "amend"), cancel]
        }
        return (kind, s)
    }

    /// Answer the overlay with button `key` and the field's `text`.
    fileprivate func answerOverlay(_ key: String, _ text: String) {
        guard let view, view.handle != 0 else { return }
        if key == "tests" {
            // The output alert's Test Results: flip the overlay's page.
            self.key(-1, KEY_TAB)
            return
        }
        let choice = ["ok", "merge", "rebase"].contains(key) ? key : "cancel"
        withUTF8Arg(choice) { cp, cl in
            withUTF8Arg(text) { tp, tl in tk_desktop_git_answer(view.handle, cp, cl, tp, tl) }
        }
        lastData = Data()
    }


    // MARK: context menus (each view renders them in its look)

    /// One context-menu entry: its title and what it does. An empty title
    /// is a separator.
    typealias MenuItem = (title: String, run: () -> Void)

    /// A key of the view's own, as a menu action.
    private func keyAction(_ pane: Int, _ c: Character) -> () -> Void {
        { [weak self] in
            guard let self = self else { return }
            self.key(pane, c == " " ? 0x20 : self.ch(c))
        }
    }

    /// The menu for core index `index` of list `pane`; `open` opens the
    /// row in the editor, the view's way.
    fileprivate func listMenuItems(_ pane: Int, _ index: Int, open: @escaping () -> Void) -> [MenuItem] {
        switch pane {
        case GitPane.files:
            let x = files[index]["x"] as? String ?? " "
            return [(x != " " && x != "?" ? "Unstage" : "Stage", keyAction(GitPane.files, " ")),
                    ("Open in Editor", open),
                    ("", {}),
                    (x == "?" ? "Delete File…" : "Discard Changes…", keyAction(GitPane.files, "d"))]
        case GitPane.branches:
            let b = branches[index]
            let name = b["name"] as? String ?? ""
            let current = state["branch"] as? String ?? ""
            var items: [MenuItem] = [("Check Out", keyAction(GitPane.branches, " "))]
            if !(b["current"] as? Bool ?? false) {
                items.append(("Bring “\(name)” into “\(current)”…", keyAction(GitPane.branches, "M")))
                items.append(("Rebase", keyAction(GitPane.branches, "r")))
            }
            return items + [("Compare on GitHub", keyAction(GitPane.branches, "o")),
                            ("", {}),
                            ("Delete Branch…", keyAction(GitPane.branches, "d"))]
        default:
            let sha = commits[index]["sha"] as? String ?? ""
            return [("Reword…", keyAction(GitPane.commits, "e")),
                    ("Copy SHA", {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(sha, forType: .string)
                    })]
        }
    }

    /// The menu for the cursor line of diff `pane`.
    fileprivate func diffMenuItems(_ pane: Int, open: @escaping () -> Void) -> [MenuItem] {
        var items: [MenuItem] = []
        switch pane {
        case GitPane.unstaged:
            items = [("Stage Line", keyAction(GitPane.unstaged, " ")),
                     ("Discard Line…", keyAction(GitPane.unstaged, "d"))]
        case GitPane.staged:
            items = [("Unstage Line", keyAction(GitPane.staged, " "))]
        default: break
        }
        return items + [("Open in Editor", open)]
    }

    /// Open the file at core index `index` of the files list.
    fileprivate func openFile(_ index: Int) {
        guard let view, view.handle != 0 else { return }
        tk_desktop_git_select(view.handle, Int64(GitPane.files), Int64(index), Int64(view.cols()), Int64(view.rows()))
        tk_desktop_git_open(view.handle, Int64(GitPane.files), Int64(index), Int64(view.cols()), Int64(view.rows()))
        onAfterAction?()
    }

    /// Ask the core to close the view; false (with a beep) while a git
    /// operation is running. `pollGit` then hides the window, before it
    /// draws the core's closed (empty) view.
    fileprivate func closeCore() -> Bool {
        guard let view, view.handle != 0 else { return true }
        let ok = tk_desktop_git_close(view.handle) != 0
        if !ok { NSSound.beep() }
        return ok
    }

    fileprivate func afterClose() {
        guard let view, view.handle != 0 else { return }
        onAfterAction?()
        _ = AppController.shared?.pollGit(view)
    }

    /// The right side's panels when they changed since the last call: the
    /// info panel (a branch's log, a commit's details) or the file's
    /// unstaged and staged ones, with the panes' colors.
    fileprivate func changedPanels()
        -> (info: [String: Any]?, unstaged: [String: Any], staged: [String: Any], o: [String: Any])? {
        guard let view, view.handle != 0 else { return nil }
        let (h, cols, rows) = (view.handle, Int64(view.cols()), Int64(view.rows()))
        let data = readCoreData(&panelsBuf, { tk_desktop_git_panels(h, cols, rows, $0, $1) }) ?? Data()
        guard data != lastPanels else { return nil }
        lastPanels = data
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let panels = o["panels"] as? [[String: Any]] ?? []
        func pane(_ id: Int) -> [String: Any]? { panels.first { ($0["pane"] as? Int) == id } }
        let info = pane(GitPane.info)
        if info != nil {
            // Named for the list driving it (kept while the cursor is in it).
            if focus == GitPane.branches { infoTitle = "Log" }
            if focus == GitPane.commits { infoTitle = "Commit" }
        }
        return (info, pane(GitPane.unstaged) ?? [:], pane(GitPane.staged) ?? [:], o)
    }
}

/// The git view as a native window, laid out like the grid one: Modified
/// files (as a tree), Branches and Commits stacked on the left; the
/// selected file's Unstaged and Staged diffs stacked on the right (or the
/// branch's log / the commit's details); the focused pane's operations
/// along the bottom, from the same hint list the grid paints as text.
final class GitController: GitViewBase, NSTableViewDataSource, NSTableViewDelegate, NSTextViewDelegate,
                           NSWindowDelegate {
    private let window: NSWindow
    private var placement: GitWindowPlacement?
    private let branchLabel = NSTextField(labelWithString: "")
    private let rootLabel = NSTextField(labelWithString: "")
    private let flashLabel = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let filesTable = GitTable()
    private let branchesTable = GitTable()
    private let commitsTable = GitTable()
    private var headers: [Int: NSTextField] = [:]
    private let unstaged = GitDiffPane(pane: GitPane.unstaged)
    private let staged = GitDiffPane(pane: GitPane.staged)
    private var unstagedHeader = NSTextField(labelWithString: "")
    private var stagedSection = NSView()
    private let actionBar = NSStackView()

    private var syncing = false
    private var overlayShown = ""
    private var dismissed = false

    override init(view: CellView) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: true)
        super.init(view: view)
        window.isReleasedWhenClosed = false
        window.title = "Local changes"
        window.delegate = self
        build()
        addDockButton()
    }

    // MARK: layout

    private func table(_ t: GitTable, pane: Int) -> NSScrollView {
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c"))
        t.addTableColumn(col)
        t.headerView = nil
        t.rowHeight = 20
        t.intercellSpacing = NSSize(width: 0, height: 0)
        t.style = .plain
        t.tag = pane
        t.dataSource = self
        t.delegate = self
        t.target = self
        t.doubleAction = #selector(tableDoubleClicked(_:))
        t.menu = NSMenu()
        t.menu?.delegate = self
        t.onKey = { [weak self, weak t] k in
            guard let self = self, let t = t else { return false }
            return self.tableKey(k, t)
        }
        let scrollView = NSScrollView()
        scrollView.documentView = t
        scrollView.hasVerticalScroller = true
        return scrollView
    }

    /// A titled section: a header row over `body`, like the grid's pane
    /// headers.
    private func section(_ title: String, _ body: NSView, pane: Int) -> (NSView, NSTextField) {
        let header = NSTextField(labelWithString: title)
        header.font = .systemFont(ofSize: 11, weight: .semibold)
        header.textColor = .secondaryLabelColor
        let box = NSView()
        for v in [header, body] {
            v.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(v)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: box.topAnchor, constant: 4),
            header.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 6),
            header.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor, constant: -6),
            body.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            body.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            body.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            box.heightAnchor.constraint(greaterThanOrEqualToConstant: 80),
        ])
        headers[pane] = header
        return (box, header)
    }

    private func build() {
        branchLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        rootLabel.textColor = .secondaryLabelColor
        rootLabel.lineBreakMode = .byTruncatingHead
        rootLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        flashLabel.textColor = .secondaryLabelColor
        flashLabel.lineBreakMode = .byTruncatingTail
        flashLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        let branchIcon = NSImageView(image: NSImage(systemSymbolName: "arrow.triangle.branch",
                                                    accessibilityDescription: "Branch") ?? NSImage())
        let top = NSStackView(views: [branchIcon, branchLabel, rootLabel, NSView(), spinner, flashLabel])
        top.spacing = 8

        // Left: the three lists, stacked.
        let left = NSSplitView()
        left.isVertical = false
        left.dividerStyle = .thin
        left.addArrangedSubview(section("Modified files", table(filesTable, pane: GitPane.files),
                                        pane: GitPane.files).0)
        left.addArrangedSubview(section("Branches", table(branchesTable, pane: GitPane.branches),
                                        pane: GitPane.branches).0)
        left.addArrangedSubview(section("Commits", table(commitsTable, pane: GitPane.commits),
                                        pane: GitPane.commits).0)

        // Right: Unstaged over Staged.
        for p in [unstaged, staged] {
            p.view.delegate = self
            p.view.menu?.delegate = self
            p.view.onKey = { [weak self, weak p] k in
                guard let self = self, let p = p else { return false }
                return self.diffKey(k, p)
            }
        }
        let right = NSSplitView()
        right.isVertical = false
        right.dividerStyle = .thin
        let (u, uh) = section("Unstaged", unstaged.scroll, pane: GitPane.unstaged)
        unstagedHeader = uh
        let (s, _) = section("Staged", staged.scroll, pane: GitPane.staged)
        stagedSection = s
        right.addArrangedSubview(u)
        right.addArrangedSubview(s)

        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(left)
        split.addArrangedSubview(right)
        left.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
        split.setHoldingPriority(NSLayoutConstraint.Priority(260), forSubviewAt: 0)
        splitView = split
        leftSplit = left
        rightSplit = right

        actionBar.spacing = 6
        let bar = NSStackView(views: [NSView(), actionBar])
        // The lists and diffs take the height; the bar keeps its own.
        bar.heightAnchor.constraint(equalToConstant: 28).isActive = true
        top.heightAnchor.constraint(equalToConstant: 24).isActive = true
        // NSSplitView's arranged subviews hold their size at this priority;
        // stay under it so the split, not the chrome, takes the height.
        for pane in [split, left, right] {
            pane.setContentHuggingPriority(.defaultLow, for: .vertical)
            pane.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        }

        let content = NSView()
        for v in [top, split, bar] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
                v.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            ])
        }
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            split.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 8),
            bar.topAnchor.constraint(equalTo: split.bottomAnchor, constant: 10),
            bar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
        ])
        window.contentView = content
    }

    private var splitView: NSSplitView?
    private var leftSplit: NSSplitView?
    private var rightSplit: NSSplitView?

    func present(in parentWindow: NSWindow) {
        let p = GitWindowPlacement(window: window, parent: parentWindow, project: view?.project)
        p.defaultFrame = { [weak window] pw in
            let room = pw.contentLayoutRect.size
            let content = NSSize(width: max(760, room.width - 40), height: max(480, room.height - 30))
            let size = window?.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size ?? content
            let parentFrame = pw.frame
            return NSRect(x: floor(parentFrame.midX - size.width / 2), y: parentFrame.maxY - 30 - size.height,
                          width: size.width, height: size.height)
        }
        p.onDockChange = { [weak self] docked in self?.showDockButton(docked) }
        placement = p
        p.start()
        window.contentView?.layoutSubtreeIfNeeded()
        splitView?.setPosition(min(380, window.frame.width * 0.34), ofDividerAt: 0)
        if let l = leftSplit {
            // Files get the most room, then the commits, like the grid.
            let h = l.frame.height
            l.setPosition(h * 0.42, ofDividerAt: 0)
            l.setPosition(h * 0.66, ofDividerAt: 1)
        }
        if let r = rightSplit { r.setPosition(r.frame.height * 0.55, ofDividerAt: 0) }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(filesTable)
    }

    /// The title bar's dock button: floats the window off the project
    /// window it covers, or docks it back over it.
    private let dockButton = NSButton()

    private func addDockButton() {
        dockButton.isBordered = false
        dockButton.bezelStyle = .regularSquare
        dockButton.imagePosition = .imageOnly
        dockButton.target = self
        dockButton.action = #selector(dockClicked(_:))
        dockButton.frame = NSRect(x: 4, y: 3, width: 22, height: 20)
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 30, height: 26))
        holder.addSubview(dockButton)
        let acc = NSTitlebarAccessoryViewController()
        acc.view = holder
        acc.layoutAttribute = .trailing
        window.addTitlebarAccessoryViewController(acc)
    }

    private func showDockButton(_ docked: Bool) {
        let label = docked ? "Float in a window of its own" : "Dock over the project window"
        dockButton.image = NSImage(systemSymbolName: docked ? "pip.enter" : "pip.exit",
                                   accessibilityDescription: label)
        dockButton.toolTip = label
    }

    @objc private func dockClicked(_ sender: Any?) { placement?.toggle() }

    func dismiss() {
        guard !dismissed else { return }
        dismissed = true
        placement?.stop()
        placement = nil
        window.attachedSheet.map { window.endSheet($0) }
        window.orderOut(nil)    // not close(): see AppController.windowShouldClose
    }

    // MARK: state

    /// Adopt a polled state; true when anything changed.
    func update(_ data: Data) -> Bool {
        guard let st = decode(data) else { return false }
        let branch = st["branch"] as? String ?? ""
        branchLabel.stringValue = branch.isEmpty ? "(detached)" : branch
        rootLabel.stringValue = st["root"] as? String ?? ""
        window.title = st["title"] as? String ?? "Local changes"
        let busy = st["busy"] as? Bool ?? false
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        flashLabel.stringValue = noteText(st)
        for (pane, h) in headers {
            let on = pane == focus
            h.textColor = on ? .labelColor : .secondaryLabelColor
            h.font = .systemFont(ofSize: 11, weight: on ? .bold : .semibold)
        }
        syncing = true
        for t in [filesTable, branchesTable, commitsTable] {
            t.reloadData()
            let selected = selection(t.tag)
            if selected >= 0 && selected < t.numberOfRows {
                t.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
                t.scrollRowToVisible(selected)
            } else {
                t.deselectAll(nil)
            }
        }
        syncing = false
        rebuildActions(st["hints"] as? [[Any]] ?? [], busy: busy)
        refreshPanels()
        if let content = window.contentView {
            syncTests(st, over: content, frame: content.bounds, platinum: false)
        }
        showOverlayIfNeeded(st["overlay"] as? [String: Any] ?? [:])
        return true
    }


    // MARK: action bar

    private func rebuildActions(_ hints: [[Any]], busy: Bool) {
        let shown = hints.filter { ($0.count > 4 ? $0[4] as? Bool : false) ?? false }
        if NSArray(array: shown).isEqual(to: lastHints) {
            for case let b as NSButton in actionBar.arrangedSubviews { b.isEnabled = !busy || b.tag == -1 }
            return
        }
        lastHints = shown
        for v in actionBar.arrangedSubviews { v.removeFromSuperview() }
        for (hintIndex, h) in shown.enumerated() {
            let keys = h[0] as? String ?? ""
            let label = h[1] as? String ?? ""
            let title = label.prefix(1).uppercased() + label.dropFirst()
            let button = NSButton(title: title, target: self, action: #selector(actionClicked(_:)))
            button.toolTip = keys
            button.tag = keys == "ESC" ? -1 : hintIndex
            if keys == "ESC" { button.keyEquivalent = "\u{1b}" }
            button.isEnabled = !busy || keys == "ESC"
            actionBar.addArrangedSubview(button)
        }
    }

    @objc private func actionClicked(_ button: NSButton) {
        if button.tag == -1 { closeClicked(); return }
        guard button.tag < lastHints.count else { return }
        let h = lastHints[button.tag]
        key(-1, UInt32(h[2] as? Int ?? 0), mods: UInt8(h[3] as? Int ?? 0))
    }

    // MARK: lists

    func numberOfRows(in tableView: NSTableView) -> Int {
        switch tableView.tag {
        case GitPane.files: return fileRows.count
        case GitPane.branches: return branches.count
        default: return commits.count
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        tableView.tag != GitPane.files || (row < fileRows.count && fileRows[row].file != nil)
    }

    private func cell(_ parts: [(String, NSColor, NSFont)], indent: CGFloat = 0) -> NSView {
        // One line, cut at the tail: a label made from an attributed string
        // wraps, so a long commit subject squeezed by the column broke over
        // several lines drawn across the neighboring rows.
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let out = NSMutableAttributedString()
        for (text, color, font) in parts {
            out.append(NSAttributedString(string: text, attributes: [.foregroundColor: color, .font: font,
                                                                     .paragraphStyle: para]))
        }
        let label = NSTextField(labelWithAttributedString: out)
        label.lineBreakMode = .byTruncatingTail
        label.usesSingleLineMode = true
        label.maximumNumberOfLines = 1
        label.cell?.wraps = false
        label.cell?.truncatesLastVisibleLine = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let v = NSTableCellView()
        label.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 6 + indent),
            label.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: v.centerYAnchor),
        ])
        return v
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row i: Int) -> NSView? {
        let body = NSFont.systemFont(ofSize: 13)
        let mono = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
        switch tableView.tag {
        case GitPane.files:
            let r = fileRows[i]
            let indent = CGFloat(r.depth) * 14
            guard let fi = r.file else {
                return cell([("   ", .labelColor, mono), (r.name, .secondaryLabelColor, body)], indent: indent)
            }
            let f = files[fi]
            let x = f["x"] as? String ?? " ", y = f["y"] as? String ?? " "
            let code = x == "?" ? "??" : (x + y)
            let color: NSColor = x == "?" ? .systemGray : y != " " ? .systemRed : .systemGreen
            return cell([(code.padding(toLength: 2, withPad: " ", startingAt: 0) + " ", color, mono),
                         (r.name, .labelColor, body)], indent: indent)
        case GitPane.branches:
            let b = branches[i]
            let current = b["current"] as? Bool ?? false
            let remote = b["remote"] as? Bool ?? false
            let name = b["name"] as? String ?? ""
            let lead = current ? "*" : (b["age"] as? String ?? "")
            return cell([(lead.padding(toLength: 5, withPad: " ", startingAt: 0), .secondaryLabelColor, mono),
                         (name, remote ? .secondaryLabelColor : .labelColor,
                          current ? .boldSystemFont(ofSize: 13) : body)])
        default:
            let c = commits[i]
            let pushed = c["pushed"] as? Bool ?? true
            let tags = c["tags"] as? String ?? ""
            var parts: [(String, NSColor, NSFont)] = [
                ((pushed ? " " : "↑") + (c["sha"] as? String ?? "") + " ",
                 pushed ? .secondaryLabelColor : .systemRed, mono),
            ]
            if !tags.isEmpty { parts.append((tags + " ", .systemPurple, mono)) }
            parts.append((c["subject"] as? String ?? "", .labelColor, body))
            return cell(parts)
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !syncing, let table = notification.object as? NSTableView,
              let index = coreIndex(table.tag, table.selectedRow) else { return }
        select(table.tag, index)
    }

    fileprivate override func select(_ pane: Int, _ index: Int) {
        unstaged.cursorLine = -1
        staged.cursorLine = -1
        super.select(pane, index)
    }

    // MARK: operations (the view's own keys)

    private func tableKey(_ k: String, _ table: GitTable) -> Bool {
        let row = table.selectedRow
        switch k {
        case "esc": closeClicked(); return true
        case "space" where row >= 0 && table.tag != GitPane.commits: key(table.tag, 0x20); return true
        case "enter" where row >= 0: tableDoubleClicked(table); return true
        case "delete" where row >= 0 && table.tag != GitPane.commits: key(table.tag, ch("d")); return true
        default: return false
        }
    }

    @objc private func tableDoubleClicked(_ sender: Any?) {
        guard let table = sender as? NSTableView, let view, view.handle != 0 else { return }
        activate(table.tag, table.clickedRow >= 0 ? table.clickedRow : table.selectedRow)
    }

    /// The close box closes the view; `pollGit` hides the window.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        closeClicked()
        return false
    }

    override fileprivate func showNote(_ text: String) { flashLabel.stringValue = text }

    // MARK: diff

    private func refreshPanels() {
        guard let p = changedPanels() else { return }
        let bg = NSColor.rgb(p.o["bg"] as? Int ?? 0)
        let fg = NSColor.rgb(p.o["fg"] as? Int ?? 0xFFFFFF)
        if let info = p.info {
            // A branch's log or a commit's details: one pane.
            unstagedHeader.stringValue = infoTitle
            stagedSection.isHidden = true
            render(info, into: unstaged, bg: bg, fg: fg)
        } else {
            unstagedHeader.stringValue = "Unstaged"
            stagedSection.isHidden = false
            render(p.unstaged, into: unstaged, bg: bg, fg: fg)
            render(p.staged, into: staged, bg: bg, fg: fg)
        }
    }

    private func render(_ p: [String: Any], into dp: GitDiffPane, bg: NSColor, fg: NSColor) {
        dp.view.backgroundColor = bg
        dp.scroll.backgroundColor = bg
        let mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let out = NSMutableAttributedString()
        dp.lineMap = []
        dp.lineStarts = []
        let addBg = NSColor.systemGreen.withAlphaComponent(0.22)
        let removedBg = NSColor.systemRed.withAlphaComponent(0.22)
        let reindentBg = NSColor.systemTeal.withAlphaComponent(0.12)
        func line(_ text: String, _ attrs: [NSAttributedString.Key: Any], _ row: Int?) -> Int {
            dp.lineStarts.append(out.length)
            dp.lineMap.append(row)
            let start = out.length
            out.append(NSAttributedString(string: text + "\n", attributes: attrs))
            return start
        }
        let rows = p["rows"] as? [[Any]] ?? []
        if rows.isEmpty && dp.pane != GitPane.info {
            _ = line(dp.pane == GitPane.unstaged ? "(no unstaged changes)" : "(no staged changes)",
                     [.font: mono, .foregroundColor: fg.withAlphaComponent(0.45)], nil)
        }
        var rowStart: [Int] = []
        for (r, row) in rows.enumerated() {
            let kind = row.first as? Int ?? 0
            let text = row.count > 1 ? (row[1] as? String ?? "") : ""
            var attrs: [NSAttributedString.Key: Any] = [.font: mono, .foregroundColor: fg]
            var shown = text
            switch kind {
            case GitLine.add: attrs[.backgroundColor] = addBg; shown = "+ " + text
            case GitLine.rem: attrs[.backgroundColor] = removedBg; shown = "- " + text
            case GitLine.ctx: shown = "  " + text
            case GitLine.reindent: attrs[.backgroundColor] = reindentBg; shown = "~ " + text
            case GitLine.fileHeader:
                attrs[.font] = NSFont.monospacedSystemFont(ofSize: 12, weight: .bold)
            case GitLine.sep:
                shown = "  ⋯"
                attrs[.foregroundColor] = fg.withAlphaComponent(0.4)
            default: break
            }
            rowStart.append(line(shown, attrs, r)
                            + (kind == GitLine.add || kind == GitLine.rem || kind == GitLine.ctx
                               || kind == GitLine.reindent ? 2 : 0))
        }
        // Syntax spans: byte ranges in the stripped row text.
        for sp in p["spans"] as? [[Int]] ?? [] where sp.count == 4 && sp[0] < rows.count {
            let text = rows[sp[0]].count > 1 ? (rows[sp[0]][1] as? String ?? "") : ""
            let u = Array(text.utf8)
            let a = min(max(sp[1], 0), u.count), b = min(max(sp[2], a), u.count)
            let pre = String(decoding: u[0..<a], as: UTF8.self).utf16.count
            let len = String(decoding: u[a..<b], as: UTF8.self).utf16.count
            guard len > 0 else { continue }
            out.addAttribute(.foregroundColor, value: NSColor.rgb(sp[3]),
                             range: NSRange(location: rowStart[sp[0]] + pre, length: len))
        }
        let clip = dp.scroll.contentView
        let keep = clip.bounds.origin
        syncing = true
        dp.view.textStorage?.setAttributedString(out)
        syncing = false
        // Same scroll: re-rendering after staging a line must not yank it.
        clip.scroll(to: keep)
        dp.scroll.reflectScrolledClipView(clip)
        dp.markCursor()
    }

    private func diffPane(_ tv: NSTextView) -> GitDiffPane? {
        tv === unstaged.view ? unstaged : tv === staged.view ? staged : nil
    }

    /// The core pane a diff view shows (the top one doubles as the info pane).
    private func corePane(_ pane: GitDiffPane) -> Int {
        pane === unstaged && stagedSection.isHidden ? GitPane.info : pane.pane
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        // Only the user's clicks move the cursor — not a re-render.
        guard !syncing, let tv = notification.object as? NSTextView, let pane = diffPane(tv),
              let view = view, view.handle != 0 else { return }
        let li = pane.lineIndex(at: tv.selectedRange().location)
        guard li >= 0, li < pane.lineMap.count, let row = pane.lineMap[li] else { return }
        pane.cursorLine = li
        pane.markCursor()
        moveCursor(corePane(pane), row)
    }

    private func diffKey(_ k: String, _ pane: GitDiffPane) -> Bool {
        switch k {
        case "esc": closeClicked(); return true
        case "space":
            guard pane.cursorRow != nil, corePane(pane) != GitPane.info else { return false }
            key(corePane(pane), 0x20); return true
        case "enter":
            openCursor(pane); return true
        default: return false
        }
    }

    private func openCursor(_ pane: GitDiffPane) {
        if let row = pane.cursorRow { openRow(corePane(pane), row) }
    }


    // MARK: overlays → alerts

    private func showOverlayIfNeeded(_ overlay: [String: Any]) {
        if overlayIsTests { overlayShown = ""; return }
        guard let spec = Self.alertSpec(overlay) else { overlayShown = ""; return }
        let kind = spec.kind, s = spec.spec
        guard kind != overlayShown, window.attachedSheet == nil else { return }
        overlayShown = kind
        let alert = NSAlert()
        alert.messageText = s.title ?? s.message
        alert.informativeText = s.title != nil ? s.message : s.detail
        alert.alertStyle = s.critical ? .critical : s.icon == .caution ? .warning : .informational
        var text: () -> String = { "" }
        switch s.field {
        case .none: break
        case .output(let out):
            alert.accessoryView = scrollingText(out, height: 260, editable: false).0
        case .message(let msg):
            let (sv, tv) = scrollingText(msg, height: 120, editable: true)
            alert.accessoryView = sv
            alert.window.initialFirstResponder = tv
            text = { tv.string }
        case .choice(let opts, let selectedIndex):
            let pop = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26))
            pop.addItems(withTitles: opts)
            pop.selectItem(at: selectedIndex)
            alert.accessoryView = pop
            text = { "\(pop.indexOfSelectedItem)" }
        case .typed:
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 22))
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
            text = { field.stringValue }
        }
        for b in s.buttons {
            let button = alert.addButton(withTitle: b.title)
            button.hasDestructiveAction = b.destructive
            if b.key == "cancel" { button.keyEquivalent = "\u{1b}" }
        }
        alert.beginSheetModal(for: window) { [weak self] r in
            guard let self = self else { return }
            let i = r.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            self.answerOverlay(i >= 0 && i < s.buttons.count ? s.buttons[i].key : "cancel", text())
            self.overlayShown = ""
            self.onAfterAction?()
        }
    }

    private func scrollingText(_ text: String, height: CGFloat, editable: Bool) -> (NSScrollView, NSTextView) {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: height))
        let tv = NSTextView(frame: scrollView.bounds)
        tv.isEditable = editable
        tv.isRichText = false
        tv.font = editable ? .systemFont(ofSize: 13) : .monospacedSystemFont(ofSize: 11, weight: .regular)
        tv.string = text
        tv.autoresizingMask = [.width]
        scrollView.documentView = tv
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        if !editable { tv.scrollToEndOfDocument(nil) }
        return (scrollView, tv)
    }
}

extension GitController: NSMenuDelegate {
    /// Context menus for the lists and the diffs, built for what's under
    /// the pointer — each item is one of the view's keys.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        var items: [MenuItem] = []
        if let t = [filesTable, branchesTable, commitsTable].first(where: { $0.menu === menu }) {
            guard let index = coreIndex(t.tag, t.clickedRow) else { return }
            select(t.tag, index)
            items = listMenuItems(t.tag, index) { [weak self, weak t] in self?.tableDoubleClicked(t) }
        } else if let pane = [unstaged, staged].first(where: { $0.view.menu === menu }) {
            guard pane.cursorRow != nil else { return }
            items = diffMenuItems(corePane(pane)) { [weak self, weak pane] in
                if let pane = pane { self?.openCursor(pane) }
            }
        }
        for item in items {
            menu.addItem(item.title.isEmpty ? .separator() : TabMenuItem(item.title, item.run))
        }
    }
}

/// The outline around the tool pane a ping (a Claude turn finishing, a
/// debugger stop) came from, shown when the user switches to its window and
/// fading out over the core's `ATTENTION_FLASH_MS`: the accent-colored
/// rounded ring of the macOS look, or, in the Mac OS 9 look, a square
/// Platinum ring that steps out the way that system's animations did. The
/// core places it (`tk_desktop_attention_flashes`); the Turbo Vision look
/// and the terminals draw theirs in cells.
final class AttentionFlashView: NSView {
    private let platinum: Bool
    private var lastAge = Int.max

    init(platinum: Bool) {
        self.platinum = platinum
        super.init(frame: .zero)
        wantsLayer = true
        layer?.opacity = 0
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    /// Decoration only: clicks go through to the pane.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        if platinum {
            NSColor.black.setFill()
            bounds.frame(withWidth: 1)
            Platinum.accent.setFill()
            bounds.insetBy(dx: 1, dy: 1).frame(withWidth: 2)
            Platinum.lavender.setFill()
            bounds.insetBy(dx: 3, dy: 3).frame(withWidth: 1)
        } else {
            let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 6, yRadius: 6)
            NSColor.controlAccentColor.withAlphaComponent(0.08).setFill()
            ring.fill()
            NSColor.controlAccentColor.setStroke()
            ring.lineWidth = 3
            ring.stroke()
        }
    }

    func update(_ p: [String: Any]) {
        let f = cellRect(p)
        if frame != f { frame = f; needsDisplay = true }
        let age = p["age"] as? Int ?? 0
        // A younger age than last time is a fresh flash: (re)start the fade.
        if age < lastAge { fade(from: age) }
        lastAge = age
    }

    /// The core's `ATTENTION_FLASH_MS`.
    private static let flashMilliseconds = 1000

    private func fade(from age: Int) {
        guard let layer else { return }
        let remaining = max(0.05, Double(Self.flashMilliseconds - age) / 1000)
        layer.removeAllAnimations()
        layer.opacity = 0   // where it ends up
        let a: CAAnimation
        if platinum {
            let k = CAKeyframeAnimation(keyPath: "opacity")
            k.values = [1, 1, 0.66, 0.33, 0]
            k.keyTimes = [0, 0.35, 0.6, 0.8, 1]
            k.calculationMode = .discrete
            a = k
        } else {
            let b = CABasicAnimation(keyPath: "opacity")
            b.fromValue = 1
            b.toValue = 0
            // Ease-in, like the cell-drawn outline: hold, then fall away.
            b.timingFunction = CAMediaTimingFunction(name: .easeIn)
            a = b
        }
        a.duration = remaining
        layer.add(a, forKey: "fade")
    }
}

/// A git list row: title (+ optional badge) over a detail line.
final class GitRowCell: NSTableCellView {
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let badge = NSTextField(labelWithString: "")
    private let row = NSStackView()

    init() {
        super.init(frame: .zero)
        title.lineBreakMode = .byTruncatingMiddle
        detail.lineBreakMode = .byTruncatingTail
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        badge.font = .systemFont(ofSize: 10, weight: .semibold)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let titleRow = NSStackView(views: [title, NSView(), badge])
        let text = NSStackView(views: [titleRow, detail])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        titleRow.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true
        row.addArrangedSubview(text)
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func set(title t: String, detail d: String, badge b: String, badgeColor: NSColor,
             bold: Bool = false, dim: Bool = false) {
        title.stringValue = t
        title.font = .systemFont(ofSize: 13, weight: bold ? .semibold : .regular)
        title.textColor = dim ? .secondaryLabelColor : .labelColor
        detail.stringValue = d
        badge.stringValue = b
        badge.textColor = badgeColor
    }
}


// MARK: - macOS-style UI: find bar
//
// In-file Find / Replace as a bar under the tabs (Safari / Xcode style)
// rather than a modal: the editor stays live while stepping through matches.
// Every button is one `tk_desktop_find` op on the focused editor, through
// the same find / replace / mark code the in-grid prompt uses.

final class FindBar: NSView, NSSearchFieldDelegate {
    var onOp: ((String) -> Void)?
    var onClose: (() -> Void)?
    private let find = NSSearchField()
    private let replace = NSTextField()
    private var toggles: [String: NSButton] = [:]
    private var replaceViews: [NSView] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        find.placeholderString = "Find"
        find.delegate = self
        find.sendsSearchStringImmediately = false
        replace.placeholderString = "Replace with"
        replace.delegate = self
        replace.usesSingleLineMode = true
        func button(_ title: String, symbol: String? = nil, _ op: String) -> NSButton {
            let button = NSButton(title: title, target: self, action: #selector(opClicked(_:)))
            if let s = symbol {
                button.image = NSImage(systemSymbolName: s, accessibilityDescription: title)
                button.imagePosition = .imageOnly
            }
            button.bezelStyle = .texturedRounded
            button.identifier = NSUserInterfaceItemIdentifier(op)
            button.toolTip = title
            return button
        }
        var views: [NSView] = [find]
        for (key, label, tip) in [("case", "Aa", "Match case"), ("word", "W", "Whole word"),
                                  ("regex", ".*", "Regular expression")] {
            let button = NSButton(title: label, target: nil, action: nil)
            button.setButtonType(.pushOnPushOff)
            button.bezelStyle = .texturedRounded
            button.toolTip = tip
            toggles[key] = button
            views.append(button)
        }
        views.append(button("Previous", symbol: "chevron.left", "prev"))
        views.append(button("Next", symbol: "chevron.right", "next"))
        views.append(button("Mark All", "mark"))
        let rep = button("Replace", "replace")
        let all = button("Replace All", "replace_all")
        replaceViews = [replace, rep, all]
        views += [replace, rep, all]
        let done = NSButton(title: "Done", target: self, action: #selector(closeClicked))
        done.bezelStyle = .texturedRounded
        views.append(done)
        let stack = NSStackView(views: views)
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            find.widthAnchor.constraint(equalToConstant: 260),
            replace.widthAnchor.constraint(equalToConstant: 200),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var mouseDownCanMoveWindow: Bool { false }

    /// Open (or re-focus) for a core request: seed, toggles, and whether
    /// the Replace half shows.
    func show(_ req: [String: Any]) {
        let seed = req["seed"] as? String ?? ""
        if !seed.isEmpty { find.stringValue = seed }
        for (k, b) in toggles { b.state = (req[k] as? Bool ?? false) ? .on : .off }
        let replacing = req["mode"] as? String == "replace"
        for v in replaceViews { v.isHidden = !replacing }
        window?.makeFirstResponder(find)
        find.currentEditor()?.selectAll(nil)
    }

    private func send(_ op: String) {
        let o: [String: Any] = [
            "op": op, "find": find.stringValue, "replace": replace.stringValue,
            "case": toggles["case"]?.state == .on, "word": toggles["word"]?.state == .on,
            "regex": toggles["regex"]?.state == .on,
        ]
        guard let d = try? JSONSerialization.data(withJSONObject: o),
              let json = String(data: d, encoding: .utf8) else { return }
        onOp?(json)
    }

    @objc private func opClicked(_ button: NSButton) {
        guard let op = button.identifier?.rawValue else { return }
        send(op)
    }

    @objc private func closeClicked() { onClose?() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.insertNewline(_:)):
            let shift = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
            send(control === replace ? "replace" : shift ? "prev" : "next")
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onClose?()
            return true
        default:
            return false
        }
    }
}


// MARK: - macOS-style UI: file tree
//
// A native source list laid over the file tree's cells (a subview of the
// cell view, framed from the core's cell rect). The core keeps the model —
// the flat visible-entry list, expansion, selection — and the separator
// column it still paints stays the resize handle. Row actions go back
// through `tk_desktop_tree_act`; the context menu is the core's own
// Rename / Delete popup, which arrives here as an NSMenu.

final class FileTreeTable: NSTableView {
    var onKey: ((String) -> Bool)?
    override func keyDown(with event: NSEvent) {
        let key: String
        switch event.keyCode {
        case 36, 76: key = "enter"
        case 123: key = "left"
        case 124: key = "right"
        default: key = ""
        }
        if !key.isEmpty, onKey?(key) == true { return }
        super.keyDown(with: event)
    }
}

final class FileTreeOverlay: NSVisualEffectView, NSTableViewDataSource, NSTableViewDelegate {
    private weak var cellView: CellView?
    private let table = FileTreeTable()
    private let scroll = NSScrollView()
    private var entries: [[Any]] = []
    private var lastData = Data()
    /// `tk_desktop_tree_stamp` of the payload last applied.
    var stamp: Int64 = 0

    private var syncing = false
    private var iconCache: [String: NSImage] = [:]

    init(view: CellView) {
        cellView = view
        super.init(frame: .zero)
        material = .sidebar
        blendingMode = .withinWindow
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c"))
        table.addTableColumn(col)
        table.headerView = nil
        table.style = .sourceList
        table.rowHeight = 22
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(doubleClicked)
        table.menu = NSMenu()
        table.menu?.delegate = self
        table.onKey = { [weak self] k in self?.key(k) ?? false }
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Adopt a `tk_desktop_tree` payload; true when it changed anything.
    func update(_ data: Data) -> Bool {
        guard data != lastData,
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return false }
        lastData = data
        let x = CGFloat(o["x"] as? Int ?? 0), y = CGFloat(o["y"] as? Int ?? 0)
        let w = CGFloat(o["w"] as? Int ?? 0), h = CGFloat(o["h"] as? Int ?? 0)
        let f = NSRect(x: x * CELL_W, y: y * CELL_H, width: w * CELL_W, height: h * CELL_H)
        if frame != f { frame = f }
        let newEntries = o["entries"] as? [[Any]] ?? []
        let changed = newEntries.count != entries.count
            || !zip(newEntries, entries).allSatisfy { NSArray(array: $0).isEqual(to: $1) }
        entries = newEntries
        syncing = true
        if changed { table.reloadData() }
        let selected = o["selected"] as? Int ?? -1
        if selected >= 0 && selected < entries.count {
            if table.selectedRow != selected {
                table.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
                table.scrollRowToVisible(selected)
            }
        } else {
            table.deselectAll(nil)
        }
        syncing = false
        return true
    }

    private func act(_ op: Int, _ index: Int, _ at: NSPoint = .zero) {
        guard let view = cellView, view.handle != 0 else { return }
        tk_desktop_tree_act(view.handle, Int64(op), Int64(index),
                            Int64(at.x / CELL_W), Int64(at.y / CELL_H))
        lastData = Data()
        view.redraw()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row i: Int) -> NSView? {
        let e = entries[i]
        let name = e[0] as? String ?? ""
        let depth = e[1] as? Int ?? 0
        let isDir = e[2] as? Bool ?? false
        let expanded = e[3] as? Bool ?? false
        let modified = e[4] as? Bool ?? false
        let path = e.count > 5 ? (e[5] as? String ?? "") : ""
        let cell = NSTableCellView()
        let indent = CGFloat(depth) * 14 + 2
        var x = indent
        if isDir {
            let chevron = NSButton(image: NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right",
                                                  accessibilityDescription: expanded ? "Collapse" : "Expand")!,
                                   target: self, action: #selector(chevronClicked(_:)))
            chevron.isBordered = false
            chevron.tag = i
            chevron.imageScaling = .scaleProportionallyDown
            chevron.frame = NSRect(x: x, y: 3, width: 14, height: 16)
            chevron.contentTintColor = .secondaryLabelColor
            cell.addSubview(chevron)
        }
        x += 16
        let icon = NSImageView(frame: NSRect(x: x, y: 3, width: 16, height: 16))
        icon.image = self.icon(path: path, isDir: isDir)
        cell.addSubview(icon)
        let label = NSTextField(labelWithString: name)
        label.frame = NSRect(x: x + 20, y: 3, width: 1000, height: 16)
        label.lineBreakMode = .byTruncatingMiddle
        label.font = .systemFont(ofSize: 13)
        label.textColor = modified ? .systemOrange : .labelColor
        cell.addSubview(label)
        label.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: x + 20),
            label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        if modified {
            label.stringValue = name + "  ●"
        }
        return cell
    }

    private func icon(path: String, isDir: Bool) -> NSImage {
        let key = isDir ? "/dir" : (path as NSString).pathExtension
        if let i = iconCache[key] { return i }
        let img: NSImage
        if isDir {
            img = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: "Folder")
                ?? NSWorkspace.shared.icon(for: .folder)
            img.isTemplate = true
        } else {
            img = NSWorkspace.shared.icon(forFile: path)
        }
        img.size = NSSize(width: 16, height: 16)
        iconCache[key] = img
        return img
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { nil }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !syncing, table.selectedRow >= 0 else { return }
        act(0, table.selectedRow)
    }

    @objc private func chevronClicked(_ button: NSButton) { act(1, button.tag) }

    @objc private func doubleClicked() {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        guard row >= 0 else { return }
        open(row)
    }

    private func open(_ row: Int) {
        let isDir = entries[row][2] as? Bool ?? false
        act(2, row)
        // A file lands in the editor: hand it the keyboard.
        if !isDir, let view = cellView { view.window?.makeFirstResponder(view) }
    }

    private func key(_ k: String) -> Bool {
        let row = table.selectedRow
        guard row >= 0, row < entries.count else { return false }
        let isDir = entries[row][2] as? Bool ?? false
        let expanded = entries[row][3] as? Bool ?? false
        switch k {
        case "enter": open(row); return true
        case "right" where isDir && !expanded: act(1, row); return true
        case "left" where isDir && expanded: act(1, row); return true
        default: return false
        }
    }
}

extension FileTreeOverlay: NSMenuDelegate {
    /// Right-click: arm the core's own row menu (Rename / Delete), which
    /// pops up as an NSMenu through the popup poll. Nothing shows here.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow
        guard row >= 0, let view = cellView, let event = NSApp.currentEvent else { return }
        let p = view.convert(event.locationInWindow, from: nil)
        DispatchQueue.main.async { [weak self] in self?.act(3, row, p) }
    }
}


// MARK: - code preview (welcome window, Settings ▸ Appearance)

/// The docked edges cutting a window in the order `order` (the config's
/// `dock_order`: edge names, first first), each edge with a panel on it, the
/// editors in what's left — the core's `dock_preview_regions`, drawn.
final class DockPreview: NSView {
    private let platinum: Bool
    var order = "" { didSet { if order != oldValue { needsDisplay = true } } }

    init(platinum: Bool) {
        self.platinum = platinum
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    /// The four edges in `spec`'s order, the missing ones after in the
    /// default order (`dock_order_edges`).
    static func edges(_ spec: String) -> [String] {
        var out: [String] = []
        for p in spec.split(separator: ",") {
            let e = p.trimmingCharacters(in: .whitespaces)
            if ["left", "right", "top", "bottom"].contains(e) && !out.contains(e) { out.append(e) }
        }
        for e in ["left", "right", "top", "bottom"] where !out.contains(e) { out.append(e) }
        return out
    }

    override func draw(_ dirtyRect: NSRect) {
        var r = bounds
        let side = floor(bounds.width / 4), band = floor(bounds.height / 4)
        var regions: [(String, NSRect)] = []
        for e in Self.edges(order) {
            switch e {
            case "left":
                regions.append(("Left", NSRect(x: r.minX, y: r.minY, width: side, height: r.height)))
                r = NSRect(x: r.minX + side, y: r.minY, width: r.width - side, height: r.height)
            case "right":
                regions.append(("Right", NSRect(x: r.maxX - side, y: r.minY, width: side, height: r.height)))
                r = NSRect(x: r.minX, y: r.minY, width: r.width - side, height: r.height)
            case "top":
                regions.append(("Top", NSRect(x: r.minX, y: r.minY, width: r.width, height: band)))
                r = NSRect(x: r.minX, y: r.minY + band, width: r.width, height: r.height - band)
            default:
                regions.append(("Bottom", NSRect(x: r.minX, y: r.maxY - band, width: r.width, height: band)))
                r = NSRect(x: r.minX, y: r.minY, width: r.width, height: r.height - band)
            }
        }
        regions.append(("Editor", r))
        for (regionIndex, reg) in regions.enumerated() {
            let editor = regionIndex == regions.count - 1
            let box = reg.1.insetBy(dx: 1, dy: 1)
            if platinum {
                Platinum.fill(box, editor ? Platinum.light : Platinum.mid)
                Platinum.bevel(box, Platinum.light, Platinum.shadow)
                Platinum.text(reg.0, in: NSRect(x: box.minX, y: box.midY - 8, width: box.width, height: 16),
                              center: true)
            } else {
                let path = NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3)
                (editor ? NSColor.textBackgroundColor : NSColor.controlAccentColor.withAlphaComponent(0.22)).setFill()
                path.fill()
                NSColor.separatorColor.setStroke()
                path.stroke()
                let para = NSMutableParagraphStyle()
                para.alignment = .center
                let font = NSFont.systemFont(ofSize: 10)
                let a = NSAttributedString(string: reg.0, attributes: [
                    .font: font, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: para,
                ])
                let h = ceil(font.ascender - font.descender)
                a.draw(in: NSRect(x: box.minX, y: box.midY - h / 2, width: box.width, height: h))
            }
        }
    }
}

/// A few lines of code painted through a theme's editor and syntax slots
/// (EDITOR_BG / EDITOR_FG = 16 / 17, SYN_* = 18…24) in a given font.
final class CodePreview: NSTextView {
    static let sizes = [0, 11, 12, 13, 14, 15, 16, 18, 20, 24]

    convenience init() {
        self.init(frame: NSRect(x: 0, y: 0, width: 400, height: 150))
        isEditable = false
        isSelectable = false
        textContainerInset = NSSize(width: 14, height: 12)
        wantsLayer = true
        layer?.cornerRadius = 8
    }

    /// A Font-list label at a size, resolved the way the editor resolves
    /// it: the built-in rows are the bundled VGA fonts (16pt default) and
    /// Chicago (12pt), anything else a system monospace family (13pt).
    static func font(label: String, size: Int, builtins: [String]) -> NSFont {
        if let index = builtins.firstIndex(of: label) {
            if index == 1 { return chicagoFont(size: CGFloat(size)) ?? .systemFont(ofSize: 12) }
            return loadCellFont(size: CGFloat(size > 0 ? size : 16))
        }
        let s = CGFloat(size > 0 ? size : 13)
        return NSFontManager.shared.font(withFamily: label, traits: [], weight: 5, size: s)
            ?? .monospacedSystemFont(ofSize: s, weight: .regular)
    }

    func render(palette pal: [UInt32], font: NSFont) {
        func c(_ slot: Int) -> NSColor {
            NSColor.rgb(Int(slot < pal.count ? pal[slot] : 0xFFFFFF))
        }
        let (fg, kw, str, com, num, ident, deco, op) = (17, 18, 19, 20, 21, 22, 23, 24)
        let lines: [[(String, Int)]] = [
            [("# A taste of your editor", com)],
            [("@", deco), ("dataclass", deco)],
            [("class", kw), (" ", fg), ("Point", ident), (":", op)],
            [("    x", fg), (":", op), (" ", fg), ("int", kw), (" = ", op), ("0", num)],
            [("", fg)],
            [("def", kw), (" ", fg), ("greet", ident), ("(", op), ("name", fg), (")", op), (":", op)],
            [("    count", fg), (" = ", op), ("42", num)],
            [("    return", kw), (" ", fg), ("f\"Hello, {name}!\"", str)],
        ]
        let out = NSMutableAttributedString()
        for (lineIndex, line) in lines.enumerated() {
            for (text, slot) in line {
                out.append(NSAttributedString(string: text, attributes: [
                    .font: font, .foregroundColor: c(slot)]))
            }
            if lineIndex + 1 < lines.count {
                out.append(NSAttributedString(string: "\n", attributes: [.font: font]))
            }
        }
        textStorage?.setAttributedString(out)
        backgroundColor = c(16)
    }
}


// MARK: - macOS-style UI: Git history sheet
//
// Git ▸ History of a file or a selection: commits on the left, the selected
// commit's patch on the right, colored like the grid view colors it (by
// line prefix) on the theme's editor background. The core fetched
// everything when it opened; this only selects and closes.

/// A native sheet whose content the core feeds as JSON (history, merge).
protocol CoreSheet: AnyObject {
    init(view: CellView)
    func update(_ data: Data) -> Bool
    func present(in window: NSWindow)
    func dismiss()
}

extension HistoryController: CoreSheet {}
extension MergeController: CoreSheet {}

final class HistoryController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private weak var view: CellView?
    private let panel: NSPanel
    private let titleLabel = NSTextField(labelWithString: "")
    private let table = GitTable()
    private let patch = NSTextView()
    private var entries: [[Any]] = []
    private var lastData = Data()
    private var shown = -1
    private var syncing = false
    private var dismissed = false
    private var buf = [UInt8](repeating: 0, count: 1 << 16)

    init(view: CellView) {
        self.view = view
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
                        styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        super.init()
        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        let close = NSButton(title: "Close", target: self, action: #selector(closeClicked))
        close.keyEquivalent = "\u{1b}"
        let top = NSStackView(views: [NSImageView(image: NSImage(systemSymbolName: "clock.arrow.circlepath",
                                                                 accessibilityDescription: "History") ?? NSImage()),
                                      titleLabel, NSView(), close])
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c"))
        table.addTableColumn(col)
        table.headerView = nil
        table.rowHeight = 38
        table.style = .inset
        table.dataSource = self
        table.delegate = self
        table.onKey = { [weak self] k in
            if k == "esc" { self?.closeClicked(); return true }
            return false
        }
        let tableScroll = NSScrollView()
        tableScroll.documentView = table
        tableScroll.hasVerticalScroller = true
        patch.isEditable = false
        patch.textContainerInset = NSSize(width: 6, height: 6)
        patch.isHorizontallyResizable = true
        patch.textContainer?.widthTracksTextView = false
        patch.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                    height: CGFloat.greatestFiniteMagnitude)
        let patchScroll = NSScrollView()
        patchScroll.documentView = patch
        patchScroll.hasVerticalScroller = true
        patchScroll.hasHorizontalScroller = true
        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(tableScroll)
        split.addArrangedSubview(patchScroll)
        tableScroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true
        split.setHoldingPriority(NSLayoutConstraint.Priority(260), forSubviewAt: 0)
        let content = NSView()
        for v in [top, split] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
                v.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            ])
        }
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            split.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 10),
            split.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
        ])
        panel.contentView = content
        splitView = split
    }

    private var splitView: NSSplitView?

    func present(in window: NSWindow) {
        let room = window.contentLayoutRect.size
        panel.setContentSize(NSSize(width: max(700, room.width - 40), height: max(460, room.height - 30)))
        panel.contentView?.layoutSubtreeIfNeeded()
        splitView?.setPosition(min(380, panel.frame.width * 0.36), ofDividerAt: 0)
        window.beginSheet(panel, completionHandler: nil)
        panel.makeFirstResponder(table)
    }

    func dismiss() {
        guard !dismissed else { return }
        dismissed = true
        panel.sheetParent?.endSheet(panel)
    }

    func update(_ data: Data) -> Bool {
        guard data != lastData,
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return false }
        lastData = data
        titleLabel.stringValue = o["title"] as? String ?? "History"
        let newEntries = o["entries"] as? [[Any]] ?? []
        if newEntries.count != entries.count { entries = newEntries; table.reloadData() }
        let selected = o["selected"] as? Int ?? -1
        syncing = true
        if selected >= 0 && selected < entries.count && table.selectedRow != selected {
            table.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
            table.scrollRowToVisible(selected)
        }
        syncing = false
        if selected != shown { showPatch(selected) }
        return true
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row i: Int) -> NSView? {
        let e = entries[i]
        let cell = GitRowCell()
        let pushed = e.count > 4 ? (e[4] as? Bool ?? true) : true
        cell.set(title: e.count > 3 ? (e[3] as? String ?? "") : "",
                 detail: "\(e[0] as? String ?? "") · \(e.count > 1 ? (e[1] as? String ?? "") : "") · \(e.count > 2 ? (e[2] as? String ?? "") : "")",
                 badge: pushed ? "" : "↑ unpushed", badgeColor: .systemRed)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !syncing, let handle = view?.handle, handle != 0, table.selectedRow >= 0 else { return }
        tk_desktop_history_act(handle, 0, Int64(table.selectedRow))
        lastData = Data()
    }

    private func showPatch(_ index: Int) {
        shown = index
        guard let handle = view?.handle, handle != 0, index >= 0 else { patch.string = ""; return }
        let data = readCoreData(&buf, { tk_desktop_history_patch(handle, Int64(index), $0, $1) }) ?? Data()
        let text = String(decoding: data, as: UTF8.self)
        let palette = themePalette(handle)
        let bg = NSColor.rgb(Int(palette[16])), fg = NSColor.rgb(Int(palette[17]))
        let mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let out = NSMutableAttributedString()
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var attrs: [NSAttributedString.Key: Any] = [.font: mono, .foregroundColor: fg]
            if line.hasPrefix("@@") {
                attrs[.foregroundColor] = NSColor.systemTeal
            } else if line.hasPrefix("+++") || line.hasPrefix("---") {
                attrs[.foregroundColor] = fg.withAlphaComponent(0.55)
            } else if line.hasPrefix("diff --git") || line.hasPrefix("index ") || line.hasPrefix("rename ")
                        || line.hasPrefix("new file") || line.hasPrefix("deleted file") {
                attrs[.foregroundColor] = NSColor.systemYellow
                attrs[.font] = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
            } else if line.hasPrefix("+") {
                attrs[.backgroundColor] = NSColor.systemGreen.withAlphaComponent(0.22)
            } else if line.hasPrefix("-") {
                attrs[.backgroundColor] = NSColor.systemRed.withAlphaComponent(0.22)
            }
            out.append(NSAttributedString(string: String(line) + "\n", attributes: attrs))
        }
        patch.textStorage?.setAttributedString(out)
        patch.backgroundColor = bg
        patch.enclosingScrollView?.backgroundColor = bg
        patch.scrollToBeginningOfDocument(nil)
    }

    @objc private func closeClicked() {
        guard let handle = view?.handle, handle != 0 else { return }
        tk_desktop_history_act(handle, 1, 0)
        view?.redraw()
    }
}


// MARK: - macOS-style UI: merge sheet
//
// A file changed on disk while its buffer had unsaved edits and the two
// don't merge cleanly. One card per conflict: your edits beside the disk's
// version with a little agreed context, and Keep Mine / Use Disk / Keep Both
// / Edit. Choices go to `tk_desktop_merge_choose`; Apply / Postpone run the
// core's own merge-done / merge-cancel handlers.


final class MergeController: NSObject, NSTextViewDelegate {
    weak var view: CellView?
    var onAfterAction: (() -> Void)?
    private let panel: NSPanel
    private let titleLabel = NSTextField(labelWithString: "")
    private let note = NSTextField(labelWithString: "")
    private let cards = NSStackView()
    private var segments: [NSSegmentedControl] = []
    private var editors: [NSScrollView] = []
    private var editViews: [NSTextView] = []
    private var conflicts: [[String: Any]] = []
    private var lastData = Data()
    private var dismissed = false

    init(view: CellView) {
        self.view = view
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 960, height: 680),
                        styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        super.init()
        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let sub = NSTextField(wrappingLabelWithString:
            "This file changed on disk while you had unsaved edits, and the two overlap. Choose what to keep for each change.")
        sub.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sub.textColor = .secondaryLabelColor
        note.textColor = .systemOrange
        cards.orientation = .vertical
        cards.alignment = .leading
        cards.spacing = 18
        cards.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        let doc = FlippedView()
        cards.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(cards)
        let scroll = NSScrollView()
        scroll.documentView = doc
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        doc.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            cards.topAnchor.constraint(equalTo: doc.topAnchor),
            cards.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            cards.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            cards.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
        let postpone = NSButton(title: "Postpone", target: self, action: #selector(postponeClicked))
        postpone.keyEquivalent = "\u{1b}"
        postpone.toolTip = "Keep your edits for now; the merge is offered again on save"
        let apply = NSButton(title: "Apply", target: self, action: #selector(applyClicked))
        apply.keyEquivalent = "\r"
        let bar = NSStackView(views: [note, NSView(), postpone, apply])
        let content = NSView()
        for v in [titleLabel, sub, scroll, bar] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
                v.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            ])
        }
        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            sub.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4),
            scroll.topAnchor.constraint(equalTo: sub.bottomAnchor, constant: 10),
            bar.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 10),
            bar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        panel.contentView = content
    }

    func present(in window: NSWindow) {
        let room = window.contentLayoutRect.size
        panel.setContentSize(NSSize(width: max(640, min(1000, room.width - 40)), height: max(420, room.height - 30)))
        window.beginSheet(panel, completionHandler: nil)
    }

    func dismiss() {
        guard !dismissed else { return }
        dismissed = true
        panel.sheetParent?.endSheet(panel)
    }

    func update(_ data: Data) -> Bool {
        guard data != lastData,
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return false }
        lastData = data
        let name = ((o["file"] as? String ?? "") as NSString).lastPathComponent
        titleLabel.stringValue = "“\(name)” changed on disk"
        let cs = o["conflicts"] as? [[String: Any]] ?? []
        if cs.count != conflicts.count { conflicts = cs; buildCards() } else { conflicts = cs }
        for (conflictIndex, c) in conflicts.enumerated() where conflictIndex < segments.count {
            let choice = c["choice"] as? Int ?? 0
            segments[conflictIndex].selectedSegment = choice == 0 ? -1 : choice - 1
            editors[conflictIndex].isHidden = choice != 4
        }
        return true
    }

    private func block(_ title: String, _ lines: [String], tint: NSColor) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        let tv = NSTextField(wrappingLabelWithString: lines.isEmpty ? "(nothing)" : lines.joined(separator: "\n"))
        tv.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        tv.isSelectable = true
        tv.wantsLayer = true
        tv.drawsBackground = true
        tv.backgroundColor = tint.withAlphaComponent(0.14)
        let s = NSStackView(views: [label, tv])
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = 3
        tv.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true
        return s
    }

    private func context(_ lines: [String]) -> NSTextField {
        let t = NSTextField(wrappingLabelWithString: lines.joined(separator: "\n"))
        t.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        t.textColor = .tertiaryLabelColor
        return t
    }

    private func buildCards() {
        for v in cards.arrangedSubviews { cards.removeArrangedSubview(v); v.removeFromSuperview() }
        segments = []; editors = []; editViews = []
        for (conflictIndex, c) in conflicts.enumerated() {
            let head = NSTextField(labelWithString: "Change \(conflictIndex + 1) of \(conflicts.count)")
            head.font = .systemFont(ofSize: 12, weight: .semibold)
            let seg = NSSegmentedControl(labels: ["Keep Mine", "Use Disk", "Keep Both", "Edit…"],
                                         trackingMode: .selectOne, target: self, action: #selector(choiceChanged(_:)))
            seg.tag = conflictIndex
            segments.append(seg)
            let sides = NSStackView(views: [
                block("YOUR EDITS", c["ours"] as? [String] ?? [], tint: .systemBlue),
                block("ON DISK", c["theirs"] as? [String] ?? [], tint: .systemOrange),
            ])
            sides.distribution = .fillEqually
            sides.alignment = .top
            sides.spacing = 12
            let editor = NSTextView()
            editor.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            editor.isRichText = false
            editor.delegate = self
            let edited = c["edited"] as? [String] ?? []
            editor.string = (edited.isEmpty ? (c["ours"] as? [String] ?? []) : edited).joined(separator: "\n")
            let es = NSScrollView()
            es.documentView = editor
            es.hasVerticalScroller = true
            es.borderType = .bezelBorder
            es.heightAnchor.constraint(equalToConstant: 110).isActive = true
            es.isHidden = true
            editors.append(es)
            editViews.append(editor)
            var parts: [NSView] = [NSStackView(views: [head, NSView(), seg])]
            let before = c["before"] as? [String] ?? []
            let after = c["after"] as? [String] ?? []
            if !before.isEmpty { parts.append(context(before)) }
            parts.append(sides)
            parts.append(es)
            if !after.isEmpty { parts.append(context(after)) }
            let card = NSStackView(views: parts)
            card.orientation = .vertical
            card.alignment = .leading
            card.spacing = 6
            for p in parts { p.widthAnchor.constraint(equalTo: card.widthAnchor).isActive = true }
            cards.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: cards.widthAnchor, constant: -16).isActive = true
            if conflictIndex + 1 < conflicts.count {
                let sep = NSBox()
                sep.boxType = .separator
                cards.addArrangedSubview(sep)
                sep.widthAnchor.constraint(equalTo: cards.widthAnchor, constant: -16).isActive = true
            }
        }
    }

    private func choose(_ index: Int, _ choice: Int) {
        guard let handle = view?.handle, handle != 0 else { return }
        let lines = choice == 4 ? editViews[index].string.components(separatedBy: "\n") : []
        let json = (try? JSONSerialization.data(withJSONObject: lines))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        withUTF8Arg(json) { p, l in tk_desktop_merge_choose(handle, Int64(index), Int64(choice), p, l) }
        note.stringValue = ""
        lastData = Data()
    }

    @objc private func choiceChanged(_ seg: NSSegmentedControl) {
        let i = seg.tag
        let choice = seg.selectedSegment + 1
        editors[i].isHidden = choice != 4
        if choice == 4 { panel.makeFirstResponder(editViews[i]) }
        choose(i, choice)
    }

    func textDidChange(_ notification: Notification) {
        guard let tv = notification.object as? NSTextView,
              let index = editViews.firstIndex(where: { $0 === tv }) else { return }
        choose(index, 4)
    }

    private func finish(_ apply: Bool) {
        guard let view, view.handle != 0 else { return }
        if tk_desktop_merge_finish(view.handle, apply ? 1 : 0, Int64(view.cols()), Int64(view.rows())) == 0 && apply {
            note.stringValue = "Choose what to keep for every change first."
            NSSound.beep()
        }
        lastData = Data()
        onAfterAction?()
    }

    @objc private func applyClicked() { finish(true) }
    @objc private func postponeClicked() { finish(false) }
}


// MARK: - macOS-style UI: review mode
//
// Git ▸ Review. The picker (commits / branches) is a sheet; picking runs the
// core's own start path, including its "check out the branch?" question.
// While reviewing, the body stays the core's grid editor — it is the review
// surface, with phantom diff rows and the git gutter — and `ReviewBar` is
// laid over the toolbar row it reserves: previous / next change, the
// line-weighted progress, the file and change counters, a file menu, Done.

final class ReviewPickerController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private weak var view: CellView?
    private let panel: NSPanel
    private let tabs = NSSegmentedControl(labels: ["Commits", "Branches"], trackingMode: .selectOne,
                                          target: nil, action: nil)
    private let table = GitTable()
    private var labels: [String] = []
    /// Per row: false for a commit that isn't on a remote yet.
    private var pushed: [Bool] = []
    private var dismissed = false

    init(view: CellView) {
        self.view = view
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 460),
                        styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        super.init()
        let title = NSTextField(labelWithString: "Review Changes")
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        tabs.target = self
        tabs.action = #selector(tabChanged)
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c"))
        table.addTableColumn(col)
        table.headerView = nil
        table.rowHeight = 26
        table.style = .inset
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(reviewClicked)
        table.onKey = { [weak self] k in
            switch k {
            case "enter": self?.reviewClicked(); return true
            case "esc": self?.cancelClicked(); return true
            default: return false
            }
        }
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelClicked))
        cancel.keyEquivalent = "\u{1b}"
        let review = NSButton(title: "Review", target: self, action: #selector(reviewClicked))
        review.keyEquivalent = "\r"
        let top = NSStackView(views: [title, NSView(), tabs])
        let bar = NSStackView(views: [NSView(), cancel, review])
        let content = NSView()
        for v in [top, scroll, bar] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
                v.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            ])
        }
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            scroll.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 10),
            bar.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 10),
            bar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        panel.contentView = content
    }

    func present(in window: NSWindow) {
        window.beginSheet(panel, completionHandler: nil)
        panel.makeFirstResponder(table)
    }

    func dismiss() {
        guard !dismissed else { return }
        dismissed = true
        panel.sheetParent?.endSheet(panel)
    }

    func update(_ o: [String: Any]) {
        tabs.selectedSegment = o["tab"] as? Int ?? 0
        let l = o["labels"] as? [String] ?? []
        let p = o["pushed"] as? [Bool] ?? []
        if l != labels || p != pushed { labels = l; pushed = p; table.reloadData() }
        let current = o["cursor"] as? Int ?? 0
        if current >= 0 && current < labels.count && table.selectedRow < 0 {
            table.selectRowIndexes(IndexSet(integer: current), byExtendingSelection: false)
            table.scrollRowToVisible(current)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { labels.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row i: Int) -> NSView? {
        let text = labels[i]
        // "sha  subject" / "name  subject": the key in monospace, the rest plain.
        // A commit that isn't on a remote yet is marked like in the git view:
        // "↑sha" in red, with a column kept for the arrow on every row.
        let parts = text.components(separatedBy: "  ")
        let local = i < pushed.count && !pushed[i]
        let lead = local ? "↑" : pushed.contains(false) ? " " : ""
        var key: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)]
        if local { key[.foregroundColor] = NSColor.systemRed }
        let s = NSMutableAttributedString(string: lead + (parts.first ?? ""), attributes: key)
        if parts.count > 1 {
            s.append(NSAttributedString(string: "  " + parts.dropFirst().joined(separator: "  ")
                .trimmingCharacters(in: .whitespaces), attributes: [
                .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.secondaryLabelColor]))
        }
        let label = NSTextField(labelWithAttributedString: s)
        label.lineBreakMode = .byTruncatingTail
        label.usesSingleLineMode = true
        label.maximumNumberOfLines = 1
        label.cell?.wraps = false
        return label
    }

    private func act(_ op: Int, _ arg: Int) {
        guard let handle = view?.handle, handle != 0 else { return }
        tk_desktop_review_act(handle, Int64(op), Int64(arg))
        view?.redraw()
    }

    @objc private func tabChanged() {
        table.deselectAll(nil)
        act(0, tabs.selectedSegment)
    }

    @objc private func reviewClicked() {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        guard row >= 0 else { return }
        act(1, row)
    }

    @objc private func cancelClicked() { act(2, 0) }
}

final class ReviewBar: NSVisualEffectView {
    private weak var cellView: CellView?
    private let previous = NSButton(title: "Previous Change", target: nil, action: nil)
    private let next = NSButton(title: "Next Change", target: nil, action: nil)
    private let files = NSPopUpButton()
    private let counter = NSTextField(labelWithString: "")
    private let progress = NSProgressIndicator()
    private var lastData = Data()

    init(view: CellView) {
        cellView = view
        super.init(frame: .zero)
        material = .titlebar
        blendingMode = .withinWindow
        previous.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)
        previous.imagePosition = .imageLeading
        next.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        next.imagePosition = .imageTrailing
        for b in [previous, next] {
            b.bezelStyle = .texturedRounded
            b.controlSize = .small
            b.target = self
        }
        previous.action = #selector(previousClicked)
        next.action = #selector(nextClicked)
        previous.toolTip = "Previous change (⇧⌘←)"
        next.toolTip = "Next change (⇧⌘→)"
        files.controlSize = .small
        files.target = self
        files.action = #selector(fileChosen)
        counter.font = .systemFont(ofSize: 11)
        counter.textColor = .secondaryLabelColor
        progress.style = .bar
        progress.isIndeterminate = false
        progress.controlSize = .small
        let done = NSButton(title: "Done Reviewing", target: self, action: #selector(doneClicked))
        done.bezelStyle = .texturedRounded
        done.controlSize = .small
        let stack = NSStackView(views: [previous, progress, counter, files, NSView(), next, done])
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            progress.widthAnchor.constraint(equalToConstant: 140),
            files.widthAnchor.constraint(lessThanOrEqualToConstant: 280),
        ])
        files.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        counter.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(_ o: [String: Any]) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: o), data != lastData else { return false }
        lastData = data
        if let bar = o["bar"] as? [String: Any] {
            // Two rows the core keeps clear: the toolbar row and the one
            // above it, so real controls fit without covering the editor.
            let f = NSRect(x: 0, y: CGFloat(bar["y"] as? Int ?? 0) * CELL_H,
                           width: CGFloat(bar["w"] as? Int ?? 0) * CELL_W,
                           height: CGFloat(bar["h"] as? Int ?? 1) * CELL_H)
            if frame != f { frame = f }
        }
        let fileRows = o["files"] as? [[Any]] ?? []
        let titles = fileRows.map { f -> String in
            let path = f.first as? String ?? ""
            let added = f.count > 1 && (f[1] as? Bool ?? false)
            let deleted = f.count > 2 && (f[2] as? Bool ?? false)
            return path + (added ? "  (new)" : deleted ? "  (deleted)" : "")
        }
        if titles != files.itemTitles {
            files.removeAllItems()
            files.addItems(withTitles: titles)
        }
        let current = o["cur_file"] as? Int ?? 0
        if current >= 0 && current < titles.count { files.selectItem(at: current) }
        let changeIndex = o["change_index"] as? Int ?? 0, changeCount = o["change_total"] as? Int ?? 0
        // ``change_index`` is already 1-based (0 = before the first).
        counter.stringValue = "File \(min(current + 1, fileRows.count)) of \(fileRows.count) · change \(min(changeIndex, changeCount)) of \(changeCount)"
        let num = o["num"] as? Int ?? 0, den = o["den"] as? Int ?? 0
        progress.maxValue = Double(max(den, 1))
        progress.doubleValue = Double(num)
        return true
    }

    private func act(_ op: Int, _ arg: Int = 0) {
        guard let view = cellView, view.handle != 0 else { return }
        tk_desktop_review_act(view.handle, Int64(op), Int64(arg))
        lastData = Data()
        view.window?.makeFirstResponder(view)
        view.redraw()
    }

    @objc private func previousClicked() { act(4) }
    @objc private func nextClicked() { act(3) }
    @objc private func doneClicked() { act(2) }
    @objc private func fileChosen() { act(5, files.indexOfSelectedItem) }
}


// MARK: - macOS-style UI: tool-pane headers
//
// One bar over each docked pane's header rows (two cells, so the buttons
// are a usable size): title, the pane's commands (Clear / Restart,
// Continue / Step…, Re-run…) as toolbar icon buttons, and
// minimize / maximize / close. The pane's content stays the core's grid.
// The core paints that row blank with no hit zones and keeps it as the
// resize handle, so this view lets every click that isn't on a button fall
// through to the cell view (`hitTest`).

/// A core-fed JSON array of objects (empty when there was none).
func jsonList(_ data: Data?) -> [[String: Any]] {
    data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [[String: Any]] } ?? []
}

/// A core-fed JSON object, if there was one.
func jsonObject(_ data: Data?) -> [String: Any]? {
    data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
}

/// The view rect of a core item's ``x`` / ``y`` / ``w`` / ``h`` in cells
/// (``defaultHeight`` when it has none).
func cellRect(_ o: [String: Any], defaultHeight: Int = 0) -> NSRect {
    NSRect(x: CGFloat(o["x"] as? Int ?? 0) * CELL_W, y: CGFloat(o["y"] as? Int ?? 0) * CELL_H,
           width: CGFloat(o["w"] as? Int ?? 0) * CELL_W,
           height: CGFloat(o["h"] as? Int ?? defaultHeight) * CELL_H)
}

/// Keep one view per keyed entry: make the missing ones, update every one
/// (true when it changed), and remove those no entry names any more. True
/// when anything changed.
func reconcileViews<V, E>(
    _ current: inout [String: V], _ entries: [E], key: (E) -> String,
    make: (E) -> V, update: (V, E) -> Bool, remove: (V) -> Void
) -> Bool {
    var changed = false
    var seen = Set<String>()
    for e in entries {
        let k = key(e)
        seen.insert(k)
        let v: V
        if let have = current[k] {
            v = have
        } else {
            v = make(e)
            current[k] = v
            changed = true
        }
        if update(v, e) { changed = true }
    }
    for (k, v) in current where !seen.contains(k) {
        remove(v)
        current[k] = nil
        changed = true
    }
    return changed
}

/// A tool pane overlay's key: the look (switching looks swaps every
/// one), the pane kind and its index.
func paneKey(_ p: [String: Any], _ platinum: Bool) -> String {
    "\(platinum ? "p" : "n"):\(p["kind"] as? Int ?? 0):\(p["index"] as? Int ?? 0)"
}

/// Hand declarative dialog ``name`` its ``[is_action, key, value]`` events
/// (``tk_desktop_ui_event``); the host action code they answer with.
func sendUIEvents(_ handle: Int64, _ name: String, _ events: [[Any]]) -> Int32 {
    guard let d = try? JSONSerialization.data(withJSONObject: ["name": name, "events": events]),
          let json = String(data: d, encoding: .utf8) else { return 0 }
    return withUTF8Arg(json) { p, l in tk_desktop_ui_event(handle, p, l) }
}

/// A declarative tree's shape — node kinds, keys and options, nested. The
/// projectors rebuild their views when it changes and update them in place
/// when only values did.
func uiTreeShape(_ n: [String: Any]) -> String {
    var s = "\(n["k"] as? String ?? "")|\(n["key"] as? String ?? "")"
    if let o = n["opts"] as? [String] { s += "[" + o.joined(separator: ",") + "]" }
    for c in n["kids"] as? [[String: Any]] ?? [] { s += "(" + uiTreeShape(c) + ")" }
    return s
}

/// Read a core JSON export into `buf` (growing it when the core reports
/// a longer payload than fits). Nil when the core had nothing to say.
func readCoreData(_ buf: inout [UInt8], _ fill: (Int64, Int64) -> Int64) -> Data? {
    var n = 0
    while true {
        n = buf.withUnsafeMutableBufferPointer { b -> Int in
            Int(fill(Int64(Int(bitPattern: b.baseAddress)), Int64(b.count)))
        }
        if n <= buf.count { break }
        buf = [UInt8](repeating: 0, count: n)
    }
    return n > 0 ? Data(buf[0..<n]) : nil
}

/// A test's state (`OUTCOME_*` in test_report.mojo; 6 running) as the native
/// views show it: an SF Symbol and its color for the macOS look, a glyph and
/// its color for the Mac OS 9 one.
enum TestOutcome {
    static func symbol(_ o: Int) -> (String, NSColor) {
        switch o {
        case 0: return ("checkmark.circle.fill", .systemGreen)
        case 1: return ("xmark.circle.fill", .systemRed)
        case 2: return ("exclamationmark.triangle.fill", .systemOrange)
        case 3: return ("arrow.uturn.right.circle", .systemYellow)
        case 4: return ("xmark.circle", .secondaryLabelColor)
        case 5: return ("exclamationmark.circle", .systemYellow)
        default: return ("circle.dotted", .systemBlue)
        }
    }
    static func glyph(_ o: Int) -> (String, NSColor) {
        let green = NSColor(srgbRed: 0, green: 0.5, blue: 0, alpha: 1)
        let red = NSColor(srgbRed: 0.8, green: 0, blue: 0, alpha: 1)
        switch o {
        case 0: return ("✓", green)
        case 1: return ("✗", red)
        case 2: return ("⚠", NSColor(srgbRed: 0.45, green: 0, blue: 0.6, alpha: 1))
        case 3: return ("↷", Platinum.dark)
        case 4: return ("x", Platinum.shadow)
        case 5: return ("!", red)
        default: return ("▸", Platinum.accent)
        }
    }
    static let labels = ["passed", "failed", "errors", "skipped", "xfail", "xpass"]
}

/// The results-view tag of a git op's tests (the core's `GIT_TESTS_TAG`).
enum GitTests { static let tag = -1 }

/// The tests a git op's hooks run, over a native git window's content, as
/// the grid git view shows them over its view (`LocalChanges.native_tests`):
/// a title row, then the same header / list / detail the Tests panel uses in
/// the look. Once the op is over (its output overlay), Git Output flips to
/// git's own output and Close closes it.
final class GitTestsLayer: NSView {
    private var host: TestResultsHost!
    private let platinum: Bool
    private var title = ""
    private var showButtons = false
    private var buttons: [NSView] = []
    var onOutput: (() -> Void)?
    var onClose: (() -> Void)?

    init(view: CellView, platinum: Bool) {
        self.platinum = platinum
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
        host = TestResultsHost(view: view, tag: GitTests.tag, platinum: platinum, parent: self)
        if platinum {
            for (label, run) in [("Git Output", { [weak self] in self?.onOutput?() }),
                                 ("Close", { [weak self] in self?.onClose?() })] as [(String, () -> Void)] {
                let button = PButton()
                button.node = ["k": "button", "text": label, "f": label == "Close" ? UIFlag.DEFAULT : 0]
                button.onPress = run
                addSubview(button)
                buttons.append(button)
            }
        } else {
            let output = NSButton(title: "Git Output", target: self, action: #selector(outputClicked))
            let close = NSButton(title: "Close", target: self, action: #selector(closeClicked))
            close.keyEquivalent = "\u{1b}"
            for b in [output, close] { addSubview(b); buttons.append(b) }
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    @objc private func outputClicked() { onOutput?() }
    @objc private func closeClicked() { onClose?() }

    /// The title, and whether the op is over (the buttons show).
    func show(title: String, buttons on: Bool) {
        if title != self.title || on != showButtons {
            self.title = title
            showButtons = on
            needsDisplay = true
        }
    }

    private static let margin: CGFloat = 12, titleH: CGFloat = 24

    /// Lay the parts out in the current bounds and refresh the results.
    func poll() -> Bool {
        let m = Self.margin, b = bounds
        var x = b.width - m
        for v in buttons.reversed() {
            v.isHidden = !showButtons
            let w = (v as? PButton)?.fit().width ?? (v as? NSButton)?.fittingSize.width ?? 80
            let h: CGFloat = platinum ? 20 : 24
            x -= w
            let rect = NSRect(x: x, y: m + (Self.titleH - h) / 2, width: w, height: h)
            if let pb = v as? PButton { pb.place(rect) } else { v.frame = rect }
            x -= 8
        }
        let top = m + Self.titleH + 8
        let headH = 2 * CELL_H
        let header = NSRect(x: m, y: top, width: b.width - 2 * m, height: headH)
        let bodyY = top + headH + 6
        let bodyH = max(0, b.height - bodyY - m)
        let listW = floor((b.width - 2 * m) * 0.38)
        let list = NSRect(x: m, y: bodyY, width: listW, height: bodyH)
        let detail = NSRect(x: m + listW + 8, y: bodyY, width: max(0, b.width - 2 * m - listW - 8), height: bodyH)
        return host.update(header: header, list: list, detail: detail)
    }

    override func draw(_ dirtyRect: NSRect) {
        (platinum ? Platinum.face : NSColor.windowBackgroundColor).setFill()
        bounds.fill()
        let rect = NSRect(x: Self.margin, y: Self.margin, width: bounds.width * 0.6, height: Self.titleH)
        if platinum {
            Platinum.text(title, in: rect)
        } else {
            let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                                                    .foregroundColor: NSColor.labelColor]
            (title as NSString).draw(at: NSPoint(x: rect.minX, y: rect.minY + 4), withAttributes: a)
        }
    }

    // Clicks that miss the parts stay here, off the git view underneath.
    override func mouseDown(with event: NSEvent) {}
}

/// What a native results view's three parts are fed from the core.
protocol TestHeaderView: NSView { func show(_ state: [String: Any]) }
protocol TestListView: NSView {
    func show(rows: [(Int, String)], selected: Int, followNewest: Bool)
}
protocol TestDetailView: NSView { func show(_ detail: [String: Any]) }

/// One test results view drawn by the host (the macOS-style and Mac OS 9
/// looks): its header, list and detail laid over the cells the core left
/// blank for them (`HOST_TEST_*`), filled from `tk_desktop_test_results`
/// a changed row at a time. The core keeps the state — the selection
/// included — and the views hand clicks back through
/// `tk_desktop_test_results_act`.
final class TestResultsHost {
    private weak var cellView: CellView?
    let tag: Int
    private let header: TestHeaderView
    private let list: TestListView
    private let detail: TestDetailView
    private var buf = [UInt8](repeating: 0, count: 1 << 16)
    private var generation = -1, version = -1
    private var rows: [(Int, String)] = []
    private var lastState = Data()
    private var selected = -2
    private var detailVersion = -1

    /// `parent`: where the views go, when not over the cell view's own
    /// cells (a native git window's tests layer).
    init(view: CellView, tag: Int, platinum: Bool, parent: NSView? = nil) {
        cellView = view
        self.tag = tag
        let act: (Int, Int, String) -> Void = { [weak view] op, index, text in
            guard let view, view.handle != 0 else { return }
            var t = Array(text.utf8)
            t.withUnsafeMutableBufferPointer { b in
                tk_desktop_test_results_act(view.handle, Int64(tag), Int64(op), Int64(index),
                                            Int64(Int(bitPattern: b.baseAddress)), Int64(b.count))
            }
            view.invalidateFrame()
        }
        if platinum {
            header = PlatinumTestHeader()
            list = PlatinumTestList(act: act)
            detail = PlatinumTestDetail(act: act)
        } else {
            header = MacTestHeader()
            list = MacTestList(act: act)
            detail = MacTestDetail(act: act)
        }
        for v in [header as NSView, list, detail] { (parent ?? view).addSubview(v) }
    }

    func remove() {
        header.removeFromSuperview()
        list.removeFromSuperview()
        detail.removeFromSuperview()
    }

    func update(header h: NSRect?, list l: NSRect?, detail d: NSRect?) -> Bool {
        guard let v = cellView, v.handle != 0 else { return false }
        var changed = false
        for (view, r) in [(header as NSView, h), (list, l), (detail, d)] {
            let hidden = r == nil
            if view.isHidden != hidden { view.isHidden = hidden; changed = true }
            if let r = r, view.frame != r { view.frame = r; changed = true }
        }
        let g = Int64(generation), ver = Int64(version)
        guard let data = readCoreData(&buf, { tk_desktop_test_results(v.handle, Int64(tag), g, ver, $0, $1) }),
              data != lastState,
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return changed }
        lastState = data
        let gen = o["generation"] as? Int ?? 0
        let count = o["count"] as? Int ?? 0
        let newRun = gen != generation
        if newRun { rows = [] }
        let before = rows.count
        if rows.count > count { rows.removeLast(rows.count - count) }
        while rows.count < count { rows.append((6, "")) }
        var selectionChanged = false
        let selectedIndex = o["selected"] as? Int ?? -1
        for r in o["rows"] as? [[Any]] ?? [] {
            guard r.count >= 3, let i = r[0] as? Int, i >= 0, i < rows.count else { continue }
            rows[i] = (r[1] as? Int ?? 6, r[2] as? String ?? "")
            if i == selectedIndex { selectionChanged = true }
        }
        generation = gen
        version = o["version"] as? Int ?? 0
        header.show(o)
        // Follow the run while nothing is picked, as the grid does.
        list.show(rows: rows, selected: selectedIndex, followNewest: rows.count > before && selectedIndex < 0)
        if selectedIndex != selected || selectionChanged || newRun {
            selected = selectedIndex
            if let dd = readCoreData(&buf, { tk_desktop_test_detail(v.handle, Int64(tag), $0, $1) }),
               let detailFields = (try? JSONSerialization.jsonObject(with: dd)) as? [String: Any] {
                detail.show(detailFields)
            }
        }
        return true
    }
}

/// A plain container with a top-left origin, like the cell view's.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// A tool pane's declarative body (`HOST_UI`, `tk_desktop_pane_ui`),
/// projected over the pane's cells in the window's look: the AppKit
/// projector's views or Platinum's, embedded instead of in a sheet. What
/// the user does goes back through `tk_desktop_pane_ui_event`.
final class PaneUIHost {
    private weak var cellView: CellView?
    let tag: Int
    private let container = FlippedView()
    private var mac: DeclarativeController?
    private var platinum: PlatinumDialog?
    private var buf = [UInt8](repeating: 0, count: 1 << 14)
    private var last = Data()

    init(view: CellView, tag: Int, platinum: Bool) {
        cellView = view
        self.tag = tag
        let send: ([[Any]]) -> Void = { [weak view] events in
            guard let view, view.handle != 0,
                  let d = try? JSONSerialization.data(withJSONObject: events),
                  let json = String(data: d, encoding: .utf8) else { return }
            withUTF8Arg(json) { p, l in tk_desktop_pane_ui_event(view.handle, Int64(tag), p, l) }
            view.invalidateFrame()
        }
        if platinum {
            self.platinum = PlatinumDialog(name: "pane:\(tag)", view: view, embedIn: container, onEvents: send)
        } else {
            mac = DeclarativeController(name: "pane:\(tag)", view: view, embedIn: container, onEvents: send)
        }
        view.addSubview(container)
    }

    func remove() { container.removeFromSuperview() }

    func update(_ rect: NSRect) -> Bool {
        guard let view = cellView, view.handle != 0 else { return false }
        var changed = false
        if container.frame != rect {
            container.frame = rect
            platinum?.relayout()
            changed = true
        }
        guard let data = readCoreData(&buf, { tk_desktop_pane_ui(view.handle, Int64(tag), $0, $1) }),
              data != last,
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tree = o["tree"] as? [String: Any]
        else { return changed }
        last = data
        if let p = platinum { _ = p.update(tree) } else { _ = mac?.update(tree) }
        return true
    }
}

// --- Claude chats -----------------------------------------------------------

/// This app's line to a chat's relay for the native panes: `tk-claude join`.
/// The core has one of its own (`attach`, which starts Claude), so this one
/// only waits for the relay to be there.
@MainActor
final class ChatLink {
    private static var links: [String: ChatLink] = [:]

    let session: ChatSession
    private let dir: String
    /// The panes showing it: two for a moment, when the look changes.
    private var viewers = 0
    private var process: Process?
    private var input: FileHandle?
    /// Which join is the current one; an older one's output is ignored.
    private var attempt = 0
    private var failures = 0
    private let writing = DispatchQueue(label: "chat-link")

    /// The chat in `dir`, for one more pane.
    static func open(_ dir: String) -> ChatLink {
        let link = links[dir] ?? ChatLink(dir)
        links[dir] = link
        link.viewers += 1
        link.join()
        return link
    }

    private init(_ dir: String) {
        self.dir = dir
        let meta = (try? Data(contentsOf: URL(fileURLWithPath: dir + "/meta.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        session = ChatSession(root: meta?["project"] as? String ?? "")
    }

    /// A pane is done with it. What's being written is kept for the next.
    func close() {
        viewers -= 1
        DispatchQueue.main.async { [self] in
            guard viewers == 0 else { return }
            attempt += 1
            process?.terminate()
            process = nil
            input = nil
            session.disconnected()
            if session.draft.isEmpty || session.gone { Self.links[dir] = nil }
        }
    }

    private func join() {
        guard viewers > 0, process == nil, !session.gone else { return }
        attempt += 1
        let mine = attempt
        let process = Process()
        process.executableURL = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("tk-claude")
        process.arguments = ["join", dir, "--from", String(session.next)]
        let toRelay = Pipe(), fromRelay = Pipe()
        process.standardInput = toRelay
        process.standardOutput = fromRelay
        process.standardError = FileHandle.nullDevice
        let input = toRelay.fileHandleForWriting
        // Writing to one that's gone is an error, not the end of the app;
        // and no program started later holds these open.
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        _ = fcntl(input.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fromRelay.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC)
        do { try process.run() } catch {
            session.failed(error.localizedDescription)
            return
        }
        self.process = process
        self.input = input
        session.connected { [weak self] data in
            self?.writing.async { try? input.write(contentsOf: data) }
        }
        fromRelay.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.attempt == mine else { return }
                    if data.isEmpty { self.ended() } else { self.session.received([UInt8](data)) }
                }
            }
        }
    }

    private func ended() {
        process = nil
        input = nil
        failures = session.live ? 0 : failures + 1
        session.disconnected()
        // The core is usually starting it right now.
        DispatchQueue.main.asyncAfter(deadline: .now() + (failures < 10 ? 0.2 : 1)) { [weak self] in
            MainActor.assumeIsolated { self?.join() }
        }
    }
}

/// Where a chat pane's native view sits: over the pane's body, taking its
/// mouse and keyboard.
final class ChatContainer: NSView {
    var onMouseDown: () -> Void = {}
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if hit != nil, let type = NSApp.currentEvent?.type, type == .leftMouseDown || type == .rightMouseDown {
            onMouseDown()
        }
        return hit
    }

    func composer(in view: NSView? = nil) -> ChatTextView? {
        for child in (view ?? self).subviews {
            if let found = child as? ChatTextView ?? composer(in: child) { return found }
        }
        return nil
    }
}

/// A Claude chat's pane body (`HOST_CHAT`), native in the window's look.
@MainActor
final class ChatHost {
    private weak var cellView: CellView?
    private let link: ChatLink
    private let container = ChatContainer()
    private var wasActive = false

    init(view: CellView, dir: String, platinum: Bool) {
        cellView = view
        link = ChatLink.open(dir)
        let openFile: (String) -> Void = { [weak view] path in
            guard let view, view.handle != 0 else { return }
            withUTF8Arg(path) { ptr, len in
                tk_desktop_open_file(view.handle, ptr, len, Int64(view.cols()), Int64(view.rows()))
            }
            view.invalidateFrame()
        }
        let body: NSView
        if platinum {
            body = PlatinumChat(session: link.session, openFile: openFile)
        } else {
            let hosting = NSHostingView(rootView: ChatView(session: link.session, openFile: openFile)
                .background(Color(nsColor: .textBackgroundColor)))
            hosting.sizingOptions = []
            body = hosting
        }
        body.autoresizingMask = [.width, .height]
        body.frame = container.bounds
        container.addSubview(body)
        container.onMouseDown = { [weak view] in
            guard let view, view.handle != 0 else { return }
            withUTF8Arg(dir) { ptr, len in tk_desktop_chat_focus(view.handle, ptr, len) }
            view.invalidateFrame()
        }
        view.addSubview(container)
    }

    func remove() {
        if holdsKeyboard, let cellView { container.window?.makeFirstResponder(cellView) }
        container.removeFromSuperview()
        link.close()
    }

    private var holdsKeyboard: Bool {
        (container.window?.firstResponder as? NSView)?.isDescendant(of: container) ?? false
    }

    /// `active`: the core has the pane focused. Then the box to write in
    /// has the keyboard, unless something else native took it.
    func update(_ rect: NSRect, active: Bool) -> Bool {
        let moved = container.frame != rect
        if moved { container.frame = rect }
        if let window = container.window, let cellView {
            if active, window.firstResponder === cellView || window.firstResponder === window {
                if let composer = container.composer() { window.makeFirstResponder(composer) }
            } else if !active, wasActive, holdsKeyboard {
                window.makeFirstResponder(cellView)
            }
        }
        wasActive = active
        return moved
    }
}

/// A chat in the Mac OS 9 look: the conversation in a Platinum list, what
/// Claude asks as push buttons, and a field to write in.
final class PlatinumChat: NSView {
    private typealias Run = (String, NSColor)
    private enum Action { case toggle(Int), open(String), earlier }
    private struct Line {
        var row: PlatinumRows.Row
        var action: Action?
        var link: URL?
    }

    private static let red = NSColor(srgbRed: 0.8, green: 0, blue: 0, alpha: 1)
    private static let green = NSColor(srgbRed: 0, green: 0.5, blue: 0, alpha: 1)
    private static let margin: CGFloat = 8
    private static let page = 200

    private let session: ChatSession
    private let openFile: (String) -> Void
    private let list = PlatinumRows()
    private let composer: ChatTextView
    private let scroll = NSScrollView()
    private let send = PButton()
    private let model = PPopup(), mode = PPopup()
    private var choices: [PNode] = []
    private var choicesShown = ""
    private var title: [String] = []
    /// Texts drawn beside options, and where.
    private var details: [(String, NSRect)] = []
    private var titleRect = NSRect.zero, completionsRect = NSRect.zero
    private var lines: [Line] = []
    private var itemOfLine: [Int] = []
    private var built: [Int: (item: ChatItem, open: Bool, lines: [Line])] = [:]
    private var builtWidth: CGFloat = 0
    private var pages = 1
    private var refreshing = false
    private var changes: AnyCancellable?
    private var clock: Timer?

    override var isFlipped: Bool { true }

    init(session: ChatSession, openFile: @escaping (String) -> Void) {
        self.session = session
        self.openFile = openFile
        composer = ChatTextView.make(session: session, font: Platinum.app)
        super.init(frame: .zero)
        composer.textColor = .black
        composer.insertionPointColor = .black
        composer.placeholderColor = .gray
        composer.autoresizingMask = .width
        composer.onResize = { [weak self] in self?.refreshSoon() }
        scroll.documentView = composer
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        list.multi = true
        list.rowH = 16
        list.onClick = { [weak self] in self?.clicked($0) }
        list.onActivate = { [weak self] row in
            guard let self, row < self.lines.count, let link = self.lines[row].link else { return }
            NSWorkspace.shared.open(link)
        }
        list.onMenu = { [weak self] row, event in self?.menu(row, event) }
        list.onKey = { [weak self] in self?.typed($0) ?? false }
        send.onPress = { [weak self] in
            guard let self else { return }
            if self.stops { session.interrupt() } else { session.sendDraft() }
        }
        model.onPick = {
            let offered = session.offeredModels
            if $0 < offered.count { session.setModel(offered[$0].value) }
        }
        mode.onPick = { session.setMode(session.modes[$0]) }
        for view in [list, scroll, send, model, mode] as [NSView] { addSubview(view) }
        changes = session.objectWillChange.sink { [weak self] in self?.refreshSoon() }
        clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if self?.session.busySince != nil { self?.refresh() } }
        }
        refreshSoon()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if superview == nil { clock?.invalidate() }
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        refresh()
    }

    private var stops: Bool { session.busySince != nil && session.draft.allSatisfy(\.isWhitespace) }

    private func refreshSoon() {
        guard !refreshing else { return }
        refreshing = true
        DispatchQueue.main.async { [weak self] in
            self?.refreshing = false
            self?.refresh()
        }
    }

    /// Everything from the session, laid out from the bottom up.
    private func refresh() {
        guard bounds.width > 80, bounds.height > 0 else { return }
        let margin = Self.margin
        let atBottom = lines.isEmpty || list.top + list.page >= lines.count
        composer.sync()
        composer.placeholder = session.shownSuggestion

        send.node = ["k": "button", "text": stops ? "Stop" : "Send",
                     "f": session.live && (stops || !session.draft.allSatisfy(\.isWhitespace)) ? 0 : UIFlag.DISABLED]
        // Claude's own list; the model in use after it when it isn't one.
        var models = session.offeredModels.map(\.name)
        let current = session.currentModel ?? models.count
        if current == models.count { models.append(ChatText.title(model: session.model)) }
        model.node = ["k": "choice", "opts": models, "n": current]
        let modes = session.modes.map { ChatText.label(mode: $0) }
        mode.node = ["k": "choice", "opts": modes, "n": session.modes.firstIndex(of: session.mode) ?? 0]
        var bottom = bounds.height - margin
        let sendWidth = send.fit().width
        send.place(NSRect(x: bounds.width - margin - sendWidth, y: bottom - 20, width: sendWidth, height: 20))
        var x = margin
        for popup in [model, mode] {
            popup.place(NSRect(x: x, y: bottom - 20, width: popup.fit().width, height: 20))
            x += popup.fit().width + 8
        }
        for node in [send, model, mode] { node.needsDisplay = true }
        bottom -= 28

        let boxWidth = bounds.width - margin * 2
        let boxHeight = composer.height(width: boxWidth - 10) + 8
        scroll.frame = NSRect(x: margin + 5, y: bottom - boxHeight + 4, width: boxWidth - 10, height: boxHeight - 8)
        composer.frame.size.width = scroll.contentSize.width
        bottom -= boxHeight + 6
        completionsRect = .zero
        if !session.completions.isEmpty {
            completionsRect = NSRect(x: margin, y: bottom - 16, width: boxWidth, height: 16)
            bottom -= 20
        }
        bottom = layoutPrompt(bottom, width: boxWidth)
        list.frame = NSRect(x: margin, y: margin, width: boxWidth, height: max(20, bottom - margin))

        buildLines(width: boxWidth - PlatinumRows.scrollBarWidth - 16)
        list.rows = lines.map(\.row)
        if atBottom { list.scrollTo(lines.count) }
        needsDisplay = true
    }

    /// What Claude asks, its foot at `bottom`; where the rest may end.
    private func layoutPrompt(_ bottom: CGFloat, width: CGFloat) -> CGFloat {
        let now = session.choices
        let asked = session.prompt == nil ? "" : "\(session.promptTitle)|\(now.map(\.label))|\(session.checked.sorted())|\(session.chosen)"
        if asked != choicesShown {
            choicesShown = asked
            for view in choices { view.removeFromSuperview() }
            choices = now.map { choice in
                let label = "\(choice.id + 1). \(choice.label)"
                let act: () -> Void = { [weak self] in self?.session.choose(choice) }
                let node: PNode
                if session.takesSeveral && choice.isOption {
                    let check = PCheck()
                    check.node = ["k": "check", "text": label, "n": session.checked.contains(choice.id) ? 1 : 0]
                    check.onPress = act
                    node = check
                } else {
                    let button = PButton()
                    button.node = ["k": "button", "text": label, "f": choice.id == session.chosen ? UIFlag.DEFAULT : 0]
                    button.onPress = act
                    node = button
                }
                addSubview(node)
                return node
            }
        }
        details = []
        titleRect = .zero
        guard session.prompt != nil else { return bottom }
        title = Self.wrap([(session.promptTitle, .black)], width: width, font: Platinum.system).map { $0.map(\.0).joined() }
        // Options that explain themselves have a line each; others flow.
        let explained = now.contains { !$0.detail.isEmpty } || session.takesSeveral
        var rects: [NSRect] = []
        var x: CGFloat = 3, y: CGFloat = 3
        let widest = choices.map { $0.fit().width }.max() ?? 0
        for node in choices {
            let size = NSSize(width: min(width - 6, node.fit().width), height: 20)
            if x > 3 && (explained || x + size.width > width - 3) {
                x = 3
                y += 28
            }
            rects.append(NSRect(origin: NSPoint(x: x, y: y), size: size))
            x += size.width + 12
        }
        let height = y + 23
        let top = bottom - height - 4
        for (node, rect) in zip(choices, rects) { node.place(rect.offsetBy(dx: Self.margin, dy: top)) }
        if explained {
            let left = Self.margin + 3 + widest + 12
            for (choice, rect) in zip(now, rects) where !choice.detail.isEmpty {
                details.append((choice.detail, NSRect(x: left, y: top + rect.minY, width: max(0, bounds.width - Self.margin - left), height: 20)))
            }
        }
        let titleHeight = CGFloat(title.count) * 16
        titleRect = NSRect(x: Self.margin, y: top - titleHeight - 4, width: width, height: titleHeight)
        return titleRect.minY - 6
    }

    override func draw(_ dirtyRect: NSRect) {
        let active = Platinum.active(self)
        Platinum.fill(bounds, Platinum.face)
        let well = scroll.frame.insetBy(dx: -5, dy: -4)
        Platinum.fill(well.insetBy(dx: 2, dy: 2), .white)
        Platinum.well(well, active: active)
        if session.draft.isEmpty {
            let hint = session.prompt == nil ? "Message Claude"
                : session.prompt?.tool == "AskUserQuestion" ? "Or answer in your own words" : "Or say what to do instead"
            Platinum.text(hint, in: NSRect(x: scroll.frame.minX + 2, y: scroll.frame.minY, width: scroll.frame.width, height: scroll.frame.height),
                          font: Platinum.app, color: Platinum.disabled)
        }
        for (row, text) in title.enumerated() where titleRect != .zero {
            Platinum.text(text, in: NSRect(x: titleRect.minX, y: titleRect.minY + CGFloat(row) * 16, width: titleRect.width, height: 16))
        }
        for (text, rect) in details { Platinum.text(text, in: rect, font: Platinum.app, color: Platinum.dark) }
        if completionsRect != .zero {
            Platinum.text(session.completions.map { "/" + $0 }.joined(separator: "   ") + "   (Tab)",
                          in: completionsRect, font: Platinum.app, color: Platinum.dark)
        }
    }

    // What the user does in the list.

    private func clicked(_ row: Int) {
        guard row < lines.count else { return }
        switch lines[row].action {
        case .toggle(let id): session.toggle(id)
        case .open(let path): openFile(path)
        case .earlier:
            pages += 1
            refresh()
        case nil: break
        }
    }

    /// Typing goes to the field, whatever was clicked last.
    private func typed(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control]).isEmpty,
              let first = event.characters?.unicodeScalars.first,
              first.value >= 32 && !(0xF700...0xF8FF).contains(first.value) || event.keyCode == 53 else { return false }
        window?.makeFirstResponder(composer)
        composer.keyDown(with: event)
        return true
    }

    private func menu(_ row: Int, _ event: NSEvent) {
        guard row < itemOfLine.count, let item = session.items.first(where: { $0.id == itemOfLine[row] }), let window else { return }
        let at = window.convertPoint(toScreen: event.locationInWindow)
        guard PlatinumMenuSession.popUp([PMItem(title: "Copy message")], selected: 0,
                                        over: NSRect(x: at.x, y: at.y - 9, width: 1, height: 18)) == 0 else { return }
        put(item.kind == .tool ? (ChatText.inputLines(item).map(\.text) + [item.result]).joined(separator: "\n") : item.text)
    }

    @objc func copy(_ sender: Any?) {
        put(list.marked.sorted().filter { $0 < lines.count }
            .map { lines[$0].row.runs.map(\.0).joined() }.joined(separator: "\n"))
    }

    private func put(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // The conversation as rows.

    private func buildLines(width: CGFloat) {
        if width != builtWidth {
            built = [:]
            builtWidth = width
        }
        lines = []
        itemOfLine = []
        func add(_ more: [Line], item: Int = -1) {
            lines += more
            itemOfLine += Array(repeating: item, count: more.count)
        }
        let blank = Line(row: .init(runs: [], selectable: false))
        func note(_ text: String) -> [Line] { text.isEmpty ? [] : plain([(text, Platinum.dark)]) }
        if !session.loaded && !session.gone {
            return add(note(session.problem.isEmpty ? "Loading…" : session.problem))
        }
        let shown = session.items.suffix(Self.page * pages)
        if shown.count < session.items.count {
            add([Line(row: .init(runs: [("Earlier messages", Platinum.accent)]), action: .earlier), blank])
        }
        for item in shown {
            let open = item.kind == .tool && session.isOpen(item)
            if let have = built[item.id], have.item == item, have.open == open {
                add(have.lines, item: item.id)
            } else {
                let made = build(item, open) + [blank]
                built[item.id] = (item, open, made)
                add(made, item: item.id)
            }
        }
        if !session.streaming.isEmpty { add(markdown(session.streaming, indent: 0) + [blank]) }
        for text in session.sending { add(plain([(text, Platinum.disabled)]) + [blank]) }
        if session.gone {
            add(note("This conversation was ended."))
        } else if let since = session.busySince, session.prompt == nil {
            add(note("\(session.activity.isEmpty ? "Working" : session.activity)… \(ChatText.elapsed(since))"))
        } else if session.items.isEmpty && session.sending.isEmpty {
            add(note("Ask Claude something."))
        }
        if !session.live && !session.gone { add(note("Reconnecting…")) }
        if lines.last?.row.selectable == false {
            lines.removeLast()
            itemOfLine.removeLast()
        }
    }

    private func plain(_ runs: [Run], font: NSFont = Platinum.app, indent: CGFloat = 0, background: NSColor? = nil) -> [Line] {
        Self.wrap(runs, width: builtWidth - indent, font: font).map {
            Line(row: .init(runs: $0, indent: indent, bg: background, font: font))
        }
    }

    private func code(_ text: [ChatText.Line], indent: CGFloat) -> [Line] {
        text.flatMap { line -> [Line] in
            let color: NSColor
            switch line.tone {
            case .plain: color = .black
            case .muted: color = Platinum.dark
            case .added: color = Self.green
            case .removed: color = Self.red
            }
            return plain([(line.text.replacingOccurrences(of: "\t", with: "    "), color)], font: PlatinumGitView.mono, indent: indent)
        }
    }

    /// Pictures decoded once, at most 2× the largest thumbnail.
    private static let thumbnails: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 100
        return cache
    }()

    private static func thumbnail(_ file: String) -> NSImage? {
        let stamp = (try? FileManager.default.attributesOfItem(atPath: file)[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? -1
        guard stamp >= 0 else { return nil }
        let key = "\(file)|\(stamp)" as NSString
        if let have = thumbnails.object(forKey: key) { return have }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 600,
        ]
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: file) as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        // Pixels at the Retina scale, so a screenshot shows at its size.
        let made = NSImage(cgImage: image, size: NSSize(width: CGFloat(image.width) / 2, height: CGFloat(image.height) / 2))
        thumbnails.setObject(made, forKey: key)
        return made
    }

    /// Rows a picture each, for the files at `paths` (relative ones are in
    /// the project); a click shows the file.
    private func pictures(_ paths: [String], indent: CGFloat) -> [Line] {
        var out: [Line] = []
        for path in paths {
            let file = path.hasPrefix("/") || session.root.isEmpty ? path : (session.root as NSString).appendingPathComponent(path)
            guard let image = Self.thumbnail(file), image.size.width > 0, image.size.height > 0 else { continue }
            let scale = min(1, max(16, min(280, builtWidth - indent - 8)) / image.size.width, 200 / image.size.height)
            let size = NSSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
            if !out.isEmpty || indent == 0 { out.append(Line(row: .init(runs: [], selectable: false))) }
            for slice in 0..<Int((size.height / 16).rounded(.up)) {
                out.append(Line(row: .init(runs: [], indent: indent, picture: image, pictureSize: size, pictureRow: slice),
                                action: .open(file)))
            }
        }
        return out
    }

    private func build(_ item: ChatItem, _ open: Bool) -> [Line] {
        switch item.kind {
        case .said: return plain([(item.text, .black)], background: Platinum.face)
        case .text: return markdown(item.text, indent: 0) + pictures(ChatMarkdown.images(item.text), indent: 0)
        case .notice: return plain([(item.text, Platinum.dark)])
        case .tool: break
        }
        let mark: Run
        switch item.state {
        case .running: mark = ("… ", Platinum.dark)
        case .done: mark = ("✓ ", Self.green)
        case .failed: mark = ("✗ ", Self.red)
        case .stopped: mark = ("■ ", Platinum.dark)
        }
        var runs: [Run] = [(open ? "▾ " : "▸ ", Platinum.dark), mark, (item.tool + "  ", .black)]
        if let counts = ChatText.changeCounts(item) {
            if counts.added > 0 { runs.append(("+\(counts.added) ", Self.green)) }
            if counts.removed > 0 { runs.append(("−\(counts.removed) ", Self.red)) }
        }
        runs.append((ChatText.summary(item, root: session.root), Platinum.dark))
        var out = [Line(row: .init(runs: runs), action: .toggle(item.id))]
        if let image = ChatText.image(item) { out += pictures([image], indent: 16) }
        guard open else {
            if item.state == .failed && !item.result.isEmpty {
                out.append(Line(row: .init(runs: [(item.result.components(separatedBy: "\n")[0], Self.red)], indent: 16)))
            }
            return out
        }
        out += item.tool == "ExitPlanMode" ? markdown(item.input["plan"] as? String ?? "", indent: 16)
            : code(ChatText.inputLines(item), indent: 16)
        out += code(ChatText.outputLines(item), indent: 16)
        let path = ChatText.path(item)
        if !path.isEmpty {
            out.append(Line(row: .init(runs: [("Open file", Platinum.accent)], indent: 16), action: .open(path)))
        }
        return out
    }

    private func markdown(_ text: String, indent: CGFloat) -> [Line] {
        var out: [Line] = []
        func runs(_ text: AttributedString) -> ([Run], URL?) {
            var link: URL?
            let runs = text.runs.map { run -> Run in
                if let url = run.link { link = link ?? url }
                return (String(text[run.range].characters), run.link == nil ? .black : Platinum.accent)
            }
            return (runs, link)
        }
        func add(_ text: AttributedString, font: NSFont = Platinum.app, indent more: CGFloat = 0, marker: String = "") {
            let (pieces, link) = runs(text)
            var made = plain(pieces, font: font, indent: indent + more)
            for index in made.indices where made[index].row.runs.contains(where: { $0.1 == Platinum.accent }) {
                made[index].link = link
            }
            if !marker.isEmpty, !made.isEmpty {
                let width = Platinum.width(marker + " ", font)
                made[0].row.indent -= width
                made[0].row.runs.insert((marker + " ", Platinum.dark), at: 0)
            }
            out += made
        }
        func gap() { if !out.isEmpty { out.append(Line(row: .init(runs: []))) } }
        var inList = false
        for block in ChatMarkdown.blocks(text) {
            if case .item(let depth, let marker, let text) = block {
                if !inList { gap() }
                inList = true
                add(text, indent: CGFloat(depth) * 18, marker: marker)
                continue
            }
            inList = false
            gap()
            switch block {
            case .paragraph(let text): add(text)
            case .heading(_, let text): add(text, font: Platinum.system)
            case .quote(let text): add(text, indent: 18)
            case .code(let source): out += code(source.components(separatedBy: "\n").map { .init(text: $0) }, indent: indent + 12)
            case .rule: out += plain([(String(repeating: "–", count: 20), Platinum.shadow)], indent: indent)
            case .table(let rows, let alignments):
                out += table(rows.map { $0.map { String($0.characters) } }, alignments, indent: indent)
            case .item: break
            }
        }
        return out
    }

    /// A table lined up in the fixed-width font; the widest columns wrap
    /// when it doesn't fit.
    private func table(_ rows: [[String]], _ alignments: [ChatAlignment], indent: CGFloat) -> [Line] {
        let font = PlatinumGitView.mono
        let columns = max(8, Int((builtWidth - indent) / max(1, Platinum.width("M", font))))
        var widths = alignments.indices.map { column in max(1, rows.map { $0[column].count }.max() ?? 1) }
        while let widest = widths.max(), widest > 4, widths.reduce(0, +) + 3 * (widths.count - 1) > columns {
            widths[widths.firstIndex(of: widest)!] -= 1
        }
        var out: [Line] = []
        for (rowIndex, row) in rows.enumerated() {
            let cells = zip(row, widths).map { cell, width in
                Self.wrap([(cell, .black)], width: CGFloat(width) * Platinum.width("M", font), font: font).map { $0.map(\.0).joined() }
            }
            for part in 0..<(cells.map(\.count).max() ?? 0) {
                let text = zip(zip(cells, widths), alignments).map { sized, alignment -> String in
                    let (cell, width) = sized
                    let piece = part < cell.count ? cell[part].trimmingCharacters(in: .whitespaces) : ""
                    let space = max(0, width - piece.count)
                    let left = alignment == .right ? space : alignment == .center ? space / 2 : 0
                    return String(repeating: " ", count: left) + piece + String(repeating: " ", count: space - left)
                }.joined(separator: " | ")
                out.append(Line(row: .init(runs: [(text, .black)], indent: indent, bg: rowIndex == 0 ? Platinum.face : nil, font: font)))
            }
        }
        return out
    }

    /// Runs broken into lines at most `width` wide, at spaces where there
    /// are any.
    private static func wrap(_ runs: [Run], width: CGFloat, font: NSFont) -> [[Run]] {
        var lines: [[Run]] = [[]]
        var x: CGFloat = 0
        func put(_ text: String, _ color: NSColor, _ textWidth: CGFloat) {
            if x > 0 && x + textWidth > width {
                lines.append([])
                x = 0
            }
            let last = lines.count - 1
            if let run = lines[last].last, run.1 == color {
                lines[last][lines[last].count - 1].0 += text
            } else {
                lines[last].append((text, color))
            }
            x += textWidth
        }
        for (text, color) in runs {
            for (index, part) in text.components(separatedBy: "\n").enumerated() {
                if index > 0 {
                    lines.append([])
                    x = 0
                }
                var word = ""
                func flush() {
                    guard !word.isEmpty else { return }
                    let wordWidth = Platinum.width(word, font)
                    if wordWidth <= width {
                        put(word, color, wordWidth)
                    } else {
                        for character in word { put(String(character), color, Platinum.width(String(character), font)) }
                    }
                    word = ""
                }
                for character in part {
                    if character != " " && word.last == " " { flush() }
                    word.append(character)
                }
                flush()
            }
        }
        return lines
    }
}

/// The links in a detail's text as `NSAttributedString` ranges (the core
/// gives codepoint columns on 0-based lines).
private func detailLinks(_ text: String, _ links: [[Any]]) -> [(NSRange, URL)] {
    let lines = text.components(separatedBy: "\n")
    var starts: [Int] = []
    var at = 0
    for l in lines { starts.append(at); at += (l as NSString).length + 1 }
    var out: [(NSRange, URL)] = []
    for l in links {
        guard l.count >= 6, let lineNumber = l[0] as? Int, lineNumber < lines.count,
              let a = l[1] as? Int, let b = l[2] as? Int, b > a,
              let path = l[3] as? String else { continue }
        let line = lines[lineNumber]
        let scalars = Array(line.unicodeScalars)
        guard b <= scalars.count else { continue }
        let pre = String(String.UnicodeScalarView(scalars[0..<a]))
        let mid = String(String.UnicodeScalarView(scalars[a..<b]))
        let loc = starts[lineNumber] + (pre as NSString).length
        var c = URLComponents()
        c.scheme = "turbokod-test"
        c.host = (l[5] as? Bool ?? false) ? "url" : "file"
        c.queryItems = [URLQueryItem(name: "p", value: path), URLQueryItem(name: "n", value: "\(l[4] as? Int ?? 0)")]
        if let u = c.url { out.append((NSRange(location: loc, length: (mid as NSString).length), u)) }
    }
    return out
}

/// A detail link back to the core: op 2 (file at line) or 3 (URL).
private func openDetailLink(_ u: URL, _ act: (Int, Int, String) -> Void) {
    let q = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let p = q.first { $0.name == "p" }?.value ?? ""
    let n = Int(q.first { $0.name == "n" }?.value ?? "") ?? 0
    act(u.host == "url" ? 3 : 2, n, p)
}

// --- macOS look -------------------------------------------------------------

/// The progress and status rows: a progress bar (green, red once something
/// failed), the counts with their symbols, and the test in progress / how
/// the run ended.
final class MacTestHeader: NSView, TestHeaderView {
    private var state: [String: Any] = [:]
    override var isFlipped: Bool { true }

    func show(_ state: [String: Any]) { self.state = state; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        let font = NSFont.systemFont(ofSize: 11)
        let row = CELL_H
        let waiting = state["waiting"] as? String ?? ""
        if !waiting.isEmpty {
            (waiting as NSString).draw(at: NSPoint(x: 10, y: (row - 14) / 2 + 1),
                                       withAttributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor])
            return
        }
        let done = state["done"] as? Int ?? 0, total = state["total"] as? Int ?? -1
        let failed = (state["failed"] as? Int ?? 0) > 0
        let label = total >= 0 ? "\(done) of \(total)" : "\(done)"
        let la: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
                                                 .foregroundColor: NSColor.labelColor]
        let labelWidth = (label as NSString).size(withAttributes: la).width
        (label as NSString).draw(at: NSPoint(x: 10, y: (row - 14) / 2 + 1), withAttributes: la)
        // The counts, right-aligned, then the bar between.
        var x = bounds.width - 10
        let counts = state["counts"] as? [Int] ?? []
        for o in (0..<counts.count).reversed() where counts[o] > 0 {
            let s = "\(counts[o])" as NSString
            let a: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
            let w = s.size(withAttributes: a).width
            x -= w
            s.draw(at: NSPoint(x: x, y: (row - 14) / 2 + 1), withAttributes: a)
            let (name, color) = TestOutcome.symbol(o)
            if let img = NSImage(systemSymbolName: name, accessibilityDescription: TestOutcome.labels[o])?
                .withSymbolConfiguration(.init(paletteColors: [color])) {
                x -= 15
                img.draw(in: NSRect(x: x, y: (row - 12) / 2, width: 12, height: 12))
            }
            x -= 10
        }
        let barX = 10 + labelWidth + 10
        if total > 0, x - barX > 20 {
            let track = NSRect(x: barX, y: (row - 6) / 2, width: x - barX - 4, height: 6)
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3).fill()
            var fill = track
            fill.size.width = track.width * CGFloat(min(done, total)) / CGFloat(total)
            (failed ? NSColor.systemRed : NSColor.systemGreen).setFill()
            NSBezierPath(roundedRect: fill, xRadius: 3, yRadius: 3).fill()
        }
        if bounds.height >= 2 * row {
            let tone = state["tone"] as? Int ?? 0
            let c: NSColor = tone == 1 ? .systemGreen : tone == 2 ? .systemRed : .secondaryLabelColor
            ((state["status"] as? String ?? "") as NSString).draw(
                with: NSRect(x: 10, y: row + (row - 14) / 2, width: bounds.width - 20, height: 15),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: [.font: font, .foregroundColor: c])
        }
    }
}

/// The list: a table of every test with its state's symbol.
final class MacTestList: NSView, TestListView, NSTableViewDataSource, NSTableViewDelegate {
    private let scroll = NSScrollView()
    private let table = NSTableView()
    private var rows: [(Int, String)] = []
    private var syncing = false
    private let act: (Int, Int, String) -> Void

    init(act: @escaping (Int, Int, String) -> Void) {
        self.act = act
        super.init(frame: .zero)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("test"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .fullWidth
        table.rowHeight = 20
        table.usesAlternatingRowBackgroundColors = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(doubleClicked)
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        table.sizeLastColumnToFit()
    }

    func show(rows: [(Int, String)], selected: Int, followNewest: Bool) {
        let clip = scroll.contentView
        let atEnd = clip.bounds.maxY >= table.bounds.maxY - table.rowHeight
        self.rows = rows
        syncing = true
        table.reloadData()
        if selected >= 0, selected < rows.count {
            if table.selectedRow != selected {
                table.selectRowIndexes([selected], byExtendingSelection: false)
                table.scrollRowToVisible(selected)
            }
        } else {
            table.deselectAll(nil)
            if followNewest && atEnd && !rows.isEmpty { table.scrollRowToVisible(rows.count - 1) }
        }
        syncing = false
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("testCell")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
            let c = NSTableCellView()
            c.identifier = id
            let img = NSImageView()
            let nameField = NSTextField(labelWithString: "")
            nameField.lineBreakMode = .byTruncatingMiddle
            nameField.font = .systemFont(ofSize: 12)
            for v in [img, nameField] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; c.addSubview(v) }
            c.imageView = img
            c.textField = nameField
            NSLayoutConstraint.activate([
                img.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 6),
                img.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                img.widthAnchor.constraint(equalToConstant: 14), img.heightAnchor.constraint(equalToConstant: 14),
                nameField.leadingAnchor.constraint(equalTo: img.trailingAnchor, constant: 6),
                nameField.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -4),
                nameField.centerYAnchor.constraint(equalTo: c.centerYAnchor),
            ])
            return c
        }()
        let (o, name) = rows[row]
        let (sym, color) = TestOutcome.symbol(o)
        cell.imageView?.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [color]))
        cell.textField?.stringValue = name
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !syncing, table.selectedRow >= 0 else { return }
        act(0, table.selectedRow, "")
    }

    @objc private func doubleClicked() {
        if table.clickedRow >= 0 { act(1, table.clickedRow, "") }
    }
}

/// The detail: the selected test's title (a link to the test), its state,
/// and its message and output in a monospaced, selectable text view whose
/// file / line references are links.
final class MacTestDetail: NSView, TestDetailView, NSTextViewDelegate {
    private let scroll = NSScrollView()
    private let text = NSTextView()
    private let act: (Int, Int, String) -> Void
    private var testIndex = -1

    init(act: @escaping (Int, Int, String) -> Void) {
        self.act = act
        super.init(frame: .zero)
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = true
        text.drawsBackground = true
        text.backgroundColor = .textBackgroundColor
        text.textContainerInset = NSSize(width: 8, height: 6)
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.delegate = self
        text.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .underlineStyle: NSUnderlineStyle.single.rawValue,
                                   .cursor: NSCursor.pointingHand]
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        text.frame.size.width = scroll.contentSize.width
    }

    func show(_ d: [String: Any]) {
        let index = d["index"] as? Int ?? -1
        let out = NSMutableAttributedString()
        if index < 0 {
            out.append(NSAttributedString(string: d["hint"] as? String ?? "", attributes: [
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor]))
        } else {
            let (sym, color) = TestOutcome.symbol(d["outcome"] as? Int ?? 6)
            if let img = NSImage(systemSymbolName: sym, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold).applying(.init(paletteColors: [color]))) {
                let a = NSTextAttachment()
                a.image = img
                out.append(NSAttributedString(attachment: a))
                out.append(NSAttributedString(string: " "))
            }
            var title: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                                                        .foregroundColor: NSColor.labelColor]
            if !(d["file"] as? String ?? "").isEmpty, let u = URL(string: "turbokod-test://test") { title[.link] = u }
            out.append(NSAttributedString(string: (d["id"] as? String ?? "") + "\n", attributes: title))
            out.append(NSAttributedString(string: (d["state"] as? String ?? "") + "\n\n", attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
            let body = d["text"] as? String ?? ""
            let start = out.length
            out.append(NSAttributedString(string: body, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.labelColor]))
            for (r, u) in detailLinks(body, d["links"] as? [[Any]] ?? []) {
                out.addAttribute(.link, value: u, range: NSRange(location: start + r.location, length: r.length))
            }
        }
        if index != testIndex { text.scroll(.zero) }
        testIndex = index
        text.textStorage?.setAttributedString(out)
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let u = link as? URL else { return false }
        if u.host == "test" { act(1, testIndex, "") } else { openDetailLink(u, act) }
        return true
    }
}

// --- Mac OS 9 look ----------------------------------------------------------

/// The progress and status rows, Platinum: a Mac OS 9 progress bar in a
/// well, the counts, and the status line, in the system font.
final class PlatinumTestHeader: NSView, TestHeaderView {
    private var state: [String: Any] = [:]
    override var isFlipped: Bool { true }

    func show(_ state: [String: Any]) { self.state = state; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        Platinum.fill(bounds, Platinum.face)
        let row = CELL_H
        let waiting = state["waiting"] as? String ?? ""
        if !waiting.isEmpty {
            Platinum.text(waiting, in: NSRect(x: 8, y: 0, width: bounds.width - 16, height: row),
                          font: Platinum.app, color: Platinum.dark)
            return
        }
        let done = state["done"] as? Int ?? 0, total = state["total"] as? Int ?? -1
        let label = total >= 0 ? "\(done) of \(total)" : "\(done)"
        let labelWidth = Platinum.width(label, Platinum.app)
        Platinum.text(label, in: NSRect(x: 8, y: 0, width: labelWidth + 2, height: row), font: Platinum.app)
        var x = bounds.width - 8
        let counts = state["counts"] as? [Int] ?? []
        for o in (0..<counts.count).reversed() where counts[o] > 0 {
            let (g, c) = TestOutcome.glyph(o)
            let s = "\(g) \(counts[o])"
            let w = Platinum.width(s, Platinum.app)
            x -= w
            Platinum.text(s, in: NSRect(x: x, y: 0, width: w + 2, height: row), font: Platinum.app, color: c)
            x -= 10
        }
        let barX = 8 + labelWidth + 10
        if total > 0, x - barX > 24 {
            let bar = NSRect(x: barX, y: (row - 12) / 2, width: x - barX - 6, height: 12)
            Platinum.well(bar)
            let inner = bar.insetBy(dx: 2, dy: 2)
            Platinum.fill(inner, Platinum.lavender)
            var f = inner
            f.size.width = floor(inner.width * CGFloat(min(done, total)) / CGFloat(total))
            let failed = (state["failed"] as? Int ?? 0) > 0
            Platinum.fill(f, failed ? NSColor(srgbRed: 0.8, green: 0.1, blue: 0.1, alpha: 1) : Platinum.accent)
            Platinum.fill(NSRect(x: f.minX, y: f.minY, width: f.width, height: 1), Platinum.lavenderDark)
        }
        if bounds.height >= 2 * row {
            let tone = state["tone"] as? Int ?? 0
            let c: NSColor = tone == 2 ? NSColor(srgbRed: 0.8, green: 0, blue: 0, alpha: 1)
                : tone == 1 ? NSColor(srgbRed: 0, green: 0.5, blue: 0, alpha: 1) : Platinum.dark
            Platinum.text(state["status"] as? String ?? "", in: NSRect(x: 8, y: row, width: bounds.width - 16, height: row),
                          font: Platinum.app, color: c)
        }
    }
}

/// The list, Platinum: a `PlatinumRows` (a white list well with its own
/// Platinum scroll bar), a state glyph before each test.
final class PlatinumTestList: NSView, TestListView {
    private let list = PlatinumRows()
    private var count = 0
    private var syncing = false

    init(act: @escaping (Int, Int, String) -> Void) {
        super.init(frame: .zero)
        list.leadW = 16
        list.onChoose = { [weak self] r in
            guard let self = self, !self.syncing else { return }
            act(0, r, "")
        }
        list.onActivate = { r in act(1, r, "") }
        addSubview(list)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        list.frame = bounds
    }

    func show(rows: [(Int, String)], selected: Int, followNewest: Bool) {
        syncing = true
        defer { syncing = false }
        list.rows = rows.map { PlatinumRows.Row(runs: [($0.1, .black)], lead: TestOutcome.glyph($0.0)) }
        if selected >= 0 {
            if list.selected != selected { list.selected = selected; list.reveal(selected) }
        } else {
            list.selected = -1
            if followNewest && !rows.isEmpty { list.reveal(rows.count - 1) }
        }
        count = rows.count
    }
}

/// The detail, Platinum: a list well of the test's lines in Monaco — its
/// title, state, message and output — where Return or a double click on a
/// line opens what it points at (the test, from the title).
final class PlatinumTestDetail: NSView, TestDetailView {
    private let list = PlatinumRows()
    private var testIndex = -1
    /// Per row, where it opens: (op, n, text) for `tk_desktop_test_results_act`.
    private var targets: [(Int, Int, String)?] = []
    private var detail: [String: Any] = [:]
    private var laidOutWidth: CGFloat = 0

    init(act: @escaping (Int, Int, String) -> Void) {
        super.init(frame: .zero)
        list.font = PlatinumGitView.mono
        list.rowH = 16
        list.onActivate = { [weak self] r in
            guard let self = self, r >= 0, r < self.targets.count, let t = self.targets[r] else { return }
            act(t.0, t.0 == 1 ? self.testIndex : t.1, t.2)
        }
        addSubview(list)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        list.frame = bounds
        if bounds.width != laidOutWidth { rebuild() }
    }

    func show(_ d: [String: Any]) {
        let index = d["index"] as? Int ?? -1
        if index != testIndex { list.selected = -1 }
        testIndex = index
        detail = d
        rebuild()
    }

    private func rebuild() {
        laidOutWidth = bounds.width
        let d = detail
        var rows: [PlatinumRows.Row] = []
        targets = []
        guard testIndex >= 0 else {
            rows.append(PlatinumRows.Row(runs: [(d["hint"] as? String ?? "", Platinum.dark)], selectable: false))
            list.rows = rows
            return
        }
        let (g, c) = TestOutcome.glyph(d["outcome"] as? Int ?? 6)
        rows.append(PlatinumRows.Row(runs: [(d["id"] as? String ?? "", .black)], lead: (g, c), font: Platinum.system))
        targets.append((1, 0, ""))
        rows.append(PlatinumRows.Row(runs: [(d["state"] as? String ?? "", Platinum.dark)], font: Platinum.app))
        targets.append(nil)
        // Hard-wrapped to the well, a line's link going with each piece.
        let charW = max(1, Platinum.width("M", PlatinumGitView.mono))
        let cols = max(8, Int((bounds.width - PlatinumRows.scrollBarWidth - 12) / charW))
        var byLine: [Int: (Int, Int, String)] = [:]
        for l in d["links"] as? [[Any]] ?? [] where l.count >= 6 {
            guard let lineNumber = l[0] as? Int, byLine[lineNumber] == nil else { continue }
            let url = l[5] as? Bool ?? false
            byLine[lineNumber] = (url ? 3 : 2, l[4] as? Int ?? 0, l[3] as? String ?? "")
        }
        let lines = (d["text"] as? String ?? "").components(separatedBy: "\n")
        for (lineIndex, line) in lines.enumerated() {
            let chars = Array(line)
            var at = 0
            repeat {
                let piece = String(chars[at..<min(chars.count, at + cols)])
                let link = byLine[lineIndex]
                rows.append(PlatinumRows.Row(runs: [(piece, link != nil ? Platinum.accent : .black)]))
                targets.append(link)
                at += cols
            } while at < chars.count
        }
        list.rows = rows
    }
}

/// Framework chrome the host draws in its look (`tk_desktop_host_items`):
/// draw-only, so clicks fall through to the cells, which the core still
/// hit-tests.
protocol HostItemView: NSView {
    func update(_ o: [String: Any]) -> Bool
}

/// What every host item view shares: flipped, click-through (the cells
/// under it keep the mouse), laid out at the core's rect, and redrawn only
/// when its item changed. A subclass reads its own fields in ``apply``.
class HostItemBase: NSView, HostItemView {
    private var last: NSDictionary?
    /// Where it shows, in its own coordinates, when the core painted
    /// something over the rest (`visible`: a popup, a dialog); nil when
    /// all of it does.
    private var shows: [NSRect]?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    final func update(_ o: [String: Any]) -> Bool {
        let d = NSDictionary(dictionary: o)
        if let last = last, d.isEqual(to: last) { return false }
        last = d
        apply(o)
        let f = hostItemFrame(o)
        if frame != f { frame = f }
        shows = (o["visible"] as? [[Int]]).map { parts in
            parts.compactMap { p in
                guard p.count == 4 else { return nil }
                return NSRect(x: CGFloat(p[0]) / 1000 * CELL_W - f.minX, y: CGFloat(p[1]) / 1000 * CELL_H - f.minY,
                              width: CGFloat(p[2]) / 1000 * CELL_W, height: CGFloat(p[3]) / 1000 * CELL_H)
            }
        }
        needsDisplay = true
        return true
    }

    func apply(_ o: [String: Any]) {}

    /// What the item looks like; drawn only where it shows.
    func drawItem(_ dirtyRect: NSRect) {}

    /// Clipped to its bounds, which a view's drawing no longer is by default
    /// since macOS 14 (a picture half scrolled out of a chat spilled over
    /// the pane's header), and to the parts nothing covers.
    final override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        let clip = NSBezierPath()
        for part in shows ?? [bounds] { clip.appendRect(part.intersection(bounds)) }
        clip.addClip()
        drawItem(dirtyRect)
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// A picture in a Claude chat drawn in cells (`HOST_IMAGE`): fitted at
/// the top left of where the whole picture is (`ka` .. `kb` along y), and
/// clipped to the part on screen, which is the view's frame.
final class HostImage: HostItemBase {
    private var path = ""
    private var top: CGFloat = 0, height: CGFloat = 0
    private var image: NSImage?
    /// Decoded pictures by path, with the file's modification date.
    private static var cache: [String: (Date, NSImage)] = [:]

    override func apply(_ o: [String: Any]) {
        let file = o["label"] as? String ?? ""
        top = CGFloat(o["ka"] as? Int ?? 0) / 1000 * CELL_H - hostItemFrame(o).minY
        height = CGFloat((o["kb"] as? Int ?? 0) - (o["ka"] as? Int ?? 0)) / 1000 * CELL_H
        if file != path || image == nil {
            path = file
            image = Self.load(file)
        }
    }

    private static func load(_ path: String) -> NSImage? {
        let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        guard let modified else { return nil }
        if let (date, image) = cache[path], date == modified { return image }
        guard let image = NSImage(contentsOfFile: path) else { return nil }
        if cache.count > 64 { cache.removeAll() }
        cache[path] = (modified, image)
        return image
    }

    override func drawItem(_ dirtyRect: NSRect) {
        guard let image, image.size.width > 0, image.size.height > 0, height > 0 else { return }
        let scale = min(bounds.width / image.size.width, height / image.size.height, 1)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        image.draw(in: NSRect(x: 0, y: top, width: size.width, height: size.height),
                   from: .zero, operation: .sourceOver, fraction: 1,
                   respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
    }
}

/// The rect of a host item, from thousandths of a cell.
func hostItemFrame(_ o: [String: Any]) -> NSRect {
    func v(_ k: String) -> CGFloat { CGFloat(o[k] as? Int ?? 0) / 1000 }
    return NSRect(x: v("x") * CELL_W, y: v("y") * CELL_H,
                  width: v("w") * CELL_W, height: v("h") * CELL_H)
}

/// A split's divider in the macOS look: a separator hairline on the window
/// background, the accent color while it's dragged — `NSSplitView`'s thin
/// divider.
final class SplitDivider: HostItemBase {
    private var side = true, active = false

    override func apply(_ o: [String: Any]) {
        side = o["side"] as? Bool ?? true
        active = o["active"] as? Bool ?? false
    }

    override func drawItem(_ dirtyRect: NSRect) {
        // What it divides is native (the test results' table and text), so
        // the window's background and a separator, as `NSSplitView` draws.
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        (active ? NSColor.controlAccentColor : NSColor.separatorColor).setFill()
        let w: CGFloat = active ? 2 : 1
        if side {
            NSRect(x: ((bounds.width - w) / 2).rounded(.down), y: 0, width: w, height: bounds.height).fill()
        } else {
            NSRect(x: 0, y: ((bounds.height - w) / 2).rounded(.down), width: bounds.width, height: w).fill()
        }
    }
}

/// The thumb span of a host scroll bar item, in the item view's own
/// coordinates along its length.
private func hostKnob(_ o: [String: Any], horizontal: Bool) -> (CGFloat, CGFloat) {
    let cell = horizontal ? CELL_W : CELL_H
    let origin = CGFloat(o[horizontal ? "x" : "y"] as? Int ?? 0)
    let a = (CGFloat(o["ka"] as? Int ?? 0) - origin) / 1000 * cell
    let b = (CGFloat(o["kb"] as? Int ?? 0) - origin) / 1000 * cell
    return (a, b)
}

/// A framework scroll bar in the macOS look: an overlay scroller's knob
/// over the content's background, where the core hit-tests the thumb (the
/// arrow cells at the ends still step a row, like a click on the track).
final class HostScrollBar: HostItemBase {
    private var horizontal = false
    private var knob: (CGFloat, CGFloat) = (0, 0)
    private var bg = NSColor.black
    private var ink = NSColor.white

    override func apply(_ o: [String: Any]) {
        horizontal = (o["kind"] as? String) == "hscroll"
        knob = hostKnob(o, horizontal: horizontal)
        let c = o["bg"] as? Int ?? 0
        bg = NSColor.rgb(c)
        let lum = 0.299 * Double((c >> 16) & 0xFF) + 0.587 * Double((c >> 8) & 0xFF) + 0.114 * Double(c & 0xFF)
        ink = lum < 128 ? .white : .black
    }

    override func drawItem(_ dirtyRect: NSRect) {
        bg.setFill()
        bounds.fill()
        let thick: CGFloat = 5
        let k: NSRect
        if horizontal {
            k = NSRect(x: knob.0 + 1, y: bounds.maxY - thick - 2, width: max(knob.1 - knob.0 - 2, thick),
                       height: thick)
        } else {
            k = NSRect(x: bounds.maxX - thick - 2, y: knob.0 + 1, width: thick,
                       height: max(knob.1 - knob.0 - 2, thick))
        }
        ink.withAlphaComponent(0.45).setFill()
        NSBezierPath(roundedRect: k, xRadius: thick / 2, yRadius: thick / 2).fill()
    }
}

/// A framework scroll bar in the Mac OS 9 look: a Platinum scroll bar two
/// cells thick (`Canvas.scroll_bar_cells`) — arrow boxes the size of the
/// end cells, a sunken track and a lavender thumb exactly where the core
/// hit-tests it.
final class PlatinumHostScrollBar: HostItemBase {
    private var horizontal = false
    private var knob: (CGFloat, CGFloat) = (0, 0)

    override func apply(_ o: [String: Any]) {
        horizontal = (o["kind"] as? String) == "hscroll"
        knob = hostKnob(o, horizontal: horizontal)
    }

    override func drawItem(_ dirtyRect: NSRect) {
        let active = Platinum.active(self)
        guard horizontal else {
            Self.vertical(bounds, box: CELL_H, knob: knob, active: active)
            return
        }
        // Drawn as a vertical bar through a transpose, which keeps the
        // light top-left / dark bottom-right of every bevel.
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let transform = NSAffineTransform()
        transform.transformStruct = NSAffineTransformStruct(m11: 0, m12: 1, m21: 1, m22: 0, tX: 0, tY: 0)
        transform.concat()
        Self.vertical(NSRect(x: 0, y: 0, width: bounds.height, height: bounds.width),
                      box: CELL_W * 2, knob: knob, active: active)
    }

    /// A Mac OS 9 look bar is two cells — 16 points, Platinum's own width —
    /// so it's the editor's pixel-for-pixel bar, its arrow boxes the end
    /// cells; anything thinner (a sub-grid of smaller cells) the narrow one.
    private static func vertical(_ track: NSRect, box: CGFloat, knob: (CGFloat, CGFloat), active: Bool) {
        if track.width >= 16 && box >= track.width {
            let t = NSRect(x: track.minX, y: track.minY + knob.0, width: track.width, height: knob.1 - knob.0)
            Platinum.scrollBar(track, thumb: t.height > 0 ? t : nil, pressed: 0, active: active)
        } else {
            Platinum.narrowScrollBar(track, box: box, knob: knob, active: active)
        }
    }
}

extension Platinum {
    /// A vertical Platinum scroll bar narrower than the 16-point original
    /// (`scrollBar`): black sides, `box`-long arrow boxes at the ends, a
    /// sunken track and a lavender thumb over `knob` (its span down `sb`).
    static func narrowScrollBar(_ track: NSRect, box: CGFloat, knob: (CGFloat, CGFloat), active: Bool) {
        fill(track, .black)
        let inner = track.insetBy(dx: 1, dy: 0)
        guard active else {
            fill(track.insetBy(dx: 1, dy: 1), face)
            return
        }
        let b = min(box, track.height / 2)
        for isDown in [false, true] {
            let rect = NSRect(x: inner.minX, y: isDown ? track.maxY - b + 1 : track.minY + 1,
                           width: inner.width, height: b - 2)
            fill(rect, face)
            bevel(rect, light, scrollBarShadow)
            // The arrow: 2, 4, 6 points wide (as wide as fits).
            let steps = min(3, Int(inner.width) / 2)
            let mid = rect.midY - CGFloat(steps) / 2
            for arrowRow in 0..<steps {
                let width = CGFloat(isDown ? 2 * (steps - arrowRow) : 2 + 2 * arrowRow)
                fill(NSRect(x: (rect.midX - width / 2).rounded(.down), y: (mid + CGFloat(arrowRow)).rounded(.down),
                            width: width, height: 1), .black)
            }
        }
        let trackTop = track.minY + b, trackBottom = track.maxY - b
        guard trackBottom > trackTop else { return }
        func sunken(_ y0: CGFloat, _ y1: CGFloat) {
            guard y1 > y0 else { return }
            let rect = NSRect(x: inner.minX, y: y0, width: inner.width, height: y1 - y0)
            fill(rect, scrollBarTrack)
            fill(NSRect(x: rect.minX, y: y0, width: 1, height: rect.height), scrollBarTrackDark)
            fill(NSRect(x: rect.maxX - 1, y: y0, width: 1, height: rect.height), scrollBarTrackLight)
            fill(NSRect(x: rect.minX, y: y0, width: rect.width, height: 1), scrollBarTrackDark)
        }
        let t0 = max(trackTop, track.minY + knob.0), t1 = min(trackBottom, track.minY + knob.1)
        guard t1 - t0 >= 3 else { sunken(trackTop, trackBottom); return }
        sunken(trackTop, t0)
        sunken(t1, trackBottom)
        fill(NSRect(x: inner.minX, y: t0, width: inner.width, height: 1), .black)
        fill(NSRect(x: inner.minX, y: t1 - 1, width: inner.width, height: 1), .black)
        let th = NSRect(x: inner.minX, y: t0 + 1, width: inner.width, height: t1 - t0 - 2)
        fill(th, scrollBarThumb)
        bevel(th, scrollBarThumbLight, scrollBarThumbDark)
        if th.height >= 10 && th.width >= 4 {
            let g = (th.midY - 4).rounded(.down)
            for ridge in 0..<4 {
                let y = g + CGFloat(2 * ridge)
                fill(NSRect(x: th.minX + 1, y: y, width: th.width - 2, height: 1), scrollBarThumbLight)
                fill(NSRect(x: th.minX + 1, y: y + 1, width: th.width - 2, height: 1), scrollBarGrip)
            }
        }
    }
}

/// A split's divider in the Mac OS 9 look: a beveled Platinum bar with a
/// grip of ridges at its middle, darkened while it's dragged.
final class PlatinumSplitDivider: HostItemBase {
    private var side = true, active = false

    override func apply(_ o: [String: Any]) {
        side = o["side"] as? Bool ?? true
        active = o["active"] as? Bool ?? false
    }

    override func drawItem(_ dirtyRect: NSRect) {
        let r = bounds
        Platinum.fill(r, active ? Platinum.mid : Platinum.face)
        // Edges against the content on either side, then the bevel.
        if side {
            Platinum.fill(NSRect(x: r.minX, y: r.minY, width: 1, height: r.height), Platinum.dark)
            Platinum.fill(NSRect(x: r.maxX - 1, y: r.minY, width: 1, height: r.height), Platinum.dark)
            Platinum.bevel(r.insetBy(dx: 1, dy: 0), Platinum.light, Platinum.shadow)
        } else {
            Platinum.fill(NSRect(x: r.minX, y: r.minY, width: r.width, height: 1), Platinum.dark)
            Platinum.fill(NSRect(x: r.minX, y: r.maxY - 1, width: r.width, height: 1), Platinum.dark)
            Platinum.bevel(r.insetBy(dx: 0, dy: 1), Platinum.light, Platinum.shadow)
        }
        // The grip: four ridges (shadow over light) across the bar.
        let n = 4, gap: CGFloat = 3
        let span = CGFloat(n - 1) * gap
        for ridge in 0..<n {
            let off = CGFloat(ridge) * gap - span / 2
            if side {
                let y = (r.midY + off).rounded(.down)
                Platinum.fill(NSRect(x: r.minX + 2, y: y, width: r.width - 4, height: 1), Platinum.shadow)
                Platinum.fill(NSRect(x: r.minX + 2, y: y + 1, width: r.width - 4, height: 1), Platinum.light)
            } else {
                let x = (r.midX + off).rounded(.down)
                Platinum.fill(NSRect(x: x, y: r.minY + 2, width: 1, height: r.height - 4), Platinum.shadow)
                Platinum.fill(NSRect(x: x + 1, y: r.minY + 2, width: 1, height: r.height - 4), Platinum.light)
            }
        }
    }
}

/// A tab of a side column rolled up into a strip (`Desktop._strip_tabs`):
/// its panel's title running down it — bottom to top on the left edge, top
/// to bottom on the right, as a book's spine reads — in the window's look.
/// Draw-only: the core takes the click on the cells under it.
final class DockTab: HostItemBase {
    private let platinum: Bool
    private var label = "", left = true, active = false

    init(platinum: Bool) {
        self.platinum = platinum
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func apply(_ o: [String: Any]) {
        label = o["label"] as? String ?? ""
        left = o["side"] as? Bool ?? true
        active = o["active"] as? Bool ?? false
    }

    override func drawItem(_ dirtyRect: NSRect) {
        let r = bounds
        if platinum {
            Platinum.fill(r, active ? Platinum.face : Platinum.mid)
            Platinum.fill(NSRect(x: r.minX, y: r.minY, width: r.width, height: 1), Platinum.dark)
            Platinum.fill(NSRect(x: r.minX, y: r.maxY - 1, width: r.width, height: 1), Platinum.dark)
            Platinum.bevel(r.insetBy(dx: 0, dy: 1), Platinum.light, Platinum.shadow)
        } else {
            NSColor.windowBackgroundColor.setFill()
            r.fill()
            let tab = NSBezierPath(roundedRect: r.insetBy(dx: 2, dy: 2), xRadius: 4, yRadius: 4)
            (active ? NSColor.controlAccentColor.withAlphaComponent(0.25)
                    : NSColor.quaternaryLabelColor).setFill()
            tab.fill()
        }
        // The title along the tab: rotate about its center, then lay the
        // text out across the tab's length.
        NSGraphicsContext.saveGraphicsState()
        let transform = NSAffineTransform()
        transform.translateX(by: r.midX, yBy: r.midY)
        transform.rotate(byDegrees: left ? -90 : 90)
        transform.concat()
        let along = NSRect(x: -r.height / 2 + 6, y: -r.width / 2, width: r.height - 12, height: r.width)
        if platinum {
            Platinum.text(label, in: along, center: true)
        } else {
            let para = NSMutableParagraphStyle()
            para.alignment = .center
            para.lineBreakMode = .byTruncatingTail
            let font = NSFont.systemFont(ofSize: 11, weight: active ? .semibold : .regular)
            let a = NSAttributedString(string: label, attributes: [
                .font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: para,
            ])
            let h = ceil(font.ascender - font.descender)
            a.draw(in: NSRect(x: along.minX, y: along.midY - h / 2, width: along.width, height: h))
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// A tool pane's host-drawn header: `PaneHeader` in the macOS look,
/// `PlatinumPaneHeader` in the Mac OS 9 look.
protocol PaneHeaderView: NSView {
    func update(_ p: [String: Any]) -> Bool
}

/// What both looks' pane headers share: the pane they head, placed over
/// its header rows, redrawn only when the core's description changed, and
/// ``act`` to run one of its controls. A look reads the rest in ``apply``.
class PaneHeaderBase: NSView, PaneHeaderView {
    weak var cellView: CellView?
    var kind = 0, index = 0
    var focused = false
    private var last: NSDictionary?

    init(view: CellView) {
        cellView = view
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    final func update(_ p: [String: Any]) -> Bool {
        let d = NSDictionary(dictionary: p)
        if let last = last, d.isEqual(to: last) { return false }
        last = d
        kind = p["kind"] as? Int ?? 0
        index = p["index"] as? Int ?? 0
        let f = cellRect(p, defaultHeight: 1)
        if frame != f { frame = f }
        focused = p["focused"] as? Bool ?? false
        apply(p)
        needsDisplay = true
        return true
    }

    func apply(_ p: [String: Any]) {}

    /// Run control ``op`` (``tk_desktop_pane_act``) and hand the keyboard
    /// back to the cells.
    func act(_ op: Int, _ cmd: String = "") {
        guard let view = cellView, view.handle != 0 else { return }
        withUTF8Arg(cmd) { p, l in tk_desktop_pane_act(view.handle, Int64(kind), Int64(index), Int64(op), p, l) }
        last = nil
        view.window?.makeFirstResponder(view)
        view.redraw()
    }
}

final class PaneHeader: PaneHeaderBase {
    private let title = NSTextField(labelWithString: "")
    private let commands = NSStackView()
    private let minimize = NSButton()
    private let maximize = NSButton()
    private let close = NSButton()

    override init(view: CellView) {
        super.init(view: view)
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        commands.spacing = 4
        for (b, symbolName, tip, op) in [(minimize, "minus", "Minimize", 2), (maximize, "arrow.up.left.and.arrow.down.right", "Maximize", 3),
                                  (close, "xmark", "Close", 1)] {
            b.image = PaneHeader.symbol(symbolName, tip)
            b.bezelStyle = .recessed
            b.showsBorderOnlyWhileMouseInside = true
            b.imagePosition = .imageOnly
            b.widthAnchor.constraint(equalToConstant: 24).isActive = true
            b.toolTip = tip
            b.tag = op
            b.target = self
            b.action = #selector(controlClicked(_:))
            b.contentTintColor = .secondaryLabelColor
        }
        let stack = NSStackView(views: [title, commands, NSView(), minimize, maximize, close])
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Only the buttons are ours; the rest of the row is the core's resize
    /// handle and focus target.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let v = super.hitTest(point)
        return v is NSButton ? v : nil
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
        if focused {
            NSColor.controlAccentColor.setFill()
            NSRect(x: 0, y: bounds.height - 2, width: bounds.width, height: 2).fill()
        }
    }

    override func apply(_ p: [String: Any]) {
        title.stringValue = p["title"] as? String ?? ""
        title.textColor = focused ? .labelColor : .secondaryLabelColor
        let state = p["state"] as? Int ?? 0
        minimize.image = PaneHeader.symbol(state == 1 ? "chevron.up" : "minus", state == 1 ? "Restore" : "Minimize")
        minimize.toolTip = state == 1 ? "Restore" : "Minimize"
        maximize.image = PaneHeader.symbol(state == 2 ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                           state == 2 ? "Restore" : "Maximize")
        maximize.toolTip = state == 2 ? "Restore" : "Maximize"
        close.isHidden = !(p["close"] as? Bool ?? false)
        for v in commands.arrangedSubviews { commands.removeArrangedSubview(v); v.removeFromSuperview() }
        for c in p["commands"] as? [[String]] ?? [] where c.count == 2 {
            let button = NSButton(title: "", target: self, action: #selector(commandClicked(_:)))
            button.bezelStyle = .texturedRounded
            button.identifier = NSUserInterfaceItemIdentifier(c[1])
            if let (sym, name) = PaneHeader.command(c[1], c[0]), let img = PaneHeader.symbol(sym, name, size: 13) {
                button.image = img
                button.imagePosition = .imageOnly
                button.toolTip = name
                button.widthAnchor.constraint(greaterThanOrEqualToConstant: 32).isActive = true
                if sym == "stop.fill" { button.contentTintColor = .systemRed }
            } else {
                button.title = c[0]
            }
            commands.addArrangedSubview(button)
        }
    }

    @objc private func controlClicked(_ button: NSButton) { act(button.tag) }
    @objc private func commandClicked(_ button: NSButton) { act(4, button.identifier?.rawValue ?? "") }

    static func symbol(_ name: String, _ description: String, size: CGFloat = 11) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: description)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .medium))
    }

    /// A pane command's icon and its spelled-out name (the tooltip), by
    /// the command id; nil leaves the core's label as the button title.
    static func command(_ id: String, _ label: String) -> (String, String)? {
        let restart = label.contains("Restart")
        switch id {
        case "debug:start_or_continue": return restart ? ("arrow.clockwise", "Restart") : ("play.fill", "Continue")
        case "debug:pause": return ("pause.fill", "Pause")
        case "debug:step_over": return ("arrowshape.turn.up.right", "Step Over")
        case "debug:step_in": return ("arrow.down.to.line", "Step Into")
        case "debug:step_out": return ("arrow.up.to.line", "Step Out")
        case "debug:stop", "test:stop": return ("stop.fill", "Stop")
        case "debug:add_watch": return ("eye", "Add Watch…")
        case "debug:clear_output", "test:clear_output", "terminal:clear": return ("trash", "Clear")
        case "target:run", "terminal:restart": return ("arrow.clockwise", "Restart")
        case "test:rerun": return ("arrow.clockwise", "Re-run")
        default: return nil
        }
    }
}


// MARK: - Mac OS 9 look: tool-pane headers

/// A tool pane's header in the Mac OS 9 look, over the same two rows as
/// `PaneHeader`: a title bar in miniature. The close box at the left, the
/// title, the pane's commands as push buttons, the zoom (maximize) and
/// collapse (minimize) boxes at the right; the focused pane's bar is
/// pinstriped, like the active window's. As with `PaneHeader`, clicks off
/// the controls fall through to the cell view (resize and focus).
final class PlatinumPaneHeader: PaneHeaderBase {
    private var title = ""
    private var closable = false
    /// (label, command id) per push button.
    private var commands: [(String, String)] = []
    /// The control held down: -1 none, 0…2 a box (op 1 close, 3 zoom,
    /// 2 collapse, by `boxes`), 10 + i the i-th command.
    private var pressed = -1 { didSet { if pressed != oldValue { needsDisplay = true } } }
    private var observers: [NSObjectProtocol] = []

    private static let buttonH = CGFloat(PlatinumButtonArt.height)

    override init(view: CellView) {
        super.init(view: view)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        // object: nil would observe every window's key changes.
        guard let window else { return }
        observers = Platinum.observeKeyState(of: window) { [weak self] in self?.needsDisplay = true }
    }

    private var boxY: CGFloat { floor((bounds.height - 12) / 2) }
    private var closeBox: NSRect { NSRect(x: 9, y: boxY, width: 12, height: 12) }
    private var collapseBox: NSRect { NSRect(x: bounds.width - 21, y: boxY, width: 12, height: 12) }
    private var zoomBox: NSRect { NSRect(x: bounds.width - 39, y: boxY, width: 12, height: 12) }
    /// (box kind for `Platinum.titleBox`, rect, `tk_desktop_pane_act` op).
    private var boxes: [(Int, NSRect, Int)] {
        (closable ? [(0, closeBox, 1)] : []) + [(1, zoomBox, 3), (2, collapseBox, 2)]
    }
    private var titleX: CGFloat { closable ? closeBox.maxX + 8 : 10 }
    private var titleW: CGFloat { min(Platinum.width(title), max(0, bounds.width / 3)) }

    private var buttonRects: [NSRect] {
        var x = titleX + titleW + 12
        let y = floor((bounds.height - Self.buttonH) / 2)
        return commands.map { c in
            let w = max(48, Platinum.width(c.0) + 20)
            defer { x += w + 6 }
            return NSRect(x: x, y: y, width: w, height: Self.buttonH)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        let lit = focused && Platinum.active(self)
        Platinum.fill(b, Platinum.face)
        Platinum.fill(NSRect(x: 0, y: 0, width: b.width, height: 1), .black)
        Platinum.bevel(NSRect(x: 0, y: 1, width: b.width, height: b.height - 1), Platinum.light, Platinum.shadow)
        let buttons = buttonRects
        if lit {
            let left = (buttons.last?.maxX ?? titleX + titleW) + 6
            Platinum.pinstripes(from: left, to: zoomBox.minX - 6, top: boxY, bottom: boxY + 13)
        }
        Platinum.text(title, in: NSRect(x: titleX, y: 1, width: titleW + 1, height: b.height - 2),
                      color: focused ? .black : Platinum.disabled)
        for (buttonIndex, r) in buttons.enumerated() where r.maxX < zoomBox.minX - 6 {
            let down = pressed == 10 + buttonIndex
            PlatinumButtonArt.paint(PlatinumButtonArt.standard(w: Int(r.width), pressed: down, disabled: false),
                                    at: r.origin)
            Platinum.text(commands[buttonIndex].0, in: r, color: down ? .white : .black, center: true)
        }
        for (boxIndex, (k, r, _)) in boxes.enumerated() { Platinum.titleBox(r, k, pressed: pressed == boxIndex) }
    }

    /// The control under `p`: its `pressed` index and rect.
    private func control(at point: NSPoint) -> (Int, NSRect)? {
        for (boxIndex, (_, r, _)) in boxes.enumerated() where r.insetBy(dx: -2, dy: -2).contains(point) {
            return (boxIndex, r.insetBy(dx: -2, dy: -2))
        }
        for (buttonIndex, r) in buttonRects.enumerated() where r.maxX < zoomBox.minX - 6 && r.contains(point) {
            return (10 + buttonIndex, r)
        }
        return nil
    }

    /// Only the controls are ours; the rest of the row is the core's
    /// resize handle and focus target.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let container = superview, control(at: convert(point, from: container)) != nil else { return nil }
        return self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window,
              let (i, r) = control(at: convert(event.locationInWindow, from: nil)) else { return }
        pressed = i
        var inside = true
        while let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            inside = r.contains(convert(event.locationInWindow, from: nil))
            if event.type == .leftMouseUp { break }
            pressed = inside ? i : -1
        }
        pressed = -1
        guard inside else { return }
        if i >= 10 { act(4, commands[i - 10].1) } else { act(boxes[i].2) }
    }

    override func apply(_ p: [String: Any]) {
        title = p["title"] as? String ?? ""
        closable = p["close"] as? Bool ?? false
        // The commands' spelled-out names (Continue, Step Over…), as on
        // the macOS look's tooltips; the core's label otherwise.
        commands = (p["commands"] as? [[String]] ?? []).filter { $0.count == 2 }.map {
            (PaneHeader.command($0[1], $0[0])?.1 ?? $0[0], $0[1])
        }
    }
}

// MARK: - macOS-style UI: debug pane inspect tables

/// The debug pane's Stack and Locals / Watches as native tables laid over
/// their cells (`tk_desktop_debug_inspect`). The core keeps the rows,
/// the current frame and the expansion; selecting a frame, a disclosure
/// click and the watch menu go back through `tk_desktop_debug_inspect_act`,
/// which stages what a grid click does. The output log under it stays the
/// core's.
final class DebugInspectOverlay: NSView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSSplitViewDelegate {
    private weak var cellView: CellView?
    private let split = NSSplitView()
    private let stackTable = NSTableView()
    private let varsTable = NSTableView()
    private let outputBar = NSTextField(labelWithString: "Output")
    private let status = NSTextField(labelWithString: "")
    private var frames: [[Any]] = []
    private var vars: [[Any]] = []
    private var lastData = Data()
    private var syncing = false
    private var showOutput = false
    private var showStatus = false
    /// The stack column's share of the width, kept across relayouts.
    private var stackShare: CGFloat = 0.4
    private var positioning = false

    init(view: CellView) {
        cellView = view
        super.init(frame: .zero)
        // The flexible column (the name, the value) takes the width the
        // fixed ones leave.
        for (t, cols) in [(stackTable, [("name", "Call Stack", 180.0, true), ("loc", "Location", 120.0, false)]),
                          (varsTable, [("name", "Name", 140.0, false), ("value", "Value", 260.0, true),
                                       ("type", "Type", 90.0, false)])] {
            for (id, title, w, flexible) in cols {
                let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
                column.title = title
                column.width = CGFloat(w)
                column.minWidth = 40
                column.resizingMask = flexible ? [.autoresizingMask, .userResizingMask] : .userResizingMask
                t.addTableColumn(column)
            }
            t.style = .fullWidth
            t.rowHeight = 20
            t.usesAlternatingRowBackgroundColors = true
            t.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
            t.allowsColumnReordering = false
            t.floatsGroupRows = false
            t.dataSource = self
            t.delegate = self
            t.target = self
            let scrollView = NSScrollView()
            scrollView.documentView = t
            scrollView.hasVerticalScroller = true
            scrollView.autohidesScrollers = true
            scrollView.borderType = .noBorder
            split.addSubview(scrollView)
        }
        stackTable.action = #selector(stackClicked)
        varsTable.action = #selector(varsClicked)
        varsTable.doubleAction = #selector(varsDoubleClicked)
        varsTable.menu = NSMenu()
        varsTable.menu?.delegate = self
        split.isVertical = true
        split.dividerStyle = .thin
        split.setHoldingPriority(.defaultLow + 1, forSubviewAt: 0)
        split.delegate = self
        outputBar.font = .systemFont(ofSize: 11, weight: .semibold)
        outputBar.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        addSubview(status)
        addSubview(split)
        addSubview(outputBar)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let barH = showOutput ? CELL_H : 0
        let top = showStatus ? CELL_H : 0
        status.isHidden = !showStatus
        status.frame = NSRect(x: 8, y: (top - 14) / 2, width: bounds.width - 16, height: 14)
        split.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - barH - top))
        outputBar.isHidden = !showOutput
        outputBar.frame = NSRect(x: 8, y: bounds.height - barH + (barH - 14) / 2, width: bounds.width - 16, height: 14)
        split.adjustSubviews()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        bounds.fill()
        if showOutput {
            NSColor.windowBackgroundColor.setFill()
            NSRect(x: 0, y: bounds.height - CELL_H, width: bounds.width, height: CELL_H).fill()
            NSColor.separatorColor.setFill()
            NSRect(x: 0, y: bounds.height - CELL_H, width: bounds.width, height: 1).fill()
        }
    }

    /// Adopt a `tk_desktop_debug_inspect` payload; true when it changed anything.
    func update(_ data: Data) -> Bool {
        guard data != lastData,
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return false }
        lastData = data
        let f = cellRect(o)
        if frame != f { frame = f }
        let out = o["output"] as? Bool ?? false
        if out != showOutput { showOutput = out; needsLayout = true; needsDisplay = true }
        let st = o["status"] as? String ?? ""
        status.stringValue = st
        if st.isEmpty == showStatus { showStatus = !st.isEmpty; needsLayout = true; needsDisplay = true }
        let newFrames = o["frames"] as? [[Any]] ?? []
        let newVars = o["vars"] as? [[Any]] ?? []
        syncing = true
        if !Self.same(newFrames, frames) {
            frames = newFrames
            stackTable.reloadData()
        }
        if !Self.same(newVars, vars) {
            let keep = varsTable.selectedRow
            vars = newVars
            varsTable.reloadData()
            if keep >= 0 && keep < vars.count {
                varsTable.selectRowIndexes(IndexSet(integer: keep), byExtendingSelection: false)
            }
        }
        if let current = frames.firstIndex(where: { $0[4] as? Bool ?? false }) {
            if stackTable.selectedRow != current {
                stackTable.selectRowIndexes(IndexSet(integer: current), byExtendingSelection: false)
                stackTable.scrollRowToVisible(current)
            }
        } else {
            stackTable.deselectAll(nil)
        }
        syncing = false
        return true
    }

    private static func same(_ a: [[Any]], _ b: [[Any]]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { NSArray(array: $0).isEqual(to: $1) }
    }

    private func act(_ op: Int, _ row: Int, _ text: String = "") {
        guard let view = cellView, view.handle != 0 else { return }
        withUTF8Arg(text) { p, l in tk_desktop_debug_inspect_act(view.handle, Int64(op), Int64(row), p, l) }
        lastData = Data()
        view.redraw()
    }

    // MARK: table data

    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === stackTable ? frames.count : vars.count
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        tableView === varsTable && (vars[row][1] as? Int ?? 0) == 0
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        !self.tableView(tableView, isGroupRow: row)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row i: Int) -> NSView? {
        let cell = NSTableCellView()
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        var leading: CGFloat = 4
        let id = tableColumn?.identifier.rawValue ?? ""
        if tableView === stackTable {
            let f = frames[i]
            let subtle = f[3] as? Bool ?? false
            label.stringValue = (id == "loc" ? f[2] : f[1]) as? String ?? ""
            label.font = .systemFont(ofSize: 12)
            label.textColor = subtle || id == "loc" ? .secondaryLabelColor : .labelColor
            if id == "loc" { label.lineBreakMode = .byTruncatingHead }
        } else {
            let v = vars[i]
            let kind = v[1] as? Int ?? 0
            if kind == 0 {
                label.stringValue = v[2] as? String ?? ""
                label.font = .systemFont(ofSize: 11, weight: .semibold)
                label.textColor = .secondaryLabelColor
            } else if id == "name" {
                let depth = v[5] as? Int ?? 0
                leading = 4 + CGFloat(depth) * 14
                if v[6] as? Bool ?? false {
                    let open = v[7] as? Bool ?? false
                    let chevron = NSButton(image: NSImage(systemSymbolName: open ? "chevron.down" : "chevron.right",
                                                          accessibilityDescription: open ? "Collapse" : "Expand")!,
                                           target: self, action: #selector(chevronClicked(_:)))
                    chevron.isBordered = false
                    chevron.tag = i
                    chevron.imageScaling = .scaleProportionallyDown
                    chevron.contentTintColor = .secondaryLabelColor
                    chevron.frame = NSRect(x: leading, y: 2, width: 14, height: 16)
                    cell.addSubview(chevron)
                }
                leading += 16
                if kind == 3 {
                    let eye = NSImageView(image: NSImage(systemSymbolName: "eye", accessibilityDescription: "Watch")!)
                    eye.contentTintColor = .secondaryLabelColor
                    eye.frame = NSRect(x: leading - 16, y: 3, width: 14, height: 14)
                    cell.addSubview(eye)
                }
                label.stringValue = v[2] as? String ?? ""
                label.font = .systemFont(ofSize: 12)
            } else if id == "value" {
                label.stringValue = v[3] as? String ?? ""
                label.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            } else {
                label.stringValue = v[4] as? String ?? ""
                label.font = .systemFont(ofSize: 11)
                label.textColor = .secondaryLabelColor
            }
        }
        label.toolTip = label.stringValue
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: leading),
            label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    /// Resizing keeps the stack's share of the width; dragging the
    /// divider changes it.
    func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        let panes = splitView.subviews
        guard panes.count == 2 else { return }
        let w = splitView.bounds.width, h = splitView.bounds.height, d = splitView.dividerThickness
        let left = min(max(120, (w * stackShare).rounded()), max(0, w - d - 120))
        positioning = true
        panes[0].frame = NSRect(x: 0, y: 0, width: left, height: h)
        panes[1].frame = NSRect(x: left + d, y: 0, width: max(0, w - left - d), height: h)
        positioning = false
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard !positioning, split.bounds.width > 0, let first = split.subviews.first else { return }
        stackShare = first.frame.width / split.bounds.width
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !syncing, (notification.object as? NSTableView) === stackTable else { return }
        let row = stackTable.selectedRow
        guard row >= 0, row < frames.count else { return }
        act(0, frames[row][0] as? Int ?? -1)
    }

    // MARK: actions

    @objc private func stackClicked() { act(4, -1) }
    @objc private func varsClicked() { act(4, -1) }

    @objc private func chevronClicked(_ button: NSButton) {
        guard button.tag < vars.count else { return }
        act(1, vars[button.tag][0] as? Int ?? -1)
    }

    @objc private func varsDoubleClicked() {
        let row = varsTable.clickedRow
        guard row >= 0, row < vars.count, vars[row][6] as? Bool ?? false else { return }
        act(1, vars[row][0] as? Int ?? -1)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let r = varsTable.clickedRow
        if r >= 0, r < vars.count, (vars[r][1] as? Int ?? 0) != 0 {
            let v = vars[r]
            let name = v[2] as? String ?? "", value = v[3] as? String ?? ""
            menu.addItem(item("Copy Value") { Self.copy(value) })
            menu.addItem(item("Copy Name") { Self.copy(name) })
            menu.addItem(.separator())
            if (v[1] as? Int ?? 0) == 3 {
                let row = v[0] as? Int ?? -1
                menu.addItem(item("Remove Watch") { [weak self] in self?.act(2, row) })
            } else if (v[5] as? Int ?? 0) == 0 {
                menu.addItem(item("Watch “\(name)”") { [weak self] in self?.act(3, -1, name) })
            }
        }
        menu.addItem(item("Add Watch…") { [weak self] in self?.promptWatch() })
    }

    private func item(_ title: String, _ run: @escaping () -> Void) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: #selector(MenuClosure.fire(_:)), keyEquivalent: "")
        let c = MenuClosure(run)
        i.target = c
        i.representedObject = c
        return i
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func promptWatch() {
        guard let window else { return }
        let a = NSAlert()
        a.messageText = "Add Watch"
        a.informativeText = "Expression to evaluate whenever the debugger stops:"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 22))
        a.accessoryView = field
        a.addButton(withTitle: "Add")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        a.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            let e = field.stringValue.trimmingCharacters(in: .whitespaces)
            if !e.isEmpty { self?.act(3, -1, e) }
        }
    }
}

/// Holds a menu item's closure; the item keeps it alive through
/// `representedObject`.
final class MenuClosure: NSObject {
    private let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire(_ sender: Any?) { run() }
}


// MARK: - macOS-style UI: editor overlay scroller
//
// Frameless tabbed editors have no grid scroll bar; this is a macOS-style
// overlay scroller down the focused editor's right edge: a slim rounded
// knob sized and placed from the core's wrap-aware position, which widens on
// hover. Dragging it (or clicking the track) scrolls through
// `tk_editor_minimap_to`, the same proportional path the minimap uses.

final class EditorScroller: NSView {
    private weak var cellView: CellView?
    private var windowIndex = 0
    private var current = 0.0, maxv = 0.0, rows = 1.0
    private var lastData = Data()
    private var hovering = false
    private var dragOffset: CGFloat? = nil
    /// Light knob on a dark editor, dark on a light one — like an overlay
    /// scroller over its content.
    private var ink = NSColor.white

    init(view: CellView) {
        cellView = view
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    func update(_ o: [String: Any]) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: o), data != lastData else { return false }
        lastData = data
        windowIndex = o["win"] as? Int ?? 0
        current = Double(o["cur"] as? Int ?? 0) / 1000
        maxv = Double(o["max"] as? Int ?? 0) / 1000
        rows = Double(max(o["h"] as? Int ?? 1, 1))
        let bg = o["bg"] as? Int ?? 0
        let lum = 0.299 * Double((bg >> 16) & 0xFF) + 0.587 * Double((bg >> 8) & 0xFF) + 0.114 * Double(bg & 0xFF)
        ink = lum < 128 ? .white : .black
        let x = CGFloat((o["x"] as? Int ?? 0) + (o["w"] as? Int ?? 0)) * CELL_W
        let f = NSRect(x: x - 11, y: CGFloat(o["y"] as? Int ?? 0) * CELL_H,
                       width: 11, height: CGFloat(o["h"] as? Int ?? 0) * CELL_H)
        if frame != f { frame = f }
        needsDisplay = true
        return true
    }

    private var knob: NSRect {
        let h = bounds.height
        let knobHeight = max(28, h * CGFloat(rows / (maxv + rows)))
        let knobY = maxv > 0 ? (h - knobHeight) * CGFloat(current / maxv) : 0
        let w: CGFloat = hovering || dragOffset != nil ? 8 : 5
        return NSRect(x: bounds.width - w - 2, y: knobY + 2, width: w, height: knobHeight - 4)
    }

    override func draw(_ dirtyRect: NSRect) {
        if hovering || dragOffset != nil {
            ink.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        ink.withAlphaComponent(hovering || dragOffset != nil ? 0.6 : 0.42).setFill()
        let k = knob
        NSBezierPath(roundedRect: k, xRadius: k.width / 2, yRadius: k.width / 2).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }

    private func scroll(toKnobTop y: CGFloat) {
        guard let view = cellView, view.handle != 0 else { return }
        let travel = bounds.height - knob.height - 4
        let frac = travel > 0 ? min(max(y / travel, 0), 1) : 0
        tk_editor_minimap_to(view.handle, Int64(windowIndex), Int64(frac * 1_000_000))
        current = Double(frac) * maxv
        needsDisplay = true
        view.redraw()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let k = knob
        if k.insetBy(dx: -4, dy: 0).contains(point) {
            dragOffset = point.y - k.minY
        } else {
            // Track click: center the knob there, then keep dragging.
            dragOffset = k.height / 2
            scroll(toKnobTop: point.y - k.height / 2)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let off = dragOffset else { return }
        scroll(toKnobTop: convert(event.locationInWindow, from: nil).y - off)
    }

    override func mouseUp(with event: NSEvent) {
        dragOffset = nil
        needsDisplay = true
    }
}


// MARK: - declarative UI: the native projector
//
// Builds AppKit views from a `ui_tree.mojo` tree (`tk_desktop_ui`) — the
// same description the grid projector (`ui_grid.mojo`) lays out in cells.
// Edits and button presses go back as `set` / `act` events
// (`tk_desktop_ui_event`), which the core applies exactly as it applies the
// grid's. The views are rebuilt only when the tree's *shape* changes (node
// kinds, keys, options); otherwise values update in place, so a field being
// typed in keeps its focus and cursor.

final class DeclarativeController: NSObject, NSTextFieldDelegate, NSTableViewDataSource,
                                   NSTableViewDelegate, NSTabViewDelegate, NSWindowDelegate {
    let name: String
    private weak var view: CellView?
    private let panel: NSWindow
    /// A window of its own (Settings) rather than a sheet: titled in its
    /// title bar, closed with its close button.
    private let asWindow: Bool
    private var cancelKey = ""
    private let titleLabel = NSTextField(labelWithString: "")
    private let host = NSView()
    private var shape = ""
    private var views: [String: NSView] = [:]
    private var tables: [ObjectIdentifier: (key: String, node: [String: Any])] = [:]
    private var lists: [String: DeclarativeList] = [:]
    /// The list a search field (`NAV`) drives: the first that isn't code.
    private var navList: DeclarativeList?
    private var navKeys: Set<String> = []
    private var large = false
    private var parentSize: NSSize?
    private var dismissed = false
    private var lastTree: [String: Any] = [:]
    var onAction: ((Int32) -> Void)?
    /// Embedded in a tool pane (`PaneUIHost`): the views go in `host`,
    /// which the pane places, and the events to `onEvents`.
    private let embedded: Bool
    private let onEvents: (([[Any]]) -> Void)?


    var window: NSWindow { panel }

    init(name: String, view: CellView, asWindow: Bool = false,
         embedIn: NSView? = nil, onEvents: (([[Any]]) -> Void)? = nil) {
        self.name = name
        self.view = view
        self.asWindow = asWindow
        self.embedded = embedIn != nil
        self.onEvents = onEvents
        panel = asWindow
            ? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 240),
                       styleMask: [.titled, .closable], backing: .buffered, defer: true)
            : NSPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 240),
                      styleMask: [.titled], backing: .buffered, defer: true)
        super.init()
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        if let into = embedIn {
            host.frame = into.bounds
            host.autoresizingMask = [.width, .height]
            into.addSubview(host)
            return
        }
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let content = NSView()
        for v in [titleLabel, host] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
                v.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            ])
        }
        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            host.topAnchor.constraint(equalTo: asWindow ? content.topAnchor : titleLabel.bottomAnchor,
                                      constant: asWindow ? 16 : 12),
            host.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])
        titleLabel.isHidden = asWindow
        panel.contentView = content
    }

    func present(in window: NSWindow) {
        parentSize = window.contentLayoutRect.size
        fitPanel()
        window.beginSheet(panel, completionHandler: nil)
    }

    func show() {
        fitPanel()
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }

    /// The close button runs the dialog's cancel action; the core then
    /// drops it and `dismiss` follows.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if !cancelKey.isEmpty { act(cancelKey) }
        return false
    }

    private func fitPanel() {
        panel.contentView?.layoutSubtreeIfNeeded()
        let fit = panel.contentView?.fittingSize ?? NSSize(width: 480, height: 240)
        if large, let room = parentSize {
            // A picker: most of the window, its list taking the height, and
            // the user can make it bigger or smaller (down to what fits).
            panel.styleMask.insert(.resizable)
            panel.contentMinSize = fit
            panel.setContentSize(NSSize(width: max(fit.width, floor(room.width * 0.8)),
                                        height: max(fit.height, floor(room.height * 0.85))))
            return
        }
        panel.setContentSize(NSSize(width: max(420, fit.width), height: fit.height))
    }

    func dismiss() {
        guard !dismissed else { return }
        dismissed = true
        if asWindow { panel.orderOut(nil) } else { panel.sheetParent?.endSheet(panel) }
    }

    // MARK: events

    private func send(_ events: [[Any]]) {
        if let f = onEvents { f(events); return }
        guard let handle = view?.handle, handle != 0 else { return }
        onAction?(sendUIEvents(handle, name, events))
        view?.redraw()
    }

    private func set(_ key: String, _ value: String) { send([[false, key, value]]) }
    private func act(_ key: String) { send([[true, key, ""]]) }

    // MARK: tree → views


    /// Adopt a tree: rebuild on a new shape, else update in place.
    func update(_ tree: [String: Any]) -> Bool {
        if NSDictionary(dictionary: tree).isEqual(to: lastTree) { return false }
        lastTree = tree
        titleLabel.stringValue = tree["text"] as? String ?? ""
        panel.title = titleLabel.stringValue
        cancelKey = tree["key"] as? String ?? ""
        large = has(tree, UIFlag.LARGE)
        let body = (tree["kids"] as? [[String: Any]])?.first ?? [:]
        let sh = uiTreeShape(body)
        if sh != shape {
            shape = sh
            views = [:]
            tables = [:]
            lists = [:]
            navList = nil
            navKeys = []
            for sub in host.subviews { sub.removeFromSuperview() }
            let v = build(body, path: "0")
            v.translatesAutoresizingMaskIntoConstraints = false
            host.addSubview(v)
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                v.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                v.topAnchor.constraint(equalTo: host.topAnchor),
                v.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            ])
            if !dismissed, panel.sheetParent != nil || (asWindow && panel.isVisible) { fitPanel() }
        }
        apply(body, path: "0")
        return true
    }

    private func has(_ n: [String: Any], _ bit: Int) -> Bool { (n["f"] as? Int ?? 0) & bit != 0 }

    private func build(_ n: [String: Any], path: String) -> NSView {
        let kids = n["kids"] as? [[String: Any]] ?? []
        let key = n["key"] as? String ?? ""
        var out: NSView
        var bound: NSView? = nil   // what `apply` updates, when not `out`
        switch n["k"] as? String ?? "" {
        case "vstack":
            let st = NSStackView(views: kids.enumerated().map { build($1, path: "\(path).\($0)") })
            st.orientation = .vertical
            st.alignment = .leading
            st.spacing = (n["n"] as? Int ?? 0) > 0 ? 14 : 4
            for v in st.arrangedSubviews {
                v.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true
            }
            // The grid's rule for spare height: the spacers take it, else
            // the last table / tabs / list. Without priorities to break the
            // tie, Auto Layout hands it to whichever pane it likes. A scroll
            // view has no intrinsic height, so hugging can't say it: the
            // others are held at their minimum height instead, weakly
            // (below the window's own size priorities).
            let kinds = kids.map { $0["k"] as? String ?? "" }
            let taker = kinds.contains("spacer") ? nil
                : kinds.lastIndex { ["table", "tabs", "list"].contains($0) }
            for (kidIndex, v) in st.arrangedSubviews.enumerated()
            where kidIndex != taker && ["table", "tabs", "list"].contains(kinds[kidIndex]) {
                let hold = v.heightAnchor.constraint(equalToConstant: v.fittingSize.height)
                hold.priority = NSLayoutConstraint.Priority(490)
                hold.isActive = true
            }
            out = st
        case "hstack":
            var subs = kids.enumerated().map { build($1, path: "\(path).\($0)") }
            let center = has(n, UIFlag.CENTER)
            if center { subs = [NSView()] + subs + [NSView()] }
            let st = NSStackView(views: subs)
            st.orientation = .horizontal
            st.spacing = 8
            if center { subs.first!.widthAnchor.constraint(equalTo: subs.last!.widthAnchor).isActive = true }
            out = st
        case "form", "row":
            let rows = (n["k"] as? String) == "row" ? [n] : kids
            let grid = NSGridView(views: rows.enumerated().map { (rowIndex, r) -> [NSView] in
                let text = r["text"] as? String ?? ""
                let label = NSTextField(labelWithString: text.isEmpty ? "" : text + ":")
                label.alignment = .right
                views["\(path).\(rowIndex).label"] = label
                let c = build((r["kids"] as? [[String: Any]])?.first ?? [:], path: "\(path).\(rowIndex).0")
                return [label, c]
            })
            grid.rowSpacing = 8
            grid.columnSpacing = 8
            grid.rowAlignment = .firstBaseline
            grid.column(at: 0).xPlacement = .trailing
            // A stacked control (a field over its hint) takes the column's
            // width like a lone field does.
            for (rowIndex, r) in rows.enumerated()
            where ((r["kids"] as? [[String: Any]])?.first?["k"] as? String) == "vstack" {
                grid.cell(atColumnIndex: 1, rowIndex: rowIndex).xPlacement = .fill
            }
            out = grid
        case "tabs":
            // The pages sit in a borderless-tabs NSTabView under a segmented
            // control: NSTabView's own tab bar is drawn with the sheet's
            // vibrancy material and came out black on black in a sheet.
            // NSTabView doesn't size itself to its pages either: pin each
            // page into its item's view and fit the tab view to the largest.
            let tv = NSTabView()
            tv.tabViewType = .noTabsBezelBorder
            var labels: [String] = []
            var fit = NSSize.zero
            for (pageIndex, page) in kids.enumerated() {
                let item = NSTabViewItem(identifier: "\(pageIndex)")
                item.label = page["text"] as? String ?? ""
                labels.append(item.label)
                let pageView = build(page, path: "\(path).\(pageIndex)")
                pageView.translatesAutoresizingMaskIntoConstraints = false
                let holder = NSView()
                holder.addSubview(pageView)
                NSLayoutConstraint.activate([
                    pageView.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 16),
                    pageView.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: -16),
                    pageView.topAnchor.constraint(equalTo: holder.topAnchor, constant: 22),
                ])
                let size = pageView.fittingSize
                fit = NSSize(width: max(fit.width, size.width), height: max(fit.height, size.height))
                item.view = holder
                tv.addTabViewItem(item)
            }
            tv.widthAnchor.constraint(greaterThanOrEqualToConstant: fit.width + 32 + 16).isActive = true
            tv.heightAnchor.constraint(greaterThanOrEqualToConstant: fit.height + 22 + 20).isActive = true
            tv.delegate = self
            tv.identifier = NSUserInterfaceItemIdentifier(key)
            let seg = NSSegmentedControl(labels: labels, trackingMode: .selectOne,
                                         target: self, action: #selector(segmentChanged(_:)))
            seg.identifier = NSUserInterfaceItemIdentifier(key)
            seg.selectedSegment = 0
            let box = NSView()
            for v in [tv, seg] as [NSView] {
                v.translatesAutoresizingMaskIntoConstraints = false
                box.addSubview(v)
            }
            NSLayoutConstraint.activate([
                seg.topAnchor.constraint(equalTo: box.topAnchor),
                seg.centerXAnchor.constraint(equalTo: box.centerXAnchor),
                tv.topAnchor.constraint(equalTo: seg.centerYAnchor),
                tv.leadingAnchor.constraint(equalTo: box.leadingAnchor),
                tv.trailingAnchor.constraint(equalTo: box.trailingAnchor),
                tv.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            ])
            views[path + ".seg"] = seg
            bound = tv
            out = box
        case "label":
            out = NSTextField(wrappingLabelWithString: n["text"] as? String ?? "")
        case "list":
            let l = DeclarativeList(n, code: has(n, UIFlag.CODE), multi: has(n, UIFlag.MULTI),
                                    embedded: embedded)
            l.set = { [weak self] k, v in self?.set(k, v) }
            l.act = { [weak self] k in self?.act(k) }
            if embedded, let t = l.table as? PaneTable {
                t.forward = { [weak v = self.view] e in v?.keyDown(with: e) }
            }
            lists[path] = l
            if navList == nil && !l.code { navList = l }
            out = l.scroll
        case "text":
            let f = NSTextField(string: n["value"] as? String ?? "")
            f.placeholderString = n["ph"] as? String
            f.delegate = self
            f.identifier = NSUserInterfaceItemIdentifier(key)
            if has(n, UIFlag.NAV) {
                navKeys.insert(key)
                f.font = .systemFont(ofSize: 15)
            }
            if let chars = n["n"] as? Int, chars > 0 {
                f.widthAnchor.constraint(equalToConstant: CGFloat(chars) * 9 + 24).isActive = true
            } else {
                f.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
            }
            out = f
            if has(n, UIFlag.BROWSE) {
                let button = NSButton(title: "Browse…", target: self, action: #selector(browse(_:)))
                button.identifier = NSUserInterfaceItemIdentifier(key)
                let row = NSStackView(views: [f, button])
                row.orientation = .horizontal
                row.spacing = 8
                views[path + ".browse"] = button
                bound = f
                out = row
            }
        case "check":
            let b = NSButton(checkboxWithTitle: n["text"] as? String ?? "", target: self,
                             action: #selector(checkChanged(_:)))
            b.identifier = NSUserInterfaceItemIdentifier(key)
            out = b
        case "choice":
            let p = NSPopUpButton()
            p.addItems(withTitles: n["opts"] as? [String] ?? [])
            p.target = self
            p.action = #selector(choiceChanged(_:))
            p.identifier = NSUserInterfaceItemIdentifier(key)
            out = p
        case "table":
            let t = NSTableView()
            for (columnIndex, title) in (n["opts"] as? [String] ?? []).enumerated() {
                let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("\(columnIndex)"))
                column.title = title
                if columnIndex == 0 && has(n, UIFlag.CHECKABLE) {
                    column.width = 24
                    column.minWidth = 24
                    column.maxWidth = 24
                }
                t.addTableColumn(column)
            }
            t.usesAlternatingRowBackgroundColors = true
            // Leading columns fit their text (``fitColumns``); the last
            // takes what's left, like the grid projector.
            t.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
            t.dataSource = self
            t.delegate = self
            t.target = self
            t.doubleAction = #selector(tableActivated(_:))
            let scrollView = NSScrollView()
            scrollView.documentView = t
            scrollView.hasVerticalScroller = true
            scrollView.borderType = .bezelBorder
            let rows = max(n["h"] as? Int ?? 6, 3)
            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: CGFloat(rows) * 22 + 24).isActive = true
            scrollView.widthAnchor.constraint(greaterThanOrEqualToConstant: 360).isActive = true
            tables[ObjectIdentifier(t)] = (key, n)
            views[path + ".table"] = t
            fitColumns(t, n)
            out = scrollView
        case "button":
            let b = NSButton(title: n["text"] as? String ?? "", target: self, action: #selector(buttonPressed(_:)))
            b.identifier = NSUserInterfaceItemIdentifier(key)
            if has(n, UIFlag.DEFAULT) { b.keyEquivalent = "\r" }
            if has(n, UIFlag.CANCEL) { b.keyEquivalent = "\u{1b}" }
            if has(n, UIFlag.DESTRUCTIVE) { b.hasDestructiveAction = true }
            out = b
        case "separator":
            let b = NSBox()
            b.boxType = .separator
            out = b
        case "preview":
            let p = CodePreview()
            p.heightAnchor.constraint(equalToConstant: 150).isActive = true
            p.widthAnchor.constraint(greaterThanOrEqualToConstant: 420).isActive = true
            out = p
        case "dock_preview":
            let p = DockPreview(platinum: false)
            p.heightAnchor.constraint(equalToConstant: 130).isActive = true
            p.widthAnchor.constraint(equalToConstant: 200).isActive = true
            out = p
        default:
            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .vertical)
            out = spacer
        }
        views[path] = bound ?? out
        return out
    }

    /// Push the tree's current values into the existing views.
    private func apply(_ n: [String: Any], path: String) {
        let kids = n["kids"] as? [[String: Any]] ?? []
        let enabled = !has(n, UIFlag.DISABLED)
        let v = views[path]
        switch n["k"] as? String ?? "" {
        case "label":
            if let l = v as? NSTextField {
                l.stringValue = n["text"] as? String ?? ""
                // Empty, it takes no room (a stack detaches hidden views).
                l.isHidden = l.stringValue.isEmpty
                l.textColor = has(n, UIFlag.SECONDARY) ? .secondaryLabelColor
                    : has(n, UIFlag.HEADING) ? .systemRed : .labelColor
                l.font = .systemFont(ofSize: 13, weight: has(n, UIFlag.HEADING) ? .semibold : .regular)
            }
        case "text":
            if let f = v as? NSTextField {
                // Never overwrite the field being typed in.
                if f.currentEditor() == nil { f.stringValue = n["value"] as? String ?? "" }
                f.isEnabled = enabled
                (views[path + ".browse"] as? NSButton)?.isEnabled = enabled
            }
        case "check":
            if let b = v as? NSButton { b.state = (n["n"] as? Int ?? 0) != 0 ? .on : .off; b.isEnabled = enabled }
        case "choice":
            if let p = v as? NSPopUpButton { p.selectItem(at: n["n"] as? Int ?? 0); p.isEnabled = enabled }
        case "button":
            if let b = v as? NSButton { b.title = n["text"] as? String ?? ""; b.isEnabled = enabled }
        case "dock_preview":
            if let p = v as? DockPreview { p.order = n["value"] as? String ?? "" }
        case "preview":
            if let p = v as? CodePreview {
                let palette = themePalette(view?.handle ?? 0)
                p.render(palette: palette, font: CodePreview.font(
                    label: n["text"] as? String ?? "", size: n["n"] as? Int ?? 0,
                    builtins: n["opts"] as? [String] ?? []))
            }
        case "tabs":
            if let tv = v as? NSTabView, let current = tv.selectedTabViewItem {
                let selected = n["n"] as? Int ?? 0
                if selected < tv.numberOfTabViewItems && tv.indexOfTabViewItem(current) != selected {
                    tv.selectTabViewItem(at: selected)
                }
                (views[path + ".seg"] as? NSSegmentedControl)?.selectedSegment = selected
            }
        case "list":
            if let l = lists[path] {
                let palette = themePalette(view?.handle ?? 0)
                l.apply(n, palette: palette)
            }
        case "table":
            if let table = views[path + ".table"] as? NSTableView {
                tables[ObjectIdentifier(table)] = (n["key"] as? String ?? "", n)
                table.reloadData()
                fitColumns(table, n)
                let selected = n["n"] as? Int ?? 0   // the tree leaves out a 0
                if selected >= 0 && selected < table.numberOfRows {
                    table.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
                }
            }
        case "form", "row":
            let rows = (n["k"] as? String) == "row" ? [n] : kids
            for (rowIndex, r) in rows.enumerated() {
                let control = (r["kids"] as? [[String: Any]])?.first ?? [:]
                if let l = views["\(path).\(rowIndex).label"] as? NSTextField {
                    l.textColor = has(control, UIFlag.DISABLED) ? .tertiaryLabelColor : .labelColor
                }
                apply(control, path: "\(path).\(rowIndex).0")
            }
            return
        default:
            break
        }
        for (kidIndex, c) in kids.enumerated() { apply(c, path: "\(path).\(kidIndex)") }
    }

    // MARK: control actions

    func controlTextDidChange(_ obj: Notification) {
        guard let f = obj.object as? NSTextField, let key = f.identifier?.rawValue else { return }
        set(key, f.stringValue)
    }

    /// A search field's arrows move its list (typing stays in the field).
    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        guard let key = control.identifier?.rawValue, navKeys.contains(key), let l = navList else { return false }
        switch sel {
        case #selector(NSResponder.moveUp(_:)): l.move(-1, extend: false)
        case #selector(NSResponder.moveDown(_:)): l.move(1, extend: false)
        case #selector(NSResponder.moveUpAndModifySelection(_:)): l.move(-1, extend: true)
        case #selector(NSResponder.moveDownAndModifySelection(_:)): l.move(1, extend: true)
        case #selector(NSResponder.pageUp(_:)), #selector(NSResponder.scrollPageUp(_:)): l.move(-l.page, extend: false)
        case #selector(NSResponder.pageDown(_:)), #selector(NSResponder.scrollPageDown(_:)): l.move(l.page, extend: false)
        default: return false
        }
        return true
    }

    @objc private func checkChanged(_ button: NSButton) {
        guard let key = button.identifier?.rawValue else { return }
        set(key, button.state == .on ? "1" : "0")
    }

    @objc private func choiceChanged(_ p: NSPopUpButton) {
        guard let key = p.identifier?.rawValue else { return }
        set(key, "\(p.indexOfSelectedItem)")
    }

    @objc private func buttonPressed(_ button: NSButton) {
        guard let key = button.identifier?.rawValue else { return }
        panel.makeFirstResponder(nil)   // commit a field mid-edit first
        act(key)
    }

    @objc private func browse(_ button: NSButton) {
        guard let key = button.identifier?.rawValue else { return }
        panel.makeFirstResponder(nil)
        let p = NSOpenPanel()
        p.canChooseFiles = true
        p.canChooseDirectories = false
        p.beginSheetModal(for: panel) { [weak self] r in
            if r == .OK, let url = p.url { self?.set(key, url.path) }
        }
    }

    @objc private func segmentChanged(_ seg: NSSegmentedControl) {
        guard let key = seg.identifier?.rawValue else { return }
        set(key, "\(seg.selectedSegment)")
    }

    func tabView(_ tabView: NSTabView, didSelect item: NSTabViewItem?) {
        guard let key = tabView.identifier?.rawValue, let item = item else { return }
        set(key, "\(tabView.indexOfTabViewItem(item))")
    }

    // MARK: tables

    func numberOfRows(in tableView: NSTableView) -> Int {
        (tables[ObjectIdentifier(tableView)]?.node["rows"] as? [[String]])?.count ?? 0
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let entry = tables[ObjectIdentifier(tableView)],
              let rows = entry.node["rows"] as? [[String]], row < rows.count else { return nil }
        let col = Int(tableColumn?.identifier.rawValue ?? "0") ?? 0
        let cell = col < rows[row].count ? rows[row][col] : ""
        if col == 0 && has(entry.node, UIFlag.CHECKABLE) {
            let button = NSButton(checkboxWithTitle: "", target: self, action: #selector(rowToggled(_:)))
            button.state = cell == "1" ? .on : .off
            button.tag = row
            return button
        }
        let label = NSTextField(labelWithString: cell)
        label.lineBreakMode = .byTruncatingMiddle
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let table = notification.object as? NSTableView, let entry = tables[ObjectIdentifier(table)],
              table.selectedRow >= 0, table.selectedRow != (entry.node["n"] as? Int ?? 0) else { return }
        set(entry.key, "\(table.selectedRow)")
    }

    /// Size every column but the last to its widest cell (title included),
    /// so short columns like a name or a kind aren't elided while a long
    /// last column has room to spare.
    private func fitColumns(_ table: NSTableView, _ n: [String: Any]) {
        let cols = table.tableColumns
        guard cols.count > 1 else { return }
        let rows = n["rows"] as? [[String]] ?? []
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let header = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        for columnIndex in 0..<(cols.count - 1) where cols[columnIndex].maxWidth != cols[columnIndex].minWidth {
            var w = (cols[columnIndex].title as NSString).size(withAttributes: [.font: header]).width
            for r in rows where columnIndex < r.count {
                w = max(w, (r[columnIndex] as NSString).size(withAttributes: [.font: font]).width)
            }
            let fit = min(ceil(w) + 16, 360)
            if abs(cols[columnIndex].width - fit) > 0.5 { cols[columnIndex].width = fit }
        }
    }

    @objc private func tableActivated(_ table: NSTableView) {
        guard let entry = tables[ObjectIdentifier(table)], let action = entry.node["value"] as? String,
              !action.isEmpty else { return }
        act(action)
    }

    @objc private func rowToggled(_ button: NSButton) { act("toggle:\(button.tag)") }
}


/// A `UI_MULTI` list's selection value, as `ui_list_selection` in
/// `ui_tree.mojo` writes it: `row`, the range `anchor:row`, or — when the
/// selection isn't that range (a Cmd-click) — `anchor:row:r,r,…`.
enum ListSelection {
    static func parse(_ text: String) -> (anchor: Int, row: Int, rows: [Int]) {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        let anchor = Int(parts.first ?? "") ?? -1
        let row = parts.count > 1 ? Int(parts[1]) ?? -1 : anchor
        if parts.count > 2 {
            return (anchor, row, parts[2].split(separator: ",").compactMap { Int($0) }.sorted())
        }
        guard row >= 0 else { return (anchor, row, []) }
        let a = anchor < 0 ? row : anchor
        return (anchor, row, Array(min(a, row)...max(a, row)))
    }

    static func encode(anchor: Int, row: Int, rows: [Int]) -> String {
        let sorted = rows.sorted()
        let lo = anchor >= 0 ? min(anchor, row) : row, hi = anchor >= 0 ? max(anchor, row) : row
        if row >= 0, sorted == Array(lo...hi) {
            return anchor < 0 || anchor == row ? "\(row)" : "\(anchor):\(row)"
        }
        return "\(anchor):\(row):" + sorted.map(String.init).joined(separator: ",")
    }
}

/// A tool pane's embedded table: it keeps the keys that move the
/// selection and hands the rest (Return, Delete, Space, letters) to the
/// core, where the pane has its own keys — the grid's routing.
final class PaneTable: NSTableView {
    var forward: ((NSEvent) -> Void)?
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 115, 116, 119, 121, 123, 124, 125, 126: super.keyDown(with: event)
        default:
            if let f = forward, !event.modifierFlags.contains(.command) { f(event) } else { super.keyDown(with: event) }
        }
    }
}

/// A `UI_LIST` in the macOS look: a table over the window of rows the core
/// sends (`first` …), reporting where its view is (`<key>@top`) so the next
/// window covers it. Cells are a primary text (with the core's colored
/// spans) over a detail; a code view is monospace on the editor colors,
/// with its marked line revealed at the golden ratio.
final class DeclarativeList: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let code: Bool
    let multi: Bool
    let table: NSTableView
    let scroll = NSScrollView()
    var set: ((String, String) -> Void)?
    var act: ((String) -> Void)?
    private var key = ""
    private var count = 0, first = 0
    private var rows: [[String]] = []
    private var spans: [Int: [[Int]]] = [:]
    private var activate = ""
    private var selection = ""
    private var mark = Int.min
    private var reportedTop = -1
    private var syncing = false
    private var palette: [UInt32] = []
    private static let mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    /// A single click runs the action too (`UIFlag.CLICK`).
    private var clickActs = false

    /// `embedded`: the body of a tool pane, which sizes it: no minimum
    /// size and no bezel of its own.
    init(_ n: [String: Any], code: Bool, multi: Bool, embedded: Bool = false) {
        self.code = code
        self.multi = multi
        table = embedded ? PaneTable() : NSTableView()
        super.init()
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("0")))
        if !code { table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("1"))) }
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.headerView = nil
        table.style = .plain
        table.rowHeight = code ? 16 : 20
        if code {
            table.selectionHighlightStyle = .none
            table.intercellSpacing = .zero
        }
        table.allowsMultipleSelection = multi
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(activated)
        table.action = #selector(clicked)
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        if embedded {
            scroll.borderType = .noBorder
            scroll.autohidesScrollers = true
            table.style = .fullWidth
        } else {
            scroll.borderType = .bezelBorder
            let h = CGFloat(max(n["h"] as? Int ?? 8, 3)) * table.rowHeight + 4
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: h).isActive = true
            scroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 520).isActive = true
        }
        scroll.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                                               name: NSView.boundsDidChangeNotification,
                                               object: scroll.contentView)
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(layoutColumns),
                                               name: NSView.frameDidChangeNotification,
                                               object: scroll.contentView)
    }

    private static let font = NSFont.systemFont(ofSize: 13)
    /// The widest primary text in the rows sent.
    private var primaryW: CGFloat = 0

    /// Two columns, as in every look (`ListColumns`).
    @objc private func layoutColumns() {
        guard !code, table.tableColumns.count == 2 else { return }
        let body = scroll.contentView.bounds.width
        let gap = table.intercellSpacing.width
        let w0 = ListColumns.detailX(primary: primaryW + 6, body: body, inset: 0, gap: gap) - gap
        table.tableColumns[0].width = w0
        table.tableColumns[1].width = max(40, body - w0 - gap)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    var page: Int { max(1, Int(scroll.contentView.bounds.height / table.rowHeight) - 1) }

    private func ends(_ selected: String) -> (anchor: Int, row: Int) {
        let p = ListSelection.parse(selected)
        return (p.anchor < 0 ? p.row : p.anchor, p.row)
    }

    func apply(_ n: [String: Any], palette pal: [UInt32]) {
        key = n["key"] as? String ?? ""
        palette = pal
        count = n["count"] as? Int ?? 0
        first = n["first"] as? Int ?? 0
        rows = n["rows"] as? [[String]] ?? []
        spans = [:]
        for span in n["spans"] as? [[Int]] ?? [] where span.count == 6 { spans[span[0], default: []].append(span) }
        activate = n["value"] as? String ?? ""
        clickActs = ((n["f"] as? Int ?? 0) & UIFlag.CLICK) != 0
        if !code {
            primaryW = rows.map { NSString(string: $0.first ?? "").size(withAttributes: [.font: Self.font]).width }
                .max() ?? 0
            layoutColumns()
        }
        syncing = true
        defer { syncing = false }
        table.reloadData()
        if code {
            if pal.count > 17 { table.backgroundColor = .rgb(Int(pal[16])) }
            let m = n["n"] as? Int ?? 0
            if m != mark {
                mark = m
                let y = max(0, CGFloat(m) * table.rowHeight - scroll.contentView.bounds.height * 0.38)
                scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            return
        }
        let selected = n["text"] as? String ?? ""
        let row = ends(selected).row
        if selected != selection || table.selectedRow != row {
            selection = selected
            if row >= 0 && row < count {
                let rows = multi ? ListSelection.parse(selected).rows.filter { $0 < count }
                    : [row]
                table.selectRowIndexes(IndexSet(rows), byExtendingSelection: false)
                table.scrollRowToVisible(row)
            } else {
                table.deselectAll(nil)
            }
        }
    }

    /// Move the selection by `delta` (a search field's arrows).
    func move(_ delta: Int, extend: Bool) {
        guard count > 0 else { return }
        let (anchor, row) = ends(selection)
        let next = max(0, min(count - 1, (row < 0 ? (delta > 0 ? -1 : count) : row) + delta))
        let a = extend && multi ? (anchor < 0 ? next : anchor) : next
        selection = a == next ? "\(next)" : "\(a):\(next)"
        syncing = true
        table.selectRowIndexes(IndexSet(integersIn: min(a, next)...max(a, next)), byExtendingSelection: false)
        table.scrollRowToVisible(next)
        syncing = false
        set?(key, selection)
    }

    @objc private func scrolled() {
        let top = table.rows(in: scroll.contentView.bounds).location
        guard top != reportedTop else { return }
        reportedTop = top
        set?(key + "@top", "\(top)")
    }

    @objc private func activated() {
        guard table.clickedRow >= 0, !activate.isEmpty else { return }
        act?(activate)
    }

    @objc private func clicked() {
        guard clickActs, table.clickedRow >= 0, !activate.isEmpty,
              NSApp.currentEvent?.clickCount ?? 1 < 2 else { return }
        act?(activate)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { count }

    private func color(_ v: Int) -> NSColor? {
        if v >= UITone.tag { return UITone.mac(v - UITone.tag) }
        if v >= 1 << 24 { return .rgb(v & 0xFFFFFF) }
        if v >= 0 && v < palette.count { return .rgb(Int(palette[v])) }
        return nil
    }

    /// `text` with the core's spans for (`row`, `col`): byte ranges.
    private func styled(_ text: String, row: Int, col: Int, font: NSFont, color fg: NSColor) -> NSAttributedString {
        let out = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: fg])
        let u = Array(text.utf8)
        for span in spans[row] ?? [] where span[1] == col {
            let a = min(max(span[2], 0), u.count), b = min(max(span[3], a), u.count)
            let pre = String(decoding: u[0..<a], as: UTF8.self).utf16.count
            let len = String(decoding: u[a..<b], as: UTF8.self).utf16.count
            guard len > 0 else { continue }
            let r = NSRange(location: pre, length: len)
            if let c = color(span[4]) { out.addAttribute(.foregroundColor, value: c, range: r) }
            if let c = color(span[5]) { out.addAttribute(.backgroundColor, value: c, range: r) }
        }
        return out
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let j = row - first
        let cells = j >= 0 && j < rows.count ? rows[j] : []
        let text = cells.first ?? ""
        if code {
            let id = NSUserInterfaceItemIdentifier("code")
            let l = (tableView.makeView(withIdentifier: id, owner: self) as? NSTextField) ?? {
                let label = NSTextField(labelWithString: "")
                label.identifier = id
                label.lineBreakMode = .byClipping
                return label
            }()
            let fg = palette.count > 17 ? NSColor.rgb(Int(palette[17])) : .labelColor
            // Tabs as four spaces: the spans are byte offsets of the raw
            // line, so the tabs are widened by a tab stop instead.
            let para = NSMutableParagraphStyle()
            para.defaultTabInterval = 4 * NSString(" ").size(withAttributes: [.font: Self.mono]).width
            para.tabStops = []
            let s = NSMutableAttributedString(attributedString: styled(text, row: row, col: 0,
                                                                       font: Self.mono, color: fg))
            s.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: s.length))
            l.attributedStringValue = s
            l.drawsBackground = row == mark
            l.backgroundColor = NSColor.findHighlightColor.withAlphaComponent(0.35)
            return l
        }
        let col = tableColumn?.identifier.rawValue == "1" ? 1 : 0
        let id = NSUserInterfaceItemIdentifier("cell\(col)")
        let l = (tableView.makeView(withIdentifier: id, owner: self) as? NSTextField) ?? {
            let label = NSTextField(labelWithString: "")
            label.identifier = id
            label.lineBreakMode = col == 0 ? .byTruncatingTail : .byTruncatingMiddle
            return label
        }()
        let value = col < cells.count ? cells[col] : ""
        l.attributedStringValue = styled(value, row: row, col: col, font: Self.font,
                                         color: col == 0 ? .labelColor : .secondaryLabelColor)
        return l
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !syncing, !code else { return }
        let index = table.selectedRowIndexes
        guard let lo = index.first, let hi = index.last else { return }
        let row = table.selectedRow
        // A Shift range grows from where it was anchored; failing that,
        // from its far end.
        let previous = ends(selection).anchor
        let anchor = index.contains(previous) ? previous : (row == lo ? hi : lo)
        selection = multi ? ListSelection.encode(anchor: anchor, row: row, rows: Array(index)) : "\(row)"
        set?(key, selection)
    }
}


// MARK: - Mac OS 9 ("Platinum") look
//
// View ▸ Mac OS 9-style UI. The host draws the declarative dialogs and the
// confirm alerts itself, in pixels, from the same data the AppKit projector
// uses (`tk_desktop_ui`, `tk_desktop_native_dialog`). No AppKit control is
// involved but the text fields' editors. The menus stay the system menu bar,
// and the workspace stays the classic grid.
// Full details in docs/platinum-ui.md.

/// A projected declarative dialog: the AppKit sheet (`DeclarativeController`)
/// or the Platinum window (`PlatinumDialog`).
protocol DeclarativeSurface: AnyObject {
    var name: String { get }
    var look: String { get }
    var window: NSWindow { get }
    /// Runs the host action an event answered with (a picker opening a
    /// project in a new window).
    var onAction: ((Int32) -> Void)? { get set }
    func update(_ tree: [String: Any]) -> Bool
    func present(in window: NSWindow)
    func show()
    func dismiss()
}

extension DeclarativeController: DeclarativeSurface {
    var look: String { "macos" }
}

enum Platinum {
    /// A Platinum alert's tree: the `icon` (none when nil) beside a column
    /// of `message`, the `extra` controls under it and the right-aligned
    /// `buttons`; Esc answers `cancelKey`.
    static func alertTree(icon: String?, message: String, extra: [[String: Any]] = [],
                          buttons: [[String: Any]], cancelKey: String) -> [String: Any] {
        let kids: [[String: Any]] = [["k": "label", "text": message]] + extra
            + [["k": "hstack", "n": 1, "f": RIGHT, "kids": buttons]]
        let column: [String: Any] = ["k": "vstack", "n": 1, "kids": kids]
        let body: [String: Any] = icon.map {
            ["k": "hstack", "n": 1, "kids": [["k": "icon", "text": $0], column]]
        } ?? column
        return ["k": "dialog", "text": "", "key": cancelKey, "kids": [body]]
    }

    /// A `PlatinumDialog` event handler for an alert: field edits collect
    /// in a map of values by key (starting from `initial`), and the first
    /// button press hands its key and the values to `answer`.
    static func alertEvents(_ initial: [String: String] = [:],
                            _ answer: @escaping (String, [String: String]) -> Void) -> ([[Any]]) -> Void {
        var values = initial
        return { events in
            for e in events {
                let key = e.count > 1 ? e[1] as? String ?? "" : ""
                guard e.first as? Bool ?? false else {
                    values[key] = e.count > 2 ? e[2] as? String ?? "" : ""
                    continue
                }
                answer(key, values)
                return
            }
        }
    }


    static func gray(_ v: Int) -> NSColor { NSColor(srgbRed: CGFloat(v) / 255, green: CGFloat(v) / 255,
                                                    blue: CGFloat(v) / 255, alpha: 1) }
    /// The dialog and window background; E3, as in Apple's own figures.
    static let face = gray(0xE3)
    static let light = NSColor.white
    static let mid = gray(0xBB)
    static let shadow = gray(0x88)
    static let dark = gray(0x55)
    static let black = NSColor.black
    static let disabled = gray(0x99)
    /// Menu highlight, and the selected tab's / focused field's ring.
    static let accent = NSColor(srgbRed: 0x33 / 255.0, green: 0x33 / 255.0, blue: 0x99 / 255.0, alpha: 1)
    static let lavender = NSColor(srgbRed: 0xCC / 255.0, green: 0xCC / 255.0, blue: 1, alpha: 1)
    static let lavenderDark = NSColor(srgbRed: 0x88 / 255.0, green: 0x88 / 255.0, blue: 0xCC / 255.0, alpha: 1)
    /// A window frame's gray (its border and title bar), darker than the
    /// content's `face`, and the frame's shadows: the Mac OS 8 Human
    /// Interface Guidelines' window figures (3-2, 3-9).
    static let frameFace = gray(0xCC)
    static let frameShadow = gray(0x99)
    /// The dark row of a title bar's pinstripes.
    static let stripeDark = gray(0x77)
    /// The keyboard focus ring round a field or a list (HIG 3-11, 2-25).
    static let focus = NSColor.rgb(0x6666CC)

    /// The system font. Silom's Latin glyphs are Chicago's, drawn on a
    /// 12-pixels-per-em grid, so at 12pt every stem lands on a whole point.
    static let system = NSFont(name: "Silom", size: 12) ?? .boldSystemFont(ofSize: 12)
    /// The application font: text fields, list rows, hints. Geneva only at
    /// 12: its outlines aren't hinted for smaller sizes, and at 10 or 9 the
    /// spacing is uneven unantialiased however the advances are rounded.
    static let app = NSFont(name: "Geneva", size: 12) ?? .systemFont(ofSize: 12)

    // A ``UIFlag`` the host adds: the alert's right-aligned button row.
    static let RIGHT = 1 << 30

    static func fill(_ rect: NSRect, _ color: NSColor) { color.setFill(); NSBezierPath.fill(rect) }

    /// Whether `v`'s window is the active one. As on Mac OS 9, an inactive
    /// window's frame goes flat and its controls draw dimmed.
    static func active(_ view: NSView) -> Bool { view.window?.isKeyWindow ?? false }

    /// Calls `onChange` when `window` gains or loses key. The caller keeps
    /// the tokens and removes them when the window goes: a block observer
    /// isn't removed by `removeObserver(self)`.
    static func observeKeyState(of window: NSWindow, _ onChange: @escaping () -> Void) -> [NSObjectProtocol] {
        [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map {
            NotificationCenter.default.addObserver(forName: $0, object: window, queue: .main) { _ in onChange() }
        }
    }

    /// A window's key state changed: redraw everything in it in the new
    /// state (a `PNode` also restyles its AppKit fields).
    static func activeChanged(_ view: NSView) {
        view.needsDisplay = true
        (view as? PNode)?.activeChanged()
        for s in view.subviews { activeChanged(s) }
    }

    /// The 1-point Mac OS 9 drop shadow under a Platinum window.
    static func castShadow(under window: NSWindow) -> RetroShadow {
        RetroShadow(under: window, offset: { NSSize(width: 1, height: 1) }, color: NSColor(white: 0, alpha: 0.5))
    }

    /// A one-point bevel just inside `r`: `tl` along the top and left, `br`
    /// along the bottom and right (views are flipped: minY is the top).
    static func bevel(_ rect: NSRect, _ topLeft: NSColor, _ bottomRight: NSColor) {
        fill(NSRect(x: rect.minX, y: rect.minY, width: rect.width - 1, height: 1), topLeft)
        fill(NSRect(x: rect.minX, y: rect.minY, width: 1, height: rect.height - 1), topLeft)
        fill(NSRect(x: rect.minX + 1, y: rect.maxY - 1, width: rect.width - 1, height: 1), bottomRight)
        fill(NSRect(x: rect.maxX - 1, y: rect.minY + 1, width: 1, height: rect.height - 1), bottomRight)
    }

    /// A closed one-point frame just inside `r`. Not `bevel(r, c, c)`: a
    /// bevel leaves its top-right and bottom-left corner points to whatever
    /// is beneath (where its light and dark edges meet), which shows as a
    /// bright notch in a dark frame — a list well's corners.
    static func outline(_ rect: NSRect, _ color: NSColor) {
        fill(NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: 1), color)
        fill(NSRect(x: rect.minX, y: rect.maxY - 1, width: rect.width, height: 1), color)
        fill(NSRect(x: rect.minX, y: rect.minY, width: 1, height: rect.height), color)
        fill(NSRect(x: rect.maxX - 1, y: rect.minY, width: 1, height: rect.height), color)
    }

    /// A sunken well: the Platinum frame of a text field or a list, a
    /// bevel at `r`'s edge round a black line (HIG 2-25, 2-27).
    static func well(_ rect: NSRect, active: Bool = true) {
        bevel(rect, active ? shadow : face, active ? light : face)
        outline(rect.insetBy(dx: 1, dy: 1), active ? black : disabled)
    }

    /// An edit text field's or a list box's frame round its black line
    /// `r`: the sunken bevel outside it, or, while it has the keyboard, the
    /// focus ring — two points of lavender, the outer corners cut (HIG
    /// 3-11). Both reach two points past `r`.
    static func fieldFrame(_ rect: NSRect, focused: Bool, active: Bool) {
        if active && focused {
            let o = rect.insetBy(dx: -2, dy: -2)
            fill(NSRect(x: o.minX + 1, y: o.minY, width: o.width - 2, height: 2), focus)
            fill(NSRect(x: o.minX + 1, y: o.maxY - 2, width: o.width - 2, height: 2), focus)
            fill(NSRect(x: o.minX, y: o.minY + 1, width: 2, height: o.height - 2), focus)
            fill(NSRect(x: o.maxX - 2, y: o.minY + 1, width: 2, height: o.height - 2), focus)
        } else if active {
            bevel(rect.insetBy(dx: -1, dy: -1), shadow, light)
        }
        outline(rect, active ? black : disabled)
    }

    /// Kerning off: Silom's kerning pairs aren't whole pixels and throw the
    /// Chicago spacing off; without them every advance is a whole point.
    static func attrs(_ font: NSFont, _ color: NSColor) -> [NSAttributedString.Key: Any] {
        [.font: font, .foregroundColor: color, .kern: 0]
    }

    static func lineHeight(_ font: NSFont) -> CGFloat { ceil(font.ascender - font.descender) }

    private struct Run { let font: CTFont; let glyphs: [CGGlyph]; let xs: [CGFloat] }

    /// One line laid out the way a bitmap font sets it: CoreText picks the
    /// glyphs (and fallback fonts for ✓, ⌘ …), then every advance is
    /// rounded to a whole point. Geneva's outlines have fractional advances
    /// that, unantialiased, smear the spacing; whole points keep it even.
    ///
    /// Rounding the advances alone isn't enough for Geneva: its outlines
    /// sit at fractional offsets, and unantialiased a glyph covers fewer
    /// whole points than its advance suggests (K's arms lose their tips,
    /// leaving three blank points before an I but one after it). So a
    /// proportional font is spaced by its rasterized ink instead: each
    /// glyph's ink starts the font's own gap (its side bearings, rounded
    /// down, at least a point) after the last one's, the way the bitmap
    /// fonts were set. Monospace fonts keep their columns.
    private static func layout(_ text: String, _ font: NSFont) -> (runs: [Run], width: CGFloat) {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs(font, black)))
        var x: CGFloat = 0
        var out: [Run] = []
        var previous: (end: CGFloat, rsb: CGFloat)? = nil
        for case let run as CTRun in CTLineGetGlyphRuns(line) as NSArray {
            let n = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: n)
            var adv = [CGSize](repeating: .zero, count: n)
            CTRunGetGlyphs(run, CFRange(location: 0, length: n), &glyphs)
            CTRunGetAdvances(run, CFRange(location: 0, length: n), &adv)
            let runFont = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
            let fixed = CTFontGetSymbolicTraits(runFont).contains(.traitMonoSpace)
            var bounds = [CGRect](repeating: .zero, count: n)
            CTFontGetBoundingRectsForGlyphs(runFont, .horizontal, glyphs, &bounds, n)
            var xs: [CGFloat] = []
            for glyphIndex in 0..<n {
                let a = max(0, adv[glyphIndex].width.rounded())
                guard !fixed, let k = ink(runFont, glyphs[glyphIndex]) else {
                    xs.append(x)
                    x += a
                    previous = nil
                    continue
                }
                var origin = x
                if let p = previous {
                    origin = p.end + 1 + max(1, floor(p.rsb + bounds[glyphIndex].minX)) - CGFloat(k.lo)
                }
                xs.append(origin)
                previous = (origin + CGFloat(k.hi), adv[glyphIndex].width - bounds[glyphIndex].maxX)
                x = origin + a
            }
            out.append(Run(font: runFont, glyphs: glyphs, xs: xs))
        }
        return (out, x)
    }

    private static var inkCache: [String: (lo: Int, hi: Int)?] = [:]

    /// The point columns a glyph's ink covers when drawn unantialiased at a
    /// whole point (relative to it), or nil for a blank one. Measured once.
    private static func ink(_ f: CTFont, _ g: CGGlyph) -> (lo: Int, hi: Int)? {
        let key = "\(CTFontCopyPostScriptName(f))|\(CTFontGetSize(f))|\(g)"
        if let c = inkCache[key] { return c }
        let size = Int(ceil(CTFontGetSize(f))) * 4 + 16
        let pad = size / 4
        var result: (lo: Int, hi: Int)? = nil
        if let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size,
                               space: CGColorSpaceCreateDeviceGray(),
                               bitmapInfo: CGImageAlphaInfo.none.rawValue) {
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: size, height: size))
            context.setShouldAntialias(false)
            context.setFillColor(gray: 0, alpha: 1)
            var gg = g
            var p = CGPoint(x: pad, y: pad)
            CTFontDrawGlyphs(f, &gg, &p, 1, context)
            if let d = context.data?.assumingMemoryBound(to: UInt8.self) {
                var lo = Int.max, hi = Int.min
                for pixel in 0..<(size * size) where d[pixel] < 128 {
                    lo = min(lo, pixel % size)
                    hi = max(hi, pixel % size)
                }
                if lo != Int.max { result = (lo - pad, hi - pad) }
            }
        }
        inkCache[key] = result
        return result
    }

    static func width(_ text: String, _ font: NSFont = system) -> CGFloat { layout(text, font).width }

    /// `s` cut down with "…" to fit `w`.
    static func fitting(_ text: String, _ w: CGFloat, _ font: NSFont) -> String {
        if width(text, font) <= w { return text }
        let chars = Array(text)
        var lo = 0, hi = chars.count
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if width(String(chars[..<mid]) + "…", font) <= w { lo = mid } else { hi = mid - 1 }
        }
        return lo == 0 ? "" : String(chars[..<lo]) + "…"
    }

    /// Draw one line of text, unantialiased, from a whole-point origin;
    /// vertically centered in `r`, cut off with "…" past its right edge.
    /// Every Platinum view is flipped, which the text matrix undoes.
    static func text(_ text: String, in rect: NSRect, font: NSFont = system, color: NSColor = .black,
                     center: Bool = false) {
        guard let cgContext = NSGraphicsContext.current?.cgContext, rect.width > 0 else { return }
        let t = fitting(text, rect.width, font)
        let (runs, w) = layout(t, font)
        let x = center ? floor(rect.minX + (rect.width - w) / 2) : floor(rect.minX)
        let base = baseline(in: rect, font)
        cgContext.saveGState()
        cgContext.setShouldAntialias(false)
        // The text matrix maps the glyph positions too, so the baseline goes
        // in negated to come out at `base`.
        cgContext.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        cgContext.setFillColor(color.cgColor)
        for run in runs {
            CTFontDrawGlyphs(run.font, run.glyphs, run.xs.map { CGPoint(x: x + $0, y: -base) },
                             run.glyphs.count, cgContext)
        }
        cgContext.restoreGState()
    }

    /// Where `text` puts the baseline of a line centered in `r`.
    static func baseline(in rect: NSRect, _ font: NSFont = system) -> CGFloat {
        floor(rect.minY + (rect.height - lineHeight(font)) / 2) + ceil(font.ascender)
    }

    /// The blank points before a capital M's ink in the system font. The
    /// HIG aligns labels on a standard letter's ink (Fig. 3-14), so a label
    /// meant to start `gap` points after a control starts this much sooner.
    static let leadM: CGFloat = {
        let f = system as CTFont
        var ch: UniChar = 0x4D
        var g: CGGlyph = 0
        CTFontGetGlyphsForCharacters(f, &ch, &g, 1)
        return CGFloat(max(0, ink(f, g)?.lo ?? 1))
    }()

    /// `s` broken into lines no wider than `w`, at spaces and newlines.
    static func wrap(_ text: String, _ w: CGFloat, _ font: NSFont) -> [String] {
        var out: [String] = []
        for para in text.components(separatedBy: "\n") {
            var line = ""
            for word in para.split(separator: " ", omittingEmptySubsequences: false) {
                let cand = line.isEmpty ? String(word) : line + " " + word
                if !line.isEmpty && width(cand, font) > w { out.append(line); line = String(word) } else { line = cand }
            }
            out.append(line)
        }
        return out
    }

    /// A small raised square (arrow boxes, the close box).
    static func raisedBox(_ rect: NSRect, pressed: Bool = false, active: Bool = true) {
        fill(rect, pressed ? (active ? gray(0x99) : mid) : face)
        outline(rect, active ? black : disabled)
        if !active { return }
        if pressed { bevel(rect.insetBy(dx: 1, dy: 1), dark, mid) } else { bevel(rect.insetBy(dx: 1, dy: 1), light, shadow) }
    }

    /// An active title bar's pinstripes between `a` and `z`, rows `top`
    /// to `bottom`: raised ridges, a white row over a dark one a point to
    /// the right (HIG 3-9).
    static func pinstripes(from a: CGFloat, to z: CGFloat, top: CGFloat, bottom: CGFloat) {
        guard z > a else { return }
        var y = top
        while y + 1 < bottom {
            fill(NSRect(x: a, y: y, width: z - a, height: 1), light)
            fill(NSRect(x: a + 1, y: y + 1, width: z - a, height: 1), stripeDark)
            y += 2
        }
    }

    /// A title-bar box (12 points square) in its gap in the pinstripes,
    /// over a bar of `ground`: `kind` 0 close, 1 zoom, 2 collapse.
    static func titleBox(_ c: NSRect, _ kind: Int, pressed: Bool, ground: NSColor = face) {
        fill(c.insetBy(dx: -2, dy: -2), ground)
        fill(c, pressed ? shadow : face)
        outline(c, dark)
        bevel(c.insetBy(dx: 1, dy: 1), pressed ? dark : light, pressed ? mid : shadow)
        if kind == 1 {
            // Zoom: a small box in the big one's top-left corner.
            outline(NSRect(x: c.minX, y: c.minY, width: 7, height: 7), dark)
        } else if kind == 2 {
            // Collapse: a bar across the middle.
            fill(NSRect(x: c.minX, y: c.minY + 5, width: c.width, height: 1), dark)
            fill(NSRect(x: c.minX, y: c.minY + 7, width: c.width, height: 1), dark)
        }
    }

    static func triangle(in rect: NSRect, down: Bool, color: NSColor = .black) {
        let context = NSGraphicsContext.current
        let was = context?.shouldAntialias ?? true
        context?.shouldAntialias = false
        let cx = floor(rect.midX), cy = floor(rect.midY)
        let path = NSBezierPath()
        if down {
            path.move(to: NSPoint(x: cx - 4, y: cy - 2)); path.line(to: NSPoint(x: cx + 4, y: cy - 2))
            path.line(to: NSPoint(x: cx, y: cy + 2))
        } else {
            path.move(to: NSPoint(x: cx - 4, y: cy + 2)); path.line(to: NSPoint(x: cx + 4, y: cy + 2))
            path.line(to: NSPoint(x: cx, y: cy - 2))
        }
        path.close()
        color.setFill(); path.fill()
        context?.shouldAntialias = was
    }

    /// A tab pane's face, and an unselected tab's (HIG 2-30).
    static let tabPane = gray(0xEF)
    static let tabBack = gray(0xCE)

    /// How far a tab's sides lean in, row by row from its top line to its
    /// foot (HIG 2-30): a rounded top, then a point every three rows.
    private static let tabSlant = [10, 8, 7, 6, 6, 5, 5, 5, 4, 4, 4, 3, 3, 3, 2, 2, 2, 1, 1, 1, 0]

    /// One tab, `t` its foot's span, in a row `tabH` tall over a pane whose
    /// top edge is at `tabH - 1`, pixel for pixel from the HIG's figure: a
    /// trapezoid with a rounded top, lit down its left side and shaded
    /// down its right. Every tab stands on the pane's edge; the selected
    /// one is the pane's face and runs on through that edge to join it.
    /// `back` is an unselected tab's face gray (the HIG's by default).
    /// Returns the rect for its label.
    static func tab(_ t: NSRect, selected sel: Bool, tabH: CGFloat, back: Int = 0xCE) -> NSRect {
        let n = Int(tabH) - 1
        let l0 = Int(t.minX), r0 = Int(t.maxX) - 1, top = Int(t.minY)
        let faceV = sel ? 0xEF : back
        func px(_ x: Int, _ y: Int, _ v: Int) {
            fill(NSRect(x: CGFloat(x), y: CGFloat(y), width: 1, height: 1), gray(v))
        }
        func run(_ a: Int, _ b: Int, _ y: Int, _ v: Int) {
            if b >= a { fill(NSRect(x: CGFloat(a), y: CGFloat(y), width: CGFloat(b - a + 1), height: 1), gray(v)) }
        }
        func slant(_ row: Int) -> Int { tabSlant[min(max(0, row + tabSlant.count - n), tabSlant.count - 1)] }
        for r in 0..<n {
            let lx = l0 + slant(r), rx = r0 - slant(r), y = top + r
            let step = r > 0 && slant(r) < slant(r - 1)
            switch r {
            case 0:
                px(lx, y, 0x21); run(lx + 1, rx, y, 0x00)
            case 1:
                px(lx, y, 0x21); px(lx + 1, y, 0x00); px(lx + 2, y, 0xBD)
                run(lx + 3, rx - 3, y, 0xCE)
                px(rx - 2, y, 0xBD); run(rx - 1, rx, y, 0x00)
            case 2:
                px(lx, y, 0x21); px(lx + 1, y, 0xBD); px(lx + 2, y, 0xCE)
                run(lx + 3, rx - 3, y, 0xFF)
                px(rx - 2, y, 0xDE); px(rx - 1, y, 0x8C); px(rx, y, 0x00)
            default:
                let left = step ? [0x21, 0xBD, 0xFF] : [0x00, 0xCE, 0xFF]
                let right = step ? [0xBD, 0x42, 0x31] : [0xDE, 0x8C, 0x00]
                // The fourth row still rounds the top corner.
                let lit = r == 3 ? [0x21, 0xBD, 0xCE, 0xFF] : left
                for (column, v) in lit.enumerated() { px(lx + column, y, v) }
                run(lx + lit.count, rx - 3, y, faceV)
                for (column, v) in right.enumerated() { px(rx - 2 + column, y, v) }
            }
        }
        if sel {
            // Through the pane's edge, and over the pane's own top bevel.
            let y = top + n
            px(l0 + 1, y, 0xCE); px(l0 + 2, y, 0xFF)
            run(l0 + 3, r0 - 2, y, faceV)
            px(r0 - 1, y, 0x8C)
            run(l0 + 2, r0 - 2, y + 1, faceV)
            run(l0 + 2, r0 - 2, y + 2, faceV)
        }
        return NSRect(x: t.minX, y: t.minY + 2, width: t.width, height: CGFloat(n - 2))
    }

    /// A tab control's pane (HIG 2-30): a black edge, two lit lines along
    /// its top and left, one shaded line along its bottom and right.
    static func tabPaneFrame(_ p: NSRect) {
        fill(p, tabPane)
        outline(p, black)
        fill(NSRect(x: p.minX + 1, y: p.minY + 1, width: p.width - 2, height: 1), tabBack)
        fill(NSRect(x: p.minX + 1, y: p.minY + 1, width: 1, height: p.height - 2), tabBack)
        fill(NSRect(x: p.minX + 2, y: p.minY + 2, width: p.width - 4, height: 1), light)
        fill(NSRect(x: p.minX + 2, y: p.minY + 2, width: 1, height: p.height - 4), light)
        fill(NSRect(x: p.maxX - 2, y: p.minY + 2, width: 1, height: p.height - 3), gray(0x9C))
        fill(NSRect(x: p.minX + 2, y: p.maxY - 2, width: p.width - 3, height: 1), gray(0x9C))
    }

    /// A pop-up menu button in `r`, pixel for pixel from the HIG's figure
    /// (2-6): a raised face with rounded corners, and at its right a
    /// 22-point box of its own holding the up-and-down arrows. Pressed, the
    /// face darkens and loses its bevels; not `live`, it's a gray outline.
    static func popUp(_ rect: NSRect, pressed: Bool, live: Bool) {
        let x0 = Int(rect.minX), y0 = Int(rect.minY), w = Int(rect.width), h = Int(rect.height)
        guard w > 30, h > 12 else { return }
        let sep = x0 + w - 22
        func px(_ x: Int, _ y: Int, _ v: Int) {
            fill(NSRect(x: CGFloat(x), y: CGFloat(y), width: 1, height: 1), gray(v))
        }
        func hrun(_ a: Int, _ b: Int, _ y: Int, _ v: Int) {
            if b >= a { fill(NSRect(x: CGFloat(a), y: CGFloat(y), width: CGFloat(b - a + 1), height: 1), gray(v)) }
        }
        func vrun(_ x: Int, _ a: Int, _ b: Int, _ v: Int) {
            if b >= a { fill(NSRect(x: CGFloat(x), y: CGFloat(a), width: 1, height: CGFloat(b - a + 1)), gray(v)) }
        }
        let xr = x0 + w - 1, yb = y0 + h - 1
        fill(rect.insetBy(dx: 1, dy: 1), gray(pressed ? 0xAA : 0xE3))
        // The outline, two points cut off each corner.
        let ink = live ? 0x00 : 0x99, soft = live ? 0x22 : 0x99
        hrun(x0 + 3, xr - 3, y0, ink); hrun(x0 + 3, xr - 3, yb, ink)
        vrun(x0, y0 + 3, yb - 3, ink); vrun(xr, y0 + 3, yb - 3, ink)
        for (x, y) in [(x0 + 2, y0), (xr - 2, y0), (x0, y0 + 2), (xr, y0 + 2),
                       (x0, yb - 2), (xr, yb - 2), (x0 + 2, yb), (xr - 2, yb)] { px(x, y, soft) }
        for (x, y) in [(x0 + 1, y0 + 1), (xr - 1, y0 + 1), (x0 + 1, yb - 1), (xr - 1, yb - 1)] { px(x, y, ink) }
        if live && !pressed {
            // The face: lit along the top and left, shaded along the foot,
            // and a dark line before the arrow box.
            hrun(x0 + 2, sep - 1, y0 + 1, 0xFF)
            vrun(x0 + 1, y0 + 2, yb - 2, 0xFF)
            hrun(x0 + 2, sep, yb - 1, 0xAA)
            vrun(sep, y0 + 2, yb - 2, 0xAA)
            // The arrow box: its own bevel, two points of shade at the right.
            hrun(sep + 2, xr - 3, y0 + 2, 0xFF)
            vrun(sep + 2, y0 + 2, yb - 3, 0xFF)
            px(xr - 2, y0 + 1, 0xBB); px(xr - 1, y0 + 2, 0xAA)
            vrun(xr - 2, y0 + 3, yb - 3, 0xAA)
            vrun(xr - 1, y0 + 3, yb - 2, 0x77)
            hrun(sep + 3, xr - 3, yb - 2, 0xAA)
            px(xr - 2, yb - 2, 0x77)
            px(sep + 1, yb - 1, 0xBB)
            hrun(sep + 2, xr - 2, yb - 1, 0x77)
        } else if !live {
            vrun(sep, y0 + 3, yb - 3, 0x99)
        }
        // The arrows: 1, 3, 5, 7 points wide, two rows apart.
        let cx = sep + 10, a = y0 + (h - 10) / 2
        for arrowRow in 0..<4 {
            hrun(cx - arrowRow, cx + arrowRow, a + arrowRow, live ? 0x00 : 0x99)
            hrun(cx - arrowRow, cx + arrowRow, a + 9 - arrowRow, live ? 0x00 : 0x99)
        }
    }

    /// The thumb of the scroll bar `sb` over content scrolled to `pos` of
    /// `maxPos`, `visible` of it on screen: as long as the share of the
    /// content that's visible (at least Mac OS 9's thumb) — the grid's rule
    /// (`scrollbar.mojo`). Nil when there's nothing to scroll.
    static func thumb(in sb: NSRect, pos: Double, max maxPos: Double, visible: Double) -> NSRect? {
        guard maxPos > 0 else { return nil }
        let w = sb.width
        let track = sb.height - 2 * w
        // At least Mac OS 9's own thumb: 15 points between its black lines.
        let len = min(track, max(w + 1, floor(track * CGFloat(visible / (maxPos + visible)))))
        let y = sb.minY + w + floor((track - len) * CGFloat(min(max(pos / maxPos, 0), 1)))
        return NSRect(x: sb.minX, y: y, width: w, height: len)
    }

    /// Where a thumb dragged to put its top at `y` scrolls to.
    static func thumbPos(in sb: NSRect, thumb: NSRect, top y: CGFloat, max maxPos: Double) -> Double {
        let travel = sb.height - 2 * sb.width - thumb.height
        guard travel > 0 else { return 0 }
        return Double((y - sb.minY - sb.width) / travel) * maxPos
    }

    /// Track a press on a row view's vertical scroll bar until the mouse
    /// goes up: drag the thumb, or step by a row (arrows) or a page
    /// (track), repeating while held. `top` / `scroll` read and set the
    /// first visible row; `pressed` reports the arrow held (1 up, 2 down,
    /// 0 none) for drawing.
    static func trackScrollBar(
        in view: NSView, from start: NSPoint, bar sb: NSRect, thumb: NSRect,
        arrow: CGFloat, maxTop: Int, visible: Int,
        top: () -> Int, scroll: (Int) -> Void, pressed: (Int) -> Void
    ) {
        guard maxTop > 0, let window = view.window else { return }
        if thumb.contains(start) {
            let grab = start.y - thumb.minY
            while let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
                if event.type == .leftMouseUp { break }
                let y = view.convert(event.locationInWindow, from: nil).y - grab
                scroll(Int(thumbPos(in: sb, thumb: thumb, top: y, max: Double(maxTop)).rounded()))
                view.display()
            }
            return
        }
        // Arrows and the track repeat while held.
        let part = start.y < sb.minY + arrow ? 1 : start.y > sb.maxY - arrow ? 2
            : start.y < thumb.minY ? 3 : 4
        func step() {
            switch part {
            case 1: scroll(top() - 1)
            case 2: scroll(top() + 1)
            case 3: scroll(top() - visible)
            default: scroll(top() + visible)
            }
            view.display()
        }
        if part <= 2 { pressed(part) }
        step()
        NSEvent.startPeriodicEvents(afterDelay: 0.3, withPeriod: 0.05)
        while let event = window.nextEvent(matching: [.leftMouseUp, .periodic, .leftMouseDragged]) {
            if event.type == .leftMouseUp { break }
            if event.type == .periodic { step() }
        }
        NSEvent.stopPeriodicEvents()
        pressed(0)
    }

    /// A vertical Platinum scroll bar in `sb`: arrows at both ends, a
    /// lavender thumb at `thumb` (none when there's nothing to scroll).
    /// `pressed`: 1 the up arrow, 2 the down one.
    static func scrollBar(_ sb: NSRect, thumb: NSRect?, pressed: Int, active: Bool = true) {
        guard active else {
            // An inactive window's scroll bar is an empty box: no arrows,
            // no thumb.
            fill(sb, face)
            outline(sb, dark)
            return
        }
        // Pixel for pixel from a Mac OS 9 screenshot: black sides, 16-point
        // arrow boxes, a sunken track and a lavender thumb. `row` and `col`
        // count columns from `x0`, the first inside the black sides (0...13).
        let w = sb.width
        let x0 = sb.minX + 1
        func row(_ y: CGFloat, _ from: Int, _ to: Int, _ color: NSColor) {
            if to >= from { fill(NSRect(x: x0 + CGFloat(from), y: y, width: CGFloat(to - from + 1), height: 1), color) }
        }
        func col(_ index: Int, _ y: CGFloat, _ h: CGFloat, _ color: NSColor) {
            if h > 0 { fill(NSRect(x: x0 + CGFloat(index), y: y, width: 1, height: h), color) }
        }
        fill(sb, .black)
        let inner = Int(w) - 2   // 14
        let live = thumb != nil
        // Arrow boxes: rows 1...14 inside a box's black top and bottom.
        for isDown in [false, true] {
            let top = isDown ? sb.maxY - w + 1 : sb.minY + 1
            let down = pressed == (isDown ? 2 : 1)
            fill(NSRect(x: x0, y: top, width: CGFloat(inner), height: w - 2), down ? scrollBarPressed : face)
            if down {
                row(top, 0, inner - 1, scrollBarTrackDark)
                col(0, top, w - 2, scrollBarTrackDark)
            } else {
                row(top, 0, inner - 2, light)              // top highlight, not the last column
                col(0, top, w - 3, light)                  // left highlight, not the last row
                col(inner - 1, top + 1, w - 3, scrollBarShadow)   // right shadow
                row(top + w - 3, 1, inner - 1, scrollBarShadow)   // bottom shadow
            }
            // The arrow: 2, 4, 6, 8 points wide.
            let color = live ? NSColor.black : disabled
            for arrowRow in 0..<4 {
                let width = isDown ? 8 - 2 * arrowRow : 2 + 2 * arrowRow
                let y = top + 5 + CGFloat(arrowRow)
                row(y, (inner - width) / 2, (inner + width) / 2 - 1, color)
            }
        }
        // The track, between the boxes' black edges.
        let trackTop = sb.minY + w, trackBottom = sb.maxY - w   // exclusive
        guard trackBottom > trackTop else { return }
        guard let t = thumb else {
            fill(NSRect(x: x0, y: trackTop, width: CGFloat(inner), height: trackBottom - trackTop), face)
            return
        }
        /// A sunken stretch of track from `y0` to `y1`: two dark steps along
        /// the top and the left, two light ones on the right.
        func sunken(_ y0: CGFloat, _ y1: CGFloat) {
            guard y1 > y0 else { return }
            fill(NSRect(x: x0, y: y0, width: CGFloat(inner), height: y1 - y0), scrollBarTrack)
            col(0, y0, y1 - y0, scrollBarTrackDark)
            col(1, y0 + 1, y1 - y0 - 1, scrollBarTrackMid)
            col(inner - 2, y0 + 1, y1 - y0 - 1, scrollBarShadow)
            col(inner - 1, y0, y1 - y0, scrollBarTrackLight)
            row(y0, 0, inner - 2, scrollBarTrackDark)
            if y1 - y0 > 1 { row(y0 + 1, 1, inner - 3, scrollBarTrackMid) }
        }
        sunken(trackTop, t.minY)
        sunken(t.maxY, trackBottom)
        // The thumb: black above and below, lavender bevel inside.
        row(t.minY, -1, inner, .black)
        row(t.maxY - 1, -1, inner, .black)
        let y0 = t.minY + 1, h = t.height - 2
        guard h > 0 else { return }
        fill(NSRect(x: x0, y: y0, width: CGFloat(inner), height: h), scrollBarThumb)
        row(y0, 0, inner - 2, scrollBarThumbLight)
        col(0, y0, h - 1, scrollBarThumbLight)
        col(inner - 1, y0 + 1, h - 1, scrollBarThumbDark)
        row(y0 + h - 1, 1, inner - 1, scrollBarThumbDark)
        row(y0, 0, 0, scrollBarThumbCorner)
        row(y0 + h - 1, 0, 0, scrollBarThumb)
        row(y0, inner - 1, inner - 1, scrollBarThumb)
        // The grip, centered: four light / dark pairs.
        if h >= 10 {
            let g = y0 + floor((h - 8) / 2)
            for ridge in 0..<4 {
                let y = g + CGFloat(2 * ridge)
                row(y, 3, 3, scrollBarThumbCorner)
                row(y, 4, 9, scrollBarThumbLight)
                row(y + 1, 4, 10, scrollBarGrip)
            }
        }
    }

    // The scroll bar's own grays and lavenders, read off Mac OS 9.
    private static let scrollBarShadow = gray(0xC7), scrollBarTrack = gray(0xB8), scrollBarTrackDark = gray(0x89)
    private static let scrollBarTrackMid = gray(0x99), scrollBarTrackLight = gray(0xD5), scrollBarPressed = gray(0xA8)
    private static let scrollBarThumb = NSColor.rgb(0xADA5FE), scrollBarThumbLight = NSColor.rgb(0xD6D4FE)
    private static let scrollBarThumbDark = NSColor.rgb(0x7D73D7), scrollBarThumbCorner = gray(0xF1), scrollBarGrip = NSColor.rgb(0x4A38AB)

    /// Follow a press until the button is released: `inside` reports
    /// whether the pointer is over the control; true when it was released
    /// there.
    static func track(_ view: NSView, _ inside: @escaping (Bool) -> Void) -> Bool {
        guard let window = view.window else { return false }
        inside(true)
        var over = true
        while let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            over = view.bounds.contains(view.convert(event.locationInWindow, from: nil))
            if event.type == .leftMouseUp { break }
            inside(over)
        }
        inside(false)
        return over
    }
}

// MARK: Platinum dialog nodes

/// One node of a projected `UINode` tree, laid out in points by its parent:
/// `fit` is the size it asks for, `place` gives it its rect.
class PNode: NSView {
    weak var dialog: PlatinumDialog?
    var node: [String: Any] = [:]
    var kids: [PNode] = []
    override var isFlipped: Bool { true }

    var key: String { node["key"] as? String ?? "" }
    var flags: Int { node["f"] as? Int ?? 0 }
    var enabled: Bool { flags & UIFlag.DISABLED == 0 }
    /// Drawn live: enabled, in the active window. Input still goes by
    /// `enabled`.
    var live: Bool { enabled && Platinum.active(self) }
    func has(_ bit: Int) -> Bool { flags & bit != 0 }

    /// The window's key state changed (`Platinum.activeChanged`).
    func activeChanged() {}

    /// How far the node draws past its visual edges: a default button's
    /// ring, a field's bevel and focus ring. Layout goes by visual edges,
    /// as the HIG measures (a default ring "does not affect the base
    /// resource size"; a field's height leaves out its bevel): `fit` is the
    /// visual size, `place` gets the visual rect, and the frame is that
    /// rect with the outset round it.
    var outset: CGFloat { 0 }
    /// The visual rect, in the node's own coordinates.
    var vis: NSRect { bounds.insetBy(dx: outset, dy: outset) }

    func fit() -> NSSize { .zero }
    /// Takes no room and no gap in a stack (an empty label).
    var collapsed: Bool { false }
    var stretchX: Bool { false }
    var stretchY: Bool { false }
    func place(_ rect: NSRect) { frame = rect.insetBy(dx: -outset, dy: -outset) }

    /// Adopt the node's current values (the tree's shape is unchanged).
    func apply(_ n: [String: Any]) {
        node = n
        needsDisplay = true
        let ks = n["kids"] as? [[String: Any]] ?? []
        for (kidIndex, k) in kids.enumerated() where kidIndex < ks.count { k.apply(ks[kidIndex]) }
    }

    static func build(_ n: [String: Any], _ dialog: PlatinumDialog) -> PNode {
        let out: PNode
        switch n["k"] as? String ?? "" {
        case "vstack": out = PStack(vertical: true)
        case "hstack": out = PStack(vertical: false)
        case "form", "row": out = PForm()
        case "tabs": out = PTabs()
        case "label": out = PLabel()
        case "text": out = PText()
        case "check": out = PCheck()
        case "choice": out = PPopup()
        case "table": out = PList()
        case "button": out = PButton()
        case "separator": out = PSeparator()
        case "preview": out = PPreview()
        case "dock_preview": out = PDockPreview()
        case "icon": out = PIcon()
        case "textarea": out = PTextArea()
        case "list": out = PListView()
        default: out = PSpacer()
        }
        out.dialog = dialog
        out.node = n
        let kidNodes: [[String: Any]]
        if (n["k"] as? String) == "row" {
            kidNodes = [n]   // a lone row is a one-row form
        } else {
            kidNodes = n["kids"] as? [[String: Any]] ?? []
        }
        if let f = out as? PForm {
            for r in kidNodes {
                let c = build((r["kids"] as? [[String: Any]])?.first ?? [:], dialog)
                f.kids.append(c)
                f.addSubview(c)
            }
        } else {
            for k in kidNodes {
                let c = build(k, dialog)
                out.kids.append(c)
                out.addSubview(c)
            }
        }
        out.built()
        return out
    }

    /// Hook for a node to finish setting up once its children exist.
    func built() {}
}

final class PSpacer: PNode {
    override var stretchY: Bool { true }
}

final class PStack: PNode {
    let vertical: Bool
    init(vertical: Bool) { self.vertical = vertical; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Between visual edges. Push buttons side by side are 12 apart (HIG
    /// 3-19); anything clickable at least 4, better 6 to leave room for a
    /// focus ring.
    private var gap: CGFloat {
        let n = node["n"] as? Int ?? 0
        return vertical ? (n > 0 ? 12 : 6) : (n > 0 ? 12 : 8)
    }
    private var align: Int { flags & (UIFlag.CENTER | Platinum.RIGHT) }

    override var stretchX: Bool { vertical || align != 0 || kids.contains { $0.stretchX } }
    override var stretchY: Bool { kids.contains { $0.stretchY } }
    /// Room for whatever a kid draws past its own visual edges.
    override var outset: CGFloat { kids.map(\.outset).max() ?? 0 }

    /// A click between the kids isn't the stack's.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let v = super.hitTest(point)
        return v === self ? nil : v
    }

    /// The kids that take room; a collapsed one is placed empty.
    private var shown: [PNode] { kids.filter { !$0.collapsed } }

    /// A row of push buttons: all as wide as the widest (HIG 3-18: "make a
    /// set of push buttons all the same size").
    private var buttonRow: Bool { !vertical && shown.count > 1 && shown.allSatisfy { $0 is PButton } }

    private func fits(_ kids: [PNode]) -> [NSSize] {
        let fs = kids.map { $0.fit() }
        guard buttonRow, let w = fs.map(\.width).max() else { return fs }
        return fs.map { NSSize(width: w, height: $0.height) }
    }

    override func fit() -> NSSize {
        let fs = fits(shown)
        let g = gap * CGFloat(max(0, fs.count - 1))
        if vertical {
            return NSSize(width: fs.map(\.width).max() ?? 0, height: fs.map(\.height).reduce(0, +) + g)
        }
        return NSSize(width: fs.map(\.width).reduce(0, +) + g, height: fs.map(\.height).max() ?? 0)
    }

    override func place(_ rect: NSRect) {
        super.place(rect)
        let o = outset
        for k in kids where k.collapsed { k.place(.zero) }
        let kids = shown
        let fs = fits(kids)
        let want = fit()
        if vertical {
            // Spare height goes to the spacers, else to the last stretchy kid.
            var spare = max(0, rect.height - want.height)
            let spacers = kids.indices.filter { kids[$0] is PSpacer }
            let takers = spacers.isEmpty ? (kids.lastIndex { $0.stretchY }.map { [$0] } ?? []) : spacers
            var y: CGFloat = 0
            for (kidIndex, k) in kids.enumerated() {
                var h = fs[kidIndex].height
                if takers.contains(kidIndex) {
                    let share = floor(spare / CGFloat(takers.count))
                    h += share
                    spare -= share
                }
                let w = k.stretchX ? rect.width : min(fs[kidIndex].width, rect.width)
                k.place(NSRect(x: o, y: o + y, width: w, height: h))
                y += h + gap
            }
        } else {
            let stretchy = kids.indices.filter { kids[$0].stretchX }
            let spare = max(0, rect.width - want.width)
            var x: CGFloat = 0
            if stretchy.isEmpty {
                if align & UIFlag.CENTER != 0 { x = floor(spare / 2) }
                if align & Platinum.RIGHT != 0 { x = spare }
            }
            for (kidIndex, k) in kids.enumerated() {
                var w = fs[kidIndex].width
                if stretchy.contains(kidIndex) { w += floor(spare / CGFloat(stretchy.count)) }
                let h = k.stretchY ? rect.height : fs[kidIndex].height
                // An alert's icon sits at the top, by its message (HIG 3-5).
                let y = k is PIcon ? 0 : floor((rect.height - h) / 2)
                k.place(NSRect(x: o + x, y: o + y, width: w, height: h))
                x += w + gap
            }
        }
    }
}

/// Labels in one right-aligned column, their controls in the next.
final class PForm: PNode {
    private var rows: [[String: Any]] {
        (node["k"] as? String) == "row" ? [node] : node["kids"] as? [[String: Any]] ?? []
    }
    private func label(_ index: Int) -> String {
        guard index < rows.count else { return "" }
        let t = rows[index]["text"] as? String ?? ""
        return t.isEmpty ? "" : t + ":"
    }
    private var labelW: CGFloat { kids.indices.map { Platinum.width(label($0)) }.max() ?? 0 }
    /// Between visual edges: stacked fields and pop-ups at least 6 apart
    /// (HIG 3-25, 3-30).
    private var gap: CGFloat { (node["n"] as? Int ?? 0) > 0 ? 10 : 6 }
    private static let row: CGFloat = 20
    /// From a label to its control (HIG 3-33: 5 points).
    private static let labelGap: CGFloat = 5

    override var stretchX: Bool { true }
    override var stretchY: Bool { kids.contains { $0.stretchY } }
    override var outset: CGFloat { kids.map(\.outset).max() ?? 0 }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let v = super.hitTest(point)
        return v === self ? nil : v
    }

    /// A checkbox labeling itself, with no form label.
    private func bareCheck(_ index: Int) -> Bool { kids[index] is PCheck && label(index).isEmpty }

    /// Above row `i`: the form's gap, except within a run of bare
    /// checkboxes, whose 18-point rows abut (HIG 3-22) — as the grid keeps
    /// such a run together (`_form_gap`).
    private func gapAbove(_ index: Int) -> CGFloat {
        index == 0 ? 0 : bareCheck(index - 1) && bareCheck(index) ? 0 : gap
    }

    private func rowHeight(_ index: Int, _ f: NSSize) -> CGFloat { bareCheck(index) ? f.height : max(f.height, Self.row) }

    override func fit() -> NSSize {
        let fs = kids.map { $0.fit() }
        let labelWidth = labelW
        let h = fs.indices.map { rowHeight($0, fs[$0]) + gapAbove($0) }.reduce(0, +)
        return NSSize(width: (labelWidth > 0 ? labelWidth + Self.labelGap : 0) + (fs.map(\.width).max() ?? 0), height: h)
    }

    override func place(_ rect: NSRect) {
        super.place(rect)
        let o = outset
        let labelWidth = labelW
        let x0: CGFloat = labelWidth > 0 ? labelWidth + Self.labelGap : 0
        var y: CGFloat = 0
        for (kidIndex, k) in kids.enumerated() {
            y += gapAbove(kidIndex)
            let f = k.fit()
            let h = rowHeight(kidIndex, f)
            let w = k.stretchX ? rect.width - x0 : min(f.width, rect.width - x0)
            k.place(NSRect(x: o + x0, y: o + y + floor((h - f.height) / 2) * (f.height < Self.row ? 1 : 0),
                           width: w, height: f.height))
            y += h
        }
    }

    override func apply(_ n: [String: Any]) {
        node = n
        needsDisplay = true
        for (kidIndex, k) in kids.enumerated() where kidIndex < rows.count {
            k.apply((rows[kidIndex]["kids"] as? [[String: Any]])?.first ?? [:])
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let labelWidth = labelW
        let o = outset
        for (kidIndex, k) in kids.enumerated() {
            let l = label(kidIndex)
            if l.isEmpty { continue }
            // Centered on the control's first line.
            let keyFrame = k.frame.insetBy(dx: k.outset, dy: k.outset)
            let line = NSRect(x: o, y: keyFrame.minY, width: labelWidth, height: min(keyFrame.height, 22))
            let w = Platinum.width(l)
            Platinum.text(l, in: NSRect(x: o + labelWidth - w, y: line.minY, width: w + 1, height: line.height),
                          color: k.live ? .black : Platinum.disabled)
        }
    }
}

final class PLabel: PNode {
    private static let wrapWidth: CGFloat = 440
    private var text: String { node["text"] as? String ?? "" }
    private var font: NSFont { has(UIFlag.SECONDARY) ? Platinum.app : Platinum.system }
    private var color: NSColor {
        !Platinum.active(self) ? Platinum.disabled : has(UIFlag.SECONDARY) ? Platinum.dark : .black
    }

    override var stretchX: Bool { has(UIFlag.HEADING) }
    override var collapsed: Bool { text.isEmpty }

    private func measure(_ w: CGFloat) -> NSSize {
        let lines = Platinum.wrap(text, w, font)
        return NSSize(width: (lines.map { Platinum.width($0, font) }.max() ?? 0) + 1,
                      height: CGFloat(max(1, lines.count)) * Platinum.lineHeight(font))
    }

    override func fit() -> NSSize { measure(Self.wrapWidth) }

    override func draw(_ dirtyRect: NSRect) {
        if has(UIFlag.HEADING) {
            // A heading carries an etched rule to its right, the way a
            // Platinum group box's title sits on its frame.
            let w = Platinum.width(text)
            Platinum.text(text, in: NSRect(x: 0, y: 0, width: w + 1, height: bounds.height), color: color)
            let y = floor(bounds.midY)
            if bounds.width > w + 8 {
                Platinum.fill(NSRect(x: w + 6, y: y, width: bounds.width - w - 6, height: 1), Platinum.shadow)
                Platinum.fill(NSRect(x: w + 6, y: y + 1, width: bounds.width - w - 6, height: 1), Platinum.light)
            }
            return
        }
        let lineHeight = Platinum.lineHeight(font)
        for (lineIndex, l) in Platinum.wrap(text, bounds.width, font).enumerated() {
            Platinum.text(l, in: NSRect(x: 0, y: CGFloat(lineIndex) * lineHeight, width: bounds.width, height: lineHeight),
                          font: font, color: color)
        }
    }
}

final class PButton: PNode {
    var pressed = false { didSet { needsDisplay = true } }
    /// Overrides the dialog action (the text field's Browse… button).
    var onPress: (() -> Void)?
    var label: String { node["text"] as? String ?? "" }
    private var ring: CGFloat { has(UIFlag.DEFAULT) ? CGFloat(PlatinumButtonArt.ring) : 0 }
    override var outset: CGFloat { ring }

    /// 20 points tall, OK and Cancel's 58 wide at least, the title at
    /// least 8 points from either end (HIG 3-16, 3-17); the default ring
    /// is outside that.
    override func fit() -> NSSize {
        NSSize(width: max(58, Platinum.width(label) + 20), height: CGFloat(PlatinumButtonArt.height))
    }

    override func draw(_ dirtyRect: NSRect) {
        let w = Int(bounds.width - ring * 2)
        let art = has(UIFlag.DEFAULT)
            ? PlatinumButtonArt.defaultButton(w: w, pressed: pressed, disabled: !live)
            : PlatinumButtonArt.standard(w: w, pressed: pressed, disabled: !live)
        PlatinumButtonArt.paint(art, at: .zero)
        let r = bounds.insetBy(dx: ring, dy: ring)
        Platinum.text(label, in: r, color: live ? (pressed ? .white : .black) : Platinum.disabled,
                      center: true)
    }

    override func mouseDown(with event: NSEvent) {
        guard enabled else { return }
        if Platinum.track(self, { [weak self] on in self?.pressed = on }) { press() }
    }

    func press() {
        if let f = onPress { f() } else { dialog?.act(key) }
    }

    /// Return / Esc / a hotkey: show the press, then run it.
    func flash() {
        pressed = true
        display()
        Thread.sleep(forTimeInterval: 0.08)
        pressed = false
        press()
    }
}

final class PCheck: PNode {
    /// Instead of telling the dialog.
    var onPress: (() -> Void)?
    private var pressed = false { didSet { needsDisplay = true } }
    private var on: Bool { (node["n"] as? Int ?? 0) != 0 }
    private var label: String { node["text"] as? String ?? "" }

    /// The label's origin: its ink 5 points after the 12-point box (HIG
    /// 3-21).
    private var labelX: CGFloat { 12 + 5 - Platinum.leadM }

    /// 18 points tall, the clickable height (HIG 3-22).
    override func fit() -> NSSize { NSSize(width: labelX + Platinum.width(label), height: 18) }

    override func draw(_ dirtyRect: NSRect) {
        // The box's foot 2 points below the label's baseline (HIG 3-21).
        let base = Platinum.baseline(in: bounds)
        let art = on ? (!live ? PlatinumCheckArt.onDisabled : pressed ? PlatinumCheckArt.onPressed
                                                               : PlatinumCheckArt.onNormal)
                     : (!live ? PlatinumCheckArt.offDisabled : pressed ? PlatinumCheckArt.offPressed
                                                                : PlatinumCheckArt.offNormal)
        PlatinumButtonArt.paint(art, at: NSPoint(x: 0, y: base + 2 - 12))
        Platinum.text(label, in: NSRect(x: labelX, y: 0, width: bounds.width - labelX, height: bounds.height),
                      color: live ? .black : Platinum.disabled)
    }

    override func mouseDown(with event: NSEvent) {
        guard enabled else { return }
        if Platinum.track(self, { [weak self] o in self?.pressed = o }) {
            var n = node
            n["n"] = on ? 0 : 1
            node = n
            if let onPress { onPress() } else { dialog?.set(key, on ? "1" : "0") }
        }
    }
}

final class PPopup: PNode {
    /// Instead of telling the dialog.
    var onPick: ((Int) -> Void)?
    private var options: [String] { node["opts"] as? [String] ?? [] }
    private var selected: Int { node["n"] as? Int ?? 0 }
    private var pressed = false { didSet { needsDisplay = true } }

    override func fit() -> NSSize {
        NSSize(width: (options.map { Platinum.width($0) }.max() ?? 40) + 12 + 22, height: 20)
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds
        Platinum.popUp(r, pressed: pressed, live: live)
        let t = selected >= 0 && selected < options.count ? options[selected] : ""
        Platinum.text(t, in: NSRect(x: 8, y: 0, width: r.width - 22 - 10, height: r.height),
                      color: live ? .black : Platinum.disabled)
    }

    override func mouseDown(with event: NSEvent) {
        guard enabled, let window, !options.isEmpty else { return }
        pressed = true
        let screen = window.convertToScreen(convert(bounds, to: nil))
        let items = options.enumerated().map { PMItem(title: $1, mark: $0 == selected ? "✓" : "") }
        let pick = PlatinumMenuSession.popUp(items, selected: selected, over: screen)
        pressed = false
        if let i = pick, i != selected {
            var n = node
            n["n"] = i
            node = n
            if let onPick { onPick(i) } else { dialog?.set(key, "\(i)") }
        }
    }
}

/// A text field: an AppKit field editor inside a Platinum well, with a
/// Browse… button when it holds a path.
final class PText: PNode {
    let field = NSTextField(string: "")
    private var browse: PButton?
    /// Has the keyboard: the field editor is in it. The ring shows as soon
    /// as the field takes the focus, not at the first keystroke (HIG 3-11).
    private var focused: Bool { field.currentEditor() != nil }

    override var stretchX: Bool { (node["n"] as? Int ?? 0) == 0 }

    override func built() {
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = Platinum.app
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.identifier = NSUserInterfaceItemIdentifier(key)
        field.delegate = dialog
        addSubview(field)
        if has(UIFlag.BROWSE) {
            let button = PButton()
            button.node = ["k": "button", "text": "Browse…"]
            button.dialog = dialog
            button.onPress = { [weak self] in self?.pickFile() }
            addSubview(button)
            browse = button
        }
    }

    private var browseW: CGFloat { browse.map { $0.fit().width + 8 } ?? 0 }

    /// The bevel outside the black line, and the focus ring a point past it.
    override var outset: CGFloat { 2 }

    /// The black line 22 points tall (HIG 3-30), the bevel outside it.
    override func fit() -> NSSize {
        let chars = node["n"] as? Int ?? 0
        return NSSize(width: (chars > 0 ? CGFloat(chars) * 7 + 12 : 240) + browseW, height: 22)
    }

    override func place(_ rect: NSRect) {
        super.place(rect)
        let well = wellRect
        field.frame = NSRect(x: well.minX + 3, y: well.minY + 3, width: well.width - 6, height: well.height - 5)
        if let b = browse {
            let w = b.fit().width
            b.place(NSRect(x: vis.maxX - w, y: vis.minY + 1, width: w, height: 20))
        }
    }

    /// The field's black line.
    private var wellRect: NSRect { NSRect(x: vis.minX, y: vis.minY, width: vis.width - browseW, height: 22) }

    override func apply(_ n: [String: Any]) {
        node = n
        needsDisplay = true
        // Never overwrite the field being typed in.
        if field.currentEditor() == nil { field.stringValue = n["value"] as? String ?? "" }
        field.placeholderString = n["ph"] as? String
        field.isEnabled = enabled
        field.textColor = live ? .black : Platinum.disabled
        var b = browse?.node ?? [:]
        b["f"] = enabled ? 0 : UIFlag.DISABLED
        browse?.node = b
        browse?.needsDisplay = true
    }

    func focusChanged() { needsDisplay = true }

    override func activeChanged() { field.textColor = live ? .black : Platinum.disabled }

    override func draw(_ dirtyRect: NSRect) {
        let r = wellRect
        Platinum.fill(r.insetBy(dx: 1, dy: 1), enabled ? .white : Platinum.face)
        Platinum.fieldFrame(r, focused: focused, active: live)
    }

    private func pickFile() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        let k = key
        panel.beginSheetModal(for: window) { [weak self] r in
            if r == .OK, let url = panel.url {
                self?.field.stringValue = url.path
                self?.dialog?.set(k, url.path)
            }
        }
    }
}

final class PSeparator: PNode {
    override var stretchX: Bool { true }
    override func fit() -> NSSize { NSSize(width: 1, height: 2) }
    override func draw(_ dirtyRect: NSRect) {
        Platinum.fill(NSRect(x: 0, y: 0, width: bounds.width, height: 1), Platinum.shadow)
        Platinum.fill(NSRect(x: 0, y: 1, width: bounds.width, height: 1), Platinum.light)
    }
}

/// An alert's icon (host-only node): Caution for a destructive question,
/// Note otherwise.
final class PIcon: PNode {
    override func fit() -> NSSize { NSSize(width: 32, height: 32) }
    override func draw(_ dirtyRect: NSRect) {
        let context = NSGraphicsContext.current
        context?.shouldAntialias = false
        let caution = (node["text"] as? String) == "caution"
        let path = NSBezierPath()
        if caution {
            path.move(to: NSPoint(x: 16, y: 1)); path.line(to: NSPoint(x: 31, y: 29))
            path.line(to: NSPoint(x: 1, y: 29)); path.close()
            NSColor(srgbRed: 1, green: 0.8, blue: 0, alpha: 1).setFill()
        } else {
            path.appendRoundedRect(NSRect(x: 1, y: 2, width: 30, height: 22), xRadius: 8, yRadius: 8)
            path.move(to: NSPoint(x: 8, y: 22)); path.line(to: NSPoint(x: 6, y: 30)); path.line(to: NSPoint(x: 15, y: 23))
            NSColor.white.setFill()
        }
        path.fill()
        path.lineWidth = 1
        NSColor.black.setStroke()
        path.stroke()
        Platinum.fill(NSRect(x: 15, y: caution ? 10 : 6, width: 2, height: 9), .black)
        Platinum.fill(NSRect(x: 15, y: caution ? 22 : 18, width: 2, height: 2), .black)
    }
}

final class PPreview: PNode {
    private let preview = CodePreview()
    override var stretchX: Bool { true }
    override func built() {
        preview.wantsLayer = false
        addSubview(preview)
    }
    override var outset: CGFloat { 1 }
    override func fit() -> NSSize { NSSize(width: 420, height: 150) }
    override func place(_ rect: NSRect) {
        super.place(rect)
        preview.frame = bounds.insetBy(dx: 2, dy: 2)
    }
    override func apply(_ n: [String: Any]) {
        node = n
        let palette = themePalette(dialog?.handle ?? 0)
        preview.render(palette: palette, font: CodePreview.font(
            label: n["text"] as? String ?? "", size: n["n"] as? Int ?? 0,
            builtins: n["opts"] as? [String] ?? []))
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) { Platinum.well(bounds, active: Platinum.active(self)) }
}

/// Settings ▸ Panels' miniature of the docked edges' cut order, in the
/// Mac OS 9 look: a `DockPreview` in a well.
final class PDockPreview: PNode {
    private let preview = DockPreview(platinum: true)
    override func built() { addSubview(preview) }
    override var outset: CGFloat { 1 }
    override func fit() -> NSSize { NSSize(width: 200, height: 130) }
    override func place(_ rect: NSRect) {
        super.place(rect)
        preview.frame = bounds.insetBy(dx: 2, dy: 2)
    }
    override func apply(_ n: [String: Any]) {
        node = n
        preview.order = n["value"] as? String ?? ""
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) { Platinum.well(bounds, active: Platinum.active(self)) }
}

/// Tab folders: the selected tab joins the raised pane below the row.
final class PTabs: PNode {
    private static let tabH: CGFloat = 22
    /// Inside the pane, as inside a group box (HIG 3-29).
    private static let pad = NSEdgeInsets(top: 12, left: 10, bottom: 10, right: 10)
    private var selected: Int { node["n"] as? Int ?? 0 }
    private var labels: [String] {
        (node["kids"] as? [[String: Any]] ?? []).map { $0["text"] as? String ?? "" }
    }
    private var tabRects: [NSRect] {
        var x: CGFloat = 8
        return labels.map { l in
            // The slanted sides take 10 points each at the top.
            let w = Platinum.width(l) + 32
            defer { x += w - 1 }
            return NSRect(x: x, y: 0, width: w, height: Self.tabH)
        }
    }

    override var stretchX: Bool { true }

    override func fit() -> NSSize {
        let fs = kids.map { $0.fit() }
        let tabsW = (tabRects.last?.maxX ?? 0) + 8
        let w = max((fs.map(\.width).max() ?? 0) + Self.pad.left + Self.pad.right, tabsW)
        return NSSize(width: w, height: Self.tabH + (fs.map(\.height).max() ?? 0) + Self.pad.top + Self.pad.bottom)
    }

    override func place(_ rect: NSRect) {
        super.place(rect)
        let inner = NSRect(x: Self.pad.left, y: Self.tabH + Self.pad.top,
                           width: rect.width - Self.pad.left - Self.pad.right,
                           height: rect.height - Self.tabH - Self.pad.top - Self.pad.bottom)
        for (kidIndex, k) in kids.enumerated() {
            k.place(inner)
            k.isHidden = kidIndex != selected
        }
    }

    override func apply(_ n: [String: Any]) {
        super.apply(n)
        for (kidIndex, k) in kids.enumerated() { k.isHidden = kidIndex != selected }
    }

    override func draw(_ dirtyRect: NSRect) {
        let pane = NSRect(x: 0, y: Self.tabH - 1, width: bounds.width, height: bounds.height - Self.tabH + 1)
        let active = Platinum.active(self)
        let ink: NSColor = active ? .black : Platinum.disabled
        Platinum.tabPaneFrame(pane)
        for (tabIndex, t) in tabRects.enumerated() where tabIndex != selected {
            Platinum.text(labels[tabIndex], in: Platinum.tab(t, selected: false, tabH: Self.tabH),
                          color: ink, center: true)
        }
        if selected < tabRects.count {
            Platinum.text(labels[selected], in: Platinum.tab(tabRects[selected], selected: true, tabH: Self.tabH),
                          color: ink, center: true)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = tabRects.firstIndex(where: { $0.contains(point) }), index != selected else { return }
        var n = node
        n["n"] = index
        apply(n)
        place(frame)
        dialog?.set(key, "\(index)")
    }
}

/// A list: rows under optional column headers in a well, with a Platinum
/// scroll bar.
final class PList: PNode {
    private static let rowH: CGFloat = 18, headH: CGFloat = 18, scrollBarWidth: CGFloat = 16
    private var top = 0
    private var rows: [[String]] { node["rows"] as? [[String]] ?? [] }
    private var columns: [String] { node["opts"] as? [String] ?? [] }
    private var selected: Int { node["n"] as? Int ?? 0 }
    private var activate: String { node["value"] as? String ?? "" }
    private var checkable: Bool { has(UIFlag.CHECKABLE) }
    private var showsHeader: Bool { columns.contains { !$0.isEmpty } }

    override var stretchX: Bool { true }
    override var stretchY: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }

    /// The bevel outside the black line, or the focus ring (HIG 2-25).
    override var outset: CGFloat { 2 }

    override func fit() -> NSSize {
        let h = CGFloat(max(node["h"] as? Int ?? 6, 3))
        return NSSize(width: 360, height: (showsHeader ? Self.headH : 0) + h * Self.rowH + 2)
    }

    /// Inside the black line.
    private var inner: NSRect { bounds.insetBy(dx: 3, dy: 3) }
    private var rowsTop: CGFloat { inner.minY + (showsHeader ? Self.headH : 0) }
    /// From the height, not `inner`: before the first `place` the bounds
    /// are empty, and insetting an empty rect gives the infinite null rect.
    private var visible: Int {
        let h = bounds.height - 6 - (showsHeader ? Self.headH : 0)
        return max(1, Int(max(0, h) / Self.rowH))
    }
    private var maxTop: Int { max(0, rows.count - visible) }
    private var scrollBarRect: NSRect { NSRect(x: inner.maxX - Self.scrollBarWidth, y: inner.minY, width: Self.scrollBarWidth, height: inner.height) }

    private var colWidths: [CGFloat] {
        let n = max(1, columns.count)
        let avail = inner.width - Self.scrollBarWidth
        var natural = (0..<n).map { c -> CGFloat in
            if c == 0 && checkable { return 22 }
            var w = Platinum.width(c < columns.count ? columns[c] : "", Platinum.app) + 12
            for r in rows.prefix(200) where c < r.count { w = max(w, Platinum.width(r[c], Platinum.app) + 12) }
            // One very long cell mustn't squeeze every other column to nothing.
            return min(w, floor(avail / 2))
        }
        let total = natural.reduce(0, +)
        if total < avail { natural[n - 1] += avail - total } else {
            let flexible = natural.indices.filter { !($0 == 0 && checkable) }
            let fixed = total - flexible.map { natural[$0] }.reduce(0, +)
            let scale = max(0.1, (avail - fixed) / max(1, total - fixed))
            for columnIndex in flexible { natural[columnIndex] = floor(natural[columnIndex] * scale) }
        }
        return natural
    }

    override func apply(_ n: [String: Any]) {
        let previousSelected = selected
        node = n
        top = min(top, maxTop)
        if selected != previousSelected { reveal(selected) }
        needsDisplay = true
    }

    private func reveal(_ row: Int) {
        guard row >= 0 else { return }
        if row < top { top = row }
        if row >= top + visible { top = row - visible + 1 }
        top = max(0, min(top, maxTop))
    }

    override func draw(_ dirtyRect: NSRect) {
        let active = Platinum.active(self)
        Platinum.fill(inner, .white)
        Platinum.fieldFrame(bounds.insetBy(dx: 2, dy: 2), focused: window?.firstResponder === self,
                            active: active)
        let widths = colWidths
        if showsHeader {
            var x = inner.minX
            for (c, w) in widths.enumerated() {
                let h = NSRect(x: x, y: inner.minY, width: w, height: Self.headH)
                Platinum.fill(h, Platinum.face)
                Platinum.bevel(h, Platinum.light, Platinum.shadow)
                Platinum.fill(NSRect(x: h.minX, y: h.maxY - 1, width: h.width, height: 1), Platinum.dark)
                if c < columns.count {
                    Platinum.text(columns[c], in: h.insetBy(dx: 6, dy: 0), font: Platinum.app,
                                  color: active ? .black : Platinum.disabled)
                }
                x += w
            }
        }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: NSRect(x: inner.minX, y: rowsTop, width: inner.width - Self.scrollBarWidth,
                                  height: inner.maxY - rowsTop)).addClip()
        let focused = window?.firstResponder === self
        for visibleRow in 0...(visible) {
            let r = top + visibleRow
            guard r < rows.count else { break }
            let y = rowsTop + CGFloat(visibleRow) * Self.rowH
            let rowRect = NSRect(x: inner.minX, y: y, width: inner.width - Self.scrollBarWidth, height: Self.rowH)
            // An inactive window's selection is an outline.
            if r == selected && active { Platinum.fill(rowRect, focused ? Platinum.lavender : Platinum.face) }
            var x = inner.minX
            for (c, w) in widths.enumerated() {
                let cell = c < rows[r].count ? rows[r][c] : ""
                let cellRect = NSRect(x: x, y: y, width: w, height: Self.rowH)
                if c == 0 && checkable {
                    let box = NSRect(x: cellRect.minX + 5, y: cellRect.minY + 3, width: 12, height: 12)
                    Platinum.fill(box, Platinum.face)
                    Platinum.outline(box, .black)
                    if cell == "1" { Platinum.text("✓", in: box.offsetBy(dx: 1, dy: 0), center: true) }
                } else {
                    Platinum.text(cell, in: cellRect.insetBy(dx: 6, dy: 0), font: Platinum.app,
                                  color: enabled ? .black : Platinum.disabled)
                }
                x += w
            }
            if r == selected && !active { Platinum.outline(rowRect, Platinum.shadow) }
        }
        NSGraphicsContext.restoreGraphicsState()
        Platinum.scrollBar(scrollBarRect, thumb: maxTop > 0 ? thumbRect : nil, pressed: pressedPart, active: active)
    }

    private var pressedPart = 0 { didSet { needsDisplay = true } }

    private var thumbRect: NSRect {
        Platinum.thumb(in: scrollBarRect, pos: Double(top), max: Double(maxTop), visible: Double(visible))
            ?? NSRect(x: scrollBarRect.minX, y: scrollBarRect.minY + Self.scrollBarWidth, width: Self.scrollBarWidth, height: Self.scrollBarWidth)
    }

    private func scroll(to t: Int) {
        let n = max(0, min(t, maxTop))
        if n != top { top = n; needsDisplay = true }
    }

    override func scrollWheel(with event: NSEvent) {
        let d = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / Self.rowH : event.scrollingDeltaY
        if abs(d) >= 0.5 { scroll(to: top - Int(d.rounded())) }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        if scrollBarRect.contains(point) { trackScrollBar(point); return }
        guard enabled, point.y >= rowsTop else { return }
        let r = top + Int((point.y - rowsTop) / Self.rowH)
        guard r < rows.count else { return }
        if checkable && point.x < inner.minX + 22 { dialog?.act("toggle:\(r)"); return }
        choose(r)
        if event.clickCount == 2 && !activate.isEmpty { dialog?.act(activate) }
    }

    private func choose(_ row: Int) {
        guard row >= 0, row < rows.count else { return }
        if row != selected {
            var n = node
            n["n"] = row
            node = n
            dialog?.set(key, "\(row)")
        }
        reveal(row)
        needsDisplay = true
    }

    private func trackScrollBar(_ start: NSPoint) {
        Platinum.trackScrollBar(
            in: self, from: start, bar: scrollBarRect, thumb: thumbRect,
            arrow: Self.scrollBarWidth, maxTop: maxTop, visible: visible,
            top: { [unowned self] in self.top },
            scroll: { [unowned self] in self.scroll(to: $0) },
            pressed: { [unowned self] in self.pressedPart = $0 })
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 125: choose(min(rows.count - 1, selected + 1))
        case 126: choose(max(0, selected - 1))
        case 115: choose(0)
        case 119: choose(rows.count - 1)
        case 116: choose(max(0, selected - visible))
        case 121: choose(min(rows.count - 1, selected + visible))
        case 36 where !activate.isEmpty, 76 where !activate.isEmpty: dialog?.act(activate)
        case 49 where checkable && selected >= 0: dialog?.act("toggle:\(selected)")
        default:
            // Typing a letter jumps to the first row whose first text column
            // starts with it, as in the grid.
            if let ch = event.charactersIgnoringModifiers?.lowercased().first, ch.isLetter || ch.isNumber,
               event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
                let col = checkable ? 1 : 0
                if let r = rows.firstIndex(where: { col < $0.count && $0[col].lowercased().first == ch }) {
                    choose(r)
                }
                return
            }
            super.keyDown(with: event)
        }
    }
}

/// A `UI_LIST` in the Mac OS 9 look: a `PlatinumRows` over the
/// window of rows the core sends, reporting where its view is
/// (`<key>@top`). A row is its primary text (with the core's spans) and
/// its detail in gray; a code view is Monaco on the editor colors, its
/// marked line framed and revealed at the golden ratio.
final class PListView: PNode {
    let list = PlatinumRows()
    private var mark = Int.min
    var code: Bool { has(UIFlag.CODE) }

    override var stretchX: Bool { true }
    override var stretchY: Bool { true }

    override func built() {
        addSubview(list)
        if code {
            list.font = PlatinumGitView.mono
            list.rowH = 16
            list.outlineCursor = true
        }
        list.multi = has(UIFlag.MULTI)
        list.onChoose = { [weak self] r in
            guard let self = self, !self.code else { return }
            self.dialog?.set(self.key, "\(r)")
        }
        list.onSelection = { [weak self] a, r, picked in
            guard let self = self else { return }
            self.dialog?.set(self.key, ListSelection.encode(anchor: a, row: r, rows: picked))
        }
        list.onActivate = { [weak self] _ in
            guard let self = self, let a = self.node["value"] as? String, !a.isEmpty else { return }
            self.dialog?.act(a)
        }
        list.onClick = { [weak self] _ in
            guard let self = self, self.has(UIFlag.CLICK),
                  let a = self.node["value"] as? String, !a.isEmpty else { return }
            self.dialog?.act(a)
        }
        list.onScroll = { [weak self] t in
            guard let self = self else { return }
            self.dialog?.set(self.key + "@top", "\(t)")
        }
    }

    override func fit() -> NSSize {
        NSSize(width: 520, height: CGFloat(max(node["h"] as? Int ?? 8, 3)) * list.rowH + 4)
    }

    override var outset: CGFloat { 1 }

    override func place(_ rect: NSRect) {
        super.place(rect)
        list.frame = bounds
        layoutColumns()
        revealMark()
    }

    /// The widest primary text in the rows sent.
    private var primaryW: CGFloat = 0

    /// Two columns, as in every look (`ListColumns`): the primary as wide
    /// as its widest text, at most half the list, then the detail.
    private func layoutColumns() {
        let body = bounds.width - 4 - PlatinumRows.scrollBarWidth
        list.detailX = ListColumns.detailX(primary: primaryW, body: body, inset: 6, gap: 12)
        list.needsDisplay = true
    }

    override func apply(_ n: [String: Any]) {
        node = n
        let palette = themePalette(dialog?.handle ?? 0)
        func color(_ v: Int) -> NSColor? {
            if v >= UITone.tag { return UITone.platinum(v - UITone.tag) }
            if v >= 1 << 24 { return .rgb(v & 0xFFFFFF) }
            return v >= 0 && v < palette.count ? .rgb(Int(palette[v])) : nil
        }
        let fg: NSColor = code ? .rgb(Int(palette[17])) : .black
        let count = n["count"] as? Int ?? 0
        let first = n["first"] as? Int ?? 0
        let cells = n["rows"] as? [[String]] ?? []
        var spans: [Int: [[Int]]] = [:]
        for sp in n["spans"] as? [[Int]] ?? [] where sp.count == 6 { spans[sp[0], default: []].append(sp) }
        var out = [PlatinumRows.Row](repeating: PlatinumRows.Row(runs: [], selectable: !code), count: count)
        for (rowOffset, row) in cells.enumerated() where first + rowOffset < count {
            let rowIndex = first + rowOffset
            let text = row.first ?? ""
            let u = Array(text.utf8)
            var runs: [(String, NSColor)] = []
            var backgrounds: [NSColor?] = []
            func piece(_ a: Int, _ b: Int) -> String {
                String(decoding: u[a..<b], as: UTF8.self).replacingOccurrences(of: "\t", with: "    ")
            }
            var pos = 0
            for sp in (spans[rowIndex] ?? []).filter({ $0[1] == 0 }).sorted(by: { $0[2] < $1[2] }) {
                let a = min(max(sp[2], pos), u.count), b = min(max(sp[3], a), u.count)
                if a > pos { runs.append((piece(pos, a), fg)); backgrounds.append(nil) }
                if b > a { runs.append((piece(a, b), color(sp[4]) ?? fg)); backgrounds.append(color(sp[5])) }
                pos = max(pos, b)
            }
            if pos < u.count { runs.append((piece(pos, u.count), fg)); backgrounds.append(nil) }
            var r = PlatinumRows.Row(runs: runs, selectable: !code)
            r.runBackgrounds = backgrounds
            if !code && row.count > 1 {
                // A detail span colors the whole detail (the status of a task).
                let tint = (spans[rowIndex] ?? []).first { $0[1] == 1 }.flatMap { color($0[4]) }
                r.detail = (row[1], tint ?? Platinum.dark)
            }
            out[rowIndex] = r
        }
        list.fill = code ? .rgb(Int(palette[16])) : .white
        primaryW = code ? 0 : cells.map { Platinum.width(($0.first ?? "").replacingOccurrences(of: "\t", with: "    "), list.font) }.max() ?? 0
        list.rows = out
        layoutColumns()
        if code {
            mark = n["n"] as? Int ?? 0
            list.selected = mark
            revealMark()
        } else {
            let p = ListSelection.parse(n["text"] as? String ?? "")
            let selected = p.row
            if list.multi {
                list.marked = Set(p.rows)
                list.anchorRow = p.anchor < 0 ? selected : p.anchor
            }
            if list.selected != selected {
                list.selected = selected
                list.reveal(selected)
            }
        }
    }

    /// A code view's new marked line goes to the golden-ratio line.
    private var revealed = Int.min
    private func revealMark() {
        guard code, mark != revealed, list.bounds.height > 0 else { return }
        revealed = mark
        list.scrollTo(mark - list.page * 38 / 100)
    }
}


// MARK: Platinum dialog window

final class PlatinumWindow: NSWindow {
    weak var dialog: PlatinumDialog?
    var document = false
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { document }

    /// The focus ring follows the keyboard: redraw the fields and lists
    /// whenever it moves (a click, Tab).
    @discardableResult
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let ok = super.makeFirstResponder(responder)
        func mark(_ view: NSView) {
            if view is PText || view is PList { view.needsDisplay = true }
            view.subviews.forEach(mark)
        }
        if let c = contentView { mark(c) }
        return ok
    }

    override func keyDown(with event: NSEvent) {
        if dialog?.handleKey(event) != true { super.keyDown(with: event) }
    }

    override func cancelOperation(_ sender: Any?) { dialog?.cancel() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command), dialog?.handleCommandKey(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// The window's frame and title bar, and the dialog body inside them.
class PlatinumFrameView: NSView {
    static let titleH: CGFloat = 22
    var title = "" { didSet { if title != oldValue { needsDisplay = true } } }
    /// A title bar (a movable modal dialog or a window); without one this
    /// is a plain modal frame (an alert).
    var titled = true
    /// Without a title bar: an alert, whose frame is red (HIG 3-5), not a
    /// modal dialog's gray (3-3).
    var alert = false { didSet { if alert != oldValue { needsDisplay = true } } }
    /// A modeless dialog's content: raised a bevel inside the frame's
    /// black line (HIG 3-9, 3-12).
    var raisedContent = false
    var closable = false
    /// A document window's zoom and collapse boxes, at the right.
    var zoomable = false
    /// With `zoomable`, the collapse box too (false: the zoom box alone).
    var collapsible = true
    var onClose: (() -> Void)?
    var onZoom: (() -> Void)?
    var onCollapse: (() -> Void)?
    /// Rolled up to the title bar (`PlatinumMainFrame.toggleShade`): no
    /// content well to draw.
    var shaded = false { didSet { needsDisplay = true } }
    /// The title-bar box held down: 0 close, 1 zoom, 2 collapse.
    private var pressedBox = -1 { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    /// A window with a close or a zoom box (a document window, a modeless
    /// dialog) has the wide frame round a black-lined content region (HIG
    /// 3-9, 5-3); a movable modal dialog and an alert a thin one (3-2, 3-5).
    var document: Bool { titled && (closable || zoomable) }
    var side: CGFloat { document ? 6 : 3 }
    /// A movable modal dialog's bevel runs under its title bar too.
    var topInset: CGFloat { titled ? Self.titleH + (document ? 0 : 2) : side }
    var content: NSRect {
        NSRect(x: side, y: topInset, width: bounds.width - 2 * side,
               height: bounds.height - topInset - side)
    }
    private var closeBox: NSRect { NSRect(x: 9, y: 5, width: 12, height: 12) }
    private var collapseBox: NSRect { NSRect(x: bounds.width - 21, y: 5, width: 12, height: 12) }
    private var zoomBox: NSRect { NSRect(x: bounds.width - 39, y: 5, width: 12, height: 12) }
    /// The boxes this frame has, by the `pressedBox` index.
    private var boxes: [(Int, NSRect)] {
        (closable ? [(0, closeBox)] : [])
            + (zoomable ? [(1, collapsible ? zoomBox : collapseBox)] : [])
            + (zoomable && collapsible ? [(2, collapseBox)] : [])
    }

    private static let alertLight = NSColor.rgb(0xFDABA9), alertDark = NSColor.rgb(0xFC7D78)

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        let active = Platinum.active(self)
        // The frame and title bar a darker gray than the content.
        Platinum.fill(b, titled ? Platinum.frameFace : Platinum.face)
        if !shaded { Platinum.fill(content, Platinum.face) }
        // An inactive window's frame is flat, in a gray outline.
        Platinum.outline(b, active ? .black : Platinum.shadow)
        if !active {
            if document && !shaded { Platinum.outline(content.insetBy(dx: -1, dy: -1), Platinum.shadow) }
        } else if document {
            // Lit outside, then the content sunk into it behind a black
            // line (HIG 3-9).
            Platinum.bevel(b.insetBy(dx: 1, dy: 1), Platinum.light, Platinum.frameShadow)
            if !shaded {
                Platinum.bevel(content.insetBy(dx: -2, dy: -2), Platinum.frameShadow, Platinum.light)
                Platinum.outline(content.insetBy(dx: -1, dy: -1), .black)
                if raisedContent { Platinum.bevel(content, Platinum.light, Platinum.shadow) }
            }
        } else if titled {
            // A movable modal dialog: a title bar, a black line under it,
            // and a two-point bevel round the content (HIG 3-2).
            Platinum.bevel(NSRect(x: 1, y: 1, width: b.width - 2, height: Self.titleH - 2),
                           Platinum.light, Platinum.frameShadow)
            Platinum.fill(NSRect(x: 1, y: Self.titleH - 1, width: b.width - 2, height: 1), .black)
            let f = NSRect(x: 1, y: Self.titleH, width: b.width - 2, height: b.height - Self.titleH - 1)
            Platinum.bevel(f, Platinum.face, Platinum.dark)
            Platinum.bevel(f.insetBy(dx: 1, dy: 1), Platinum.light, Platinum.frameShadow)
        } else {
            // A modal dialog's frame; an alert's is red (HIG 3-3, 3-5).
            let ring = b.insetBy(dx: 1, dy: 1)
            Platinum.bevel(ring, alert ? Self.alertLight : Platinum.gray(0xC7),
                           alert ? Self.alertDark : Platinum.gray(0x68))
            Platinum.bevel(ring.insetBy(dx: 1, dy: 1), Platinum.light, Platinum.gray(0xA9))
        }
        guard titled else { return }
        let titleWidth = min(Platinum.width(title), max(0, b.width - 120))
        let titleX = floor((b.width - titleWidth) / 2)
        if active {
            // The pinstripes, broken for the title and the boxes.
            let left: CGFloat = closable ? closeBox.maxX + 4 : 6
            let right = zoomable ? (collapsible ? zoomBox : collapseBox).minX - 4 : b.width - 6
            for (a, z) in [(left, titleX - 6), (titleX + titleWidth + 6, right)] {
                Platinum.pinstripes(from: a, to: z, top: 5, bottom: Self.titleH - 4)
            }
            for (boxKind, c) in boxes {
                Platinum.titleBox(c, boxKind, pressed: pressedBox == boxKind, ground: Platinum.frameFace)
            }
        }
        Platinum.text(title, in: NSRect(x: titleX, y: 1, width: titleWidth + 1, height: Self.titleH - 2),
                      color: active ? .black : Platinum.disabled)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard titled, point.y < Self.titleH else { return }
        if let (i, box) = boxes.first(where: { $0.1.insetBy(dx: -2, dy: -2).contains(point) }) {
            guard let window else { return }
            pressedBox = i
            var inside = true
            while let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
                inside = box.insetBy(dx: -2, dy: -2).contains(convert(event.locationInWindow, from: nil))
                if event.type == .leftMouseUp { break }
                pressedBox = inside ? i : -1
            }
            pressedBox = -1
            if inside { [onClose, onZoom, onCollapse][i]?() }
            return
        }
        if event.clickCount == 2 && zoomable { onCollapse?(); return }
        window?.performDrag(with: event)
    }
}

/// A project window's class. In the Mac OS 9 look it's borderless (its
/// frame is a `PlatinumMainFrame`), and in the Turbo Vision look too (a
/// `TVMainFrame`); a borderless window neither becomes key on its own nor
/// closes, zooms or minimizes from the Window menu.
final class MainWindow: NSWindow {
    private var unzoomed: NSRect?
    var borderless: Bool { !styleMask.contains(.titled) }
    /// Borderless and zoomed to fill the screen.
    var filled: Bool { unzoomed != nil && frame.size == screen?.visibleFrame.size }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func performClose(_ sender: Any?) {
        guard borderless else { return super.performClose(sender) }
        if delegate?.windowShouldClose?(self) ?? true { close() }
    }

    override func performMiniaturize(_ sender: Any?) {
        guard borderless else { return super.performMiniaturize(sender) }
        // The Mac OS 9 look rolls the window up rather than into the Dock.
        if let frame = contentView as? PlatinumMainFrame { frame.toggleShade() } else { miniaturize(sender) }
    }

    override func performZoom(_ sender: Any?) {
        guard borderless else { return super.performZoom(sender) }
        MainWindow.toggleFill(self, &unzoomed)
    }

    /// A borderless window's zoom: fill the screen, and back to
    /// `unzoomed` (where it was before) when it already does.
    static func toggleFill(_ window: NSWindow, _ unzoomed: inout NSRect?) {
        guard let visible = window.screen?.visibleFrame else { return }
        if let u = unzoomed, window.frame.size == visible.size {
            unzoomed = nil
            window.setFrame(u, display: true)
        } else {
            unzoomed = window.frame
            window.setFrame(visible, display: true)
        }
    }
}

/// A look's own window frame (`PlatinumMainFrame`, `TVMainFrame`): a
/// borderless window's content view, holding the cell grid.
protocol LookFrame: NSView {
    var retroShadow: RetroShadow? { get set }
    func layoutChrome()
}

extension PlatinumMainFrame: LookFrame {}
extension TVMainFrame: LookFrame {}

/// Make `window` borderless inside `frame` (which holds `cell`) at `f`,
/// under the look's shadow.
func installLookFrame(
    _ window: NSWindow, _ frame: LookFrame, cell: NSView, at f: NSRect,
    background: NSColor, shadow: (NSWindow) -> RetroShadow
) {
    window.styleMask = [.borderless, .miniaturizable, .resizable]
    window.backgroundColor = background
    window.contentView = frame
    window.setFrame(f, display: false)
    frame.retroShadow = shadow(window)
    frame.layoutChrome()
    window.makeFirstResponder(cell)
}

/// Take `window` out of `frame` and back into the system's frame (and
/// shadow), `cell` its content again, at `f`.
func removeLookFrame(_ window: NSWindow, _ frame: LookFrame, cell: NSView, at f: NSRect) {
    frame.retroShadow?.detach(restoreSystemShadow: true)
    cell.removeFromSuperview()
    window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
    window.contentView = cell
    window.setFrame(f, display: true)
    window.makeFirstResponder(cell)
}

/// The Turbo Vision look's project window: borderless, with the grid one
/// cell in from the sides and below a title row, inside a ring of cells the
/// core paints (`tk_desktop_layout_frame`): the close box, the proxy icon's
/// cells, the title and the zoom box. The grid's last row is the status
/// bar, outside the frame; the core draws the frame's bottom border on the
/// row above its tab bar.
///
/// The ring is window chrome: the title row drags the window (a double
/// click zooms it, per the system setting), the close box closes the
/// project, the zoom box enters full screen (Option-click: fills the
/// screen instead, as the green button does), and the sides and bottom
/// corners resize. The proxy icon is the focused file's: drag it, or
/// ⌘-click it or the title for the path menu.
final class TVMainFrame: NSView, NSDraggingSource {
    let cell: CellView
    /// The ring's grid, as large as the window. Hidden: only the title row
    /// and the two side columns of it show, and a view is backed by pixels
    /// for all of its bounds (26 MB for a full-screen one at 2x), so
    /// `strips` draw those parts of it instead.
    let chrome = CellView()
    private let strips = [TVRingStrip(), TVRingStrip(), TVRingStrip()]
    var retroShadow: RetroShadow?
    private let icon = TVProxyIcon()
    private var info: [String: Any] = [:]
    private var infoData = Data()

    init(cell: CellView) {
        self.cell = cell
        super.init(frame: .zero)
        chrome.surface = .frame
        chrome.handle = cell.handle
        chrome.isHidden = true
        chrome.standIns = strips
        icon.imageScaling = .scaleProportionallyDown
        addSubview(chrome)
        for s in strips {
            s.grid = chrome
            s.onMouse = { [weak self] e in self?.frameMouse(e) }
            addSubview(s)
        }
        addSubview(cell)
        addSubview(icon)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    /// The window's grid, ring included.
    var cols: Int { max(12, Int(bounds.width / CELL_W)) }
    var rows: Int { max(6, Int(bounds.height / CELL_H)) }

    override func resizeSubviews(withOldSize oldSize: NSSize) { layoutChrome() }

    /// Whole cells: the ring on the window's grid, the core's grid inside it.
    /// Rerun every poll, since a font change moves the cell size.
    func layoutChrome() {
        let c = CGFloat(cols), r = CGFloat(rows)
        let ring = NSRect(x: 0, y: 0, width: c * CELL_W, height: r * CELL_H)
        if chrome.frame != ring {
            chrome.frame = ring
            chrome.redraw()
            window?.invalidateCursorRects(for: self)
        }
        let inner = NSRect(x: CELL_W, y: CELL_H, width: (c - 2) * CELL_W, height: (r - 1) * CELL_H)
        if cell.frame != inner { cell.frame = inner }
        // The ring around the grid: the title row and the two side columns.
        let side = (r - 1) * CELL_H
        strips[0].show(NSRect(x: 0, y: 0, width: ring.width, height: CELL_H))
        strips[1].show(NSRect(x: 0, y: CELL_H, width: CELL_W, height: side))
        strips[2].show(NSRect(x: (c - 1) * CELL_W, y: CELL_H, width: CELL_W, height: side))
        placeIcon()
    }

    /// Adopt a `tk_desktop_frame_info` payload and repaint the ring if it
    /// changed. True when anything did.
    func poll(info data: Data?) -> Bool {
        layoutChrome()
        var changed = false
        if let data = data, data != infoData {
            infoData = data
            info = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            placeIcon()
            changed = true
        }
        if chrome.pollFrame() { chrome.needsDisplay = true; changed = true }
        return changed
    }

    private var path: String { info["path"] as? String ?? "" }
    private var iconCol: Int { path.isEmpty ? -1 : info["icon"] as? Int ?? -1 }

    private func placeIcon() {
        let x = iconCol
        icon.isHidden = x < 0
        guard x >= 0 else { return }
        let side = min(2 * CELL_W, CELL_H)
        icon.frame = NSRect(x: CGFloat(x) * CELL_W + (2 * CELL_W - side) / 2,
                            y: (CELL_H - side) / 2, width: side, height: side)
        if icon.path != path {
            icon.path = path
            icon.image = NSWorkspace.shared.icon(forFile: path)
        }
    }

    override func resetCursorRects() {
        let c = CGFloat(cols), r = CGFloat(rows)
        let side = (r - 2) * CELL_H
        addCursorRect(NSRect(x: 0, y: CELL_H, width: CELL_W, height: side), cursor: .resizeLeftRight)
        addCursorRect(NSRect(x: (c - 1) * CELL_W, y: CELL_H, width: CELL_W, height: side),
                      cursor: .resizeLeftRight)
    }

    private func frameMouse(_ event: NSEvent) {
        guard let window else { return }
        let p = chrome.convert(event.locationInWindow, from: nil)
        let x = Int(p.x / CELL_W), y = Int(p.y / CELL_H)
        let c = cols, r = rows
        guard y == 0 else {
            // The sides resize; the bottom corners (above the tab bar and
            // the status bar) and the cells below them resize down as well.
            if x == 0 || x >= c - 1 { resize(left: x == 0, down: y >= r - 3) }
            return
        }
        if (1...3).contains(x) {
            if pressed(cellsFrom: 1, to: 3) { window.performClose(nil) }
            return
        }
        if (c - 4...c - 2).contains(x) {
            if pressed(cellsFrom: c - 4, to: c - 2) { zoom(fill: event.modifierFlags.contains(.option)) }
            return
        }
        let t = info["title"] as? [Int] ?? []
        let onIcon = iconCol >= 0 && (x == iconCol || x == iconCol + 1)
        let onTitle = t.count == 2 && t[0] >= 0 && x >= t[0] && x < t[1]
        if (onIcon || onTitle) && !path.isEmpty && event.modifierFlags.contains(.command) {
            pathMenu()
            return
        }
        if onIcon {
            dragIcon(event)
            return
        }
        if event.clickCount == 2 {
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "Minimize": window.performMiniaturize(nil)
            case "None": break
            default: window.performZoom(nil)
            }
            return
        }
        window.performDrag(with: event)
    }

    /// Track a press on title-row cells `a...b`: true when it's released
    /// over them.
    private func pressed(cellsFrom a: Int, to b: Int) -> Bool {
        guard let window else { return false }
        let box = NSRect(x: CGFloat(a) * CELL_W, y: 0, width: CGFloat(b - a + 1) * CELL_W, height: CELL_H)
        while let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if event.type == .leftMouseUp { return box.contains(chrome.convert(event.locationInWindow, from: nil)) }
        }
        return false
    }

    private func zoom(fill: Bool) {
        guard let window else { return }
        if fill && !window.styleMask.contains(.fullScreen) {
            window.performZoom(nil)
        } else {
            window.toggleFullScreen(nil)
        }
    }

    /// Drag a side (or a bottom corner, `down`) in whole cells, the opposite
    /// side and the top staying put.
    private func resize(left: Bool, down: Bool) {
        guard let window else { return }
        trackCellResize(window, left: left, down: down, minCols: 40, minRows: 12)
    }

    /// A press on the proxy icon: past a few points of motion, drag the file.
    private func dragIcon(_ down: NSEvent) {
        guard let window else { return }
        let start = down.locationInWindow
        while let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if event.type == .leftMouseUp { return }
            let q = event.locationInWindow
            if hypot(q.x - start.x, q.y - start.y) > 3 {
                let item = NSDraggingItem(pasteboardWriter: URL(fileURLWithPath: path) as NSURL)
                item.setDraggingFrame(icon.frame, contents: icon.image)
                beginDraggingSession(with: [item], event: down, source: self)
                return
            }
        }
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        [.copy, .link, .generic]
    }

    /// The path menu a ⌘-click on a title bar's proxy icon shows: the file,
    /// then each folder up to the volume. Picking one shows it in Finder.
    private func pathMenu() {
        let menu = NSMenu()
        var url = URL(fileURLWithPath: path).standardizedFileURL
        while true {
            let item = NSMenuItem(title: FileManager.default.displayName(atPath: url.path),
                                  action: #selector(revealPath(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = url
            let img = NSWorkspace.shared.icon(forFile: url.path)
            img.size = NSSize(width: 16, height: 16)
            item.image = img
            menu.addItem(item)
            if url.path == "/" { break }
            url = url.deletingLastPathComponent()
        }
        let x = CGFloat(max(iconCol, 0)) * CELL_W
        menu.popUp(positioning: menu.items.first, at: NSPoint(x: x, y: CELL_H), in: self)
    }

    @objc private func revealPath(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

/// The Turbo Vision look's dialog window: a declarative dialog (a picker,
/// Project Settings, …) out of the project window, as the other looks show
/// them. Borderless; the core paints all of it, frame included
/// (`tk_desktop_surface_layout`). The title row drags it, the close box is
/// the core's, and the sides and bottom corners resize the ones that can be
/// (the large dialogs); the rest follow the size the core asks for. (The
/// git view has a window of its own, `TVGitWindow`.) Modal like the in-grid dialog: a click on the project
/// window hands the keyboard straight back.
final class TVDialogWindow: NSObject {
    let view: CellView
    weak var mainView: CellView?
    private let window: TVCellWindow
    private var shadow: RetroShadow?
    private var kind = ""
    private var size = (cols: 0, rows: 0)
    private var resizable = false
    private var userSized = false
    private var cellSize = NSSize.zero

    init(mainView: CellView, view: CellView) {
        self.view = view
        self.mainView = mainView
        window = TVCellWindow.make(NSRect(x: 0, y: 0, width: 400, height: 200), view: view)
        super.init()
        window.isReleasedWhenClosed = false
        view.onChromeMouse = { [weak self] e in self?.chromeMouse(e) ?? false }
    }

    func present(in parent: NSWindow) {
        place(over: parent)
        parent.addChildWindow(window, ordered: .above)
        window.makeKeyAndOrderFront(nil)
        shadow = RetroShadow(under: window)
        window.makeFirstResponder(view)
    }

    func dismiss() {
        view.onChromeMouse = nil
        view.handle = 0          // the project window's view owns the handle
        shadow?.detach()
        shadow = nil
        window.parent?.removeChildWindow(window)
        window.orderOut(nil)
    }

    /// Adopt the core's `{kind, title, cols, rows, resizable}` and repaint.
    func update(_ spec: [String: Any]) -> Bool {
        var changed = false
        let k = spec["kind"] as? String ?? ""
        let c = spec["cols"] as? Int ?? 40, r = spec["rows"] as? Int ?? 10
        window.title = spec["title"] as? String ?? ""
        if k != kind {
            // Another dialog in the same window: its own size again.
            kind = k
            userSized = false
        }
        resizable = spec["resizable"] as? Bool ?? false
        let cell = NSSize(width: CELL_W, height: CELL_H)
        if (c, r) != size || cell != cellSize {
            size = (c, r)
            cellSize = cell
            if !userSized, let p = window.parent { place(over: p); changed = true }
        }
        // Modal: the project window taking the key (a click on it) hands
        // the keyboard straight back.
        if let p = window.parent, p.isKeyWindow { window.makeKey() }
        if window.isVisible && window.occlusionState.contains(.visible) && view.pollFrame() {
            view.needsDisplay = true
            changed = true
        }
        return changed
    }

    /// The core's size, centered over `parent` in its upper third.
    private func place(over parent: NSWindow) {
        let w = CGFloat(size.cols) * CELL_W, h = CGFloat(size.rows) * CELL_H
        let parentFrame = parent.frame
        let top = parentFrame.maxY - max(CELL_H, (parentFrame.height - h) / 3)
        window.setFrame(NSRect(x: floor(parentFrame.midX - w / 2), y: floor(top - h), width: w, height: h),
                     display: true)
        view.redraw()
    }

    private func chromeMouse(_ event: NSEvent) -> Bool {
        Self.chromeMouse(event, view: view, resizable: resizable) { [weak self] in self?.userSized = true }
    }

    /// A Turbo Vision-framed window's chrome, which the core paints in
    /// `view`'s cells: the title row drags the window (the close box is the
    /// core's); the sides and bottom corners resize a resizable one, in
    /// whole cells, the top and the opposite side staying put.
    static func chromeMouse(_ event: NSEvent, view: CellView, resizable: Bool,
                            resized: () -> Void = {}) -> Bool {
        guard let window = view.window else { return false }
        let p = view.convert(event.locationInWindow, from: nil)
        let x = Int(p.x / CELL_W), y = Int(p.y / CELL_H)
        let c = view.cols(), r = view.rows()
        if y == 0 {
            if (1...3).contains(x) { return false }
            window.performDrag(with: event)
            return true
        }
        guard resizable && (x == 0 || x >= c - 1) else { return false }
        trackCellResize(window, left: x == 0, down: y >= r - 1, minCols: 40, minRows: 10) {
            resized()
            view.redraw()
        }
        return true
    }
}

/// A borderless window doesn't become key on its own.
final class TVCellWindow: NSWindow {
    override var canBecomeKey: Bool { true }

    /// A Turbo Vision cell window: borderless (the core paints the frame
    /// in `view`'s cells, which fill it), black under the grid.
    static func make(_ rect: NSRect, _ style: NSWindow.StyleMask = [], view: NSView,
                     deferred: Bool = true) -> TVCellWindow {
        let w = TVCellWindow(contentRect: rect, styleMask: style.union(.borderless),
                                 backing: .buffered, defer: deferred)
        w.backgroundColor = .black
        w.acceptsMouseMovedEvents = true
        w.contentView = view
        return w
    }
}

/// `x` cut down to a whole number of `cell`s, and at least `minCells`.
func snapCells(_ x: CGFloat, _ cell: CGFloat, min minCells: CGFloat = 0) -> CGFloat {
    max(minCells * cell, (x / cell).rounded(.down) * cell)
}

/// Follow a resize drag of `window` from the mouse-down until the button
/// comes up, keeping the grid inside its `chrome` a whole number of cells
/// (at least `minCols` × `minRows`): `left` drags the left side (else the
/// right) and `down` the bottom too; the top and the opposite side stay
/// put. `step` runs after each change of frame.
func trackCellResize(_ window: NSWindow, left: Bool, down: Bool, chrome: NSSize = .zero,
                     minCols: CGFloat, minRows: CGFloat, step: () -> Void = {}) {
    let start = NSEvent.mouseLocation
    let f0 = window.frame
    while let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
        let p = NSEvent.mouseLocation
        let w = f0.width - chrome.width + (left ? start.x - p.x : p.x - start.x)
        let h = f0.height - chrome.height + (down ? start.y - p.y : 0)
        let frameWidth = snapCells(w, CELL_W, min: minCols) + chrome.width
        let frameHeight = snapCells(h, CELL_H, min: minRows) + chrome.height
        window.setFrame(NSRect(x: left ? f0.maxX - frameWidth : f0.minX, y: f0.maxY - frameHeight, width: frameWidth, height: frameHeight),
                     display: true)
        step()
        if event.type == .leftMouseUp { break }
    }
}

/// `f` shrunk (and, if need be, shifted) to lie wholly inside the visible
/// frame of the display it will show on: the one holding most of it, else
/// `fallback`. A frame remembered from a larger display, or a default sized
/// off something bigger than this screen, would otherwise hang off the edge.
func frameFittedToScreen(_ f: NSRect, fallback: NSScreen?) -> NSRect {
    func overlap(_ s: NSScreen) -> CGFloat {
        let r = s.visibleFrame.intersection(f)
        return r.isNull ? 0 : r.width * r.height
    }
    let best = NSScreen.screens.filter { overlap($0) > 0 }.max { overlap($0) < overlap($1) }
    guard let screen = best ?? fallback ?? NSScreen.main else { return f }
    let visible = screen.visibleFrame
    let w = min(f.width, visible.width), h = min(f.height, visible.height)
    let x = min(max(f.minX, visible.minX), visible.maxX - w)
    let top = max(min(f.maxY, visible.maxY), visible.minY + h)
    return NSRect(x: x, y: top - h, width: w, height: h)
}

/// Where a project's git window sits. By default it's *docked*: a child
/// window covering the project window it came from, the two frames kept
/// in sync both ways, so moving or resizing either moves or resizes both.
/// The title bar's dock box (each look has one) floats it into a window
/// of its own, and back. Both the choice and the floating frame are
/// remembered per display configuration (`displayConfigKey`) like the
/// project window and the floating panels, so it comes back on the screen
/// it was left on — and at a default when that screen isn't attached.
final class GitWindowPlacement {
    private weak var window: NSWindow?
    private weak var parent: NSWindow?
    private let project: String?
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?
    private var syncing = false
    private(set) var docked = true
    /// Snap a frame to the look's grid (the Turbo Vision look's whole cells).
    var snap: (NSRect) -> NSRect = { $0 }
    /// Where a floating window goes with no remembered frame, given the
    /// project window.
    var defaultFrame: (NSWindow) -> NSRect = { $0.frame }
    /// The window was docked (true) or floated: update the dock box.
    var onDockChange: ((Bool) -> Void)?

    init(window: NSWindow, parent: NSWindow, project: String?) {
        self.window = window
        self.parent = parent
        self.project = project
    }

    /// Place the window, docked or floating as it was last left, and
    /// follow moves and resizes from here on.
    func start() {
        if let project = project { docked = AppController.shared?.savedGitDocked(project) ?? true }
        apply()
        guard let window, let parent = parent, observers.isEmpty else { return }
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            observers.append(NotificationCenter.default.addObserver(
                forName: name, object: window, queue: .main) { [weak self] _ in self?.windowChanged() })
            observers.append(NotificationCenter.default.addObserver(
                forName: name, object: parent, queue: .main) { [weak self] _ in self?.parentChanged() })
        }
    }

    /// The dock box: float a docked window, dock a floating one.
    func toggle() {
        if !docked { flush() }
        docked.toggle()
        if let project = project { AppController.shared?.recordGitDocked(project, docked) }
        apply()
    }

    /// Docked, get out of the way of the project window it covers (a file
    /// was just opened from the view): hide until `reveal`.
    func stepAside() {
        guard docked, let window else { return }
        window.parent?.removeChildWindow(window)
        window.orderOut(nil)
    }

    /// Back over the project window if it stepped aside; the caller orders
    /// it front.
    func reveal() {
        if docked, window?.parent == nil { apply() }
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        flush()
        if let window, window.parent != nil { window.parent?.removeChildWindow(window) }
    }

    private func apply() {
        guard let window, let parent = parent else { return }
        syncing = true
        defer { syncing = false }
        if docked {
            if window.parent !== parent { parent.addChildWindow(window, ordered: .above) }
            let f = snap(parent.frame)
            if window.frame != f { window.setFrame(f, display: window.isVisible) }
        } else {
            if window.parent != nil { window.parent?.removeChildWindow(window) }
            if !restore() { window.setFrame(snap(defaultFrame(parent)), display: window.isVisible) }
            let frame = window.frame
            let fitted = snap(frameFittedToScreen(frame, fallback: parent.screen))
            if fitted != frame { window.setFrame(fitted, display: window.isVisible) }
        }
        onDockChange?(docked)
    }

    /// The remembered floating frame, if one lands on a screen.
    private func restore() -> Bool {
        guard let project = project, let window,
              let f = AppController.shared?.savedGitFrame(project),
              NSScreen.screens.contains(where: { $0.visibleFrame.intersects(f) })
        else { return false }
        window.setFrame(snap(f), display: window.isVisible)
        return true
    }

    /// Docked, the project window follows the git window's moves and
    /// resizes; floating, they're remembered.
    private func windowChanged() {
        guard !syncing, let window else { return }
        guard docked else { return schedule() }
        guard let parent = parent, parent.frame != window.frame else { return }
        syncing = true
        defer { syncing = false }
        // Moving a parent carries its child windows along, and the git
        // window is its child: it would move a second time by the same
        // amount, so every drag event doubled the offset and the pair
        // ran off screen. Let go of it while the parent catches up.
        let attached = window.parent === parent
        if attached { parent.removeChildWindow(window) }
        parent.setFrame(window.frame, display: true)
        if attached { parent.addChildWindow(window, ordered: .above) }
    }

    /// Docked, the git window follows the project window.
    private func parentChanged() {
        guard !syncing, docked, let window, let parent = parent else { return }
        let f = snap(parent.frame)
        guard window.frame != f else { return }
        syncing = true
        window.setFrame(f, display: true)
        syncing = false
    }

    /// Debounced, like the project window's: one write per gesture.
    private func schedule() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
            self?.timer = nil
            self?.save()
        }
    }

    private func flush() {
        if timer != nil { save() }
        timer?.invalidate()
        timer = nil
    }

    private func save() {
        guard !docked, let project = project, let window, window.isVisible else { return }
        AppController.shared?.recordGitFrame(project, window.frame)
    }
}

/// The git view in the Turbo Vision look: a borderless window of its own
/// whose cells the core paints, frame and close box included
/// (`tk_desktop_surface_layout`). Not modal — the project window stays live
/// beside it. The title row drags it and the sides and bottom corners
/// resize it, as on a dialog window.
final class TVGitWindow: NSObject, GitSurface {
    var look: String { "tv" }
    var onAfterAction: (() -> Void)?
    let view: CellView
    weak var mainView: CellView?
    private let window: TVCellWindow
    private var shadow: RetroShadow?
    private var placement: GitWindowPlacement?
    private var lastData = Data()
    var gitWindow: NSWindow { window }
    var gitPlacement: GitWindowPlacement? { placement }

    init(mainView: CellView, view: CellView) {
        self.view = view
        self.mainView = mainView
        window = TVCellWindow.make(NSRect(x: 0, y: 0, width: 400, height: 200),
                                    [.miniaturizable, .resizable], view: view)
        super.init()
        window.isReleasedWhenClosed = false
        window.title = "Local changes"
        view.onChromeMouse = { [weak self] e in
            guard let self = self else { return false }
            // The dock box, where a window's zoom box sits (`paint_git_window`).
            let p = self.view.convert(e.locationInWindow, from: nil)
            let x = Int(p.x / CELL_W), c = self.view.cols()
            if Int(p.y / CELL_H) == 0, c >= 12, (c - 4...c - 2).contains(x) {
                self.placement?.toggle()
                return true
            }
            return TVDialogWindow.chromeMouse(e, view: self.view, resizable: true)
        }
    }

    func present(in parent: NSWindow) {
        let p = GitWindowPlacement(window: window, parent: parent, project: mainView?.project)
        p.snap = { f in
            let w = snapCells(f.width, CELL_W, min: 40), h = snapCells(f.height, CELL_H, min: 10)
            return NSRect(x: f.minX, y: f.maxY - h, width: w, height: h)
        }
        p.defaultFrame = { pw in
            // The grid's size for it: most of the project window, near its top.
            let parentFrame = pw.frame
            let w = snapCells(parentFrame.width * 0.9, CELL_W, min: 60)
            let h = snapCells(parentFrame.height - 4 * CELL_H, CELL_H, min: 16)
            return NSRect(x: floor(parentFrame.midX - w / 2), y: floor(parentFrame.maxY - 2 * CELL_H - h), width: w, height: h)
        }
        p.onDockChange = { [weak self] docked in
            guard let self = self, let handle = self.mainView?.handle, handle != 0 else { return }
            tk_desktop_set_git_docked(handle, docked ? 1 : 0)
            self.view.redraw()
        }
        placement = p
        p.start()
        view.invalidateFrame()
        window.makeKeyAndOrderFront(nil)
        shadow = RetroShadow(under: window)
        window.makeFirstResponder(view)
    }

    func dismiss() {
        placement?.stop()
        placement = nil
        view.onChromeMouse = nil
        view.handle = 0          // the project window's view owns the handle
        shadow?.detach()
        shadow = nil
        window.orderOut(nil)
    }

    /// Adopt the core's `{title}` and repaint.
    func update(_ data: Data) -> Bool {
        var changed = false
        if data != lastData {
            lastData = data
            let spec = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            window.title = spec?["title"] as? String ?? "Local changes"
            changed = true
        }
        shadow?.ensureAttached()
        if window.isVisible && window.occlusionState.contains(.visible) && view.pollFrame() {
            view.needsDisplay = true
            changed = true
        }
        return changed
    }

    func closeClicked() {
        guard let v = mainView, v.handle != 0 else { return }
        if tk_desktop_git_close(v.handle) == 0 { NSSound.beep() }
        onAfterAction?()
        // Hide the window now, before it draws the core's closed (blank) view.
        _ = AppController.shared?.pollGit(v)
    }
}

/// A hard-edged retro drop shadow under a window, in place of the system's
/// soft one: `offset` right and down, a translucent `color` that dims
/// whatever it falls on. The Turbo Vision look's is two cells wide down the
/// right from the second row and one row tall along the bottom from the
/// third column (as `paint_drop_shadow` does in the grid); the Mac OS 9
/// look's is a point (`Platinum.castShadow`). A click-through child window
/// ordered below its owner, so it moves with it; resizes and full screen
/// are followed by notification, and a window frame's per-tick poll calls
/// `ensureAttached` for an owner that came on screen unannounced.
final class RetroShadow {
    private weak var owner: NSWindow?
    private let window: NSWindow
    private let offset: () -> NSSize
    private var observers: [NSObjectProtocol] = []
    private var fullScreen = false

    init(under owner: NSWindow,
         offset: @escaping () -> NSSize = { NSSize(width: 2 * CELL_W, height: CELL_H) },
         color: NSColor = NSColor(white: 0, alpha: 0.6)) {
        self.owner = owner
        self.offset = offset
        window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        let view = RetroShadowView()
        view.wantsLayer = true
        view.offset = offset
        view.color = color
        window.contentView = view
        owner.hasShadow = false
        let center = NotificationCenter.default
        let names: [(NSNotification.Name, Bool?)] = [
            (NSWindow.didResizeNotification, nil), (NSWindow.didMoveNotification, nil),
            (NSWindow.didDeminiaturizeNotification, nil),
            (NSWindow.didChangeOcclusionStateNotification, nil),
            (NSWindow.willEnterFullScreenNotification, true), (NSWindow.didExitFullScreenNotification, false),
        ]
        for (name, full) in names {
            observers.append(center.addObserver(forName: name, object: owner, queue: .main) { [weak self] _ in
                if let full = full { self?.fullScreen = full }
                self?.sync()
            })
        }
        fullScreen = owner.styleMask.contains(.fullScreen)
        sync()
    }

    /// Take the shadow off for good; with `restoreSystemShadow`, hand the
    /// owner back the system's.
    func detach(restoreSystemShadow: Bool = false) {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if let o = owner {
            o.removeChildWindow(window)
            if restoreSystemShadow { o.hasShadow = true }
        }
        window.orderOut(nil)
    }

    /// Attach to an owner that is on screen now. A shadow made before its
    /// owner showed (a project window restored at launch) can miss the
    /// moment it did: an app launched in the background never makes it
    /// key, and its occlusion change can come before anyone listens.
    func ensureAttached() {
        guard let o = owner, !fullScreen, o.isVisible, window.parent == nil else { return }
        sync()
    }

    /// Follow the owner's frame; hidden in (or entering) full screen.
    func sync() {
        guard let o = owner else { return }
        if fullScreen || !o.isVisible {
            if window.parent != nil { o.removeChildWindow(window) }
            window.orderOut(nil)
            return
        }
        let f = o.frame
        let d = offset()
        window.setFrame(NSRect(x: f.minX + d.width, y: f.minY - d.height, width: f.width, height: f.height),
                     display: false)
        window.contentView?.needsDisplay = true
        if window.parent == nil { o.addChildWindow(window, ordered: .below) }
    }
}

/// The L that shows past the owner, as two colored layers: nothing is
/// drawn, so the window (as large as its owner) has no backing store. A
/// view that fills the two strips itself costs the whole rectangle in
/// pixels, 26 MB under a full-screen window at 2x.
private final class RetroShadowView: NSView {
    var offset: () -> NSSize = { .zero }
    var color = NSColor.black
    private let below = CALayer(), beside = CALayer()

    override var wantsUpdateLayer: Bool { true }

    /// The two strips, which don't overlap, so nothing doubles up where
    /// they meet.
    private var strips: (below: NSRect, beside: NSRect) {
        let b = bounds, d = offset()
        return (NSRect(x: 0, y: 0, width: b.width, height: d.height),
                NSRect(x: b.width - d.width, y: d.height, width: d.width, height: b.height - d.height))
    }

    override func updateLayer() {
        guard let l = layer else { return }
        if below.superlayer == nil { l.addSublayer(below); l.addSublayer(beside) }
        // Not animated: the shadow moves with its owner.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        below.backgroundColor = color.cgColor
        beside.backgroundColor = color.cgColor
        (below.frame, beside.frame) = strips
        CATransaction.commit()
    }

    /// For `captureWindowPNG`, which draws the shadow into its own image;
    /// on screen the view updates its layers and this is never called.
    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        strips.below.fill()
        strips.beside.fill()
    }
}

/// One part of the Turbo Vision ring: it draws `grid`'s cells under its
/// own rectangle, in `grid`'s coordinates (its bounds start where its frame
/// does), and hands its clicks to the frame.
final class TVRingStrip: NSView {
    weak var grid: CellView?
    var onMouse: ((NSEvent) -> Void)?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    // A layer of its own: views without one are drawn into a layer they
    // share, as large as all of them together, which is the whole window.
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Cover `rect` of the ring (the frame view's coordinates, which are
    /// the ring's).
    func show(_ rect: NSRect) {
        guard frame != rect || bounds.origin != rect.origin else { return }
        frame = rect
        setBoundsOrigin(rect.origin)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let grid = grid, let context = NSGraphicsContext.current?.cgContext else { return }
        // Clipped by hand: a view's pixels cover what was drawn, not its
        // bounds, and the grid draws the whole ring.
        context.saveGState()
        context.clip(to: bounds)
        grid.draw(dirtyRect)
        context.restoreGState()
    }
    override func mouseDown(with event: NSEvent) { onMouse?(event) }
}

/// The proxy icon over its two cells of the frame's title row. Clicks go
/// through to the ring, which owns the gestures.
final class TVProxyIcon: NSImageView {
    var path = ""
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The Mac OS 9 look's project window: the Settings window's frame and
/// title bar around a tab strip and the cell grid, a grow box in the
/// bottom-right corner.
final class PlatinumMainFrame: PlatinumFrameView {
    let cell: CellView
    let tabs = PlatinumTabStrip()
    /// View ▸ Projects as Tabs: the project tabs, over the file tabs.
    let projectTabs = PlatinumTabStrip()
    var retroShadow: RetroShadow?
    private let grow = PlatinumGrowBox()
    private var observers: [NSObjectProtocol] = []

    init(cell: CellView) {
        self.cell = cell
        super.init(frame: .zero)
        closable = true
        zoomable = true
        tabs.isHidden = true
        projectTabs.isHidden = true
        addSubview(projectTabs)
        addSubview(tabs)
        addSubview(cell)
        addSubview(grow)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        // object: nil would observe every window's key changes.
        guard let window else { return }
        observers = Platinum.observeKeyState(of: window) { [weak self] in
            if let self = self { Platinum.activeChanged(self) }
        }
    }

    /// Show or hide the tab strip; true when that changed.
    func showTabs(_ on: Bool) -> Bool {
        if tabs.isHidden != on { return false }
        tabs.isHidden = !on
        layoutChrome()
        return true
    }

    /// Show or hide the project tab strip; true when that changed.
    func showProjectTabs(_ on: Bool) -> Bool {
        if projectTabs.isHidden != on { return false }
        projectTabs.isHidden = !on
        layoutChrome()
        return true
    }

    /// The tab strips' height together.
    private var stripsH: CGFloat {
        (tabs.isHidden ? 0 : PlatinumTabStrip.height) + (projectTabs.isHidden ? 0 : PlatinumTabStrip.height)
    }

    /// The window frame and the grid's size differ by this.
    var chrome: NSSize {
        NSSize(width: 2 * side, height: topInset + side + stripsH)
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) { layoutChrome() }

    /// The size the window unrolls to while it's rolled up.
    private var unrolledSize: NSSize?

    /// The window's frame unrolled — its own unless it's rolled up. What
    /// gets saved and kept across a change of look, so a rolled-up window
    /// comes back at its size.
    var restingFrame: NSRect? {
        guard let w = window else { return nil }
        guard let s = unrolledSize else { return w.frame }
        return NSRect(x: w.frame.minX, y: w.frame.maxY - s.height, width: s.width, height: s.height)
    }

    /// WindowShade, as on Mac OS 8 and 9: the collapse box (or a double
    /// click on the title bar) rolls the window up to its title bar, its top
    /// staying put, and again rolls it back down. The grid keeps its size
    /// meanwhile — the window just clips it away — so nothing relays out.
    func toggleShade() {
        guard let window else { return }
        let frame = window.frame
        if let s = unrolledSize {
            unrolledSize = nil
            shaded = false
            window.setFrame(NSRect(x: frame.minX, y: frame.maxY - s.height, width: s.width, height: s.height), display: true)
            window.makeFirstResponder(cell)
        } else {
            unrolledSize = frame.size
            shaded = true
            // Typing would go to an editor nobody can see.
            window.makeFirstResponder(nil)
            window.setFrame(NSRect(x: frame.minX, y: frame.maxY - Self.titleH, width: frame.width, height: Self.titleH),
                         display: true)
        }
    }

    func layoutChrome() {
        guard unrolledSize == nil else { return }
        let c = content
        let projectTabsHeight = projectTabs.isHidden ? 0 : PlatinumTabStrip.height
        projectTabs.frame = NSRect(x: c.minX, y: c.minY, width: c.width, height: projectTabsHeight)
        let fileTabsHeight = tabs.isHidden ? 0 : PlatinumTabStrip.height
        tabs.frame = NSRect(x: c.minX, y: c.minY + projectTabsHeight, width: c.width, height: fileTabsHeight)
        let th = projectTabsHeight + fileTabsHeight
        // Whole cells only; a leftover strip stays the frame's gray.
        let w = max(CELL_W, floor(c.width / CELL_W) * CELL_W)
        let h = max(CELL_H, floor((c.height - th) / CELL_H) * CELL_H)
        let f = NSRect(x: c.minX, y: c.minY + th, width: w, height: h)
        if cell.frame != f { cell.frame = f }
        let g = PlatinumGrowBox.size
        grow.frame = growUnder.map {
            let r = convert($0, from: cell)
            return NSRect(x: r.minX, y: r.maxY, width: g, height: g)
        } ?? NSRect(x: c.maxX - g, y: c.maxY - g, width: g, height: g)
        needsDisplay = true
    }

    /// The editor's scroll bar, in the grid's coordinates: the grow box
    /// goes at its foot, as on a Mac OS 9 document window, rather than over
    /// the status bar's end in the corner.
    var growUnder: NSRect? {
        didSet { if growUnder != oldValue { layoutChrome() } }
    }
}

/// The grow box: drag to resize the window, its top-left corner staying put.
final class PlatinumGrowBox: NSView {
    static let size: CGFloat = 2 * CELL_W
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        Platinum.fill(b, Platinum.face)
        Platinum.fill(NSRect(x: 0, y: 0, width: b.width, height: 1), .black)
        Platinum.fill(NSRect(x: 0, y: 0, width: 1, height: b.height), .black)
        guard Platinum.active(self) else { return }
        // Two overlapping windows, the classic glyph.
        for r in [NSRect(x: 7, y: 7, width: 6, height: 6), NSRect(x: 4, y: 4, width: 6, height: 6)] {
            Platinum.fill(r, Platinum.face)
            Platinum.outline(r, Platinum.dark)
            Platinum.fill(NSRect(x: r.minX + 1, y: r.minY + 1, width: r.width - 2, height: 1), Platinum.light)
            Platinum.fill(NSRect(x: r.minX + 1, y: r.minY + 1, width: 1, height: r.height - 2), Platinum.light)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let window, let frame = superview as? PlatinumMainFrame else { return }
        // Whole cells, so the grid fills the window.
        trackCellResize(window, left: false, down: true, chrome: frame.chrome, minCols: 40, minRows: 12)
    }
}

/// The Mac OS 9 look's tab strip, the Settings dialog's tabs over the
/// editor: one tab per window (`tk_desktop_tabs`) or, as the project
/// strip above it, one per project (`tk_desktop_project_tabs`). The
/// selected tab carries a close box, and an unsaved tab a dot where that
/// box goes.
final class PlatinumTabStrip: NSView {
    private static let tabH: CGFloat = 22
    /// Air between the title bar and the tabs' tops.
    private static let gap: CGFloat = 6
    static let height: CGFloat = gap + tabH + 1
    private static let minTabW: CGFloat = 60
    /// The close box / unsaved dot, left of the title.
    private static let slot: CGFloat = 16
    /// An unselected tab's face: darker than the HIG's 0xCE (kept by the
    /// Settings dialog's tabs), so the window's tabs read apart from the
    /// strip behind them and from the selected one.
    private static let unselectedBack = 0xBD
    /// The strip behind the tabs while the window isn't key: a step down
    /// from the frame's face, so a background window's tab row recedes.
    private static let inactiveBack = Platinum.gray(0xCE)

    private(set) var tabs: [TabInfo] = []
    private(set) var focused = -1
    private var lastData = Data()
    private var frames: [NSRect] = []
    private var layoutWidth: CGFloat = -1
    private var closePressed = false { didSet { needsDisplay = true } }
    private var scroll = TabStripScroll()
    var onSelect: ((Int) -> Void)?
    var onClose: ((Int) -> Void)?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        // Since macOS 14 a view draws past its bounds by default: a tab
        // scrolled to the edge would paint over the window frame.
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Adopt a `tk_desktop_tabs` or `tk_desktop_project_tabs` payload; true
    /// when it changed anything.
    func update(from data: Data) -> Bool {
        if data == lastData { return false }
        lastData = data
        guard let d = TabInfo.decode(data) else { return false }
        focused = d.focused
        tabs = d.tabs
        layoutWidth = -1
        needsDisplay = true
        return true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutWidth = -1
    }

    /// Every tab is as wide as its whole title; when they don't all fit
    /// the strip scrolls.
    private func layoutTabs() {
        guard layoutWidth != bounds.width else { return }
        layoutWidth = bounds.width
        let widths = tabs.map { max(Self.minTabW, ceil(Platinum.width($0.title)) + Self.slot + 30) }
        var x: CGFloat = 8

        frames = widths.map { w in
            defer { x += w - 1 }
            return NSRect(x: x, y: Self.gap, width: w, height: Self.tabH)
        }
        scroll.settle(frames: frames, focused: focused, width: bounds.width, margin: 8)
    }

    /// An event's location in the (scrolled) tab layout.
    private func local(_ event: NSEvent) -> NSPoint {
        layoutTabs()
        var point = convert(event.locationInWindow, from: nil)
        point.x += scroll.x
        return point
    }

    override func scrollWheel(with event: NSEvent) {
        layoutTabs()
        guard scroll.overflows(bounds.width) else { return super.scrollWheel(with: event) }
        if scroll.scroll(event, width: bounds.width) { needsDisplay = true }
    }

    private func tabRect(_ index: Int) -> NSRect {
        layoutTabs()
        return index < frames.count ? frames[index] : .zero
    }

    private func closeBox(_ index: Int) -> NSRect {
        let rect = tabRect(index)
        // Clear of the tab's slanted side.
        return NSRect(x: rect.minX + 12, y: rect.minY + 7, width: 10, height: 10)
    }

    override func draw(_ dirtyRect: NSRect) {
        let active = window?.isKeyWindow ?? false
        Platinum.fill(bounds, active ? Platinum.face : Self.inactiveBack)
        // The top edge of the pane the editor sits in.
        Platinum.fill(NSRect(x: 0, y: Self.gap + Self.tabH - 1, width: bounds.width, height: 1), .black)
        Platinum.fill(NSRect(x: 0, y: Self.gap + Self.tabH, width: bounds.width, height: 1), Platinum.tabBack)
        layoutTabs()
        NSGraphicsContext.current?.cgContext.translateBy(x: -scroll.x, y: 0)
        for tabIndex in tabs.indices where tabIndex != focused { drawTab(tabIndex, active) }
        if focused >= 0 && focused < tabs.count { drawTab(focused, active) }
    }

    private func drawTab(_ index: Int, _ active: Bool) {
        let selected = index == focused
        let t = tabRect(index)
        let label = Platinum.tab(t, selected: selected, tabH: Self.tabH, back: Self.unselectedBack)
        let c = closeBox(index)
        if selected && active {
            Platinum.fill(c, closePressed ? Platinum.shadow : Platinum.face)
            Platinum.outline(c, Platinum.dark)
            Platinum.bevel(c.insetBy(dx: 1, dy: 1), closePressed ? Platinum.dark : Platinum.light,
                           closePressed ? Platinum.mid : Platinum.shadow)
        }
        if tabs[index].dirty {
            Platinum.fill(NSRect(x: c.midX - 2, y: c.midY - 2, width: 4, height: 4), .black)
        }
        let text = NSRect(x: c.maxX + 4, y: label.minY, width: label.maxX - c.maxX - 12, height: label.height)
        Platinum.text(tabs[index].title, in: text, color: active ? .black : Platinum.disabled)
    }

    override func mouseDown(with event: NSEvent) {
        let p = local(event)
        // The selected tab is drawn on top: it wins where tabs overlap.
        let order = [focused] + tabs.indices.filter { $0 != focused }
        guard let i = order.first(where: { $0 >= 0 && $0 < tabs.count && tabRect($0).contains(p) })
        else { return }
        if i == focused, closeBox(i).insetBy(dx: -2, dy: -2).contains(p) {
            let box = closeBox(i).insetBy(dx: -2, dy: -2)
            guard let window else { return }
            closePressed = true
            var inside = true
            while let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
                inside = box.contains(local(event))
                if event.type == .leftMouseUp { break }
                closePressed = inside
            }
            closePressed = false
            if inside { onClose?(i) }
            return
        }
        if i != focused { onSelect?(i) }
    }
}

/// The Mac OS 9 look's scroll bar for the focused editor, in the two cells
/// the core leaves clear at the editor's right (`Window.scroll_gutter`).
final class PlatinumScroller: NSView {
    private weak var cellView: CellView?
    private var windowIndex = 0
    /// Position and maximum in visual rows; `page` rows on screen.
    private var current = 0.0, maxv = 0.0, page = 1.0
    private var lastData = Data()
    private var pressedPart = 0 { didSet { needsDisplay = true } }

    init(view: CellView) {
        cellView = view
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    func update(_ o: [String: Any]) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: o), data != lastData else { return false }
        lastData = data
        windowIndex = o["win"] as? Int ?? 0
        current = Double(o["cur"] as? Int ?? 0) / 1000
        maxv = Double(o["max"] as? Int ?? 0) / 1000
        page = Double(max(o["h"] as? Int ?? 1, 1))
        // The grow box takes the gutter's last square.
        let f = NSRect(x: CGFloat((o["x"] as? Int ?? 0) + (o["w"] as? Int ?? 0)) * CELL_W,
                       y: CGFloat(o["y"] as? Int ?? 0) * CELL_H, width: 2 * CELL_W,
                       height: max(0, CGFloat(o["h"] as? Int ?? 0) * CELL_H - PlatinumGrowBox.size))
        if frame != f { frame = f }
        needsDisplay = true
        return true
    }

    private var w: CGFloat { bounds.width }

    private var thumb: NSRect? {
        Platinum.thumb(in: bounds, pos: current, max: maxv, visible: page)
    }

    override func draw(_ dirtyRect: NSRect) {
        Platinum.scrollBar(bounds, thumb: thumb, pressed: pressedPart, active: Platinum.active(self))
    }

    private func go(to v: Double) {
        guard let cell = cellView, cell.handle != 0, maxv > 0 else { return }
        let n = min(max(v, 0), maxv)
        tk_editor_minimap_to(cell.handle, Int64(windowIndex), Int64(n / maxv * 1_000_000))
        current = n
        display()
        cell.invalidateFrame()
        cell.display()
    }

    override func scrollWheel(with event: NSEvent) { cellView?.scrollWheel(with: event) }

    override func mouseDown(with event: NSEvent) {
        guard maxv > 0, let window, let t = thumb else { return }
        let start = convert(event.locationInWindow, from: nil)
        if t.contains(start) {
            let grab = start.y - t.minY
            while let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
                if event.type == .leftMouseUp { break }
                let y = convert(event.locationInWindow, from: nil).y - grab
                go(to: Platinum.thumbPos(in: bounds, thumb: t, top: y, max: maxv))
            }
            return
        }
        // Arrows and the track repeat while held; the track stops paging
        // once the thumb reaches the pointer.
        let part = start.y < w ? 1 : start.y > bounds.height - w ? 2 : start.y < t.minY ? 3 : 4
        func step() {
            switch part {
            case 1: go(to: current - 1)
            case 2: go(to: current + 1)
            case 3: if let t = thumb, start.y < t.minY { go(to: current - page + 1) }
            default: if let t = thumb, start.y > t.maxY { go(to: current + page - 1) }
            }
        }
        if part <= 2 { pressedPart = part }
        step()
        NSEvent.startPeriodicEvents(afterDelay: 0.3, withPeriod: 0.05)
        while let event = window.nextEvent(matching: [.leftMouseUp, .periodic, .leftMouseDragged]) {
            if event.type == .leftMouseUp { break }
            if event.type == .periodic { step() }
        }
        NSEvent.stopPeriodicEvents()
        pressedPart = 0
    }
}

/// The Platinum projection of a declarative dialog: a movable modal window
/// over its parent (or, for Settings, a window of its own), drawn and laid
/// out by the `PNode`s above.
final class PlatinumDialog: NSObject, DeclarativeSurface, NSTextFieldDelegate {
    let name: String
    var look: String { "platinum" }
    private weak var view: CellView?
    private let asWindow: Bool
    private let platinumWindow: PlatinumWindow
    private let frameView = PlatinumFrameView()
    private var retroShadow: RetroShadow?
    private var root: PNode?
    private var shape = ""
    private var lastTree: NSDictionary?
    private var cancelKey = ""
    private var dismissed = false
    /// Where the answers go instead of `tk_desktop_ui_event` (the confirm
    /// alert answers `tk_desktop_native_confirm_answer`).
    private let onEvents: (([[Any]]) -> Void)?
    /// From the content's edge to the controls' visual edges: push buttons
    /// 12 points from the edges (HIG 3-19), and the same all round for a
    /// balanced box.
    private static let margin = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
    var onAction: ((Int32) -> Void)?
    /// A picker (`LARGE`): most of its window rather than its natural size.
    private var large = false
    private var parentFrame: NSRect?
    /// Block observers answer to their tokens, not to `removeObserver(self)`.
    private var keyObservers: [NSObjectProtocol] = []

    var window: NSWindow { platinumWindow }
    var handle: Int64 { view?.handle ?? 0 }

    /// Embedded in a tool pane (`PaneUIHost`): the body goes in this view,
    /// which the pane places, instead of in a window.
    private weak var embedHost: NSView?

    init(name: String, view: CellView, asWindow: Bool = false, titled: Bool = true,
         embedIn: NSView? = nil, onEvents: (([[Any]]) -> Void)? = nil) {
        self.name = name
        self.view = view
        self.asWindow = asWindow
        self.onEvents = onEvents
        self.embedHost = embedIn
        platinumWindow = PlatinumWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 200),
                             styleMask: [.borderless], backing: .buffered, defer: true)
        super.init()
        platinumWindow.dialog = self
        platinumWindow.document = asWindow
        platinumWindow.isReleasedWhenClosed = false
        platinumWindow.hasShadow = false
        platinumWindow.isOpaque = true
        platinumWindow.backgroundColor = Platinum.face
        frameView.titled = titled
        frameView.closable = asWindow
        frameView.raisedContent = asWindow
        frameView.onClose = { [weak self] in self?.cancel() }
        platinumWindow.contentView = frameView
        keyObservers = Platinum.observeKeyState(of: platinumWindow) { [weak self] in
            if let f = self?.frameView { Platinum.activeChanged(f) }
        }
    }

    // MARK: presentation

    func present(in parent: NSWindow) {
        parentFrame = parent.frame
        relayout()
        let ownerFrame = parent.frame
        let size = platinumWindow.frame.size
        // Alerts and dialogs sit in the upper third, the classic placement.
        platinumWindow.setFrameOrigin(NSPoint(x: floor(ownerFrame.midX - size.width / 2),
                                   y: floor(ownerFrame.maxY - (ownerFrame.height - size.height) / 3 - size.height)))
        parent.addChildWindow(platinumWindow, ordered: .above)
        platinumWindow.makeKeyAndOrderFront(nil)
        if retroShadow == nil { retroShadow = Platinum.castShadow(under: platinumWindow) }
        focusFirst()
    }

    func show() {
        relayout()
        platinumWindow.center()
        platinumWindow.makeKeyAndOrderFront(nil)
        if retroShadow == nil { retroShadow = Platinum.castShadow(under: platinumWindow) }
        focusFirst()
    }

    func dismiss() {
        guard !dismissed else { return }
        dismissed = true
        retroShadow?.detach()
        retroShadow = nil
        platinumWindow.parent?.removeChildWindow(platinumWindow)
        platinumWindow.orderOut(nil)
        keyObservers.forEach(NotificationCenter.default.removeObserver)
        keyObservers = []
    }

    /// The dialog over a window that just took the key back (a click on the
    /// workspace behind it) keeps the keyboard, as a modal should.
    func reclaimKey() {
        if !dismissed, !asWindow, let p = platinumWindow.parent, p.isKeyWindow { platinumWindow.makeKey() }
    }

    private func focusFirst() {
        guard let r = root else { return }
        let fields = Self.focusables(r)
        for (fieldIndex, f) in fields.enumerated() { f.nextKeyView = fields[(fieldIndex + 1) % fields.count] }
        if let f = fields.first { platinumWindow.makeFirstResponder(f) } else { platinumWindow.makeFirstResponder(nil) }
    }

    private static func focusables(_ node: PNode) -> [NSView] {
        if node.isHidden { return [] }
        if let t = node as? PText, t.enabled { return [t.field] }
        if node is PList { return [node] }
        if let t = node as? PTextArea, t.enabled { return [t.text] }
        if let l = node as? PListView, !l.code { return [l.list] }
        return node.kids.flatMap { focusables($0) }
    }

    // MARK: tree


    func update(_ tree: [String: Any]) -> Bool {
        let nd = NSDictionary(dictionary: tree)
        if let last = lastTree, nd.isEqual(to: last) { return false }
        lastTree = nd
        frameView.title = tree["text"] as? String ?? ""
        platinumWindow.title = frameView.title   // drawn by the frame; kept for the Window list
        // An alert is an icon, text and buttons (HIG "Alert Boxes"); a
        // prompt with a field is a modal dialog.
        frameView.alert = Self.hasIcon(tree)
        cancelKey = tree["key"] as? String ?? ""
        large = ((tree["f"] as? Int ?? 0) & UIFlag.LARGE) != 0
        let body = (tree["kids"] as? [[String: Any]])?.first ?? [:]
        let sh = uiTreeShape(body)
        if sh != shape || root == nil {
            shape = sh
            root?.removeFromSuperview()
            let r = PNode.build(body, self)
            (embedHost ?? frameView).addSubview(r)
            root = r
            r.apply(body)
            relayout()
            if platinumWindow.isVisible { focusFirst() }
        } else {
            root?.apply(body)
            relayout()
        }
        return true
    }

    private static func hasIcon(_ n: [String: Any]) -> Bool {
        (n["k"] as? String) == "icon" || (n["kids"] as? [[String: Any]] ?? []).contains(where: hasIcon)
    }

    /// Size the window to the body and place everything; a dialog keeps
    /// its top edge where it is.
    func relayout() {
        guard let r = root else { return }
        if let into = embedHost {
            // A pane's body fills the pane.
            r.place(into.bounds)
            return
        }
        let m = Self.margin
        let fit = r.fit()
        var contentWidth = max(fit.width, asWindow ? 360 : 260) + m.left + m.right
        var contentHeight = fit.height + m.top + m.bottom
        if large, let parentRect = parentFrame {
            contentWidth = max(contentWidth, floor(parentRect.width * 0.8))
            contentHeight = max(contentHeight, floor(parentRect.height * 0.8))
        }
        let size = NSSize(width: contentWidth + 2 * frameView.side,
                          height: contentHeight + frameView.topInset + frameView.side)
        if platinumWindow.frame.size != size {
            let top = platinumWindow.frame.maxY
            var frame = platinumWindow.frame
            frame.size = size
            if platinumWindow.isVisible { frame.origin.y = top - size.height }
            platinumWindow.setFrame(frame, display: false)
        }
        let c = frameView.content
        r.place(NSRect(x: c.minX + m.left, y: c.minY + m.top,
                       width: c.width - m.left - m.right, height: c.height - m.top - m.bottom))
        frameView.needsDisplay = true
    }

    // MARK: events

    private func send(_ events: [[Any]]) {
        if let f = onEvents { f(events); return }
        guard let view, view.handle != 0 else { return }
        onAction?(sendUIEvents(view.handle, name, events))
        view.redraw()
    }

    func set(_ key: String, _ value: String) { send([[false, key, value]]) }
    func act(_ key: String) { send([[true, key, ""]]) }

    func cancel() {
        if let b = buttons().first(where: { $0.has(UIFlag.CANCEL) && $0.enabled }) { b.flash(); return }
        if !cancelKey.isEmpty { act(cancelKey) }
    }

    private func buttons() -> [PButton] {
        func walk(_ node: PNode) -> [PButton] {
            if node.isHidden { return [] }
            return (node as? PButton).map { [$0] } ?? node.kids.flatMap(walk)
        }
        return root.map(walk) ?? []
    }

    private func pressDefault() -> Bool {
        guard let b = buttons().first(where: { $0.has(UIFlag.DEFAULT) && $0.enabled }) else { return false }
        b.flash()
        return true
    }

    /// Return, Esc, Tab and the one-letter answers, for keys no field or
    /// list took.
    func handleKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 36, 76: return pressDefault()
        case 53: cancel(); return true
        case 48:
            if event.modifierFlags.contains(.shift) { platinumWindow.selectPreviousKeyView(nil) } else { platinumWindow.selectNextKeyView(nil) }
            return true
        default: break
        }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let ch = event.charactersIgnoringModifiers?.lowercased().first else { return false }
        return pressHotkey(ch)
    }

    /// ⌘. cancels; ⌘-letter presses a one-letter answer, as NSAlert's do.
    func handleCommandKey(_ event: NSEvent) -> Bool {
        guard let ch = event.charactersIgnoringModifiers?.lowercased().first else { return false }
        if ch == "." { cancel(); return true }
        if platinumWindow.firstResponder is NSText { return false }
        return pressHotkey(ch)
    }

    private func pressHotkey(_ ch: Character) -> Bool {
        guard let b = buttons().first(where: {
            $0.has(UIFlag.HOTKEY) && $0.enabled && $0.label.lowercased().first == ch
        }) else { return false }
        b.flash()
        return true
    }

    // MARK: NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        guard let f = obj.object as? NSTextField, let key = f.identifier?.rawValue else { return }
        set(key, f.stringValue)
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        ((obj.object as? NSView)?.superview as? PText)?.focusChanged()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        ((obj.object as? NSView)?.superview as? PText)?.focusChanged()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.insertNewline(_:)): return pressDefault()
        case #selector(NSResponder.cancelOperation(_:)): cancel(); return true
        default: break
        }
        // A search field's arrows move its list; the typing stays here.
        guard (control.superview as? PText)?.has(UIFlag.NAV) == true,
              let l = root.flatMap(Self.navList)?.list else { return false }
        switch sel {
        case #selector(NSResponder.moveUp(_:)): l.move(-1)
        case #selector(NSResponder.moveDown(_:)): l.move(1)
        case #selector(NSResponder.moveUpAndModifySelection(_:)): l.move(-1, extend: true)
        case #selector(NSResponder.moveDownAndModifySelection(_:)): l.move(1, extend: true)
        case #selector(NSResponder.pageUp(_:)), #selector(NSResponder.scrollPageUp(_:)): l.move(-l.page)
        case #selector(NSResponder.pageDown(_:)), #selector(NSResponder.scrollPageDown(_:)): l.move(l.page)
        default: return false
        }
        return true
    }

    /// The list a search field drives: the first that isn't a code view.
    private static func navList(_ node: PNode) -> PListView? {
        if let l = node as? PListView, !l.code { return l }
        for k in node.kids { if let l = navList(k) { return l } }
        return nil
    }
}

/// A multi-line text box in a Platinum well (the git view's commit message
/// and its output): an AppKit text view, like `PText`'s field. Host-only:
/// the core's trees never use it, the alerts built in Swift do.
final class PTextArea: PNode, NSTextViewDelegate {
    let scroll = NSScrollView()
    let text = NSTextView()

    override var stretchX: Bool { true }

    override func built() {
        text.isRichText = false
        text.font = has(UIFlag.SECONDARY) ? PlatinumGitView.mono : Platinum.app
        text.textColor = .black
        text.drawsBackground = false
        text.isEditable = enabled
        text.isSelectable = true
        text.textContainerInset = .zero
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.string = node["value"] as? String ?? ""
        text.delegate = self
        scroll.documentView = text
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        addSubview(scroll)
    }

    override func fit() -> NSSize {
        NSSize(width: 440, height: CGFloat(max(node["h"] as? Int ?? 6, 2)) * 16 + 8)
    }

    override var outset: CGFloat { 1 }

    override func place(_ rect: NSRect) {
        super.place(rect)
        scroll.frame = bounds.insetBy(dx: 5, dy: 4)
        text.frame.size.width = scroll.contentSize.width
        if !enabled { text.scrollToEndOfDocument(nil) }
    }

    /// Never overwrite what's being typed.
    override func apply(_ n: [String: Any]) { node = n; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        Platinum.fill(bounds.insetBy(dx: 2, dy: 2), .white)
        Platinum.well(bounds, active: Platinum.active(self))
    }

    override func activeChanged() { text.textColor = live ? .black : Platinum.disabled }

    func textDidChange(_ notification: Notification) { dialog?.set(key, text.string) }

    /// Esc cancels the alert (a text view would offer completions).
    func textView(_ textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.cancelOperation(_:)) || sel == #selector(NSResponder.complete(_:)) {
            dialog?.cancel()
            return true
        }
        return false
    }
}

// MARK: Platinum git window

/// The git view's window in one of the looks (`GitController`,
/// `PlatinumGitView`, `TVGitWindow`). Not modal: the project window stays
/// live beside it.
protocol GitSurface: AnyObject {
    var look: String { get }
    var onAfterAction: (() -> Void)? { get set }
    /// The window it's shown in.
    var gitWindow: NSWindow { get }
    func update(_ data: Data) -> Bool
    /// Refresh what changes without the git state changing (the tests
    /// layer's results).
    func pollTests() -> Bool
    func present(in window: NSWindow)
    func dismiss()
    /// The close box / ⌘W: close the view (refused while a git op runs).
    func closeClicked()
    var gitPlacement: GitWindowPlacement? { get }
}

extension GitSurface {
    func pollTests() -> Bool { false }

    /// Git ▸ Local changes while it's up: bring it forward (back over the
    /// project window, if docked and it stepped aside).
    func raise() {
        gitPlacement?.reveal()
        gitWindow.makeKeyAndOrderFront(nil)
    }
}

extension GitController: GitSurface {
    var look: String { "macos" }
    var gitWindow: NSWindow { window }
    var gitPlacement: GitWindowPlacement? { placement }
}

/// The Mac OS 9 look's list: rows of colored runs in a well, a selection
/// (lavender) or a cursor (a frame, as in a diff, so the line's own color
/// shows), and a Platinum scroll bar. The git window's lists and diffs,
/// the test results and every declarative `UI_LIST` use it.
final class PlatinumRows: NSView {
    struct Row {
        var runs: [(String, NSColor)]
        /// Drawn in a column `leadW` wide before the runs (a status code,
        /// a SHA), so the runs line up in a proportional font.
        var lead: (String, NSColor)? = nil
        var indent: CGFloat = 0
        var bg: NSColor? = nil
        var font: NSFont? = nil
        var selectable = true
        /// A background behind run `i` (a search hit), parallel to `runs`.
        var runBackgrounds: [NSColor?] = []
        /// The second column, at `detailX`; the runs are cut short of it.
        var detail: (String, NSColor)? = nil
        /// A picture `pictureSize` big drawn over consecutive rows from its
        /// top, this row showing its slice `pictureRow` (0 is the top).
        var picture: NSImage? = nil
        var pictureSize = NSSize.zero
        var pictureRow = 0
    }

    static let scrollBarWidth: CGFloat = 16
    var rows: [Row] = [] { didSet { top = min(top, maxTop); needsDisplay = true } }
    var font = Platinum.app
    var rowH: CGFloat = 18
    var leadW: CGFloat = 0
    /// Where a row's `detail` column starts, from the row's left.
    var detailX: CGFloat = 0
    var fill: NSColor = .white { didSet { needsDisplay = true } }
    var selected = -1 { didSet { if selected != oldValue { needsDisplay = true } } }
    /// Several rows can be selected (a `UI_MULTI` list): Shift extends from
    /// `anchorRow`, Cmd toggles a row. `selected` is then the caret.
    var multi = false
    var marked: Set<Int> = [] { didSet { if marked != oldValue { needsDisplay = true } } }
    var anchorRow = -1
    /// A multi list's selection changed: `(anchor, caret, rows)`.
    var onSelection: ((Int, Int, [Int]) -> Void)?
    var outlineCursor = false
    var placeholder = ""
    /// The user moved the selection to a row.
    var onChoose: ((Int) -> Void)?
    /// Double-click or Return.
    var onActivate: ((Int) -> Void)?
    /// A plain single click on row `r` (after it's chosen).
    var onClick: ((Int) -> Void)?
    /// Keys before the list's own (arrows, Return); true when taken.
    var onKey: ((NSEvent) -> Bool)?
    var onMenu: ((Int, NSEvent) -> Void)?
    var onFocus: (() -> Void)?
    /// The view now starts at this row (a windowed list asks for it).
    var onScroll: ((Int) -> Void)?
    private(set) var top = 0 { didSet { if top != oldValue { onScroll?(top) } } }
    private var pressedPart = 0 { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; onFocus?(); return true }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }
    var focused: Bool { window?.firstResponder === self }

    private var inner: NSRect { bounds.insetBy(dx: 2, dy: 2) }
    /// From the height, not `inner`: insetting an empty rect gives the null rect.
    private var visible: Int { max(1, Int(max(0, bounds.height - 4) / rowH)) }
    private var maxTop: Int { max(0, rows.count - visible) }
    private var scrollBarRect: NSRect {
        NSRect(x: inner.maxX - Self.scrollBarWidth, y: inner.minY, width: Self.scrollBarWidth, height: inner.height)
    }
    private var thumbRect: NSRect {
        Platinum.thumb(in: scrollBarRect, pos: Double(top), max: Double(maxTop), visible: Double(visible))
            ?? NSRect(x: scrollBarRect.minX, y: scrollBarRect.minY + Self.scrollBarWidth, width: Self.scrollBarWidth, height: Self.scrollBarWidth)
    }

    private func isMarked(_ row: Int) -> Bool { multi ? marked.contains(row) : row == selected }

    /// A multi list's click or arrow onto `r`: Shift extends the range from
    /// the anchor, Cmd toggles `r`, otherwise `r` alone.
    func select(_ row: Int, extend: Bool, toggle: Bool) {
        guard row >= 0, row < rows.count, rows[row].selectable else { return }
        if extend {
            let a = anchorRow >= 0 ? anchorRow : (selected >= 0 ? selected : row)
            marked = Set((min(a, row)...max(a, row)).filter { rows[$0].selectable })
            anchorRow = a
        } else if toggle {
            if marked.contains(row) { marked.remove(row) } else { marked.insert(row) }
            anchorRow = row
        } else {
            marked = [row]
            anchorRow = row
        }
        selected = row
        reveal(row)
        onSelection?(anchorRow, row, marked.sorted())
    }

    func reveal(_ row: Int) {
        guard row >= 0 else { return }
        if row < top { top = row }
        if row >= top + visible { top = row - visible + 1 }
        top = max(0, min(top, maxTop))
        needsDisplay = true
    }

    private func scroll(to t: Int) {
        let n = max(0, min(t, maxTop))
        if n != top { top = n; needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        let active = Platinum.active(self)
        Platinum.fill(inner, fill)
        Platinum.well(bounds, active: active)
        let body = NSRect(x: inner.minX, y: inner.minY, width: inner.width - Self.scrollBarWidth, height: inner.height)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: body).addClip()
        if rows.isEmpty && !placeholder.isEmpty {
            Platinum.text(placeholder, in: NSRect(x: body.minX + 6, y: body.minY, width: body.width - 12,
                                                  height: rowH), font: font, color: Platinum.disabled)
        }
        let focused = self.focused
        for visibleRow in 0...visible {
            let r = top + visibleRow
            guard r < rows.count else { break }
            let row = rows[r]
            let rowRect = NSRect(x: body.minX, y: body.minY + CGFloat(visibleRow) * rowH, width: body.width, height: rowH)
            if let bg = row.bg { Platinum.fill(rowRect, bg) }
            if isMarked(r) && !outlineCursor && active {
                Platinum.fill(rowRect, focused ? Platinum.lavender : Platinum.face)
            }
            let f = row.font ?? font
            var x = rowRect.minX + 6 + row.indent
            if let lead = row.lead {
                Platinum.text(lead.0, in: NSRect(x: x, y: rowRect.minY, width: leadW - 4, height: rowH), font: font,
                              color: lead.1)
                x += leadW
            }
            let end = row.detail == nil ? rowRect.maxX - 2 : rowRect.minX + detailX - 12
            for (runIndex, (t, c)) in row.runs.enumerated() where !t.isEmpty {
                guard x < end else { break }
                let w = Platinum.width(t, f)
                if runIndex < row.runBackgrounds.count, let b = row.runBackgrounds[runIndex] {
                    Platinum.fill(NSRect(x: x, y: rowRect.minY + 1, width: min(w, end - x), height: rowH - 2), b)
                }
                Platinum.text(t, in: NSRect(x: x, y: rowRect.minY, width: end - x, height: rowH),
                              font: f, color: c)
                x += w
            }
            if let (t, c) = row.detail {
                let detailLeft = rowRect.minX + detailX
                Platinum.text(t, in: NSRect(x: detailLeft, y: rowRect.minY, width: rowRect.maxX - 2 - detailLeft, height: rowH),
                              font: f, color: c)
            }
            if let picture = row.picture {
                let whole = NSRect(x: rowRect.minX + 6 + row.indent, y: rowRect.minY - CGFloat(row.pictureRow) * rowH,
                                   width: row.pictureSize.width, height: row.pictureSize.height)
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(rect: rowRect).addClip()
                picture.draw(in: whole, from: .zero, operation: .sourceOver, fraction: 1,
                             respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
                Platinum.outline(whole, Platinum.shadow)
                NSGraphicsContext.restoreGraphicsState()
            }
            // An inactive window's selection is an outline.
            if isMarked(r) && (outlineCursor || !active) {
                Platinum.outline(rowRect, focused && active ? Platinum.accent : Platinum.shadow)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        Platinum.scrollBar(scrollBarRect, thumb: maxTop > 0 ? thumbRect : nil, pressed: pressedPart, active: active)
    }

    private func row(at point: NSPoint) -> Int? {
        guard point.y >= inner.minY, point.x < scrollBarRect.minX else { return nil }
        let r = top + Int((point.y - inner.minY) / rowH)
        return r < rows.count ? r : nil
    }

    /// Select row `r` as the user did; `onChoose` only when it moved.
    func choose(_ row: Int) {
        guard row >= 0, row < rows.count, rows[row].selectable else { return }
        if row != selected {
            selected = row
            onChoose?(row)
        }
        reveal(row)
    }

    /// Put row `r` at the top of the view.
    func scrollTo(_ row: Int) { scroll(to: row) }

    /// Rows that fit.
    var page: Int { visible }

    /// Move the selection by `d` rows (a search field's arrows).
    func move(_ d: Int, extend: Bool = false) { step(d, extend: extend) }

    /// Move by `d` rows, onto the nearest selectable one (with `extend`, a
    /// multi list's range grows to it).
    private func step(_ d: Int, extend: Bool = false) {
        guard !rows.isEmpty else { return }
        var r = max(0, min(rows.count - 1, (selected < 0 ? (d > 0 ? -1 : rows.count) : selected) + d))
        let dir = d >= 0 ? 1 : -1
        while r >= 0, r < rows.count, !rows[r].selectable { r += dir }
        if r < 0 || r >= rows.count {
            r = max(0, min(rows.count - 1, r))
            while r >= 0, r < rows.count, !rows[r].selectable { r -= dir }
        }
        if r >= 0 && r < rows.count {
            if multi { select(r, extend: extend, toggle: false) } else { choose(r) }
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        if scrollBarRect.contains(point) { trackScrollBar(point); return }
        guard let r = row(at: point) else { return }
        if multi && !event.modifierFlags.contains(.control) {
            select(r, extend: event.modifierFlags.contains(.shift),
                   toggle: event.modifierFlags.contains(.command))
        } else {
            choose(r)
        }
        if event.modifierFlags.contains(.control) { onMenu?(r, event); return }
        if event.clickCount == 2 && r == selected { onActivate?(r) }
        if event.clickCount == 1 && r == selected { onClick?(r) }
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let r = row(at: convert(event.locationInWindow, from: nil)) else { return }
        choose(r)
        onMenu?(r, event)
    }

    override func scrollWheel(with event: NSEvent) {
        let d = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / rowH : event.scrollingDeltaY
        if abs(d) >= 0.5 { scroll(to: top - Int(d.rounded())) }
    }

    override func keyDown(with event: NSEvent) {
        if onKey?(event) == true { return }
        let shift = event.modifierFlags.contains(.shift)
        switch event.keyCode {
        case 125: step(1, extend: shift)
        case 126: step(-1, extend: shift)
        case 116: step(-visible, extend: shift)
        case 121: step(visible, extend: shift)
        case 115: selected = -1; step(1)
        case 119: selected = -1; step(-1)
        case 36, 76: if selected >= 0 { onActivate?(selected) }
        default: super.keyDown(with: event)
        }
    }

    private func trackScrollBar(_ start: NSPoint) {
        Platinum.trackScrollBar(
            in: self, from: start, bar: scrollBarRect, thumb: thumbRect,
            arrow: Self.scrollBarWidth, maxTop: maxTop, visible: visible,
            top: { [unowned self] in self.top },
            scroll: { [unowned self] in self.scroll(to: $0) },
            pressed: { [unowned self] in self.pressedPart = $0 })
    }
}

final class PlatinumGitWindow: NSWindow {
    weak var git: PlatinumGitView?
    override var canBecomeKey: Bool { true }
    override func keyDown(with event: NSEvent) {
        if git?.handleKey(event) != true { super.keyDown(with: event) }
    }
    override func cancelOperation(_ sender: Any?) { git?.closeClicked() }
}

/// The window's body: draws the branch line and the section headings
/// around the lists, which are its subviews.
final class PlatinumGitBody: NSView {
    weak var git: PlatinumGitView?
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) { git?.drawBody() }
    override func resizeSubviews(withOldSize oldSize: NSSize) { git?.layoutBody() }
}

/// The git view in the Mac OS 9 look: a Platinum window over the project
/// window with the macOS git window's layout — Modified files (as a tree),
/// Branches and Commits stacked on the left, the selected file's Unstaged
/// and Staged diffs (or the branch's log / the commit's details) on the
/// right, the focused pane's operations as push buttons along the bottom.
/// Like `GitController` it drives the core only through `tk_desktop_git*`:
/// selection, cursor, the view's own keys, and the overlays' answers.
final class PlatinumGitView: GitViewBase, GitSurface {
    var look: String { "platinum" }

    static let mono = NSFont(name: "Monaco", size: 12) ?? .monospacedSystemFont(ofSize: 12, weight: .regular)
    private static let red = NSColor(srgbRed: 0.8, green: 0, blue: 0, alpha: 1)
    private static let green = NSColor(srgbRed: 0, green: 0.5, blue: 0, alpha: 1)
    private static let purple = NSColor(srgbRed: 0.45, green: 0, blue: 0.6, alpha: 1)
    private static let margin: CGFloat = 12, headH: CGFloat = 20, barH: CGFloat = 26

    private let window: PlatinumGitWindow
    private let frameView = PlatinumFrameView()
    private var retroShadow: RetroShadow?
    private let body = PlatinumGitBody()
    private let filesList = PlatinumRows()
    private let branchesList = PlatinumRows()
    private let commitsList = PlatinumRows()
    private let unstaged = PlatinumRows()
    private let staged = PlatinumRows()
    private var unstagedMap: [Int?] = []
    private var stagedMap: [Int?] = []
    private var buttons: [PButton] = []
    private var headings: [(String, NSRect, Int)] = []

    private var showsFile = true
    private var busy = false
    private var note = ""
    private var alert: PlatinumDialog?
    private var overlayShown = ""
    private var dismissed = false
    private var placement: GitWindowPlacement?
    var gitWindow: NSWindow { window }
    var gitPlacement: GitWindowPlacement? { placement }
    private var keyObservers: [NSObjectProtocol] = []

    override init(view: CellView) {
        window = PlatinumGitWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
                                styleMask: [.borderless], backing: .buffered, defer: true)
        super.init(view: view)
        window.git = self
        window.isReleasedWhenClosed = false
        window.hasShadow = false
        window.isOpaque = true
        window.backgroundColor = Platinum.face
        window.title = "Local changes"
        frameView.title = "Local changes"
        frameView.closable = true
        frameView.onClose = { [weak self] in self?.closeClicked() }
        window.contentView = frameView
        body.git = self
        frameView.addSubview(body)
        keyObservers = Platinum.observeKeyState(of: window) { [weak self] in
            if let f = self?.frameView { Platinum.activeChanged(f) }
        }
        setUpLists()
        // The files list has the keyboard from the start. Left to pick a
        // key view for itself when first shown, the window lands on a
        // diff, which tells the core the focus moved there.
        window.initialFirstResponder = filesList
    }

    private func setUpLists() {
        let lists = [(filesList, GitPane.files), (branchesList, GitPane.branches), (commitsList, GitPane.commits)]
        for (l, pane) in lists {
            body.addSubview(l)
            l.onChoose = { [weak self] r in
                guard let self = self, let index = self.coreIndex(pane, r) else { return }
                self.select(pane, index)
            }
            l.onActivate = { [weak self] r in self?.activate(pane, r) }
            l.onKey = { [weak self] e in self?.listKey(pane, e) ?? false }
            l.onMenu = { [weak self] r, e in self?.listMenu(pane, r, e) }
            l.onFocus = { [weak self, weak l] in
                guard let self = self, let l = l, self.focus != pane, let index = self.coreIndex(pane, l.selected)
                else { return }
                self.select(pane, index)
            }
        }
        filesList.leadW = 26
        branchesList.leadW = 40
        commitsList.leadW = 72
        filesList.placeholder = "No changes"
        for d in [unstaged, staged] {
            body.addSubview(d)
            d.font = Self.mono
            d.rowH = 16
            d.leadW = Platinum.width("+ ", Self.mono)
            d.outlineCursor = true
            d.onChoose = { [weak self, weak d] line in
                guard let self = self, let d = d, let row = self.coreRow(d, line) else { return }
                self.moveCursor(self.corePane(d), row)
            }
            d.onActivate = { [weak self, weak d] line in
                guard let self = self, let d = d, let row = self.coreRow(d, line) else { return }
                self.openRow(self.corePane(d), row)
            }
            d.onKey = { [weak self, weak d] e in
                guard let self = self, let d = d else { return false }
                return self.diffKey(d, e)
            }
            d.onMenu = { [weak self, weak d] line, e in
                guard let self = self, let d = d else { return }
                self.diffMenu(d, line, e)
            }
            d.onFocus = { [weak self, weak d] in
                guard let self = self, let d = d, self.focus != self.corePane(d) else { return }
                let line = d.selected >= 0 ? d.selected : (d.rows.firstIndex { $0.selectable } ?? -1)
                if let row = self.coreRow(d, line) { self.moveCursor(self.corePane(d), row) }
            }
        }
    }

    // MARK: presentation

    func present(in parent: NSWindow) {
        let p = GitWindowPlacement(window: window, parent: parent, project: view?.project)
        p.defaultFrame = { pw in
            let parentFrame = pw.frame
            let size = NSSize(width: max(760, parentFrame.width - 40), height: max(480, parentFrame.height - 50))
            return NSRect(x: floor(parentFrame.midX - size.width / 2), y: parentFrame.maxY - 30 - size.height,
                          width: size.width, height: size.height)
        }
        // The zoom box docks and floats it; no collapse box.
        frameView.zoomable = true
        frameView.collapsible = false
        frameView.onZoom = { [weak p] in p?.toggle() }
        placement = p
        p.start()
        body.frame = frameView.content
        layoutBody()
        window.makeKeyAndOrderFront(nil)
        if retroShadow == nil { retroShadow = Platinum.castShadow(under: window) }
        window.makeFirstResponder(filesList)
    }

    func dismiss() {
        guard !dismissed else { return }
        dismissed = true
        placement?.stop()
        placement = nil
        retroShadow?.detach()
        retroShadow = nil
        alert?.dismiss()
        alert = nil
        window.orderOut(nil)
        keyObservers.forEach(NotificationCenter.default.removeObserver)
        keyObservers = []
    }

    func layoutBody() {
        let b = body.bounds
        let m = Self.margin, hh = Self.headH
        let top = m + 22
        let bottom = b.height - m - Self.barH - 8
        let leftW = floor(min(380, b.width * 0.34))
        let colH = max(0, bottom - top)
        headings = []
        var y = top
        let left = [("Modified files", filesList, GitPane.files, 0.42),
                    ("Branches", branchesList, GitPane.branches, 0.24),
                    ("Commits", commitsList, GitPane.commits, 0.34)]
        for (title, l, pane, frac) in left {
            let h = floor(colH * CGFloat(frac))
            headings.append((title, NSRect(x: m, y: y, width: leftW, height: hh), pane))
            l.frame = NSRect(x: m, y: y + hh, width: leftW, height: max(0, h - hh - 8))
            y += h
        }
        let rightX = m + leftW + 12
        let rightWidth = max(0, b.width - rightX - m)
        if showsFile {
            let upperHeight = floor(colH * 0.55)
            headings.append(("Unstaged", NSRect(x: rightX, y: top, width: rightWidth, height: hh), GitPane.unstaged))
            unstaged.frame = NSRect(x: rightX, y: top + hh, width: rightWidth, height: max(0, upperHeight - hh - 8))
            headings.append(("Staged", NSRect(x: rightX, y: top + upperHeight, width: rightWidth, height: hh), GitPane.staged))
            staged.frame = NSRect(x: rightX, y: top + upperHeight + hh, width: rightWidth, height: max(0, colH - upperHeight - hh - 8))
            staged.isHidden = false
        } else {
            headings.append((infoTitle, NSRect(x: rightX, y: top, width: rightWidth, height: hh), GitPane.info))
            unstaged.frame = NSRect(x: rightX, y: top + hh, width: rightWidth, height: max(0, colH - hh - 8))
            staged.isHidden = true
        }
        // The operations, right-aligned along the bottom.
        var x = b.width - m
        for button in buttons.reversed() {
            let w = button.fit().width
            x -= w
            button.place(NSRect(x: x, y: b.height - m - 20, width: w, height: 20))
            x -= 12   // push buttons side by side (HIG 3-19)
        }
        body.needsDisplay = true
    }

    func drawBody() {
        let b = body.bounds
        let m = Self.margin
        let branch = state["branch"] as? String ?? ""
        let name = branch.isEmpty ? "(detached)" : branch
        let nameWidth = Platinum.width(name)
        let active = Platinum.active(body)
        Platinum.text(name, in: NSRect(x: m, y: m - 2, width: nameWidth + 1, height: 18),
                      color: active ? .black : Platinum.disabled)
        let noteW = min(Platinum.width(note, Platinum.app) + 1, b.width * 0.45)
        Platinum.text(note, in: NSRect(x: b.width - m - noteW, y: m - 2, width: noteW, height: 18),
                      font: Platinum.app, color: busy ? .black : Platinum.dark)
        let rootX = m + nameWidth + 12
        Platinum.text(state["root"] as? String ?? "",
                      in: NSRect(x: rootX, y: m - 2, width: max(0, b.width - m - noteW - 12 - rootX), height: 18),
                      font: Platinum.app, color: Platinum.dark)
        // Headings carry an etched rule, like a group box's title; the
        // focused pane's reads black, the rest gray.
        for (title, r, pane) in headings {
            let on = pane == focus || (pane == GitPane.info && (focus == GitPane.info))
            let w = Platinum.width(title)
            Platinum.text(title, in: NSRect(x: r.minX, y: r.minY, width: w + 1, height: r.height - 2),
                          color: on && active ? .black : Platinum.disabled)
            let ruleY = floor(r.minY + (r.height - 2) / 2)
            if r.width > w + 8 {
                Platinum.fill(NSRect(x: r.minX + w + 6, y: ruleY, width: r.width - w - 6, height: 1), Platinum.shadow)
                Platinum.fill(NSRect(x: r.minX + w + 6, y: ruleY + 1, width: r.width - w - 6, height: 1), Platinum.light)
            }
        }
    }

    // MARK: state

    func update(_ data: Data) -> Bool {
        guard let st = decode(data) else { return false }
        busy = st["busy"] as? Bool ?? false
        let title = st["title"] as? String ?? "Local changes"
        if frameView.title != title {
            frameView.title = title
            window.title = title
            frameView.needsDisplay = true
        }
        note = noteText(st)

        filesList.rows = fileRows.map { r in
            guard let fi = r.file else {
                return PlatinumRows.Row(runs: [(r.name, Platinum.dark)], indent: CGFloat(r.depth) * 14, selectable: false)
            }
            let f = files[fi]
            let x = f["x"] as? String ?? " ", y = f["y"] as? String ?? " "
            let color = x == "?" ? Platinum.shadow : y != " " ? Self.red : Self.green
            return PlatinumRows.Row(runs: [(r.name, .black)], lead: (x == "?" ? "??" : x + y, color),
                                indent: CGFloat(r.depth) * 14)
        }
        branchesList.rows = branches.map { b in
            let current = b["current"] as? Bool ?? false
            let remote = b["remote"] as? Bool ?? false
            return PlatinumRows.Row(runs: [(b["name"] as? String ?? "", remote ? Platinum.dark : .black)],
                                lead: (current ? "✓" : (b["age"] as? String ?? ""), Platinum.dark),
                                font: current ? Platinum.system : nil)
        }
        commitsList.rows = commits.map { c in
            let pushed = c["pushed"] as? Bool ?? true
            let tags = c["tags"] as? String ?? ""
            var runs: [(String, NSColor)] = []
            if !tags.isEmpty { runs.append((tags + " ", Self.purple)) }
            runs.append((c["subject"] as? String ?? "", .black))
            return PlatinumRows.Row(runs: runs, lead: ((pushed ? "" : "↑") + (c["sha"] as? String ?? ""),
                                                   pushed ? Platinum.dark : Self.red))
        }
        for (l, s) in [(filesList, selection(GitPane.files)),
                       (branchesList, selection(GitPane.branches)),
                       (commitsList, selection(GitPane.commits))] {
            l.selected = s < l.rows.count ? s : -1
            l.reveal(l.selected)
        }
        rebuildActions(st["hints"] as? [[Any]] ?? [])
        refreshPanels()
        layoutBody()
        syncTests(st, over: frameView, frame: body.frame, platinum: true)
        showOverlayIfNeeded(st["overlay"] as? [String: Any] ?? [:])
        return true
    }

    override fileprivate func showNote(_ text: String) {
        note = text
        body.needsDisplay = true
    }

    private func listKey(_ pane: Int, _ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.keyCode {
        case 49 where pane != GitPane.commits: key(pane, 0x20); return true
        case 51 where pane != GitPane.commits, 117 where pane != GitPane.commits:
            key(pane, ch("d")); return true
        default: return false
        }
    }

    /// Keys no list or diff took: Esc, Tab, and the focused pane's
    /// operations by the letters the grid answers to.
    func handleKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 53: closeClicked(); return true
        case 48:
            cycleFocus(back: event.modifierFlags.contains(.shift))
            return true
        default: break
        }
        guard !busy, event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let c = event.characters?.unicodeScalars.first?.value else { return false }
        guard (state["hints"] as? [[Any]] ?? []).contains(where: {
            $0.count > 3 && ($0[2] as? Int) == Int(c) && ($0[3] as? Int ?? 0) == 0
        }) else { return false }
        key(-1, c)
        return true
    }

    private func cycleFocus(back: Bool) {
        let ring: [PlatinumRows] = [filesList, branchesList, commitsList, unstaged] + (showsFile ? [staged] : [])
        let current = ring.firstIndex { $0 === window.firstResponder } ?? -1
        let n = ring.count
        window.makeFirstResponder(ring[((current < 0 ? 0 : current) + (back ? n - 1 : 1)) % n])
    }

    // MARK: action bar

    private func rebuildActions(_ hints: [[Any]]) {
        let shown = hints.filter { ($0.count > 4 ? $0[4] as? Bool : false) ?? false }
        if !NSArray(array: shown).isEqual(to: lastHints) {
            lastHints = shown
            buttons.forEach { $0.removeFromSuperview() }
            buttons = shown.map { h in
                let keys = h[0] as? String ?? ""
                let label = h[1] as? String ?? ""
                let button = PButton()
                button.node = ["k": "button", "text": label.prefix(1).uppercased() + label.dropFirst()]
                button.toolTip = keys
                button.onPress = { [weak self] in
                    if keys == "ESC" { self?.closeClicked(); return }
                    self?.key(-1, UInt32(h[2] as? Int ?? 0), mods: UInt8(h[3] as? Int ?? 0))
                }
                body.addSubview(button)
                return button
            }
        }
        for (b, h) in zip(buttons, lastHints) {
            var n = b.node
            n["f"] = busy && (h[0] as? String) != "ESC" ? UIFlag.DISABLED : 0
            b.node = n
            b.needsDisplay = true
        }
    }

    // MARK: diffs

    private func corePane(_ rows: PlatinumRows) -> Int {
        rows === unstaged ? (showsFile ? GitPane.unstaged : GitPane.info) : GitPane.staged
    }

    private func coreRow(_ rows: PlatinumRows, _ line: Int) -> Int? {
        let map = rows === unstaged ? unstagedMap : stagedMap
        return line >= 0 && line < map.count ? map[line] : nil
    }


    private func diffKey(_ rows: PlatinumRows, _ event: NSEvent) -> Bool {
        guard event.keyCode == 49, event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              coreRow(rows, rows.selected) != nil, corePane(rows) != GitPane.info else { return false }
        key(corePane(rows), 0x20)
        return true
    }

    private func refreshPanels() {
        guard let p = changedPanels() else { return }
        let bg = NSColor.rgb(p.o["bg"] as? Int ?? 0xFFFFFF)
        let fg = NSColor.rgb(p.o["fg"] as? Int ?? 0)
        if let info = p.info {
            showsFile = false
            unstagedMap = render(info, into: unstaged, pane: GitPane.info, bg: bg, fg: fg)
        } else {
            showsFile = true
            unstagedMap = render(p.unstaged, into: unstaged, pane: GitPane.unstaged, bg: bg, fg: fg)
            stagedMap = render(p.staged, into: staged, pane: GitPane.staged, bg: bg, fg: fg)
        }
    }

    /// Fill `d` from a panel; returns each line's core row. The cursor is
    /// the core's, shown while that pane has the focus.
    private func render(_ p: [String: Any], into d: PlatinumRows, pane: Int, bg: NSColor, fg: NSColor) -> [Int?] {
        d.fill = bg
        d.placeholder = pane == GitPane.unstaged ? "(no unstaged changes)"
                      : pane == GitPane.staged ? "(no staged changes)" : ""
        let rows = p["rows"] as? [[Any]] ?? []
        var spans: [Int: [[Int]]] = [:]
        for span in p["spans"] as? [[Int]] ?? [] where span.count == 4 { spans[span[0], default: []].append(span) }
        let addBg = NSColor(srgbRed: 0.2, green: 0.75, blue: 0.2, alpha: 0.22)
        let removedBg = NSColor(srgbRed: 0.9, green: 0.15, blue: 0.15, alpha: 0.22)
        let reindentBg = NSColor(srgbRed: 0.1, green: 0.6, blue: 0.7, alpha: 0.12)
        func runs(_ text: String, _ row: Int) -> [(String, NSColor)] {
            let u = Array(text.utf8)
            func piece(_ a: Int, _ b: Int) -> String {
                String(decoding: u[a..<b], as: UTF8.self).replacingOccurrences(of: "\t", with: "    ")
            }
            var out: [(String, NSColor)] = []
            var pos = 0
            for span in (spans[row] ?? []).sorted(by: { $0[1] < $1[1] }) {
                let a = min(max(span[1], pos), u.count), b = min(max(span[2], a), u.count)
                if a > pos { out.append((piece(pos, a), fg)) }
                if b > a { out.append((piece(a, b), NSColor.rgb(span[3]))) }
                pos = max(pos, b)
            }
            if pos < u.count { out.append((piece(pos, u.count), fg)) }
            return out
        }
        var out: [PlatinumRows.Row] = []
        var map: [Int?] = []
        for (r, row) in rows.enumerated() {
            let kind = row.first as? Int ?? 0
            let text = row.count > 1 ? (row[1] as? String ?? "") : ""
            var line = PlatinumRows.Row(runs: runs(text, r))
            switch kind {
            case GitLine.add: line.bg = addBg; line.lead = ("+", fg)
            case GitLine.rem: line.bg = removedBg; line.lead = ("-", fg)
            case GitLine.ctx: line.lead = ("", fg)
            case GitLine.reindent: line.bg = reindentBg; line.lead = ("~", fg)
            case GitLine.fileHeader: line.runs = [(text, fg)]; line.font = Platinum.system
            case GitLine.sep: line.runs = [("  ⋯", fg.withAlphaComponent(0.4))]
            default: break
            }
            out.append(line)
            map.append(r)
        }
        d.rows = out
        let current = p["cursor"] as? Int ?? -1
        d.selected = focus == pane ? (map.firstIndex { $0 == current } ?? -1) : -1
        if d.selected >= 0 { d.reveal(d.selected) }
        return map
    }

    // MARK: contextual menus

    private func popUp(_ items: [MenuItem], at event: NSEvent) {
        guard !items.isEmpty, let w = event.window else { return }
        let p = w.convertPoint(toScreen: event.locationInWindow)
        let popup = items.map { PMItem(title: $0.0, separator: $0.0.isEmpty) }
        if let i = PlatinumMenuSession.popUp(popup, selected: 0, over: NSRect(x: p.x, y: p.y - 18, width: 1, height: 18)),
           i >= 0, i < items.count {
            items[i].1()
        }
    }

    private func listMenu(_ pane: Int, _ row: Int, _ event: NSEvent) {
        guard let index = coreIndex(pane, row) else { return }
        popUp(listMenuItems(pane, index) { [weak self] in self?.activate(pane, row) }, at: event)
    }

    private func diffMenu(_ rows: PlatinumRows, _ line: Int, _ event: NSEvent) {
        guard let row = coreRow(rows, line) else { return }
        let pane = corePane(rows)
        popUp(diffMenuItems(pane) { [weak self] in self?.openRow(pane, row) }, at: event)
    }


    // MARK: overlays → Platinum alerts

    private func showOverlayIfNeeded(_ overlay: [String: Any]) {
        if overlayIsTests { overlayShown = ""; return }
        guard let spec = Self.alertSpec(overlay) else {
            // The core closed it on its own.
            overlayShown = ""
            alert?.dismiss()
            alert = nil
            return
        }
        let kind = spec.kind, s = spec.spec
        guard kind != overlayShown, alert == nil, let view else { return }
        overlayShown = kind
        var extra: [[String: Any]] = []
        if !s.detail.isEmpty { extra.append(["k": "label", "text": s.detail, "f": UIFlag.SECONDARY]) }
        var values: [String: String] = [:]
        switch s.field {
        case .none: break
        case .output(let out):
            extra.append(["k": "textarea", "key": "output", "value": out, "h": 16,
                          "f": UIFlag.DISABLED | UIFlag.SECONDARY])
        case .message(let msg):
            values["text"] = msg
            extra.append(["k": "textarea", "key": "text", "value": msg, "h": 7])
        case .choice(let opts, let selectedIndex):
            values["text"] = "\(selectedIndex)"
            extra.append(["k": "choice", "key": "text", "opts": opts, "n": selectedIndex])
        case .typed:
            extra.append(["k": "text", "key": "text", "value": ""])
        }
        // Platinum lays the buttons out left to right, the default last;
        // a lone button is the default and the cancel both.
        let buttons: [[String: Any]] = s.buttons.enumerated().reversed().map { buttonIndex, b in
            var f = buttonIndex == 0 ? UIFlag.DEFAULT : 0
            if b.key == s.cancelKey { f |= UIFlag.CANCEL }
            if b.destructive { f |= UIFlag.DESTRUCTIVE }
            return ["k": "button", "key": b.key, "text": b.title, "f": f]
        }
        let icon: String? = s.icon == .none ? nil : s.icon == .caution ? "caution" : "note"
        let a = PlatinumDialog(name: "git", view: view, titled: false,
                               onEvents: Platinum.alertEvents(values) { [weak self] key, values in
            guard let self = self else { return }
            self.alert?.dismiss()
            self.alert = nil
            self.answerOverlay(key, values["text"] ?? "")
            self.overlayShown = ""
            self.window.makeKey()
            self.onAfterAction?()
        })
        _ = a.update(Platinum.alertTree(icon: icon, message: s.message.isEmpty ? s.title ?? "" : s.message,
                                        extra: extra, buttons: buttons, cancelKey: s.cancelKey))
        alert = a
        a.present(in: window)
    }
}

// MARK: Platinum menus

struct PMItem {
    var title: String
    var shortcut = ""
    var enabled = true
    var separator = false
    /// The check column: "✓", "◆" (open elsewhere) or empty.
    var mark = ""
}

final class PlatinumMenuView: NSView {
    static let itemH: CGFloat = 18, sepH: CGFloat = 8, shadow: CGFloat = 2
    var items: [PMItem] = []
    var selected: Int? { didSet { if selected != oldValue { needsDisplay = true } } }
    override var isFlipped: Bool { true }

    static func size(_ items: [PMItem]) -> NSSize {
        let titleWidth = items.map { Platinum.width($0.title) }.max() ?? 40
        let shortcutWidth = items.map { Platinum.width($0.shortcut) }.max() ?? 0
        let h = items.map { $0.separator ? sepH : itemH }.reduce(0, +)
        return NSSize(width: 22 + titleWidth + (shortcutWidth > 0 ? 24 + shortcutWidth : 0) + 16 + shadow, height: h + 4 + shadow)
    }

    func rowRect(_ index: Int) -> NSRect {
        var y: CGFloat = 2
        for above in items[..<index] { y += above.separator ? Self.sepH : Self.itemH }
        return NSRect(x: 1, y: y, width: bounds.width - Self.shadow - 2,
                      height: items[index].separator ? Self.sepH : Self.itemH)
    }

    func item(at point: NSPoint) -> Int? {
        for itemIndex in items.indices where rowRect(itemIndex).contains(point) {
            return items[itemIndex].separator || !items[itemIndex].enabled ? nil : itemIndex
        }
        return nil
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        bounds.fill()
        let body = NSRect(x: 0, y: 0, width: bounds.width - Self.shadow, height: bounds.height - Self.shadow)
        let sh = NSColor(white: 0, alpha: 0.45)
        Platinum.fill(NSRect(x: body.maxX, y: Self.shadow, width: Self.shadow, height: body.height), sh)
        Platinum.fill(NSRect(x: Self.shadow, y: body.maxY, width: body.width - Self.shadow, height: Self.shadow), sh)
        Platinum.fill(body, Platinum.face)
        Platinum.outline(body, Platinum.dark)
        Platinum.bevel(body.insetBy(dx: 1, dy: 1), Platinum.light, Platinum.shadow)
        let shortcutWidth = items.map { Platinum.width($0.shortcut) }.max() ?? 0
        for (itemIndex, it) in items.enumerated() {
            let rect = rowRect(itemIndex)
            if it.separator {
                Platinum.fill(NSRect(x: rect.minX + 1, y: floor(rect.midY) - 1, width: rect.width - 2, height: 1), Platinum.shadow)
                Platinum.fill(NSRect(x: rect.minX + 1, y: floor(rect.midY), width: rect.width - 2, height: 1), Platinum.light)
                continue
            }
            let isSelected = itemIndex == selected
            if isSelected { Platinum.fill(rect, Platinum.accent) }
            let color: NSColor = !it.enabled ? Platinum.disabled : isSelected ? .white : .black
            if !it.mark.isEmpty {
                Platinum.text(it.mark, in: NSRect(x: rect.minX + 4, y: rect.minY, width: 14, height: rect.height), color: color)
            }
            Platinum.text(it.title, in: NSRect(x: rect.minX + 21, y: rect.minY, width: rect.width - 21, height: rect.height),
                          color: color)
            if !it.shortcut.isEmpty {
                Platinum.text(it.shortcut, in: NSRect(x: rect.maxX - 10 - shortcutWidth, y: rect.minY, width: shortcutWidth + 1, height: rect.height),
                              color: color)
            }
        }
    }
}

final class PlatinumMenuPanel: NSPanel {
    let menuView = PlatinumMenuView()

    init(items: [PMItem]) {
        super.init(contentRect: NSRect(origin: .zero, size: PlatinumMenuView.size(items)),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .popUpMenu
        menuView.items = items
        contentView = menuView
    }

    /// Show with its top-left at `p` (screen coordinates), kept on screen.
    func show(topLeft p: NSPoint) {
        var o = NSPoint(x: p.x, y: p.y - frame.height)
        if let visible = NSScreen.screens.first(where: { $0.frame.contains(p) })?.visibleFrame ?? NSScreen.main?.visibleFrame {
            o.x = min(max(o.x, visible.minX), visible.maxX - frame.width)
            o.y = min(max(o.y, visible.minY), visible.maxY - frame.height)
        }
        setFrameOrigin(o)
        orderFront(nil)
    }

    func item(atScreen p: NSPoint) -> Int? {
        guard frame.contains(p) else { return nil }
        return menuView.item(at: menuView.convert(convertPoint(fromScreen: p), from: nil))
    }
}

/// One press-drag-release (or click-to-open, "sticky") pass through a set
/// of menus, the way Mac OS 8 tracked them: drag across `titles` to switch
/// menus, release on an item to pick it, click and release a title to keep
/// its menu open, arrows and Return from the keyboard.
enum PlatinumMenuSession {
    static func run(menus: [[PMItem]], titles: [NSRect], start: Int, item: Int? = nil,
                    origin: (Int, NSSize) -> NSPoint, highlight: (Int?) -> Void) -> (Int, Int)? {
        var current = start
        var panel: PlatinumMenuPanel? = nil
        var sticky = false
        func open(_ index: Int) {
            panel?.orderOut(nil)
            let p = PlatinumMenuPanel(items: menus[index])
            p.show(topLeft: origin(index, p.frame.size))
            panel = p
            current = index
            highlight(index)
        }
        func title(at point: NSPoint) -> Int? { titles.firstIndex { $0.contains(point) } }
        func move(_ d: Int) {
            guard let pv = panel?.menuView else { return }
            let n = pv.items.count
            var candidate = pv.selected ?? (d > 0 ? -1 : n)
            for _ in 0..<n {
                candidate = (candidate + d + n) % n
                if !pv.items[candidate].separator && pv.items[candidate].enabled { pv.selected = candidate; return }
            }
        }
        open(start)
        panel?.menuView.selected = item
        defer {
            NSEvent.stopPeriodicEvents()
            panel?.orderOut(nil)
            highlight(nil)
        }
        NSEvent.startPeriodicEvents(afterDelay: 0, withPeriod: 0.03)
        while let e = NSApp.nextEvent(matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged, .periodic,
                                                 .keyDown, .rightMouseDown],
                                      until: .distantFuture, inMode: .eventTracking, dequeue: true) {
            let p = NSEvent.mouseLocation
            switch e.type {
            case .periodic, .leftMouseDragged:
                if e.type == .periodic && sticky && panel?.frame.contains(p) != true { continue }
                if let t = title(at: p), t != current, titles.count > 1 { open(t) }
                if let openMenu = panel {
                    let over = openMenu.item(atScreen: p)
                    if over != nil || openMenu.frame.contains(p) || !sticky { openMenu.menuView.selected = over }
                }
            case .leftMouseUp:
                if let openMenu = panel, let i = openMenu.item(atScreen: p) { return (current, i) }
                if title(at: p) != nil { sticky = true; continue }
                if !sticky { return nil }
            case .leftMouseDown:
                if let openMenu = panel, openMenu.frame.contains(p) { sticky = false; continue }
                if let t = title(at: p) {
                    if t == current { return nil }
                    open(t)
                    sticky = false
                    continue
                }
                return nil
            case .rightMouseDown:
                return nil
            case .keyDown:
                sticky = true
                switch e.keyCode {
                case 53: return nil
                case 36, 76:
                    if let s = panel?.menuView.selected { return (current, s) }
                    return nil
                case 125: move(1)
                case 126: move(-1)
                case 123 where titles.count > 1: open((current - 1 + menus.count) % menus.count)
                case 124 where titles.count > 1: open((current + 1) % menus.count)
                default: break
                }
            default: break
            }
        }
        return nil
    }

    /// A pop-up menu over the control at `over` (screen rect), the selected
    /// item laid on the control. The picked index, or nil.
    static func popUp(_ items: [PMItem], selected: Int, over: NSRect) -> Int? {
        let probe = PlatinumMenuView()
        probe.items = items
        probe.frame = NSRect(origin: .zero, size: PlatinumMenuView.size(items))
        let selectedIndex = max(0, min(selected, items.count - 1))
        let row = probe.rowRect(selectedIndex)
        let pick = run(menus: [items], titles: [over], start: 0, item: selectedIndex, origin: { _, _ in
            NSPoint(x: over.minX - 1, y: over.maxY + row.minY - floor((over.height - row.height) / 2))
        }, highlight: { _ in })
        return pick?.1
    }
}


/// Platinum push buttons pixel for pixel. The grays, the bevels and every
/// corner step are read off Apple's own figures in the Mac OS 8 Human
/// Interface Guidelines (Push Buttons, Default Buttons), where a button is
/// 20 points tall and the default ring 3 more on each side. A vector
/// approximation never looked right: the bevel is asymmetric (a face-colored
/// gap before the top-left highlight, the dark shadow right against the
/// outline at the bottom-right) and the corners are blended pixel by pixel.
/// A grid is rows of gray levels; -1 is transparent.
enum PlatinumButtonArt {
    static let height = 20
    static let ring = 3
    private static let T = -1

    private struct Style {
        let face: Int
        let top: [Int]      // rows 0...3, between the corners
        let left: [Int]     // columns 0...3
        let right: [Int]    // columns w-4...w-1
        let bottom: [Int]   // rows h-4...h-1
        let tl: [[Int]], tr: [[Int]], bl: [[Int]], br: [[Int]]   // 4×4, row by row
    }

    private static let normal = Style(
        face: 0xE3,
        top: [0x00, 0xE3, 0xFF, 0xE3], left: [0x00, 0xE3, 0xFF, 0xE3],
        right: [0xE3, 0xB8, 0x89, 0x00], bottom: [0xE3, 0xB8, 0x89, 0x00],
        tl: [[T, T, 0x2D, 0x00], [T, 0x00, 0xC7, 0xE3], [0x2D, 0xC7, 0xFF, 0xFF], [0x00, 0xE3, 0xFF, 0xFF]],
        tr: [[0x00, 0x2D, T, T], [0xE3, 0xC7, 0x00, T], [0xFF, 0xE3, 0xC7, 0x2D], [0xE3, 0xB8, 0x89, 0x00]],
        bl: [[0x00, 0xE3, 0xFF, 0xE3], [0x2D, 0xC7, 0xE3, 0xB8], [T, 0x00, 0xC7, 0x89], [T, T, 0x2D, 0x00]],
        br: [[0xB8, 0xB8, 0x89, 0x00], [0xB8, 0x89, 0x89, 0x2D], [0x89, 0x89, 0x00, T], [0x00, 0x2D, T, T]])

    private static let pressed = Style(
        face: 0x79,
        top: [0x00, 0x55, 0x67, 0x79], left: [0x00, 0x55, 0x67, 0x79],
        right: [0x79, 0x89, 0x99, 0x00], bottom: [0x79, 0x89, 0x99, 0x00],
        tl: [[T, T, 0x2D, 0x00], [T, 0x00, 0x55, 0x55], [0x2D, 0x55, 0x55, 0x67], [0x00, 0x55, 0x67, 0x67]],
        tr: [[0x00, 0x2D, T, T], [0x55, 0x55, 0x00, T], [0x67, 0x79, 0x89, 0x2D], [0x79, 0x89, 0x99, 0x00]],
        bl: [[0x00, 0x55, 0x67, 0x79], [0x2D, 0x55, 0x79, 0x89], [T, 0x00, 0x89, 0x99], [T, T, 0x2D, 0x00]],
        br: [[0x89, 0x89, 0x99, 0x00], [0x89, 0x99, 0x99, 0x2D], [0x99, 0x99, 0x00, T], [0x00, 0x2D, T, T]])

    private static let disabled = Style(
        face: 0xE3,
        top: [0x99, 0xE3, 0xE3, 0xE3], left: [0x99, 0xE3, 0xE3, 0xE3],
        right: [0xE3, 0xE3, 0xE3, 0x99], bottom: [0xE3, 0xE3, 0xE3, 0x99],
        tl: [[T, T, 0x99, 0x99], [T, 0x99, 0xE3, 0xE3], [0x99, 0xE3, 0xE3, 0xE3], [0x99, 0xE3, 0xE3, 0xE3]],
        tr: [[0x99, 0x99, T, T], [0xE3, 0xE3, 0x99, T], [0xE3, 0xE3, 0xE3, 0x99], [0xE3, 0xE3, 0xE3, 0x99]],
        bl: [[0x99, 0xE3, 0xE3, 0xE3], [0x99, 0xE3, 0xE3, 0xE3], [T, 0x99, 0xE3, 0xE3], [T, T, 0x99, 0x99]],
        br: [[0xE3, 0xE3, 0xE3, 0x99], [0xE3, 0xE3, 0xE3, 0x99], [0xE3, 0xE3, 0x99, T], [0x99, 0x99, T, T]])

    /// A push button `w` points wide.
    static func standard(w: Int, pressed p: Bool, disabled d: Bool) -> [[Int]] {
        let st = d ? disabled : p ? pressed : normal
        let w = max(w, 8), h = height
        var g = Array(repeating: Array(repeating: st.face, count: w), count: h)
        for x in 0..<w {
            for depth in 0..<4 { g[depth][x] = st.top[depth]; g[h - 4 + depth][x] = st.bottom[depth] }
        }
        for y in 0..<h {
            for depth in 0..<4 { g[y][depth] = st.left[depth]; g[y][w - 4 + depth] = st.right[depth] }
        }
        for r in 0..<4 {
            for c in 0..<4 {
                g[r][c] = st.tl[r][c]
                g[r][w - 4 + c] = st.tr[r][c]
                g[h - 4 + r][c] = st.bl[r][c]
                g[h - 4 + r][w - 4 + c] = st.br[r][c]
            }
        }
        return g
    }

    /// The default button: a standard one inside its 3-point ring, a trough
    /// (face then B8 on the top-left, B8 then 89 on the bottom-right). The
    /// button's transparent corners show the trough's shading.
    static func defaultButton(w: Int, pressed p: Bool, disabled d: Bool) -> [[Int]] {
        let inner = standard(w: w, pressed: p, disabled: d)
        let innerWidth = inner[0].count, innerHeight = inner.count
        let outerWidth = innerWidth + 2 * ring, outerHeight = innerHeight + 2 * ring
        var g = Array(repeating: Array(repeating: T, count: outerWidth), count: outerHeight)
        func set(_ x: Int, _ y: Int, _ v: Int) { g[y][x] = v }
        for x in 4..<(outerWidth - 4) { set(x, 0, 0x00); set(x, outerHeight - 1, 0x00); set(x, outerHeight - 2, 0x89) }
        for x in 3..<(outerWidth - 4) { set(x, 1, 0xE3); set(x, outerHeight - 3, 0xB8) }
        for x in 4..<(outerWidth - 4) { set(x, 2, 0xB8) }
        for y in 4..<(outerHeight - 4) { set(0, y, 0x00); set(outerWidth - 1, y, 0x00); set(outerWidth - 2, y, 0x89) }
        for y in 3..<(outerHeight - 4) { set(1, y, 0xE3); set(outerWidth - 3, y, 0xB8) }
        for y in 4..<(outerHeight - 4) { set(2, y, 0xB8) }
        // Corners: the outline steps in four, the trough blends into it.
        set(3, 0, 0x2D); set(2, 1, 0x00); set(1, 2, 0x00); set(0, 3, 0x2D)
        set(3, 1, 0xE3); set(2, 2, 0xE3); set(3, 2, 0xE3); set(2, 3, 0xE3)
        set(outerWidth - 4, 0, 0x2D); set(outerWidth - 3, 1, 0x00); set(outerWidth - 2, 2, 0x00); set(outerWidth - 1, 3, 0x2D)
        set(outerWidth - 4, 1, 0xD5); set(outerWidth - 4, 2, 0xB8); set(outerWidth - 3, 2, 0xC7); set(outerWidth - 2, 3, 0x99)
        set(0, outerHeight - 4, 0x2D); set(1, outerHeight - 3, 0x00); set(2, outerHeight - 2, 0x00); set(3, outerHeight - 1, 0x2D)
        set(1, outerHeight - 4, 0xD5); set(2, outerHeight - 4, 0xB8); set(2, outerHeight - 3, 0xC7); set(3, outerHeight - 2, 0x99)
        set(outerWidth - 1, outerHeight - 4, 0x2D); set(outerWidth - 2, outerHeight - 3, 0x00); set(outerWidth - 3, outerHeight - 2, 0x00); set(outerWidth - 4, outerHeight - 1, 0x2D)
        set(outerWidth - 2, outerHeight - 4, 0x89); set(outerWidth - 3, outerHeight - 4, 0x99); set(outerWidth - 4, outerHeight - 3, 0x99)
        set(outerWidth - 3, outerHeight - 3, 0x89); set(outerWidth - 4, outerHeight - 2, 0x89)
        // The button, its corners filled from the trough.
        let outer: Set<[Int]> = [[0, 0], [innerWidth - 1, 0], [0, innerHeight - 1], [innerWidth - 1, innerHeight - 1]]
        for y in 0..<innerHeight {
            for x in 0..<innerWidth {
                var v = inner[y][x]
                if v == T { v = outer.contains([x, y]) ? 0xB8 : 0x89 }
                // The one blend pixel that blends with the trough instead.
                if x == innerWidth - 2 && y == 2 && v == 0xC7 { v = 0xB8 }
                g[y + ring][x + ring] = v
            }
        }
        if d {
            // Disabled: the ring is a gray outline round a flat trough.
            for y in 0..<outerHeight {
                for x in 0..<outerWidth where (x < ring || x >= outerWidth - ring || y < ring || y >= outerHeight - ring) && g[y][x] != T {
                    g[y][x] = (g[y][x] == 0x00 || g[y][x] == 0x2D) ? 0x99 : 0xE3
                }
            }
        }
        return g
    }

    /// Paint a grid with its top-left at `p` (a flipped view), one fill per
    /// run of equal pixels.
    static func paint(_ g: [[Int]], at point: NSPoint) {
        for (y, row) in g.enumerated() {
            var x = 0
            while x < row.count {
                let v = row[x]
                var e = x + 1
                while e < row.count && row[e] == v { e += 1 }
                if v != T {
                    Platinum.fill(NSRect(x: point.x + CGFloat(x), y: point.y + CGFloat(y), width: CGFloat(e - x), height: 1),
                                  Platinum.gray(v))
                }
                x = e
            }
        }
    }
}

/// Checkboxes, pixel for pixel from the Mac OS 8 Human Interface
/// Guidelines (Fig. 2-8), the dialog gray (DD there) as this look's face:
/// 12 points square, the checkmark running two points out past the box's
/// top right. `PlatinumButtonArt.paint` draws them.
enum PlatinumCheckArt {
    private static let T = -1
    static let offNormal: [[Int]] = [
        [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, T, T],
        [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xE3, 0x00, T, T],
        [0x00, 0xFF, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, 0x00, T, T],
        [0x00, 0xFF, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, 0x00, T, T],
        [0x00, 0xFF, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, 0x00, T, T],
        [0x00, 0xFF, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, 0x00, T, T],
        [0x00, 0xFF, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, 0x00, T, T],
        [0x00, 0xFF, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, 0x00, T, T],
        [0x00, 0xFF, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, 0x00, T, T],
        [0x00, 0xFF, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, 0x00, T, T],
        [0x00, 0xE3, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x00, T, T],
        [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, T, T]
    ]
    static let offPressed: [[Int]] = [
        [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, T, T],
        [0x00, 0x55, 0x55, 0x55, 0x55, 0x55, 0x55, 0x55, 0x55, 0x55, 0x77, 0x00, T, T],
        [0x00, 0x55, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x99, 0x00, T, T],
        [0x00, 0x55, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x99, 0x00, T, T],
        [0x00, 0x55, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x99, 0x00, T, T],
        [0x00, 0x55, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x99, 0x00, T, T],
        [0x00, 0x55, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x99, 0x00, T, T],
        [0x00, 0x55, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x99, 0x00, T, T],
        [0x00, 0x55, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x99, 0x00, T, T],
        [0x00, 0x55, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x99, 0x00, T, T],
        [0x00, 0x77, 0x99, 0x99, 0x99, 0x99, 0x99, 0x99, 0x99, 0x99, 0x99, 0x00, T, T],
        [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, T, T]
    ]
    static let offDisabled: [[Int]] = [
        [0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, T, T],
        [0x88, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, T, T],
        [0x88, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, T, T],
        [0x88, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, T, T],
        [0x88, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, T, T],
        [0x88, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, T, T],
        [0x88, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, T, T],
        [0x88, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, T, T],
        [0x88, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, T, T],
        [0x88, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, T, T],
        [0x88, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, T, T],
        [0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, T, T]
    ]
    static let onPressed: [[Int]] = [
        [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, T, T],
        [0x00, 0x55, 0x55, 0x55, 0x55, 0x55, 0x55, 0x55, 0x55, 0x55, 0x77, 0x00, 0x00, T],
        [0x00, 0x55, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x00, 0x00, 0x55, 0x77],
        [0x00, 0x55, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x00, 0x00, 0x00, 0x77, T],
        [0x00, 0x55, 0x77, 0x77, 0x77, 0x77, 0x77, 0x77, 0x00, 0x00, 0x44, 0x00, T, T],
        [0x00, 0x55, 0x00, 0x00, 0x77, 0x77, 0x77, 0x00, 0x00, 0x44, 0x55, 0x00, T, T],
        [0x00, 0x55, 0x77, 0x00, 0x00, 0x77, 0x00, 0x00, 0x44, 0x55, 0x99, 0x00, T, T],
        [0x00, 0x55, 0x77, 0x55, 0x00, 0x00, 0x00, 0x44, 0x55, 0x77, 0x99, 0x00, T, T],
        [0x00, 0x55, 0x77, 0x77, 0x55, 0x00, 0x44, 0x55, 0x77, 0x77, 0x99, 0x00, T, T],
        [0x00, 0x55, 0x77, 0x77, 0x77, 0x44, 0x55, 0x77, 0x77, 0x77, 0x99, 0x00, T, T],
        [0x00, 0x77, 0x99, 0x99, 0x99, 0x99, 0x99, 0x99, 0x99, 0x99, 0x99, 0x00, T, T],
        [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, T, T]
    ]
    static let onNormal: [[Int]] = [
        [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, T, T],
        [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xE3, 0x00, 0x00, T],
        [0x00, 0xFF, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x00, 0x00, 0x77, 0xAA],
        [0x00, 0xFF, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x00, 0x00, 0x00, 0xAA, T],
        [0x00, 0xFF, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x00, 0x00, 0x55, 0x00, T, T],
        [0x00, 0xFF, 0x00, 0x00, 0xE3, 0xE3, 0xE3, 0x00, 0x00, 0x77, 0x77, 0x00, T, T],
        [0x00, 0xFF, 0xE3, 0x00, 0x00, 0xE3, 0x00, 0x00, 0x77, 0xAA, 0x88, 0x00, T, T],
        [0x00, 0xFF, 0xE3, 0xAA, 0x00, 0x00, 0x00, 0x77, 0xAA, 0xE3, 0x88, 0x00, T, T],
        [0x00, 0xFF, 0xE3, 0xE3, 0xAA, 0x00, 0x77, 0xAA, 0xE3, 0xE3, 0x88, 0x00, T, T],
        [0x00, 0xFF, 0xE3, 0xE3, 0xE3, 0x77, 0xAA, 0xE3, 0xE3, 0xE3, 0x88, 0x00, T, T],
        [0x00, 0xE3, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x00, T, T],
        [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, T, T]
    ]
    static let onDisabled: [[Int]] = [
        [0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, T, T],
        [0x88, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, 0x88, T],
        [0x88, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, 0x88, T, T],
        [0x88, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, 0x88, 0x88, T, T],
        [0x88, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, 0x88, 0xE3, 0x88, T, T],
        [0x88, 0xE3, 0x88, 0x88, 0xE3, 0xE3, 0xE3, 0x88, 0x88, 0xE3, 0xE3, 0x88, T, T],
        [0x88, 0xE3, 0xE3, 0x88, 0x88, 0xE3, 0x88, 0x88, 0xE3, 0xE3, 0xE3, 0x88, T, T],
        [0x88, 0xE3, 0xE3, 0xE3, 0x88, 0x88, 0x88, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, T, T],
        [0x88, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, T, T],
        [0x88, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, T, T],
        [0x88, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0x88, T, T],
        [0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, T, T]
    ]
}

/// Handoff between the Mac and the phone app: one activity type, with
/// `file` (absolute, on the Mac), `line` (1-based) and `host`, the Mac's
/// `gethostname` (which the remote `hello` reports too), so the phone
/// knows which of its Macs the file is on.
enum Handoff {
    static let type = "net.kodare.turbokod.file"
    static let hostname: String = {
        var buf = [CChar](repeating: 0, count: 256)
        guard gethostname(&buf, buf.count) == 0 else { return "" }
        return String(cString: buf)
    }()
}

/// Claude's "needs you", pushed to the phone app (docs/remote.md): when a
/// Claude session in any window starts waiting, an alert to every phone
/// that registered (`register_push`, kept in
/// `~/.config/turbokod/remote/push.json`), and the phones' Live Activity
/// started, kept up to date and ended over APNs. The login keychain locking
/// is pushed too, as an alert the phone opens on its unlock, and the open
/// projects with their bells and where Claude is working or needs the
/// user, silently, for its widget. Nothing without an APNs key: `~/.config/turbokod/apns.json`, `{"team_id": …, "key_id": …,
/// "key": "<path to the AuthKey_….p8>"}`.
final class ClaudePush {
    struct Phone: Decodable {
        var phone: String
        var device: String
        var start: String
        var activity: String
        var env: String
        var topic: String
    }

    private struct Key {
        var team: String
        var id: String
        var key: P256.Signing.PrivateKey
    }

    /// `~/.config/turbokod`; elsewhere for `scripts/claude_push_check.sh`,
    /// which also gives the session a protocol that catches the requests.
    let configDirectory: String
    private let session: URLSession

    init(configDirectory: String = NSHomeDirectory() + "/.config/turbokod",
         configuration: URLSessionConfiguration = .ephemeral) {
        self.configDirectory = configDirectory
        session = URLSession(configuration: configuration)
    }

    private var key: Key?
    private var keyStamp: Date?
    private var phones: [Phone] = []
    private var phonesStamp: Date?
    private var jwt: (token: String, made: Date)?
    /// Sessions waiting at the last look, to tell the new ones; none told
    /// at the first look (the app starting up isn't news).
    private var waiting: Set<String> = []
    private var primed = false
    /// The Live Activity's content as last sent, to send only a change.
    private var sent: [String: Any]?
    /// Phones whose activity was started, by push, and not yet ended.
    private var started: Set<String> = []
    /// Activity tokens of activities ended: a phone may not have said so yet.
    private var ended: Set<String> = []
    /// Whether the login keychain was locked at the last look that could
    /// tell (macOS doesn't always say); nil until the first such look.
    private var keychainLocked: Bool?
    /// The open projects as the phones' widgets last had them, and what
    /// they've been since, for how many looks (`tellProjects`).
    private var projectsSent: [NSDictionary]?
    private var projectsSeen: [NSDictionary] = []
    private var projectsLooks = 0
    /// The same count without where Claude is working, so Claude starting
    /// and stopping doesn't hold up a bell.
    private var bellsLooks = 0
    /// How many looks (one a second) the projects and their bells have to
    /// stay the same before they're pushed.
    static let projectsSettle = 5
    /// The same when only where Claude is working changed: that's often, and
    /// iOS allows few pushes, so short turns aren't told.
    static let workingSettle = 30

    /// Look at the Claude sessions and the keychain (`ask` answers a remote
    /// request, as `tk_remote_ask` does) and push what changed.
    func tick(ask: (String) -> Data?) {
        reload()
        guard key != nil, !phones.isEmpty else { return }
        tellKeychain(ask: ask)
        lookAtProjects(ask: ask)
        // After the alerts, which carry the projects too.
        defer { tellProjects() }
        func list(_ op: String) -> [[String: Any]]? {
            guard let data = ask("{\"id\": 0, \"op\": \"\(op)\"}"),
                  let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            return answer["result"] as? [[String: Any]]
        }
        guard var sessions = list("claude_sessions") else { return }
        // A chat is known by its directory where a terminal is by its session.
        sessions += (list("chats") ?? []).map { $0.merging(["session": $0["dir"] ?? ""]) { $1 } }
        let blocked = sessions.filter { $0["claude"] as? String == "blocked" }
        let waitingNow = Set(blocked.compactMap { $0["session"] as? String })
        for s in blocked where !waiting.contains(s["session"] as? String ?? "") {
            guard primed else { break }
            let name = s["name"] as? String ?? "Claude", project = Self.base(s["root"])
            let body = name == project ? name : "\(name) · \(project)"
            for p in phones where !p.device.isEmpty {
                send(p, token: p.device, type: "alert", topic: p.topic, payload: projectsPayload(aps: [
                    "alert": ["title": "Claude needs you", "body": body],
                    "sound": "default", "thread-id": "claude",
                ]))
            }
            projectsSent = projectsSeen
        }
        waiting = waitingNow
        primed = true
        let content: [String: Any] = [
            "waiting": blocked.count,
            "sessions": blocked.prefix(3).map {
                ["name": $0["name"] as? String ?? "", "project": Self.base($0["root"])]
            },
            "mac": Self.macName,
        ]
        guard sent.map({ NSDictionary(dictionary: $0) != NSDictionary(dictionary: content) }) ?? true else { return }
        sent = content
        let stamp = Int(Date().timeIntervalSince1970)
        for p in phones {
            let topic = p.topic + ".push-type.liveactivity"
            let activity = ended.contains(p.activity) ? "" : p.activity
            if blocked.isEmpty {
                // Nothing waits: the activity goes away.
                if !activity.isEmpty {
                    send(p, token: activity, type: "liveactivity", topic: topic, payload: ["aps": [
                        "timestamp": stamp, "event": "end", "content-state": content, "dismissal-date": stamp,
                    ]])
                    ended.insert(activity)
                }
                started.remove(p.phone)
            } else if !activity.isEmpty {
                send(p, token: activity, type: "liveactivity", topic: topic, payload: ["aps": [
                    "timestamp": stamp, "event": "update", "content-state": content,
                ]])
            } else if !started.contains(p.phone), !p.start.isEmpty {
                send(p, token: p.start, type: "liveactivity", topic: topic, payload: ["aps": [
                    "timestamp": stamp, "event": "start", "content-state": content,
                    "attributes-type": "ClaudeAttributes", "attributes": ["mac": Self.macName],
                    "alert": ["title": "Claude needs you", "body": "\(blocked.count) waiting on \(Self.macName)"],
                ]])
                started.insert(p.phone)
            }
        }
    }

    /// The login keychain locking (`keychain`): an alert, which the phone
    /// opens on that Mac's unlock (`kind`, and `host`, the `gethostname` its
    /// `hello` says too). Found locked at the first look is told as well:
    /// it wants unlocking all the same. Once per lock. Not the keybag
    /// (`locked` without `login_locked`): that locks with the screen, every
    /// time.
    private func tellKeychain(ask: (String) -> Data?) {
        guard let data = ask(#"{"id": 0, "op": "keychain"}"#),
              let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let state = answer["result"] as? [String: Any],
              state["known"] as? Bool == true, let locked = state["login_locked"] as? Bool
        else { return }
        defer { keychainLocked = locked }
        guard locked, keychainLocked != true else { return }
        for p in phones where !p.device.isEmpty {
            send(p, token: p.device, type: "alert", topic: p.topic, payload: [
                "aps": [
                    "alert": ["title": "Keychain locked on \(Self.macName)",
                              "body": "Claude and git push can't get at their keys. Tap to unlock."],
                    "sound": "default", "thread-id": "keychain",
                ],
                "kind": "keychain", "host": Handoff.hostname,
            ])
        }
    }

    /// The open projects now: `root`, `group` when that's another folder
    /// (a task's repository), `bell` when it has an unseen ping, and
    /// `working` or `blocked` when Claude is.
    private func lookAtProjects(ask: (String) -> Data?) {
        guard let data = ask(#"{"id": 0, "op": "projects"}"#),
              let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = answer["result"] as? [[String: Any]]
        else { return }
        let now = list.compactMap { project -> NSDictionary? in
            guard let root = project["root"] as? String else { return nil }
            var entry: [String: Any] = ["root": root]
            if let group = project["group"] as? String, group != root { entry["group"] = group }
            if project["unseen"] as? Int ?? 0 > 0 { entry["bell"] = true }
            if let claude = project["claude"] as? String, ["working", "blocked"].contains(claude) { entry[claude] = true }
            return entry as NSDictionary
        }
        projectsLooks = now == projectsSeen ? projectsLooks + 1 : 1
        bellsLooks = Self.withoutWorking(now) == Self.withoutWorking(projectsSeen) ? bellsLooks + 1 : 1
        projectsSeen = now
    }

    private static func withoutWorking(_ projects: [NSDictionary]) -> [NSDictionary] {
        projects.map { project in
            let entry = NSMutableDictionary(dictionary: project)
            entry.removeObject(forKey: "working")
            return entry
        }
    }

    /// The projects changed: tell the phones' widgets, with a push that
    /// shows nothing. iOS lets only a few of those an hour wake the app, so
    /// not for a bell that's seen at once.
    private func tellProjects() {
        guard projectsSent != projectsSeen else { return }
        let bellsChanged = projectsSent.map(Self.withoutWorking) != Self.withoutWorking(projectsSeen)
        guard bellsChanged ? bellsLooks >= Self.projectsSettle : projectsLooks >= Self.workingSettle else { return }
        projectsSent = projectsSeen
        for p in phones where !p.device.isEmpty {
            send(p, token: p.device, type: "background", topic: p.topic, payload: projectsPayload(aps: [:]))
        }
    }

    /// `aps` with the projects (`WidgetStore.received` on the phone), waking
    /// the phone's app to take them. APNs refuses more than 4096 bytes:
    /// the last projects with nothing to show go first, then the ones
    /// where Claude is working, then the ones with a bell.
    private func projectsPayload(aps: [String: Any]) -> [String: Any] {
        var aps = aps
        aps["content-available"] = 1
        var projects = projectsSeen
        while true {
            let payload: [String: Any] = ["aps": aps, "kind": "projects", "host": Handoff.hostname, "projects": projects]
            let size = (try? JSONSerialization.data(withJSONObject: payload))?.count ?? 0
            if size <= 4096 || projects.isEmpty { return payload }
            projects.remove(at: projects.lastIndex { $0["blocked"] == nil && $0["bell"] == nil && $0["working"] == nil }
                ?? projects.lastIndex { $0["blocked"] == nil && $0["bell"] == nil }
                ?? projects.lastIndex { $0["blocked"] == nil } ?? projects.count - 1)
        }
    }

    private static func base(_ path: Any?) -> String {
        ((path as? String ?? "") as NSString).lastPathComponent
    }

    /// The Mac's name, as the phone's Live Activity shows it.
    static let macName: String = {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? Handoff.hostname
    }()

    private static func modified(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    /// The key and the phones, read again when their files change.
    private func reload() {
        let keyPath = configDirectory + "/apns.json"
        let ks = Self.modified(keyPath)
        if ks != keyStamp {
            keyStamp = ks
            key = nil
            jwt = nil
            if let data = FileManager.default.contents(atPath: keyPath),
               let o = try? JSONSerialization.jsonObject(with: data) as? [String: String],
               let team = o["team_id"], let id = o["key_id"], let path = o["key"],
               let pem = try? String(contentsOfFile: (path as NSString).expandingTildeInPath, encoding: .utf8) {
                do {
                    key = Key(team: team, id: id, key: try P256.Signing.PrivateKey(pemRepresentation: pem))
                } catch {
                    print("apns: can't read the key \(path): \(error)")
                }
            }
        }
        let phonesPath = configDirectory + "/remote/push.json"
        let ps = Self.modified(phonesPath)
        if ps != phonesStamp {
            phonesStamp = ps
            struct File: Decodable { var phones: [Phone] }
            phones = FileManager.default.contents(atPath: phonesPath)
                .flatMap { try? JSONDecoder().decode(File.self, from: $0) }?.phones ?? []
        }
    }

    /// The provider token: an ES256 JWT, good for an hour; made anew after 50 minutes.
    private func token() -> String? {
        guard let key else { return nil }
        if let jwt, Date().timeIntervalSince(jwt.made) < 50 * 60 { return jwt.token }
        func b64(_ d: Data) -> String {
            d.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let head = b64(Data(#"{"alg":"ES256","kid":"\#(key.id)"}"#.utf8))
        let claims = b64(Data(#"{"iss":"\#(key.team)","iat":\#(Int(Date().timeIntervalSince1970))}"#.utf8))
        guard let sig = try? key.key.signature(for: Data("\(head).\(claims)".utf8)) else { return nil }
        let t = "\(head).\(claims).\(b64(sig.rawRepresentation))"
        jwt = (t, Date())
        return t
    }

    private func send(_ phone: Phone, token pushToken: String, type: String, topic: String, payload: [String: Any]) {
        guard let bearer = token(),
              let body = try? JSONSerialization.data(withJSONObject: payload),
              let url = URL(string: "https://api\(phone.env == "production" ? "" : ".sandbox").push.apple.com/3/device/\(pushToken)")
        else { return }
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.httpBody = body
        r.setValue("bearer \(bearer)", forHTTPHeaderField: "authorization")
        r.setValue(topic, forHTTPHeaderField: "apns-topic")
        r.setValue(type, forHTTPHeaderField: "apns-push-type")
        if type == "background" {
            // The only priority APNs takes for these. A phone that's off
            // gets the last one when it's back.
            r.setValue("5", forHTTPHeaderField: "apns-priority")
            r.setValue("projects", forHTTPHeaderField: "apns-collapse-id")
            r.setValue(String(Int(Date().timeIntervalSince1970) + 24 * 60 * 60), forHTTPHeaderField: "apns-expiration")
        } else {
            r.setValue("10", forHTTPHeaderField: "apns-priority")
        }
        session.dataTask(with: r) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status != 200 {
                let why = data.map { String(decoding: $0, as: UTF8.self) } ?? error?.localizedDescription ?? ""
                print("apns: \(type) to \(phone.phone): \(status) \(why)")
            }
        }.resume()
    }
}
