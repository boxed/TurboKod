import Combine
import Network
import SwiftUI
import UIKit

@main
struct TurboKodRemoteApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var hosts = HostStore()

    var body: some Scene {
        WindowGroup { RootView(hosts: hosts.hosts).environmentObject(hosts) }
    }
}

/// The project last tapped on the widget, until it's shown.
@MainActor
final class TappedProject: ObservableObject {
    @Published var link: ProjectLink?
    /// The screen (its value on the path) waiting to go on to a terminal;
    /// nil once the user has moved on from it themselves. `path` doesn't
    /// tell: most of what a project's screen opens isn't on it.
    var waiting: AnyHashable?
}

private struct TappedProjectKey: EnvironmentKey {
    static let defaultValue: TappedProject? = nil
}

extension EnvironmentValues {
    /// The window's, for screens to say that the user moved on.
    var tappedProject: TappedProject? {
        get { self[TappedProjectKey.self] }
        set { self[TappedProjectKey.self] = newValue }
    }
}

/// On a screen a widget tap waits on: something opened over it, or going
/// back, ends the wait. Only its own: the screen a tap replaces goes too.
struct EndsWait: ViewModifier {
    let screen: AnyHashable
    @Environment(\.tappedProject) private var tapped

    func body(content: Content) -> some View {
        content.onDisappear { if tapped?.waiting == screen { tapped?.waiting = nil } }
    }
}

struct RootView: View {
    @EnvironmentObject private var hosts: HostStore
    @State private var path: NavigationPath
    /// A file handed off from a Mac, shown over everything.
    @State private var handoff: HandoffRequest?
    /// A tapped notification's destination, likewise.
    @StateObject private var route = NotificationRoute.shared
    /// A project tapped on the widget: this window's, not every one's.
    @StateObject private var tapped: TappedProject

    /// `hosts`: the saved Macs as the app starts. With only one, start on
    /// its screen, the list a step back; later changes to them don't
    /// navigate. `tapped`: one already tapped (tests).
    @MainActor
    init(hosts: [MacHost], tapped: TappedProject? = nil) {
        _path = State(initialValue: hosts.count == 1 ? NavigationPath(hosts) : NavigationPath())
        _tapped = StateObject(wrappedValue: tapped ?? TappedProject())
    }

    var body: some View {
        NavigationStack(path: $path) {
            HostsView()
        }
        .environment(\.tappedProject, tapped)
        .onContinueUserActivity(Handoff.type) { handoff = HandoffRequest($0) }
        .onOpenURL { tapped.link = ProjectLink($0) }
        .task(id: tapped.link) { await openProject() }
        .sheet(item: $handoff) { HandoffScreen(request: $0).environmentObject(hosts) }
        .sheet(item: $route.keychain) { KeychainUnlockScreen(request: $0).environmentObject(hosts) }
    }

    /// Go to the project tapped on the widget. Until its Mac is connected,
    /// the Mac's own screen: that says what's wrong if it can't be.
    private func openProject() async {
        guard let link = tapped.link else { return }
        defer { if tapped.link == link { tapped.link = nil } }
        guard let host = hosts.hosts.first(where: { $0.id == link.host }) else { return }
        handoff = nil
        route.keychain = nil
        let connection = Connections.shared.connection(for: host)
        if case .ready = connection.state {
            connection.reconnect()
        } else {
            path = NavigationPath([host])
            if case .failed = connection.state { await connection.connect() }
            // Only if the user is still waiting there.
            guard case .success = await Handoff.connect(to: host), !Task.isCancelled, path.count == 1 else { return }
        }
        var destination = NavigationPath([host])
        if let root = link.root {
            let project = ProjectInfo(root: root, name: (root as NSString).lastPathComponent, group: link.group,
                                      claude: "none", unseen: 0, dirty: false, unpushed: 0, editors: 0)
            destination.append(project)
            tapped.waiting = project
        } else {
            let repo = RepoInfo(group: link.group)
            destination.append(repo)
            tapped.waiting = repo
        }
        defer { if tapped.link == link { tapped.waiting = nil } }
        path = destination
        if let wanted = link.terminal { await openTerminal(wanted, link, from: destination, on: connection) }
    }

