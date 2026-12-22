import UIKit
import XCTest
@testable import TurboKod

/// The key bar's input: sticky modifiers, the arrow strip, commands.
@MainActor
final class KeyBarTests: XCTestCase {
    func canvas() -> (TerminalCanvas, () -> [UInt8]) {
        let c = TerminalCanvas(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
        c.layoutIfNeeded()
        var sent: [UInt8] = []
        c.send = { sent += $0 }
        return (c, { defer { sent = [] }; return sent })
    }

    func testCtrlIsForOneKeyThenLocked() {
        let (c, sent) = canvas()
        c.ctrl = c.ctrl.tapped
        XCTAssertEqual(c.ctrl, .once)
        c.insertText("c")
        c.insertText("c")
        XCTAssertEqual(sent(), [0x03, UInt8(ascii: "c")])
        c.ctrl = c.ctrl.tapped
        c.ctrl = c.ctrl.tapped
        XCTAssertEqual(c.ctrl, .locked)
        c.insertText("a")
        c.insertText("e")
        XCTAssertEqual(sent(), [0x01, 0x05])
        c.ctrl = c.ctrl.tapped
        XCTAssertEqual(c.ctrl, .off)
        c.alt = c.alt.tapped
        c.insertText("b")
        c.insertText("b")
        XCTAssertEqual(sent(), [0x1B, UInt8(ascii: "b"), UInt8(ascii: "b")])
    }

    func testArrowPadSendsAnArrowPerStep() {
        let pad = ArrowPad()
        var keys: [Vt.Key] = []
        pad.send = { keys.append($0) }
        pad.moved(dx: ArrowPad.step * 2.5, dy: 3)
        XCTAssertEqual(keys, [.right, .right])
        keys = []
        pad.moved(dx: 0, dy: -(ArrowPad.step + 3))  // the 3 down carried
        XCTAssertEqual(keys, [.up])
        keys = []
        pad.moved(dx: ArrowPad.step * 0.6, dy: 0)  // with the half step carried
        XCTAssertEqual(keys, [.right])
    }

    func testCommandsTypeWithOrWithoutReturn() {
        let (c, sent) = canvas()
        c.ctrl = .once
        c.typeText("ls", run: true)
        XCTAssertEqual(sent(), Array("ls\r".utf8))
        XCTAssertEqual(c.ctrl, .once, "a command leaves the modifiers")
        c.typeText("git ", run: false)
        XCTAssertEqual(sent(), Array("git ".utf8))
    }

    /// A tap at the cursor offers Paste and leaves the keyboard up; one
    /// away from it hides and shows the keyboard.
    func testATapAtTheCursorOffersPaste() async throws {
        let (c, sent) = canvas()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.rootViewController?.view.addSubview(c)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        func wait(_ what: String, _ done: () -> Bool) async throws {
            for _ in 0..<40 where !done() { try await Task.sleep(for: .milliseconds(100)) }
            XCTAssertTrue(done(), what)
        }
        c.feed(Array("one\r\ntwo\r\n$ ".utf8))
        _ = sent()
        UIPasteboard.general.string = "echo hi\nls"
        let cursor = CGPoint(x: c.cursorRect.midX + 12, y: c.cursorRect.midY + 12)
        let away = CGPoint(x: 300, y: 250)

        c.tap(at: cursor)
        XCTAssertTrue(c.isFirstResponder, "the keyboard comes up")
        try await wait("the menu opens") { c.menuShown }
        c.tap(at: cursor)
        XCTAssertTrue(c.isFirstResponder, "and stays up")
        XCTAssertFalse(c.menuShown, "a tap with the menu open closes it")
        try await Task.sleep(for: .seconds(1))
        c.tap(at: cursor)
        try await wait("the menu opens again") { c.menuShown }
        let shot = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        try save(shot, "paste-menu")

        XCTAssertTrue(c.canPerformAction(#selector(UIResponderStandardEditActions.paste(_:)), withSender: nil))
        XCTAssertFalse(c.canPerformAction(#selector(UIResponderStandardEditActions.copy(_:)), withSender: nil),
                       "nothing is selected")
        c.paste(nil)
        XCTAssertEqual(sent(), Array("echo hi\rls".utf8))
        c.feed(Array("\u{1B}[?2004h".utf8))
        c.paste(nil)
        XCTAssertEqual(sent(), Array("\u{1B}[200~echo hi\rls\u{1B}[201~".utf8))

        _ = c.resignFirstResponder()
        try await Task.sleep(for: .seconds(1))
        c.tap(at: away)
        XCTAssertTrue(c.isFirstResponder)
        c.tap(at: away)
        XCTAssertFalse(c.isFirstResponder)
        XCTAssertFalse(c.menuShown)
    }

    /// Long press and drag to select, drag an end, copy; the keyboard stays
    /// down throughout, and program output only ends the selection if it
    /// changes what's selected.
    func testSelectAndCopy() async throws {
        let (c, sent) = canvas()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.rootViewController?.view.addSubview(c)
        c.frame.origin.y = 80
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        c.feed(Array("\r\n\r\n\r\nerror in src/main.py: bad\r\nsecond line here\r\n$ ".utf8))
        func at(_ row: Int, _ col: Int) -> CGPoint {
            CGPoint(x: (CGFloat(col) + 0.5) * c.face.cell.width, y: (CGFloat(row) + 0.5) * c.face.cell.height)
        }
        c.press(at: at(3, 14))
        XCTAssertEqual(c.selectedText, "src/main.py")
        c.drag(to: at(4, 5))
        XCTAssertEqual(c.selectedText, "src/main.py: bad\nsecond")
        c.release(at: at(4, 5))
        for _ in 0..<40 where !c.menuShown { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(c.menuShown, "Copy is offered")
        XCTAssertFalse(c.isFirstResponder, "without the keyboard")
        try await Task.sleep(for: .milliseconds(500))
        try save(UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }, "select")

        // The ends: at the selection's corners.
        XCTAssertFalse(c.grabHandle(at: at(4, 30)))
        XCTAssertTrue(c.grabHandle(at: CGPoint(x: 6 * c.face.cell.width, y: 5 * c.face.cell.height)))
        c.dragHandle(to: CGPoint(x: 11 * c.face.cell.width, y: 5 * c.face.cell.height))
        c.releaseHandle()
        XCTAssertEqual(c.selectedText, "src/main.py: bad\nsecond line")
        c.feed(Array("more".utf8))
        XCTAssertNotNil(c.selection, "output elsewhere leaves it")

        c.copy(nil)
        XCTAssertEqual(UIPasteboard.general.string, "src/main.py: bad\nsecond line")
        XCTAssertNil(c.selection)
        c.press(at: at(4, 0))
        c.release(at: at(4, 0))
        c.feed(Array("\u{1B}[5;1Hthird!".utf8))
        XCTAssertNil(c.selection, "output over it ends it")
        c.selectAll(nil)
        XCTAssertEqual(c.selectedText, "\n\n\nerror in src/main.py: bad\nthird! line here\n$ more")
        c.tap(at: at(10, 10))
        XCTAssertNil(c.selection)
        XCTAssertFalse(c.isFirstResponder, "the tap only deselected")
        XCTAssertEqual(sent(), [])
    }

    /// A line wrapped at the screen's edge is copied whole; a frame's rows
    /// and lines that end there aren't joined.
    func testCopyJoinsWrappedLines() {
        func copied(_ text: String) -> String? {
            let vt = Vt(cols: 10, rows: 5)
            _ = vt.write(Array(text.utf8))
            return TerminalSelection.all(of: vt.cells())?.text(in: vt.cells())
        }
        XCTAssertEqual(copied("https://example.com/a/b\r\nok"), "https://example.com/a/b\nok")
        XCTAssertEqual(copied("┌────────┐\r\n│ a      │\r\n└────────┘"), "┌────────┐\n│ a      │\n└────────┘")
        XCTAssertEqual(copied("a  \r\n\r\n漢字 b"), "a\n\n漢字 b")
        XCTAssertNil(copied(""))
    }

    func testRenderTheBar() throws {
        let (c, _) = canvas()
        Snippets.save("test", ["git status", "make", "pytest -x"])
        let bar = KeyBar(canvas: c, snippetKey: "test")
        c.ctrl = .locked
        c.alt = .once
        bar.frame = CGRect(x: 0, y: 0, width: 390, height: 88)
        bar.overrideUserInterfaceStyle = .dark
        bar.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: bar.bounds).image { ctx in
            UIColor.darkGray.setFill()
            ctx.fill(bar.bounds)
            bar.drawHierarchy(in: bar.bounds, afterScreenUpdates: true)
        }
        try save(image, "keybar")
    }

    private func save(_ image: UIImage, _ name: String) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tk-e2e")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name + ".png")
        try image.pngData()!.write(to: url)
        print("SNAPSHOT \(url.path)")
    }
}
