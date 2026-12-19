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
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tk-e2e")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("keybar.png")
        try image.pngData()!.write(to: url)
        print("SNAPSHOT \(url.path)")
    }
}