    /// On from the project to the terminal that pinged, or where Claude is
    /// working or needs the user, unless the user has gone elsewhere
    /// meanwhile. The Mac says which it is now: what the widget shows can be
    /// old. A link that died in the background fails the question once
    /// that's noticed, so it's asked again on the next one.
    private func openTerminal(_ wanted: ProjectLink.Terminal, _ link: ProjectLink, from start: NavigationPath,
                              on connection: Connection) async {
        let deadline = Date() + 15
        while Date() < deadline {
            let remote = connection.remote
            let found = switch wanted {
            case .bell: try? await remote?.pinged(group: link.group, root: link.root)
            case .blocked, .working:
                try? await remote?.claude(wanted.rawValue, group: link.group, root: link.root)
            }
            guard !Task.isCancelled, path == start, tapped.waiting != nil, handoff == nil, route.keychain == nil
            else { return }
            if let found {
                guard let place = found.first else { return }
                var destination = NavigationPath([connection.host])
                destination.append(place.project)
                if let terminal = place.terminal { destination.append(terminal) }
                if let chat = place.chat { destination.append(chat) }
                path = destination
                return
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }
}

/// The saved Macs, in UserDefaults.
@MainActor
final class HostStore: ObservableObject {
    @Published var hosts: [MacHost] = [] { didSet { save() } }
    private let key = "hosts"

    /// These, not saved (tests).
    init(hosts: [MacHost]) { self.hosts = hosts }

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([MacHost].self, from: data) {
            hosts = list
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(hosts) {
            UserDefaults.standard.set(data, forKey: key)
        }
        WidgetStore.keep(Dictionary(hosts.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first }))
    }
}

/// A connection to one Mac's TurboKod: the SSH connection, the `tk --remote`
/// channel over it, and what the app said about itself.
@MainActor
final class Connection: ObservableObject {
    enum State {
        case connecting
        case ready
        /// First contact: the user decides whether to trust this host key.
        case trust(String)
        case failed(String)
    }

    let host: MacHost
    @Published var state: State = .connecting
    private(set) var ssh: SSHConnection?
    private(set) var remote: RemoteClient?
    private(set) var hello: Hello?
    /// The terminals' colors: the phone's theme (`PhoneSettings.theme`) or
    /// the Mac's.
    @Published private(set) var palette = TermPalette.fallback
    /// The theme's editor background, for what's around the code.
    @Published private(set) var editorBg: UInt32 = 0x0000AA
    /// The Mac's theme (`theme`): its 256 colors, its name.
    private var macPalette: [UInt32]?
    private(set) var macThemeName: String?
    private var themeWatch: AnyCancellable?

    /// The link once connected: a drop is retried on `backoff`, then given
    /// up on until the user asks (`LinkBanner` shows it).
    enum Link: Equatable {
        case up
        /// Attempt `attempt` of `backoff.count`, `wait` seconds away (0:
        /// under way), after `reason`.
        case retrying(attempt: Int, wait: Int, reason: String)
        case down(String)
    }

    /// Seconds before each reconnect attempt.
    var backoff = [0, 1, 4, 10]
    /// A key in PEM to log in with instead of the phone's (tests).
    var softwareKeyPEM: String?
    @Published private(set) var link: Link = .up
    /// Bumped by every connect, so what holds a channel of its own (a
    /// terminal) opens it again on the new connection.
    @Published private(set) var generation = 0
    private var retry: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var lastReason = ""

    private enum OpenError: LocalizedError {
        case version(String)
        var errorDescription: String? { if case .version(let s) = self { return s }; return nil }
    }

    init(host: MacHost) {
        self.host = host
        // `$theme` sends the new name before the property has it.
        themeWatch = PhoneSettings.shared.$theme.dropFirst().sink { [weak self] name in
            self?.applyTheme(name)
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // Back from the background, the connection may well be gone:
            // find out now rather than at the next heartbeat. A link that
            // gave up while the app wasn't looking tries again.
            Task { @MainActor in self?.kick() }
        }
        NetworkWatch.start()
        NotificationCenter.default.addObserver(forName: NetworkWatch.changed, object: nil, queue: .main) {
            [weak self] _ in
            // Another Wi-Fi, back online, or a VPN (Tailscale) coming up:
            // sockets on the old path are likely dead, and a Mac that
            // couldn't be reached may be reachable now.
            Task { @MainActor in self?.kick() }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // A bell just looked at shouldn't stay on the widget.
            Task { @MainActor in await self?.refreshWidget() }
        }
    }

