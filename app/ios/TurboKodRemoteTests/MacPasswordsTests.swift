import XCTest
@testable import TurboKod

/// The Mac passwords kept on the phone (`MacPasswords`), without Face ID:
/// the simulator has no passcode, which the real items need.
final class MacPasswordsTests: XCTestCase {
    func testKeptPerMacReadAndForgotten() async {
        let mac = UUID(), other = UUID()
        defer { MacPasswords.forget(mac); MacPasswords.forget(other) }
        XCTAssertFalse(MacPasswords.has(mac))
        let none = await MacPasswords.read(mac)
        XCTAssertNil(none)
        XCTAssertTrue(MacPasswords.save("hunter2 ä", for: mac, biometric: false))
        XCTAssertTrue(MacPasswords.has(mac))
        XCTAssertFalse(MacPasswords.has(other), "one Mac's password isn't another's")
        let kept = await MacPasswords.read(mac)
        XCTAssertEqual(kept, "hunter2 ä")
        // Saving again replaces it.
        XCTAssertTrue(MacPasswords.save("new", for: mac, biometric: false))
        let replaced = await MacPasswords.read(mac)
        XCTAssertEqual(replaced, "new")
        MacPasswords.forget(mac)
        XCTAssertFalse(MacPasswords.has(mac))
    }
}
