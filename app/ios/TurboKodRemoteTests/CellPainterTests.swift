import UIKit
import XCTest
@testable import TurboKod

/// The terminal's cells as drawn: every glyph at its own cell, whatever is
/// around it (`CellPainter`).
@MainActor
final class CellPainterTests: XCTestCase {
    /// `bytes` through a terminal of 20 × 2 cells at the size `px`, drawn.
    private func render(_ bytes: String, px: Int = CellFace.defaultPx) -> UIImage {
        let canvas = TerminalCanvas(frame: .zero)
        canvas.setFace(px: px)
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
    private func pixels(_ image: UIImage, cols: Range<Int>, px: Int = CellFace.defaultPx) -> Data {
        let face = CellFace(px: px)
        let scale = image.scale
        let rect = CGRect(x: CGFloat(cols.lowerBound) * face.cell.width * scale, y: 0,
                          width: CGFloat(cols.count) * face.cell.width * scale, height: face.cell.height * scale)
        let crop = image.cgImage!.cropping(to: rect.integral)!
        return UIImage(cgImage: crop).pngData()!
    }

    func testABlankCellTmuxSkipsIsASpace() {
        for px in [CellFace.defaultPx, 32, 64] {
            // tmux moves the cursor over a cell that's blank already rather
            // than writing a space there ("\e[C"): the typed space.
            let skipped = render("foo\u{1B}[Cbar\u{1B}[2Cbaz", px: px)
            let written = render("foo bar  baz", px: px)
            XCTAssertEqual(pixels(skipped, cols: 0..<20, px: px), pixels(written, cols: 0..<20, px: px),
                           "px \(px): text after a skipped cell moved")
        }
    }

    func testAGlyphFromAnotherFontKeepsItsCell() {
        for px in [CellFace.defaultPx, 32, 64] {
            // ❯ and ╭ aren't the VGA font's: what follows stays in its cells.
            let symbol = render("\u{276F} abc\u{256D}d", px: px)
            let plain = render("  abc d", px: px)
            XCTAssertEqual(pixels(symbol, cols: 2..<5, px: px), pixels(plain, cols: 2..<5, px: px), "px \(px)")
            XCTAssertEqual(pixels(symbol, cols: 6..<7, px: px), pixels(plain, cols: 6..<7, px: px), "px \(px)")
            XCTAssertNotEqual(pixels(symbol, cols: 0..<1, px: px), pixels(plain, cols: 0..<1, px: px),
                              "px \(px): the symbol is drawn")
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