    /// Keep the Mac's open projects, their bells and where Claude is
    /// working or needs the user for the widget.
    func refreshWidget() async {
        guard let remote, let projects = try? await remote.projects() else { return }
        showInWidget(projects)
    }

    func showInWidget(_ projects: [ProjectInfo]) {
        WidgetStore.update(WidgetMac(
            host: host.id, hostname: hello?.hostname ?? host.hostname, name: host.displayName,
            projects: projects.map {
                WidgetProject(root: $0.root, group: $0.group, bell: $0.unseen > 0, working: $0.claude == "working",
                              blocked: $0.claude == "blocked")
            },
            updated: Date()))
    }

    private var started = false

    /// Connect, unless that's been started (by a screen or `Connections`).
    func start() async {
        guard !started else { return }
        started = true
        await connect()
    }

    func connect() async {
        started = true
        state = .connecting
        do {
            try await open()
            state = .ready
        } catch SSHError.unknownHostKey(let key) {
            state = .trust(key)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// An SSH connection and `tk --remote` on it, made the current ones.
    private func open() async throws {
        let ssh = try await SSHConnection.connect(host, softwareKeyPEM: softwareKeyPEM)
        let remote: RemoteClient
        let hello: Hello
        do {
            remote = try await RemoteClient.open(ssh)
            hello = try await remote.hello()
        } catch {
            ssh.close()
            throw error
        }
        guard hello.protocol == RemoteClient.protocolVersion else {
            remote.close()
            ssh.close()
            throw OpenError.version(hello.protocol < RemoteClient.protocolVersion
                ? "TurboKod on the Mac is older than this app: update it and relaunch it."
                : "TurboKod on the Mac is newer than this app: update the app.")
        }
        if let t = try? await remote.request("theme", as: Theme.self), let ansi = t.ansi, ansi.count == 16 {
            palette = TermPalette(ansi: ansi.map { UInt32($0) }, fg: UInt32(t.paneFg ?? 0xAAAAAA),
                                  bg: UInt32(t.paneBg ?? 0))
            if let all = t.palette, all.count == 256 { macPalette = all.map { UInt32($0) } }
            macThemeName = t.name
            editorBg = UInt32(t.editorBg ?? 0x0000AA)
        }
        applyTheme()
        remote.onClose = { [weak self, weak remote] in
            guard let self, let remote, self.remote === remote else { return }
            self.dropped(remote.closeReason)
        }
        self.ssh?.close()
        self.ssh = ssh
        self.remote = remote
        self.hello = hello
        link = .up
        generation += 1
        startHeartbeat()
        PushRegistry.shared.connected(self)
        Task { await refreshWidget() }
    }

    /// The link went down: start retrying, unless that's under way.
    private func dropped(_ reason: String) {
        guard case .ready = state, retry == nil else { return }
        heartbeat?.cancel()
        heartbeat = nil
        let r = remote
        remote = nil
        r?.close()
        ssh?.close()
        ssh = nil
        retry = Task { await retryLoop(reason) }
    }

    /// Try again after giving up (the banner's button).
    func reconnect() {
        guard retry == nil, case .down = link else { return }
        retry = Task { await retryLoop(lastReason) }
    }

    /// Set by `kick` while a retry waits or is under way: the schedule
    /// starts over, now.
    private var kicked = false
    /// The last retry gave up because the host key changed.
    private var hostKeyRefused = false

    /// The app came to the foreground or the network changed: a link that's
    /// up is checked, one waiting to retry stops waiting, one that gave up
    /// (or a first connect that failed) tries again. Not a changed host
    /// key, which only the user can settle.
    func kick() {
        switch state {
        case .ready:
            switch link {
            case .up: check()
            case .retrying: kicked = true
            case .down:
                if !hostKeyRefused { reconnect() }
            }
        case .failed:
            if started { Task { await connect() } }
        case .connecting, .trust:
            break
        }
    }

    private func retryLoop(_ first: String) async {
        var reason = first
        defer { retry = nil }
        kicked = false
        hostKeyRefused = false
        var attempt = 0
        while attempt < backoff.count {
            var left = backoff[attempt]
            while left > 0 && !kicked {
                link = .retrying(attempt: attempt + 1, wait: left, reason: reason)
                try? await Task.sleep(for: .seconds(1))
                left -= 1
            }
            if kicked {
                kicked = false
                attempt = 0
            }
            // Attempts made in the background (a silent push woke the app,
            // or it's about to be suspended) fail for want of a network and
            // would use the schedule up before the user is back.
            while UIApplication.shared.applicationState == .background {
                try? await Task.sleep(for: .seconds(1))
            }
            link = .retrying(attempt: attempt + 1, wait: 0, reason: reason)
            do {
                try await open()
                return
            } catch SSHError.hostKeyChanged(let key) {
                // Not something to retry past.
                reason = SSHError.hostKeyChanged(key).localizedDescription
                hostKeyRefused = true
                break
            } catch {
                reason = error.localizedDescription
            }
            attempt += 1
            if kicked {
                kicked = false
                attempt = 0
            }
        }
        lastReason = reason
        link = .down(reason)
    }

    /// A `hello` every 10 s: a network that went away silently leaves
    /// requests hanging rather than failing, so silence is a drop too.
    private func startHeartbeat() {
        heartbeat?.cancel()
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                self?.check()
                Task { await self?.refreshWidget() }
            }
        }
    }

