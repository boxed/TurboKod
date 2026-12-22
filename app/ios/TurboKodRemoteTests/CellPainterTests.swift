import UIKit
import XCTest
@testable import TurboKod

/// The terminal's cells as drawn: every glyph at its own cell, whatever is
/// around it (`CellPainter`).
@MainActor
final class CellPainterTests: XCTestCase {
    /// The terminal's font at a few sizes, and the code's VGA font drawn
    /// both ways (its bitmap and its outlines).
    private static let faces = [CellFace(points: CellFace.defaultPoints), CellFace(points: 7.5), CellFace(points: 15),
                                CellFace(px: CellFace.defaultPx), CellFace(px: 32), CellFace(px: 64)]

    /// `bytes` through a terminal of 20 × 2 cells in `face`, drawn.
    private func render(_ bytes: String, face: CellFace) -> UIImage {
        let canvas = TerminalCanvas(frame: .zero)
        canvas.setFace(face)
        canvas.frame = CGRect(origin: .zero, size: CGSize(width: canvas.face.cell.width * 20,
                                                          height: canvas.face.cell.height * 2))
        canvas.layoutIfNeeded()
        canvas.feed(Array(bytes.utf8))
        let format = UIGraphicsImageRendererFormat()
        format.scale = CellFace.scale
        return UIGraphicsImageRenderer(size: canvas.bounds.size, format: format).image { _ in
            canvas.draw(canvas.bounds)
        }
    }

    /// The pixels of cells `cols` on the first row.
    private func pixels(_ image: UIImage, cols: Range<Int>, face: CellFace) -> Data {
        let scale = image.scale
        let rect = CGRect(x: CGFloat(cols.lowerBound) * face.cell.width * scale, y: 0,
                          width: CGFloat(cols.count) * face.cell.width * scale, height: face.cell.height * scale)
        let crop = image.cgImage!.cropping(to: rect.integral)!
        return UIImage(cgImage: crop).pngData()!
    }

    func testABlankCellTmuxSkipsIsASpace() {
        for face in Self.faces {
            // tmux moves the cursor over a cell that's blank already rather
            // than writing a space there ("\e[C"): the typed space.
            let skipped = render("foo\u{1B}[Cbar\u{1B}[2Cbaz", face: face)
            let written = render("foo bar  baz", face: face)
            XCTAssertEqual(pixels(skipped, cols: 0..<20, face: face), pixels(written, cols: 0..<20, face: face),
                           "\(face): text after a skipped cell moved")
        }
    }

    func testAGlyphFromAnotherFontKeepsItsCell() {
        for face in Self.faces {
            // ❯ and ╭ aren't in every font: what follows stays in its cells.
            // (Not the cell right after ╭: its line runs a hair into it, to
            // join the next one's.)
            let symbol = render("\u{276F} abc\u{256D} d", face: face)
            let plain = render("  abc  d", face: face)
            XCTAssertEqual(pixels(symbol, cols: 2..<5, face: face), pixels(plain, cols: 2..<5, face: face), "\(face)")
            XCTAssertEqual(pixels(symbol, cols: 7..<8, face: face), pixels(plain, cols: 7..<8, face: face), "\(face)")
            XCTAssertNotEqual(pixels(symbol, cols: 0..<1, face: face), pixels(plain, cols: 0..<1, face: face),
                              "\(face): the symbol is drawn")
        }
    }

    /// The terminal's cell is at least a fifth smaller each way than the
    /// code's, and its cells are whole pixels.
    func testTheTerminalsFontIsCompact() {
        let compact = CellFace(points: CellFace.defaultPoints), vga = CellFace(px: CellFace.defaultPx)
        XCTAssertLessThanOrEqual(compact.cell.width, vga.cell.width * 0.8)
        XCTAssertLessThanOrEqual(compact.cell.height, vga.cell.height * 0.8)
        for face in Self.faces {
            for side in [face.cell.width, face.cell.height] {
                XCTAssertEqual(side * CellFace.scale, (side * CellFace.scale).rounded(), accuracy: 0.001, "\(face)")
            }
        }
    }

    /// A Claude Code screen as tmux sends it (blank cells skipped, symbols
    /// the VGA font hasn't got), on an iPhone 12 mini's width: to look at.
    func testRenderAClaudeScreen() throws {
        let canvas = TerminalCanvas(frame: CGRect(x: 0, y: 0, width: 375, height: 240))
        canvas.layoutIfNeeded()
        let cols = canvas.gridSize.cols
        let rule = String(repeating: "\u{2500}", count: cols - 2)
        let esc = "\u{1B}"
        canvas.feed(Array((
            "\(esc)[38;5;208m\u{273B}\(esc)[0m Welcome to \(esc)[1mClaude Code\(esc)[0m!\r\n\r\n"
            + "\(esc)[32m\u{23FA}\(esc)[0m Read\(esc)[C2\(esc)[Cfiles\r\n"
            + "  \u{23BF}\(esc)[2C\(esc)[2mDone (2 files)\(esc)[0m\r\n\r\n"
            + "\(esc)[38;5;245m\u{256D}\(rule)\u{256E}\r\n"
            + "\u{2502}\(esc)[0m \(esc)[1m\u{276F}\(esc)[0m foo\(esc)[Cbar\(esc)[Cbaz"
            + "\(esc)[\(cols)G\(esc)[38;5;245m\u{2502}\r\n"
            + "\u{2570}\(rule)\u{256F}\(esc)[0m\r\n"
            + "  \(esc)[2m? for shortcuts\(esc)[0m"
        ).utf8))
        let image = UIGraphicsImageRenderer(bounds: canvas.bounds).image { _ in canvas.draw(canvas.bounds) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tk-e2e")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("terminal-claude.png")
        try image.pngData()!.write(to: url)
        print("SNAPSHOT \(url.path)")
    }
}
