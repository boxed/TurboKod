import UIKit
import XCTest
@testable import TurboKod

/// The icons Settings offers are the ones the bundle holds. (Setting one
/// can't be tested here: iOS answers with an alert nothing dismisses.)
final class AppIconTests: XCTestCase {
    func testEveryIconIsInTheBundle() throws {
        let icons = try XCTUnwrap(Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any])
        let alternates = try XCTUnwrap(icons["CFBundleAlternateIcons"] as? [String: Any])
        let offered = AppIcon.all.compactMap(\.alternateName)
        XCTAssertEqual(Set(offered), Set(alternates.keys))
        XCTAssertEqual(offered.count, AppIcon.all.count - 1)
        for icon in AppIcon.all {
            XCTAssertNotNil(UIImage(named: icon.preview), icon.preview)
        }
    }
}