    /// Whether the Mac still answers, within 5 s; a drop if not.
    private func check() {
        guard case .ready = state, link == .up, let remote else { return }
        Task {
            let ok = await Self.answers(remote, within: 5)
            if !ok && self.remote === remote { dropped("The Mac stopped answering.") }
        }
    }

    private static func answers(_ remote: RemoteClient, within seconds: Double) async -> Bool {
        await withCheckedContinuation { cont in
            var done = false
            func finish(_ ok: Bool) {
                if done { return }
                done = true
                cont.resume(returning: ok)
            }
            Task { @MainActor in finish((try? await remote.hello()) != nil) }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(seconds))
                finish(false)
            }
        }
    }

    func trust(_ key: String) async {
        KnownHosts.set(host.hostPort, key)
        await connect()
    }

    /// Draw in the phone's theme `name`, or with none (or one it hasn't
    /// got) the Mac's. Terminals take the ANSI 16 and the pane colors from
    /// the palette, as the Mac's `theme` answer does.
    private func applyTheme(_ name: String? = nil) {
        let name = name ?? PhoneSettings.shared.theme
        guard let all = EditorCore.shared.themePalette(named: name) ?? macPalette else { return }
        palette = TermPalette(ansi: Array(all[0..<16]), fg: all[26], bg: all[25])
        editorBg = all[16]
        EditorCore.shared.setPalette(all)
    }

    private struct Theme: Decodable {
        var name: String?
        var ansi: [Int]?
        var paneFg: Int?
        var paneBg: Int?
        var editorBg: Int?
        var palette: [Int]?
    }
}

/// Posts `changed` on the main queue when the phone's network changes in a
/// way that matters to a connection: it comes back, or the interfaces it can
/// use do (another Wi-Fi, cellular, a VPN such as Tailscale coming or
/// going). The first report, at start, isn't a change.
enum NetworkWatch {
    static let changed = Notification.Name("TurboKodNetworkChanged")
    @MainActor private static var monitor: NWPathMonitor?
    @MainActor private static var last: String?

    @MainActor static func start() {
        guard monitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { path in
            let interfaces = path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
            let satisfied = path.status == .satisfied
            DispatchQueue.main.async { seen(satisfied ? interfaces : nil) }
        }
        m.start(queue: DispatchQueue(label: "NetworkWatch"))
        monitor = m
    }

    /// `interfaces`: nil while there's no network.
    @MainActor private static func seen(_ interfaces: String?) {
        defer { last = interfaces ?? "" }
        guard let interfaces, let before = last, interfaces != before else { return }
        NotificationCenter.default.post(name: changed, object: nil)
    }
}
