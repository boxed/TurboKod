import SwiftUI
import WidgetKit
import XCTest
@testable import TurboKod

/// The projects widget: what the app and the Mac's pushes put in it, its
/// rows, where a tap goes, and its looks.
@MainActor
final class ProjectsWidgetTests: XCTestCase {
    private let suite = "ProjectsWidgetTests"
    private var appGroup: UserDefaults?
    private let studio = UUID()
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        appGroup = WidgetStore.defaults
        WidgetStore.defaults = UserDefaults(suiteName: suite)
        WidgetStore.defaults?.removePersistentDomain(forName: suite)
    }

    override func tearDown() async throws {
        WidgetStore.defaults?.removePersistentDomain(forName: suite)
        WidgetStore.defaults = appGroup
    }

    private func mac(_ projects: [WidgetProject], at date: Date? = nil) -> WidgetMac {
        WidgetMac(host: studio, hostname: "studio.local", name: "Studio", projects: projects, updated: date ?? start)
    }

    func testTheAppGroupIsThere() {
        XCTAssertNotNil(FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.net.kodare.turbokod"))
    }

    func testAPushUpdatesTheMacItIsFrom() {
        // As `ClaudePush` sends it.
        let push: [AnyHashable: Any] = [
            "aps": ["content-available": 1], "kind": "projects", "host": "studio.local",
            "projects": [["root": "/p/alpha"], ["root": "/p/beta.tasks/fix", "group": "/p/beta", "bell": true]],
        ]
        XCTAssertFalse(WidgetStore.received(push), "a Mac the app doesn't know")
        XCTAssertEqual(WidgetStore.load(), [])
        WidgetStore.update(mac([]))
        XCTAssertTrue(WidgetStore.received(push, now: start + 60))
        XCTAssertEqual(WidgetStore.load(), [mac([
            WidgetProject(root: "/p/alpha", group: "/p/alpha", bell: false),
            WidgetProject(root: "/p/beta.tasks/fix", group: "/p/beta", bell: true),
        ], at: start + 60)])
        XCTAssertFalse(WidgetStore.received(["kind": "keychain", "host": "studio.local"]))
        XCTAssertEqual(WidgetStore.load()[0].projects.count, 2)
    }

    func testUpdatesAndForgetsMacs() {
        let alpha = WidgetProject(root: "/p/alpha", group: "/p/alpha", bell: false)
        WidgetStore.update(mac([alpha]))
        WidgetStore.update(mac([alpha], at: start + 10))
        XCTAssertEqual(WidgetStore.load()[0].updated, start, "the same so soon isn't kept again")
        WidgetStore.update(mac([alpha], at: start + 600))
        XCTAssertEqual(WidgetStore.load()[0].updated, start + 600)
        WidgetStore.update(mac([], at: start + 601))
        XCTAssertEqual(WidgetStore.load()[0].projects, [])
        WidgetStore.keep([studio: "Desk"])
        XCTAssertEqual(WidgetStore.load().map(\.name), ["Desk"])
        WidgetStore.keep([:])
        XCTAssertEqual(WidgetStore.load(), [])
    }

    func testRowsAndWhereTheyGo() {
        let rows = WidgetRow.rows([mac([
            WidgetProject(root: "/p/alpha", group: "/p/alpha", bell: false),
            WidgetProject(root: "/p/beta", group: "/p/beta", bell: false),
            WidgetProject(root: "/p/beta.tasks/fix", group: "/p/beta", bell: true),
            WidgetProject(root: "/p/gamma", group: "/p/gamma", bell: false),
            WidgetProject(root: "/p/gamma.tasks/one", group: "/p/gamma", bell: false),
        ])])
        XCTAssertEqual(rows.map(\.name), ["beta", "alpha", "gamma"], "the bell first")
        XCTAssertEqual(rows.map(\.bell), [true, false, false])
        XCTAssertEqual(rows.map(\.task), ["fix", nil, nil])
        XCTAssertEqual(rows.map(\.link.root), ["/p/beta.tasks/fix", "/p/alpha", nil])
        for row in rows { XCTAssertEqual(ProjectLink(row.link.url), row.link) }
        let odd = ProjectLink(host: studio, group: "/p/å & b=c+d #1", root: "/p/x?y%20z")
        XCTAssertEqual(ProjectLink(odd.url), odd)
        XCTAssertNil(ProjectLink(URL(string: "turbokod-remote://project?group=/p")!))
    }

    /// Every size, for a person to look at (tmp/ios_e2e/shots), at the
    /// iPhone 12 mini's widget sizes.
    func testRenderTheWidget() throws {
        let names = ["turbokod", "dryft", "iommi", "a-project-with-quite-a-long-name", "notes", "website"]
        var projects = names.map { WidgetProject(root: "/p/" + $0, group: "/p/" + $0, bell: $0 == "iommi") }
        projects.append(WidgetProject(root: "/p/dryft.tasks/sentry", group: "/p/dryft", bell: true))
        let laptop = WidgetMac(host: UUID(), hostname: "laptop", name: "Laptop", projects: [
            WidgetProject(root: "/p/scratch", group: "/p/scratch", bell: false)], updated: start)
        let one = [mac(projects)]
        let sizes: [(WidgetFamily, [WidgetMac], CGSize, String)] = [
            (.systemSmall, one, CGSize(width: 155, height: 155), "widget-small"),
            (.systemMedium, one, CGSize(width: 329, height: 155), "widget-medium"),
            (.systemLarge, one + [laptop], CGSize(width: 329, height: 345), "widget-large"),
            (.systemSmall, [], CGSize(width: 155, height: 155), "widget-empty"),
        ]
        for (family, macs, size, name) in sizes {
            let renderer = ImageRenderer(content: ProjectsWidgetView(macs: macs, family: family, date: start)
                .padding(16)
                .frame(width: size.width, height: size.height)
                .background(Color(red: 0, green: 0, blue: 0.667)))
            renderer.scale = 3
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tk-e2e")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent(name + ".png")
            try XCTUnwrap(renderer.uiImage?.pngData()).write(to: url)
            print("SNAPSHOT \(url.path)")
        }
    }
}
