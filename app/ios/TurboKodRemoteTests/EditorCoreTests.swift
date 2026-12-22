import XCTest
@testable import TurboKod

/// The Mac's editor, compiled for iOS: highlighting, wrapping and painting
/// run here as they do on the Mac.
final class EditorCoreTests: XCTestCase {
    let view = ViewSettings(wrapMode: 1, lineNumbers: true, smartWrapCommaThreshold: -1,
                            compressKwargs: false, indentSize: 4)

    override func setUp() {
        // The Mac's default palette is unknown here: give each index a
        // color of its own, so a token's index can be read back.
        EditorCore.shared.setPalette((0..<256).map { UInt32($0) })
    }

    /// The text of visual row `r`, cells joined.
    func text(_ doc: EditorDoc, _ row: Int) -> String {
        let cells = doc.paint(first: row, count: 1)
        var s = String.UnicodeScalarView()
        for x in 0..<doc.width where cells[x * 4 + 3] >> 8 != 0 {
            s.append(Unicode.Scalar(cells[x * 4]) ?? "?")
        }
        return String(s)
    }

    func testHighlightsWrapsAndPaints() {
        let long = "    return some_function(first_argument, second_argument, third_one)"
        let doc = EditorDoc(text: "def f(x):\n\(long)\n", path: "/p/x.py")
        doc.setView(view, wrap: true)
        doc.layout(cols: 40)
        XCTAssertGreaterThan(doc.highlightCount, 0, "the python grammar loaded")
        // The long line wraps: more visual rows than lines.
        XCTAssertGreaterThan(doc.rows, 3)
        XCTAssertEqual(doc.width, 40)
        XCTAssertEqual(doc.line(ofRow: 0), 0)
        XCTAssertEqual(doc.row(ofLine: 1), 1)
        XCTAssertEqual(doc.line(ofRow: 2), 1, "the second row of line 1 is a continuation")
        // Line numbers, then the code.
        let row0 = text(doc, 0)
        XCTAssertTrue(row0.contains("1"), row0)
        XCTAssertTrue(row0.contains("def f(x):"), row0)
        // `def` is a keyword: another color than the `f` after it.
        let cells = doc.paint(first: 0, count: 1)
        let d = row0.unicodeScalars.firstIndex(of: "d")!
        let dx = row0.unicodeScalars.distance(from: row0.unicodeScalars.startIndex, to: d)
        XCTAssertNotEqual(cells[dx * 4 + 1], cells[(dx + 4) * 4 + 1], "def vs f")
        // A continuation row is indented under its line (hanging indent).
        let cont = text(doc, 2)
        let lead = cont.prefix { $0 == " " }.count
        XCTAssertGreaterThan(lead, row0.prefix { $0 == " " }.count + 4, cont)
        // Not wrapping: one row a line, as wide as the longest.
        doc.setView(view, wrap: false)
        doc.layout(cols: 40)
        XCTAssertEqual(doc.rows, 3)
        XCTAssertGreaterThan(doc.width, long.count)
    }

    func testSelectingIsTheEditorsMouse() {
        let doc = EditorDoc(text: "def f(x):\n    return x\n", path: "/p/x.py")
        doc.setView(ViewSettings(wrapMode: 1, lineNumbers: false, smartWrapCommaThreshold: -1,
                                 compressKwargs: false, indentSize: 4), wrap: true)
        doc.layout(cols: 40)
        XCTAssertNil(doc.selection)
        // Double click on `return`: the word.
        doc.touch(row: 1, x: 6, phase: .press, clicks: 2)
        doc.touch(row: 1, x: 6, phase: .release, clicks: 2)
        XCTAssertEqual(doc.selection, "return")
        // Press and drag: from the press to the finger.
        doc.touch(row: 0, x: 4, phase: .press)
        doc.touch(row: 1, x: 10, phase: .drag)
        doc.touch(row: 1, x: 10, phase: .release)
        XCTAssertEqual(doc.selection, "f(x):\n    return")
        // Three taps: the line.
        doc.touch(row: 1, x: 6, phase: .press, clicks: 3)
        doc.touch(row: 1, x: 6, phase: .release)
        XCTAssertEqual(doc.selection, "    return x\n")
        // A plain click elsewhere clears it.
        Thread.sleep(forTimeInterval: 0.6)
        doc.touch(row: 0, x: 0, phase: .press)
        doc.touch(row: 0, x: 0, phase: .release)
        XCTAssertNil(doc.selection)
        doc.selectAll()
        XCTAssertEqual(doc.selection, "def f(x):\n    return x\n")
    }

    func testWideGlyphsTakeTwoCells() {
        let doc = EditorDoc(text: "漢字 ok\n", path: "/p/x.txt")
        doc.setView(ViewSettings(wrapMode: 0, lineNumbers: false, smartWrapCommaThreshold: -1,
                                 compressKwargs: false, indentSize: 4), wrap: false)
        doc.layout(cols: 40)
        let cells = doc.paint(first: 0, count: 1)
        XCTAssertEqual(cells[3] >> 8, 2)
        XCTAssertEqual(cells[4 + 3] >> 8, 0, "the second half")
        XCTAssertEqual(text(doc, 0).prefix(5), "漢字 ok")
    }
}
