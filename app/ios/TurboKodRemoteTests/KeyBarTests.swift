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
        XCTAssertFalse(c.canPerformAction(#selector(UIResponderStandardEditActions.copy(_:)), withSender: nil))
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
