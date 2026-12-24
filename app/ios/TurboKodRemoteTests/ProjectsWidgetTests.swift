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
            "projects": [["root": "/p/alpha", "working": true], ["root": "/p/delta", "blocked": true], ["root": "/p/beta.tasks/fix", "group": "/p/beta", "bell": true]],
        ]
        XCTAssertFalse(WidgetStore.received(push), "a Mac the app doesn't know")
        XCTAssertEqual(WidgetStore.load(), [])
        WidgetStore.update(mac([]))
        XCTAssertTrue(WidgetStore.received(push, now: start + 60))
        XCTAssertEqual(WidgetStore.load(), [mac([
            WidgetProject(root: "/p/alpha", group: "/p/alpha", bell: false, working: true),
            WidgetProject(root: "/p/delta", group: "/p/delta", bell: false, blocked: true),
            WidgetProject(root: "/p/beta.tasks/fix", group: "/p/beta", bell: true),
        ], at: start + 60)])
        XCTAssertFalse(WidgetStore.received(["kind": "keychain", "host": "studio.local"]))
        XCTAssertEqual(WidgetStore.load()[0].projects.count, 3)
    }

    func testReadsWhatAnOlderVersionKept() throws {
        let old = Data(#"{"root": "/p/alpha", "group": "/p/alpha", "bell": true}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(WidgetProject.self, from: old),
                       WidgetProject(root: "/p/alpha", group: "/p/alpha", bell: true))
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
            WidgetProject(root: "/p/gamma.tasks/one", group: "/p/gamma", bell: false, working: true),
            WidgetProject(root: "/p/delta", group: "/p/delta", bell: true),
            WidgetProject(root: "/p/delta.tasks/two", group: "/p/delta", bell: false, blocked: true),
        ])])
        XCTAssertEqual(rows.map(\.name), ["delta", "beta", "gamma", "alpha"],
                       "Claude needing the user first, then the bell, then Claude working")
        XCTAssertEqual(rows.map(\.blocked), [true, false, false, false])
        XCTAssertEqual(rows.map(\.bell), [true, true, false, false])
        XCTAssertEqual(rows.map(\.working), [false, false, true, false])
        XCTAssertEqual(rows.map(\.task), ["two", "fix", "one", nil])
        XCTAssertEqual(rows.map(\.link.root), ["/p/delta.tasks/two", "/p/beta.tasks/fix", "/p/gamma.tasks/one", "/p/alpha"])
        XCTAssertEqual(rows.map(\.link.terminal), [.blocked, .bell, .working, nil])
        for row in rows { XCTAssertEqual(ProjectLink(row.link.url), row.link) }
        let odd = ProjectLink(host: studio, group: "/p/å & b=c+d #1", root: "/p/x?y%20z")
        XCTAssertEqual(ProjectLink(odd.url), odd)
        XCTAssertNil(ProjectLink(URL(string: "turbokod-remote://project?group=/p")!))
    }

    func testASecondColumnOnlyWhenOneIsFull() {
        func columns(_ count: Int, _ family: WidgetFamily) -> [[String]] {
            let projects = (0..<count).map { WidgetProject(root: "/p/\($0)", group: "/p/\($0)", bell: false) }
            return ProjectsWidgetView.columns(WidgetRow.rows([mac(projects)]), family: family).map { $0.map(\.name) }
        }
        XCTAssertEqual(columns(4, .systemMedium), [["0", "1", "2", "3"]])
        XCTAssertEqual(columns(5, .systemMedium), [["0", "1", "2", "3"], ["4"]])
        XCTAssertEqual(columns(20, .systemMedium).map(\.count), [4, 4])
        XCTAssertEqual(columns(11, .systemLarge).map(\.count), [11])
        XCTAssertEqual(columns(30, .systemLarge).map(\.count), [11, 11])
        XCTAssertEqual(columns(20, .systemSmall).map(\.count), [4])
    }

    /// Every size, for a person to look at (tmp/ios_e2e/shots), at the
    /// iPhone 12 mini's widget sizes.
    func testRenderTheWidget() throws {
        let names = ["turbokod", "dryft", "iommi", "a-project-with-quite-a-long-name", "notes", "website"]
        var projects = names.map { WidgetProject(root: "/p/" + $0, group: "/p/" + $0, bell: $0 == "iommi",
                                                working: ["dryft", "a-project-with-quite-a-long-name"].contains($0),
                                                blocked: $0 == "website") }
        projects.append(WidgetProject(root: "/p/dryft.tasks/sentry", group: "/p/dryft", bell: true))
        let laptop = WidgetMac(host: UUID(), hostname: "laptop", name: "Laptop", projects: [
            WidgetProject(root: "/p/scratch", group: "/p/scratch", bell: false)], updated: start)
        let one = [mac(projects)]
        let more = ["docs", "infrastructure", "blog", "tri.struct", "rex", "okrand", "instar", "mutmut", "hammett"]
        let many = [mac(projects + more.map {
            WidgetProject(root: "/p/" + $0, group: "/p/" + $0, bell: false, working: $0 == "infrastructure")
        })]
        let few = [mac(Array(projects.prefix(3)))]
        let sizes: [(WidgetFamily, [WidgetMac], CGSize, String)] = [
            (.systemSmall, one, CGSize(width: 155, height: 155), "widget-small"),
            (.systemMedium, one, CGSize(width: 329, height: 155), "widget-medium"),
            (.systemMedium, few, CGSize(width: 329, height: 155), "widget-medium-few"),
            (.systemMedium, many, CGSize(width: 329, height: 155), "widget-medium-many"),
            (.systemLarge, one + [laptop], CGSize(width: 329, height: 345), "widget-large"),
            (.systemLarge, many + [laptop], CGSize(width: 329, height: 345), "widget-large-many"),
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
