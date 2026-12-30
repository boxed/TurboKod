import SwiftUI
import XCTest
@testable import TurboKod

/// The phone's own view settings: chosen in Settings, drawn in its preview.
@MainActor
final class SettingsTests: XCTestCase {
    /// A theme the phone picks colors the code whatever the Mac says, and
    /// back to the Mac's leaves the palette to the connections.
    func testAThemeOfThePhonesOwn() throws {
        let settings = PhoneSettings.shared
        let before = settings.theme
        defer { settings.theme = before }
        let name = try XCTUnwrap(EditorCore.shared.themeNames.last)
        settings.theme = name
        XCTAssertEqual(EditorCore.shared.palette, EditorCore.shared.themePalette(named: name))
        let version = EditorCore.shared.paletteVersion
        settings.theme = ""
        XCTAssertEqual(EditorCore.shared.paletteVersion, version, "no Mac connected: nothing to go back to")
    }

    /// A long press on a line number copies where it is: in the project,
    /// then on the Mac.
    func testLineReferences() {
        XCTAssertEqual(CodeGridView.references(path: "/p/src/a.py", project: "/p", line: 41),
                       ["src/a.py:42", "/p/src/a.py:42"])
        XCTAssertEqual(CodeGridView.references(path: "/p/src/a.py", project: "/p/", line: 0),
                       ["src/a.py:1", "/p/src/a.py:1"])
        XCTAssertEqual(CodeGridView.references(path: "/px/a.py", project: "/p", line: 0), ["/px/a.py:1"])
        XCTAssertEqual(CodeGridView.references(path: "/p/a.py", project: nil, line: 9), ["/p/a.py:10"])
    }

    /// The Settings screen in a phone-sized window, default and with a
    /// light theme and Menlo, for a person to look at (tmp/ios_e2e/shots).
    func testRenderSettings() async throws {
        let settings = PhoneSettings.shared
        let before = (settings.theme, settings.codeFont, settings.wrap)
        defer { (settings.theme, settings.codeFont, settings.wrap) = before }
        settings.theme = EditorCore.shared.themeNames.first ?? ""
        settings.codeFont = .vga
        settings.wrap = .soft
        try await render("settings")
        settings.wrap = .smart
        try await render("settings-smart")
        settings.theme = "One Light"
        settings.codeFont = .menlo
        settings.wrap = .smart
        try await render("settings-light")
    }

    private func render(_ name: String) async throws {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else {
            throw XCTSkip("no window scene in the test host")
        }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = UIHostingController(rootView: NavigationStack { SettingsView() })
        window.makeKeyAndVisible()
        try await Task.sleep(for: .seconds(1))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        window.isHidden = true
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tk-e2e")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name + ".png")
        try XCTUnwrap(image.pngData()).write(to: url)
        print("SNAPSHOT \(url.path)")
    }
}
