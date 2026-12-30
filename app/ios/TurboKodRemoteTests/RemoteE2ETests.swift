import SwiftUI
import UIKit
import XCTest
import CryptoKit
@testable import TurboKod

/// The phone's whole stack against a scratch Mac (app/ios/e2e/host.py): a
/// user-level sshd, `tk --remote` in a scratch HOME, a headless TurboKod
/// answering it and a tmux session tagged as the project's.
@MainActor
final class RemoteE2ETests: XCTestCase {
    struct ThemeColors: Decodable {
        var ansi: [Int]
        var paneFg: Int
        var paneBg: Int
        var editorBg: Int
        var palette: [Int]
    }

    func palette(_ t: ThemeColors) -> TermPalette {
        TermPalette(ansi: t.ansi.map { UInt32($0) }, fg: UInt32(t.paneFg), bg: UInt32(t.paneBg))
    }

    /// Render `view` to a PNG in the simulator's temp dir, for a person to
    /// look at; its path goes to the log.
    func snapshot(_ view: UIView, _ name: String) throws {
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { ctx in
            view.layer.render(in: ctx.cgContext)
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tk-e2e")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name + ".png")
        try image.pngData()!.write(to: url)
        print("SNAPSHOT \(url.path)")
    }

    /// The scratch Mac's details, or a skip.
    func scratch() throws -> (host: MacHost, pem: String, hostKey: String, project: String) {
        let env = ProcessInfo.processInfo.environment
        guard let pem = env["TK_E2E_KEY"], let hostKey = env["TK_E2E_HOSTKEY"],
              let project = env["TK_E2E_PROJECT"], let user = env["TK_E2E_USER"] else {
            throw XCTSkip("no scratch Mac (TK_E2E_* unset)")
        }
        return (MacHost(name: "e2e", hostname: "127.0.0.1", port: 2222, user: user), pem, hostKey, project)
    }

    /// A `Connection` to the scratch Mac, as the app makes one.
    func connected() async throws -> (Connection, project: String) {
        let s = try scratch()
        KnownHosts.set(s.host.hostPort, s.hostKey)
        let connection = Connection(host: s.host)
        connection.softwareKeyPEM = s.pem
        await connection.connect()
        guard case .ready = connection.state else { throw XCTSkip("not connected: \(connection.state)") }
        return (connection, s.project)
    }

    /// Show `view` in a phone-sized window for `seconds`, then save what's
    /// on screen (`snapshot`): the app's real screens, fed by the scratch Mac.
    func screen<V: SwiftUI.View>(_ view: V, _ name: String, seconds: Double = 2,
                                 then act: ((UIWindow) async throws -> Void)? = nil) async throws {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else {
            throw XCTSkip("no window scene in the test host")
        }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        try await Task.sleep(for: .seconds(seconds))
        if let act {
            try await act(window)
            try await Task.sleep(for: .seconds(1))
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tk-e2e")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name + ".png")
        try image.pngData()!.write(to: url)
        print("SNAPSHOT \(url.path)")
        window.isHidden = true
    }

    /// The app's screens against the scratch Mac, saved for a person to
    /// look at (tmp/ios_e2e/shots).
    func testScreens() async throws {
        let (connection, project) = try await connected()
        // The code view: the file shown first is one the Mac doesn't have
        // open; its two open files follow as tabs.
        let editors = try await connection.remote!.editors(project: project)
        XCTAssertEqual(editors.map { ($0.path as NSString).lastPathComponent }, ["util.py", "notes.md"])
        try await screen(NavigationStack {
            CodeScreen(connection: connection, project: project, path: "hello.py", row: 0)
        }, "code-tabs", seconds: 4)
        // A file the Mac has open: the button to its cursor.
        try await screen(NavigationStack {
            CodeScreen(connection: connection, project: project, path: "util.py", row: 0)
        }, "code-open-file", seconds: 4)
        // Push tokens: kept by the Mac (in its scratch home), one entry
        // per phone however often it registers.
        for _ in 0..<2 {
            let registered = try await connection.remote!.registerPush([
                "phone": "e2e-phone", "device": "00ff", "start": "", "activity": "", "env": "sandbox",
                "topic": "net.kodare.turbokod.ios",
            ])
            XCTAssertEqual(registered.phones, 1)
        }

        // A Handoff from the Mac: found by the hostname `hello` gave, the
        // file shown at its line in the project holding it.
        let hostname = try XCTUnwrap(connection.hello?.hostname)
        XCTAssertFalse(hostname.isEmpty)
        Connections.shared.adopt(connection)
        let handoff = NSUserActivity(activityType: Handoff.type)
        handoff.addUserInfoEntries(from: ["file": project + "/util.py", "line": 2, "host": hostname])
        try await screen(HandoffScreen(request: try XCTUnwrap(HandoffRequest(handoff)))
            .environmentObject(HostStore(hosts: [connection.host])), "handoff", seconds: 3)

        // Following the Mac: its focused editor (notes.md, opened last),
        // with the text since the phone has none.
        let follow = try await connection.remote!.follow(project: project, path: "", change: -1)
        XCTAssertEqual((follow.path as NSString).lastPathComponent, "notes.md")
        XCTAssertEqual(follow.file?.text.hasPrefix("# Notes"), true)
        let again = try await connection.remote!.follow(project: project, path: follow.path, change: follow.change ?? -1)
        XCTAssertNil(again.file, "up to date: no text")
        try await screen(NavigationStack {
            CodeScreen(connection: connection, project: project, path: "hello.py", startFollowing: true)
        }, "code-follow", seconds: 4)

        // The locked keychain's banner, and its sheet.
        try await screen(NavigationStack {
            List { KeychainSection(connection: connection, state: .constant(KeychainState(locked: true, known: true))) }
        }, "keychain-locked", seconds: 1)
        try await screen(UnlockKeychainSheet(connection: connection) { _ in }, "keychain-unlock", seconds: 1)
        // New Project, from the projects screen.
        try await screen(NewProjectSheet(connection: connection, location: "") { _ in }, "new-project", seconds: 2)
        // New Task, as the project and repository screens open it.
        try await screen(NewTaskSheet(connection: connection, repo: RepoInfo(group: project)) { _ in }, "new-task", seconds: 2)

        // Go to: files by Quick Open's matching, the Mac's symbol index,
        // and text through rg.
        try await screen(NavigationStack {
            GoToView(connection: connection, project: project, query: "gr/py")
        }, "goto-files", seconds: 3)
        try await screen(NavigationStack {
            GoToView(connection: connection, project: project, query: "greet", kind: .symbols)
        }, "goto-symbols", seconds: 4)
        try await screen(NavigationStack {
            GoToView(connection: connection, project: project, query: "name", kind: .text)
        }, "goto-text", seconds: 4)
        // Local changes: a modified file, a staged one, an untracked one.
        let ssh = connection.ssh!
        _ = try await ssh.output("cd \(shq(project)) && printf 'def triple(x):\\n    return 3 * x\\n' >> util.py"
            + " && printf 'Staged.\\n' >> notes.md && git add notes.md && echo new > scratch.txt")
        try await screen(NavigationStack { GitView(connection: connection, project: project) }, "git-changes", seconds: 3)
        try await screen(NavigationStack {
            DiffScreen(connection: connection, title: "util.py", command: "cd \(shq(project)) && git diff -- util.py")
        }, "git-diff", seconds: 3)
        _ = try await ssh.output("cd \(shq(project)) && git reset -q && git checkout -q -- util.py notes.md && rm scratch.txt")

        // "Needs you" answers through tmux: type into a pane, read it back.
        let claude = try await connection.remote!.claudeSessions()
        XCTAssertEqual(claude, [])
        let n = Int.random(in: 100...999)
        await ClaudePanes.send(connection, "proj-shell", text: "echo inbox-$((\(n)+1))", keys: ["Enter"])
        var seen = false
        var panes: [String: [String]] = [:]
        for _ in 0..<30 where !seen {
            try await Task.sleep(for: .milliseconds(200))
            panes = await ClaudePanes.capture(connection, ["proj-shell"])
            seen = panes["proj-shell"]?.contains("inbox-\(n + 1)") == true
        }
        XCTAssertTrue(seen, "the pane ran what was sent: \(panes)")
        let symbols = try await connection.remote!.symbols(project: project, query: "greeting_f", fresh: false)
        XCTAssertTrue(symbols.ready)
        XCTAssertEqual(symbols.hits.map(\.name), ["greeting_for"])

        // A ping (a program's status report): the bell is on the terminal it
        // came from as well as the project, and looking at it clears both.
        let remote = connection.remote!
        func bells() async throws -> (terminal: Int?, project: Int?) {
            (try await remote.terminals(project: project).first { $0.session == "proj-shell" }?.unseen,
             try await remote.projects().first { $0.root == project }?.unseen)
        }
        try await remote.terminalSeen(session: "proj-shell")
        await ClaudePanes.send(connection, "proj-shell", text: "printf '\\033]7501;state=blocked\\007'", keys: ["Enter"])
        var count = try await bells()
        for _ in 0..<30 where count.terminal != 1 {
            try await Task.sleep(for: .milliseconds(200))
            count = try await bells()
        }
        XCTAssertEqual(count.terminal, 1)
        XCTAssertEqual(count.project, 1)
        let shown = try await remote.projects().first { $0.root == project }
        let info = try XCTUnwrap(shown)
        try await screen(NavigationStack { ProjectView(connection: connection, project: info) }, "project-bell", seconds: 3)
        // The widget has the bell.
        await connection.refreshWidget()
        let kept = WidgetStore.load().first { $0.host == connection.host.id }
        XCTAssertEqual(kept?.projects.first { $0.root == project }?.bell, true)
        // Opening the terminal is looking at it.
        let row = try await remote.terminals(project: project).first { $0.session == "proj-shell" }
        let pinged = try XCTUnwrap(row)
        try await screen(NavigationStack { TerminalScreen(connection: connection, terminal: pinged) }, "terminal", seconds: 3)
        count = try await bells()
        XCTAssertEqual(count.terminal, 0)
        XCTAssertEqual(count.project, 0)
    }

    func navigation(_ controller: UIViewController?) -> UINavigationController? {
        guard let controller else { return nil }
        if let found = controller as? UINavigationController { return found }
        return controller.children.lazy.compactMap { self.navigation($0) }.first
    }

    /// The titles of the screens on the navigation stack.
    private func titles(_ window: UIWindow) -> [String?] {
        navigation(window.rootViewController)?.viewControllers.map(\.navigationItem.title) ?? []
    }

    /// The app starts on its only Mac's screen, connected, with the list a
    /// step back; with several Macs, or none, on the list.
    func testStartsOnTheOnlyMac() async throws {
        let mac = try scratch()
        KnownHosts.set(mac.host.hostPort, mac.hostKey)
        let connection = Connection(host: mac.host)
        connection.softwareKeyPEM = mac.pem
        Connections.shared.adopt(connection)
        func root(_ hosts: [MacHost]) -> some SwiftUI.View {
            RootView(hosts: hosts).environmentObject(HostStore(hosts: hosts))
        }
        try await screen(root([mac.host]), "start-one-mac", seconds: 3) { window in
            XCTAssertEqual(self.titles(window), ["TurboKod", "e2e"])
            guard case .ready = connection.state else { return XCTFail("not connected: \(connection.state)") }
            // Back is the list, and it stays there.
            self.navigation(window.rootViewController)?.popViewController(animated: false)
            try await Task.sleep(for: .seconds(2))
            XCTAssertEqual(self.titles(window), ["TurboKod"])
        }
        let other = MacHost(name: "other", hostname: "127.0.0.1", port: 1, user: mac.host.user)
        try await screen(root([mac.host, other]), "start-two-macs") { window in
            XCTAssertEqual(self.titles(window), ["TurboKod"])
        }
        try await screen(root([]), "start-no-mac") { window in
            XCTAssertEqual(self.titles(window), ["TurboKod"])
        }
    }

    /// A tap on the widget goes to the project, whether it launches the app
    /// (its Mac not connected yet) or finds it running; one on a repository
    /// from there, to its tasks.
    func testATapOnTheWidget() async throws {
        let mac = try scratch()
        KnownHosts.set(mac.host.hostPort, mac.hostKey)
        let connection = Connection(host: mac.host)
        connection.softwareKeyPEM = mac.pem
        Connections.shared.adopt(connection)
        let name = (mac.project as NSString).lastPathComponent
        let project = ProjectLink(host: mac.host.id, group: mac.project, root: mac.project)
        for shot in ["widget-tap-launch", "widget-tap"] {
            let tapped = TappedProject()
            tapped.link = project
            let root = RootView(hosts: [mac.host], tapped: tapped).environmentObject(HostStore(hosts: [mac.host]))
            try await screen(root, shot, seconds: 3) { window in
                XCTAssertEqual(self.titles(window), ["TurboKod", "e2e", name], shot)
                XCTAssertNil(tapped.link)
                tapped.link = ProjectLink(host: mac.host.id, group: "/p/elsewhere", root: nil)
                try await Task.sleep(for: .seconds(2))
                XCTAssertEqual(self.titles(window), ["TurboKod", "e2e", "elsewhere"], shot)
                tapped.link = project
                try await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// A tap on a bell goes on to the terminal that pinged, from the
    /// checkout or its repository; one already seen, only to the project.
    func testATapOnABell() async throws {
        let mac = try scratch()
        KnownHosts.set(mac.host.hostPort, mac.hostKey)
        let connection = Connection(host: mac.host)
        connection.softwareKeyPEM = mac.pem
        Connections.shared.adopt(connection)
        await connection.connect()
        let remote = try XCTUnwrap(connection.remote)
        let name = (mac.project as NSString).lastPathComponent
        for (shot, root) in [("widget-tap-bell", mac.project), ("widget-tap-bell-repo", nil)] {
            try await remote.terminalSeen(session: "proj-shell")
            await ClaudePanes.send(connection, "proj-shell", text: "printf '\\033]7501;state=blocked\\007'", keys: ["Enter"])
            var pinged = try await remote.pinged(group: mac.project, root: root)
            for _ in 0..<30 where pinged.isEmpty {
                try await Task.sleep(for: .milliseconds(200))
                pinged = try await remote.pinged(group: mac.project, root: root)
            }
            XCTAssertEqual(pinged.map(\.terminal?.session), ["proj-shell"])
            let kind = try XCTUnwrap(pinged.first?.terminal?.kind)
            let tapped = TappedProject()
            let link = ProjectLink(host: mac.host.id, group: mac.project, root: root, terminal: .bell)
            tapped.link = link
            let view = RootView(hosts: [mac.host], tapped: tapped).environmentObject(HostStore(hosts: [mac.host]))
            try await screen(view, shot, seconds: 3) { window in
                XCTAssertEqual(self.titles(window), ["TurboKod", "e2e", name, kind], shot)
                XCTAssertNil(tapped.link)
                let left = try await remote.pinged(group: mac.project, root: nil)
                XCTAssertTrue(left.isEmpty, "looking at it is seeing it")
                guard root != nil else { return }
                tapped.link = link
                try await Task.sleep(for: .seconds(2))
                XCTAssertEqual(self.titles(window), ["TurboKod", "e2e", name], "seen already")
            }
            // Only a change to `blocked` pings: clear it for the next one.
            await ClaudePanes.send(connection, "proj-shell", text: "printf '\\033]7501;state=clear\\007'", keys: ["Enter"])
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    func list(_ view: UIView?) -> UICollectionView? {
        guard let view else { return nil }
        if let found = view as? UICollectionView { return found }
        return view.subviews.lazy.compactMap { self.list($0) }.first
    }

    /// With the link down, a tap on a bell waits at the project: on to the
    /// terminal once it's back, but not from a screen the user has opened
    /// from there meanwhile. Another tap goes there from that screen too.
    func testALateBellDoesNotTakeTheUserAway() async throws {
        let mac = try scratch()
        KnownHosts.set(mac.host.hostPort, mac.hostKey)
        let connection = Connection(host: mac.host)
        connection.softwareKeyPEM = mac.pem
        Connections.shared.adopt(connection)
        await connection.connect()
        let name = (mac.project as NSString).lastPathComponent
        try await connection.remote?.terminalSeen(session: "proj-shell")
        await ClaudePanes.send(connection, "proj-shell", text: "printf '\\033]7501;state=blocked\\007'", keys: ["Enter"])
        for _ in 0..<30 where try await connection.remote?.pinged(group: mac.project, root: nil).isEmpty != false {
            try await Task.sleep(for: .milliseconds(200))
        }
        connection.backoff = [4]
        let link = ProjectLink(host: mac.host.id, group: mac.project, root: mac.project, terminal: .bell)
        func drop() async throws {
            connection.ssh?.close()
            for _ in 0..<50 where connection.link == .up { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertNotEqual(connection.link, .up)
        }
        func back() async throws {
            for _ in 0..<100 where connection.link != .up { try await Task.sleep(for: .milliseconds(100)) }
            XCTAssertEqual(connection.link, .up)
            try await Task.sleep(for: .seconds(2))
        }
        let tapped = TappedProject()
        let view = RootView(hosts: [mac.host], tapped: tapped).environmentObject(HostStore(hosts: [mac.host]))
        try await screen(view, "widget-tap-late", seconds: 1) { window in
            try await drop()
            tapped.link = link
            try await Task.sleep(for: .milliseconds(1500))
            XCTAssertEqual(self.titles(window), ["TurboKod", "e2e", name], "waiting at the project")
            // The second row of "Open files", a file or "Go to".
            let rows = try XCTUnwrap(self.list(self.navigation(window.rootViewController)?.topViewController?.view))
            let row = IndexPath(item: 1, section: 2)
            rows.selectItem(at: row, animated: false, scrollPosition: [])
            rows.delegate?.collectionView?(rows, didSelectItemAt: row)
            try await Task.sleep(for: .seconds(1))
            let opened = self.titles(window)
            XCTAssertEqual(opened.count, 4, "\(opened)")
            XCTAssertNotEqual(connection.link, .up, "opened while waiting")
            try await back()
            XCTAssertEqual(self.titles(window), opened, "stays where the user went")
            XCTAssertNil(tapped.link)
            tapped.link = link
            try await Task.sleep(for: .seconds(2))
            XCTAssertEqual(self.titles(window), ["TurboKod", "e2e", name, "shell"], "from the opened screen")
            // Off the terminal, or it'd see the next bell.
            self.navigation(window.rootViewController)?.popToRootViewController(animated: false)
            try await Task.sleep(for: .seconds(1))
        }
        // And without the user doing anything, on once the link is back.
        await ClaudePanes.send(connection, "proj-shell", text: "printf '\\033]7501;state=clear\\007'", keys: ["Enter"])
        try await Task.sleep(for: .milliseconds(500))
        await ClaudePanes.send(connection, "proj-shell", text: "printf '\\033]7501;state=blocked\\007'", keys: ["Enter"])
        try await Task.sleep(for: .seconds(1))
        // A tap of its own: the first view can outlive its window for a
        // while, and would take this one.
        let tappedAgain = TappedProject()
        let again = RootView(hosts: [mac.host], tapped: tappedAgain).environmentObject(HostStore(hosts: [mac.host]))
        try await screen(again, "widget-tap-late-on", seconds: 1) { window in
            try await drop()
            tappedAgain.link = link
            try await back()
            XCTAssertEqual(self.titles(window), ["TurboKod", "e2e", name, "shell"], "on once the link is back")
        }
        await ClaudePanes.send(connection, "proj-shell", text: "printf '\\033]7501;state=clear\\007'", keys: ["Enter"])
        try await Task.sleep(for: .milliseconds(500))
    }

    /// A tap where Claude is working goes on to its terminal; once it has
    /// stopped with a question, to the bell that raised. A tap where it needs
    /// the user goes there though the bell has been seen.
    func testATapWhereClaudeIsWorking() async throws {
        let mac = try scratch()
        KnownHosts.set(mac.host.hostPort, mac.hostKey)
        let connection = Connection(host: mac.host)
        connection.softwareKeyPEM = mac.pem
        Connections.shared.adopt(connection)
        await connection.connect()
        let remote = try XCTUnwrap(connection.remote)
        let name = (mac.project as NSString).lastPathComponent
        func report(_ state: String) async {
            await ClaudePanes.send(connection, "proj-shell",
                                   text: "printf '\\033]7501;state=\(state):app=claude-code\\007'", keys: ["Enter"])
        }
        try await remote.terminalSeen(session: "proj-shell")
        let taps: [(state: String, wanted: ProjectLink.Terminal, shot: String)] = [
            ("working", .working, "widget-tap-working"), ("blocked", .working, "widget-tap-worked"),
            ("blocked", .blocked, "widget-tap-blocked"),
        ]
        for (state, wanted, shot) in taps {
            await report(state)
            var claude: String?
            for _ in 0..<30 where claude != state {
                try await Task.sleep(for: .milliseconds(200))
                claude = try await remote.terminals(project: mac.project).first { $0.session == "proj-shell" }?.claude
            }
            XCTAssertEqual(claude, state)
            let places = try await remote.claude(wanted.rawValue, group: mac.project, root: nil)
            XCTAssertEqual(places.map(\.terminal?.session), ["proj-shell"], shot)
            let kind = try XCTUnwrap(places.first?.terminal?.kind)
            let tapped = TappedProject()
            tapped.link = ProjectLink(host: mac.host.id, group: mac.project, root: mac.project, terminal: wanted)
            let view = RootView(hosts: [mac.host], tapped: tapped).environmentObject(HostStore(hosts: [mac.host]))
            try await screen(view, shot, seconds: 3) { window in
                XCTAssertEqual(self.titles(window), ["TurboKod", "e2e", name, kind], shot)
            }
        }
        await ClaudePanes.send(connection, "proj-shell", text: "printf '\\033]7501;state=clear\\007'", keys: ["Enter"])
        try await Task.sleep(for: .milliseconds(500))
        try await remote.terminalSeen(session: "proj-shell")
    }

    static let claudePrompt = [
        "⏺ Update(settings/base.py)",
        "  ⎿  Updated settings/base.py with 1 addition and 1 removal",
        "       12 - SENTRY_TRACES_SAMPLE_RATE = 1.0",
        "       12 + SENTRY_TRACES_SAMPLE_RATE = 0.2",
        "",
        "╭──────────────────────────────────────────────╮",
        "│ Do you want to make this edit to base.py?    │",
        "│ ❯ 1. Yes                                     │",
        "│   2. Yes, allow all edits during this session│",
        "│   3. No, and tell Claude what to do          │",
        "╰──────────────────────────────────────────────╯",
    ]

    func testClaudePromptOptions() {
        let s = ClaudeSession(root: "/r/sentry", name: "sentry", group: "/r/dryft", session: "dryft-claude", claude: "blocked")
        let card = ClaudeCard(hostDisplayName: "Sangha", session: s, lines: Self.claudePrompt)
        XCTAssertEqual(card.options.map(\.n), ["1", "2", "3"])
        XCTAssertEqual(card.options.map(\.label),
                       ["Yes", "Yes, allow all edits during this session", "No, and tell Claude what to do"])
        XCTAssertEqual(title(s), "dryft · sentry")
        XCTAssertTrue(ClaudeCard(hostDisplayName: "x", session: s, lines: ["Shall I commit?", "> "]).options.isEmpty)
    }

    /// The Live Activity's content as the Mac's `ClaudePush` sends it.
    func testLiveActivityStateDecodesWhatTheMacSends() async throws {
        let json = #"{"waiting": 4, "sessions": [{"name": "sentry", "project": "sentry"},"#
            + #" {"name": "turbokod", "project": "turbokod"}, {"name": "api", "project": "dryft"}], "mac": "Sangha"}"#
        let state = try JSONDecoder().decode(ClaudeAttributes.ContentState.self, from: Data(json.utf8))
        XCTAssertEqual(state.waiting, 4)
        XCTAssertEqual(state.sessions.map(\.name), ["sentry", "turbokod", "api"])
        let attributes = try JSONDecoder().decode(ClaudeAttributes.self, from: Data(#"{"mac": "Sangha"}"#.utf8))
        XCTAssertEqual(attributes.mac, "Sangha")
        try await screen(VStack {
            ClaudeActivityView(state: state)
                .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 22))
                .padding(.horizontal, 10)
            Spacer()
        }
        .padding(.top, 120)
        .background(LinearGradient(colors: [.indigo, .purple], startPoint: .top, endPoint: .bottom)),
        "live-activity", seconds: 1)
    }

    /// Screens the Mac hasn't answered: loading, not empty.
    func testRenderLoading() async throws {
        let connection = Connection(host: MacHost(name: "Sangha", hostname: "sangha.local", user: "u"))
        let project = ProjectInfo(root: "/r/turbokod", name: "turbokod", group: "/r/turbokod", claude: "none",
                                  unseen: 0, dirty: false, unpushed: 0, editors: 0)
        try await screen(NavigationStack { ProjectView(connection: connection, project: project) }, "loading-project", seconds: 1)
        try await screen(NavigationStack { ProjectsView(connection: connection) }, "loading-projects", seconds: 1)
        try await screen(NavigationStack { GitView(connection: connection, project: project.root) }, "loading-git", seconds: 1)
    }

    /// `stats` as the Mac sends it, on the project list's row and its screen.
    func testRenderMacStats() async throws {
        let now = Int(Date().timeIntervalSince1970)
        let json = #"{"ready": true, "cpu": 37.5, "cores": 10, "load": [3.1, 2.75, 2.5], "top": ["#
            + #"{"pid": 489, "cpu": 157.8, "user": "_spotlight", "name": "mds_stores"},"#
            + #" {"pid": 90774, "cpu": 99.1, "user": "boxed", "name": "mojo"}],"#
            + #" "disks": [{"path": "/", "name": "Macintosh HD", "total": 994662584320, "free": 64424509440},"#
            + #" {"path": "/Volumes/Backup", "name": "Backup", "total": 2000000000000, "free": 150000000000}],"#
            + #" "claude": {"at": \#(now - 300), "limits": ["#
            + #"{"kind": "five_hour", "utilization": 0.25, "resets_at": \#(now + 7800), "status": "allowed"},"#
            + #" {"kind": "seven_day", "utilization": 0.54, "resets_at": \#(now + 300_000), "status": "allowed"},"#
            + #" {"kind": "model", "utilization": 0.84, "resets_at": \#(now + 300_000), "status": "allowed"},"#
            + #" {"kind": "seven_day_opus", "utilization": 0.97, "resets_at": \#(now - 60), "status": "rejected"}]}}"#
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let stats = try decoder.decode(MacStats.self, from: Data(json.utf8))
        XCTAssertEqual(stats.startupDisk?.name, "Macintosh HD")
        let limits = try XCTUnwrap(stats.claude?.limits)
        XCTAssertEqual(limits.map(\.label), ["Current session", "Current week (all models)",
                                             "Model-specific limit", "Current week (Opus)"])
        // A window that has ended since: nothing used of the next one.
        XCTAssertEqual(limits[3].used(Date()), 0)
        XCTAssertEqual(limits[0].used(Date()), 0.25)
        let older = try decoder.decode(MacStats.self, from: Data(#"{"ready": false, "claude": null}"#.utf8))
        XCTAssertNil(older.cpu)
        let connection = Connection(host: MacHost(name: "Sangha", hostname: "sangha.local", user: "u"))
        try await screen(NavigationStack { List { MacStatsSection(connection: connection, stats: stats) } }, "mac-stats-row", seconds: 1)
        try await screen(NavigationStack { MacStatsView(connection: connection, first: stats) }, "mac-stats", seconds: 1)
        // The plan's limits, further down.
        var limitsOnly = stats
        limitsOnly.top = nil
        limitsOnly.disks = nil
        try await screen(NavigationStack { MacStatsView(connection: connection, first: limitsOnly) }, "mac-stats-claude", seconds: 1)
    }

    func testRenderTheInbox() async throws {
        let connection = Connection(host: MacHost(name: "Sangha", hostname: "sangha.local", user: "u"))
        let blocked = ClaudeCard(hostDisplayName: "Sangha", session: ClaudeSession(
            root: "/r/sentry", name: "sentry", group: "/r/dryft", session: "a", claude: "blocked"),
            lines: Self.claudePrompt)
        let idle = ClaudeCard(hostDisplayName: "Sangha", session: ClaudeSession(
            root: "/r/turbokod", name: "turbokod", group: "/r/turbokod", session: "b", claude: "idle"),
            lines: ["⏺ All 14 suites pass. Shall I also run make ios-e2e", "  before committing?", "",
                    "> ", "  ? for shortcuts"])
        try await screen(NavigationStack {
            List {
                Section("Needs you") {
                    ClaudeCardView(connection: connection, card: blocked, showHost: true) {}
                    ClaudeCardView(connection: connection, card: idle, showHost: true) {}
                }
            }
            .navigationTitle("TurboKod")
        }, "inbox", seconds: 1)
    }

    func testGitStatusParsing() {
        let out = "\u{1E}S\n M util.py\nM  notes.md\nMM both.py\n?? new.txt\nR  old.py -> src/moved.py\n"
            + " M \"caf\\303\\251.txt\"\n"
            + "\u{1E}U\n1\t0\tutil.py\n3\t2\tboth.py\n0\t1\t\"caf\\303\\251.txt\"\n"
            + "\u{1E}C\n2\t2\tnotes.md\n1\t1\tboth.py\n0\t0\tsrc/moved.py\n"
        let c = GitChanges.parse(out)
        XCTAssertEqual(c.unstaged.map(\.path), ["util.py", "both.py", "new.txt", "café.txt"])
        XCTAssertEqual(c.unstaged.map(\.status), ["M", "M", "?", "M"])
        XCTAssertEqual(c.unstaged[1].added, 3)
        XCTAssertEqual(c.unstaged[3].deleted, 1)
        XCTAssertEqual(c.staged.map(\.path), ["notes.md", "both.py", "src/moved.py"])
        XCTAssertEqual(c.staged.map(\.status), ["M", "M", "R"])
        XCTAssertEqual(c.staged[0].added, 2)
        let log = GitChanges.parseLog("abc1234\u{1F}T\u{1F}2 hours ago\u{1F}init\u{1F}HEAD -> main\n")
        XCTAssertEqual(log, [GitCommit(hash: "abc1234", author: "T", when: "2 hours ago", subject: "init",
                                       refs: "HEAD -> main")])
    }

    func testHandoffFindsTheMacAndTheProject() {
        let a = MacHost(name: "Studio", hostname: "studio.local", user: "u")
        let b = MacHost(name: "Laptop", hostname: "192.168.1.7", user: "u")
        // By what a connected Mac said in `hello`, by the saved name, by
        // being the only one.
        XCTAssertEqual(Handoff.mac(named: "Boxeds-MBP.local", hosts: [a, b], helloHostnames: [b.id: "Boxeds-MBP.local"]), b)
        XCTAssertEqual(Handoff.mac(named: "Studio", hosts: [a, b], helloHostnames: [:]), a)
        XCTAssertEqual(Handoff.mac(named: "STUDIO.local.", hosts: [a, b], helloHostnames: [:]), a)
        XCTAssertNil(Handoff.mac(named: "elsewhere", hosts: [a, b], helloHostnames: [:]))
        XCTAssertEqual(Handoff.mac(named: "elsewhere", hosts: [b], helloHostnames: [:]), b)
        XCTAssertEqual(Handoff.project(of: "/p/app/src/x.py", in: ["/p", "/p/app", "/p/ap"]), "/p/app")
        XCTAssertEqual(Handoff.project(of: "/p/application/x.py", in: ["/p/app"]), nil)
        let act = NSUserActivity(activityType: Handoff.type)
        act.addUserInfoEntries(from: ["file": "/p/x.py", "line": 12, "host": "studio"])
        let r = HandoffRequest(act)
        XCTAssertEqual(r?.file, "/p/x.py")
        XCTAssertEqual(r?.line, 12)
        XCTAssertNil(HandoffRequest(NSUserActivity(activityType: "other")))
    }

    func testAgainstScratchMac() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let pem = env["TK_E2E_KEY"], let hostKey = env["TK_E2E_HOSTKEY"],
              let project = env["TK_E2E_PROJECT"], let user = env["TK_E2E_USER"] else {
            throw XCTSkip("no scratch Mac (TK_E2E_* unset)")
        }
        let host = MacHost(name: "e2e", hostname: "127.0.0.1", port: 2222, user: user)

        // An unknown host key is refused by name, for the user to decide.
        UserDefaults.standard.removeObject(forKey: "knownHosts")
        do {
            _ = try await SSHConnection.connect(host, softwareKeyPEM: pem)
            XCTFail("connected to an unknown host")
        } catch SSHError.unknownHostKey(let presented) {
            XCTAssertEqual(presented.split(separator: " ").prefix(2), hostKey.split(separator: " ").prefix(2))
        }
        KnownHosts.set(host.hostPort, hostKey)

        let ssh = try await SSHConnection.connect(host, softwareKeyPEM: pem)
        let remote = try await RemoteClient.open(ssh)
        let hello = try await remote.hello()
        XCTAssertEqual(hello.app, "turbokod")
        XCTAssertEqual(hello.protocol, 2)

        let projects = try await remote.projects()
        XCTAssertEqual(projects.map(\.root), [project])

        // Requests in flight together are answered each to its own.
        async let entries = remote.ls(project: project, dir: "")
        async let text = remote.read(project: project, path: "hello.py")
        let (ls, file) = try await (entries, text)
        XCTAssertEqual(ls.map(\.name), ["src", "hello.py", "notes.md", "util.py"])
        XCTAssertTrue(file.text.hasPrefix("def hi(name):\n"), file.text)
        XCTAssertTrue(file.text.contains("# ä ✓"))
        XCTAssertFalse(file.open)
        // The phone's own editor shows it, in the Mac's theme (as
        // `Connection.connect` sets it).
        let theme = try await remote.request("theme", as: ThemeColors.self)
        XCTAssertEqual(theme.palette.count, 256)
        EditorCore.shared.setPalette(theme.palette.map { UInt32($0) })
        let doc = EditorDoc(text: file.text, path: file.path)
        var wrapped = file.view
        if wrapped.wrapMode == 0 { wrapped.wrapMode = 1 }
        doc.setView(wrapped)
        doc.layout(cols: 40)
        XCTAssertGreaterThanOrEqual(doc.rows, 2)

        // The Mac's Project menu, its folders, and opening a project there.
        let recent = try await remote.recentProjects()
        XCTAssertTrue(recent.contains { $0.root == project && $0.open }, "\(recent)")
        let other = env["TK_E2E_OTHER"]!
        let home = try await remote.browse("")
        XCTAssertTrue(home.entries.contains { $0.name == "Code" }, "\(home.entries)")
        let code = try await remote.browse((home.dir as NSString).appendingPathComponent("Code"))
        XCTAssertEqual(code.entries.map(\.name), ["other"])
        XCTAssertTrue(code.entries[0].git)
        let openedRoot = try await remote.openProject(other)
        XCTAssertEqual(openedRoot, other)
        var openedOther = false
        for _ in 0..<40 where !openedOther {
            openedOther = try await remote.projects().contains { $0.root == other }
            if !openedOther { try await Task.sleep(for: .milliseconds(100)) }
        }
        XCTAssertTrue(openedOther, "the Mac opened the project")

        // A new project: a folder made beside it, a repository, opened.
        let codeDir = (home.dir as NSString).appendingPathComponent("Code")
        let fresh = try await remote.newProject(dir: codeDir, name: "fresh", git: true)
        XCTAssertEqual(fresh, (codeDir as NSString).appendingPathComponent("fresh"))
        var openedFresh = false
        for _ in 0..<40 where !openedFresh {
            openedFresh = try await remote.projects().contains { $0.root == fresh }
            if !openedFresh { try await Task.sleep(for: .milliseconds(100)) }
        }
        XCTAssertTrue(openedFresh, "the Mac opened the new project")
        let codeEntries = try await remote.browse(codeDir).entries
        XCTAssertTrue(codeEntries.contains { $0.name == "fresh" && $0.git }, "\(codeEntries)")
        do {
            _ = try await remote.newProject(dir: codeDir, name: "fresh", git: true)
            XCTFail("made the same project twice")
        } catch RemoteError.answer(let message) {
            XCTAssertTrue(message.contains("already exists"), message)
        }

        // A new task: the Mac makes the worktree and opens a window on it
        // (here, a Desktop the scratch Mac makes on the registry's `show`).
        let made = try await remote.newTask(group: project, name: "Phone task", prompt: "hi")
        XCTAssertEqual(made.name, "phone-task")
        XCTAssertTrue(made.path.hasSuffix("/proj.tasks/phone-task"), made.path)
        var live = false
        for _ in 0..<100 where !live {
            live = try await remote.tasks(group: project).contains { $0.path == made.path && $0.live }
            if !live { try await Task.sleep(for: .milliseconds(100)) }
        }
        XCTAssertTrue(live, "the task's window is open")
        do {
            _ = try await remote.newTask(group: project, name: "phone task", prompt: "")
            XCTFail("made the same task twice")
        } catch RemoteError.answer(let message) {
            XCTAssertTrue(message.contains("already exists"), message)
        }

        do {
            _ = try await remote.read(project: "/nope", path: "x")
            XCTFail("read of a project that isn't open")
        } catch RemoteError.answer(let message) {
            XCTAssertTrue(message.contains("not open"), message)
        }

        // How busy the Mac is: the CPU comes a moment after the first ask.
        var stats = try await remote.stats()
        for _ in 0..<30 where stats.cpu == nil {
            try await Task.sleep(for: .milliseconds(200))
            stats = try await remote.stats()
        }
        XCTAssertNotNil(stats.cpu)
        XCTAssertNotNil(stats.startupDisk)
        XCTAssertFalse(stats.top?.isEmpty ?? true)

        // The keychain's state, as the Mac app sees it (never unlocked here).
        let keychain = try await remote.keychain()
        XCTAssertTrue(keychain.known)
        do {
            _ = try await remote.unlockKeychain(password: "")
            XCTFail("unlocked without a password")
        } catch RemoteError.answer(let message) {
            XCTAssertEqual(message, "no password")
        }

        let terms = try await remote.terminals(project: project)
        XCTAssertEqual(terms.map(\.session), ["proj-shell"])
        // A new terminal pane on the Mac, reachable once its session is up.
        // (Not a Claude pane: that would start a real Claude here.)
        let pane = try await remote.newTerminal(project: project, claude: false)
        XCTAssertEqual(pane.kind, "shell")
        XCTAssertNotEqual(pane.session, "proj-shell")
        var paneUp = false
        for _ in 0..<50 where !paneUp {
            paneUp = try await remote.terminals(project: project).contains { $0.session == pane.session }
            if !paneUp { try await Task.sleep(for: .milliseconds(100)) }
        }
        XCTAssertTrue(paneUp, "the pane's tmux session \(pane.session) is up")
        try await remote.terminalSeen(session: pane.session)

        // The terminal: a tmux client on a pty, through the Mac's emulator,
        // drawn by the canvas the app shows it in.
        let canvas = TerminalCanvas(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
        canvas.palette = palette(try await remote.request("theme", as: ThemeColors.self))
        canvas.layoutIfNeeded()
        let vt = canvas.vt
        var session: SSHSession?
        session = try await ssh.exec(
            "exec \(shq(hello.tmux)) -u -S \(shq(hello.tmuxSocket)) attach -t \(shq("=proj-shell"))",
            pty: .init(cols: vt.cols, rows: vt.rows),
            onData: { bytes in canvas.feed(bytes) },
            onExit: { _ in })
        canvas.send = { session?.write($0) }
        func screen() -> String {
            let (cols, _, cells) = vt.cells()
            return stride(from: 0, to: cells.count, by: cols).map { start in
                cells[start..<start + cols].map { $0.text.isEmpty ? " " : $0.text }.joined()
            }.joined(separator: "\n")
        }
        func waitFor(_ needle: String, count: Int = 1) async throws {
            for _ in 0..<100 {
                if screen().components(separatedBy: needle).count - 1 >= count { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTFail("never saw \(needle) ×\(count) on:\n\(screen())")
        }
        try await Task.sleep(for: .milliseconds(500))
        // Output that only the program can produce (the typed line has the
        // sum, not its value), and that differs per run: tmux keeps the
        // screen of the last one.
        let n = Int.random(in: 100_000...999_999)
        canvas.insertText("clear; printf '\\033[1;31mred\\033[0m ä ✓ 漢字 v%s\\n' $((\(n)+1))\n")
        try await waitFor("v\(n + 1)")
        try await Task.sleep(for: .milliseconds(200))
        try snapshot(canvas, "terminal")
        // A resize reaches tmux (it redraws at the new width).
        canvas.frame = CGRect(x: 0, y: 0, width: 300, height: 240)
        canvas.layoutIfNeeded()
        session?.resize(cols: vt.cols, rows: vt.rows)
        try await Task.sleep(for: .milliseconds(500))
        try await waitFor("v\(n + 1)")

        // The code view, drawn.
        let grid = CodeGridView()
        grid.frame = CGRect(x: 0, y: 0, width: 390, height: 160)
        grid.backgroundColor = UIColor(rgb: UInt32(theme.editorBg))
        grid.show(doc, view: wrapped, line: 0)
        grid.layoutIfNeeded()
        try snapshot(grid, "code")

        session?.close()
        remote.close()
        ssh.close()
    }

    /// The link's reconnects: a dropped connection is retried on the
    /// backoff and comes back; attempts that keep failing give up with the
    /// reason; a kick (foreground, network change) tries again and cuts a
    /// wait short; a changed host key gives up at once, kick or not;
    /// Reconnect tries again.
    func testReconnectsThenGivesUp() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let pem = env["TK_E2E_KEY"], let hostKey = env["TK_E2E_HOSTKEY"],
              let user = env["TK_E2E_USER"] else {
            throw XCTSkip("no scratch Mac (TK_E2E_* unset)")
        }
        let host = MacHost(name: "e2e", hostname: "127.0.0.1", port: 2222, user: user)
        KnownHosts.set(host.hostPort, hostKey)
        let connection = Connection(host: host)
        connection.softwareKeyPEM = pem
        connection.backoff = [0, 0, 0, 0]
        await connection.connect()
        guard case .ready = connection.state else { return XCTFail("\(connection.state)") }
        XCTAssertEqual(connection.link, .up)
        XCTAssertEqual(connection.generation, 1)
        var seen: [Connection.Link] = []
        let watch = connection.$link.sink { seen.append($0) }
        defer { watch.cancel() }

        func waitFor(_ what: String, _ done: () -> Bool) async throws {
            for _ in 0..<100 where !done() { try await Task.sleep(for: .milliseconds(100)) }
            XCTAssertTrue(done(), what)
        }

        // The connection drops under it: back on the first attempt.
        connection.ssh?.close()
        try await waitFor("reconnected") { connection.generation == 2 && connection.link == .up }
        XCTAssertTrue(seen.contains { if case .retrying(1, 0, _) = $0 { return true }; return false }, "\(seen)")
        _ = try await connection.remote?.projects()

        // A key the Mac refuses: every attempt fails, then it gives up.
        seen = []
        connection.softwareKeyPEM = P256.Signing.PrivateKey().pemRepresentation
        connection.ssh?.close()
        try await waitFor("gave up") { if case .down = connection.link { return true }; return false }
        let attempts = Set(seen.compactMap { if case .retrying(let a, _, _) = $0 { return a }; return nil })
        XCTAssertEqual(attempts, [1, 2, 3, 4])
        if case .down(let reason) = connection.link { XCTAssertTrue(reason.contains("refused"), reason) }

        // Back in the foreground or on another network, with the right key:
        // a link that gave up tries again by itself.
        connection.softwareKeyPEM = pem
        connection.kick()
        try await waitFor("reconnected by a kick") { connection.link == .up && connection.generation == 3 }

        // A kick cuts a retry's wait short.
        connection.backoff = [60]
        connection.ssh?.close()
        try await waitFor("waiting to retry") {
            if case .retrying(_, let wait, _) = connection.link { return wait > 0 }; return false
        }
        connection.kick()
        try await waitFor("retried at the kick") { connection.link == .up && connection.generation == 4 }
        connection.backoff = [0, 0, 0, 0]

        // A changed host key isn't retried past, not even on a kick.
        seen = []
        KnownHosts.set(host.hostPort, "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEXAMPLE")
        connection.ssh?.close()
        try await waitFor("gave up on the host key") { if case .down = connection.link { return true }; return false }
        connection.kick()
        try await Task.sleep(for: .milliseconds(300))
        let tried = Set(seen.compactMap { if case .retrying(let a, _, _) = $0 { return a }; return nil })
        XCTAssertEqual(tried, [1])
        if case .down = connection.link {} else { XCTFail("\(connection.link)") }

        // Reconnect, the key trusted again: up again.
        KnownHosts.set(host.hostPort, hostKey)
        connection.reconnect()
        try await waitFor("reconnected by hand") { connection.link == .up && connection.generation == 5 }
    }
}
