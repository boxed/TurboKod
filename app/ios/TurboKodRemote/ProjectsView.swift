import SwiftUI

/// What a task's Claude is doing, as the Mac's Tasks panel says it.
struct ClaudeBadge: View {
    let claude: String?

    var body: some View {
        switch claude {
        case "working": Label("working", systemImage: "ellipsis").foregroundStyle(.blue)
        case "blocked": Label("needs you", systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
        case "failed": Label("failed", systemImage: "xmark.octagon").foregroundStyle(.orange)
        case "idle": Label("waiting", systemImage: "checkmark.circle").foregroundStyle(.green)
        default: EmptyView()
        }
    }
}

/// A ping (Claude finished or has a question, the debugger stopped) that
/// the user hasn't seen.
struct PingBell: View {
    var body: some View {
        Image(systemName: "bell.fill").foregroundStyle(.yellow).accessibilityLabel("Unseen ping")
    }
}

private struct WorkBadges: View {
    let dirty: Bool
    let unpushed: Int
    let unseen: Int

    var body: some View {
        HStack(spacing: 6) {
            if unseen > 0 { PingBell() }
            if dirty { Text("*").bold() }
            if unpushed > 0 { Text("↑\(unpushed)") }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

/// Refresh `body` every few seconds while on screen: what Claude is doing
/// changes under us.
func poll(every seconds: Double, _ body: @escaping () async -> Void) async {
    while !Task.isCancelled {
        await body()
        try? await Task.sleep(for: .seconds(seconds))
    }
}

/// A repository: its main checkout is the `group` every task of it names.
struct RepoInfo: Hashable {
    var group: String
    var name: String { (group as NSString).lastPathComponent }
}

/// Which of several Claude states a repository shows: the one that most
/// wants the user (`TaskClaude.urgency` on the Mac).
func mostUrgent(_ states: [String?]) -> String? {
    let order = ["none", "idle", "working", "failed", "blocked"]
    return states.compactMap { $0 }.max { (order.firstIndex(of: $0) ?? 0) < (order.firstIndex(of: $1) ?? 0) }
}

extension TaskInfo {
    /// The task as a project to open, when a window has it (`live`).
    func project(group: String) -> ProjectInfo {
        ProjectInfo(root: path, name: name, group: group, claude: claude ?? "none",
                    unseen: unseen ?? 0, dirty: dirty ?? false, unpushed: unpushed ?? 0, editors: 0)
    }
}

/// The task's row: its name, what its Claude is doing and its uncommitted /
/// unpushed work; a task no window has open is grayed out and can't be
/// opened from here.
private struct TaskRow: View {
    let task: TaskInfo
    let current: Bool

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(task.name).foregroundStyle(task.live ? .primary : .secondary)
                if task.main || !task.live {
                    Text([task.main ? "main checkout" : nil, task.live ? nil : "not open"]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if current { Image(systemName: "checkmark").foregroundStyle(.secondary) }
            Spacer()
            ClaudeBadge(claude: task.claude).font(.caption)
            WorkBadges(dirty: task.dirty ?? false, unpushed: task.unpushed ?? 0, unseen: task.unseen ?? 0)
        }
    }
}

extension View {
    /// Close an open project's window(s) on the Mac from its row: a swipe
    /// to the left, or a long press. Not a full swipe, which a scroll can
    /// set off; closing loses nothing (unsaved edits stay drafts, tmux
    /// terminals keep running), but it's a window on the Mac.
    func closeProjectActions(_ label: String, _ close: @escaping () -> Void) -> some View {
        self
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(action: close) { Label(label, systemImage: "xmark") }.tint(.red)
            }
            .contextMenu {
                Button(action: close) { Label(label, systemImage: "xmark") }
            }
    }
}

/// `~/x` for a path in a home folder on the Mac.
func abbreviatedPath(_ path: String) -> String {
    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
    if parts.count > 3, parts[1] == "Users" {
        return "~/" + parts[3...].joined(separator: "/")
    }
    return path
}

/// A connected Mac's screen (`ConnectionView`): one row per repository,
/// however many of its tasks
/// are open (in the Mac app each open task is a window of its own).
struct ProjectsView: View {
    @ObservedObject var connection: Connection
    @State private var projects: [ProjectInfo] = []
    /// The Mac has answered: no projects means none.
    @State private var loaded = false
    @State private var recent: [RecentProject] = []
    @State private var error: String?
    @State private var browsing = false
    @State private var creating = false
    @State private var keychain: KeychainState?
    @State private var stats: MacStats?
    /// A project being opened on the Mac, until it shows up.
    @State private var opening: String?
    @State private var opened: ProjectInfo?

    /// The open projects by repository, in the Mac's window order.
    private var repos: [(repo: RepoInfo, open: [ProjectInfo])] {
        var order: [String] = []
        var by: [String: [ProjectInfo]] = [:]
        for p in projects {
            if by[p.group] == nil { order.append(p.group) }
            by[p.group, default: []].append(p)
        }
        return order.map { (RepoInfo(group: $0), by[$0]!) }
    }

    @StateObject private var inbox = Inbox()

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            KeychainSection(connection: connection, state: $keychain)
            MacStatsSection(connection: connection, stats: stats)
            InboxSection(inbox: inbox, conns: [connection], showHost: false)
            Section("Open") {
                if !loaded {
                    if error == nil { LoadingRow(connection: connection) }
                } else if projects.isEmpty {
                    Text("No project is open in TurboKod.").foregroundStyle(.secondary)
                }
                ForEach(repos, id: \.repo) { entry in
                    let open = entry.open
                    let row = HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.repo.name)
                            let tasks = open.filter { $0.root != $0.group }.count
                            if tasks > 0 {
                                Text(tasks == 1 ? "1 task open" : "\(tasks) tasks open")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        ClaudeBadge(claude: mostUrgent(open.map(\.claude))).font(.caption)
                        WorkBadges(dirty: false, unpushed: 0, unseen: open.map(\.unseen).reduce(0, +))
                    }
                    // Only the main checkout open: straight to it.
                    Group {
                        if open.count == 1, open[0].root == open[0].group {
                            NavigationLink(value: open[0]) { row }
                        } else {
                            NavigationLink(value: entry.repo) { row }
                        }
                    }
                    .closeProjectActions(open.count == 1 ? "Close" : "Close \(open.count) Windows") {
                        close(entry.repo)
                    }
                }
            }
            // The Mac's Project menu: what isn't open already opens there.
            let closed = recent.filter { !$0.open }
            if !closed.isEmpty {
                Section("Recent") {
                    ForEach(closed) { r in
                        Button { open(r.root) } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(r.name).foregroundStyle(.primary)
                                    Text(abbreviatedPath(r.root)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if opening == r.root { ProgressView() }
                            }
                        }
                        .disabled(opening != nil)
                    }
                }
            }
            Section {
                Button { browsing = true } label: {
                    Label("Open Project…", systemImage: "folder")
                }
                .disabled(opening != nil)
                Button { creating = true } label: {
                    Label("New Project…", systemImage: "folder.badge.plus")
                }
                .disabled(opening != nil)
                if let opening, !recent.contains(where: { $0.root == opening }) {
                    HStack {
                        Text("Opening \((opening as NSString).lastPathComponent)…")
                        Spacer()
                        ProgressView()
                    }
                }
            }
        }
        .linkBanner(connection)
        .inbox(inbox, [connection])
        .refreshable { await load() }
        .task { await poll(every: 3) { await load() } }
        .sheet(isPresented: $browsing) {
            FolderPicker(connection: connection) { path in
                browsing = false
                open(path)
            }
        }
        .sheet(isPresented: $creating) {
            NewProjectSheet(connection: connection, location: defaultLocation) { root in
                creating = false
                opening = root
                Task {
                    defer { opening = nil }
                    await waitForOpen(root)
                }
            }
        }
        .navigationDestination(item: $opened) { ProjectView(connection: connection, project: $0) }
    }

    /// Open `path` on the Mac, wait for its window, and go to it.
    private func open(_ path: String) {
        guard let remote = connection.remote else { return }
        opening = path
        Task {
            defer { opening = nil }
            do {
                let root = try await remote.openProject(path)
                opening = root
                await waitForOpen(root)
            } catch {
                if connection.link == .up { self.error = error.localizedDescription }
            }
        }
    }

    /// Close every window of `repo` on the Mac (its tasks' too), as their
    /// close boxes do: the row goes at once, and the next load agrees.
    private func close(_ repo: RepoInfo) {
        guard let remote = connection.remote else { return }
        Task {
            do {
                _ = try await remote.closeProject(repo.group, repo: true)
                projects.removeAll { $0.group == repo.group }
                await load()
            } catch {
                if connection.link == .up { self.error = error.localizedDescription }
            }
        }
    }

    /// Wait for the Mac's window on `root` and go to it.
    private func waitForOpen(_ root: String) async {
        guard let remote = connection.remote else { return }
        do {
            for _ in 0..<40 {
                let list = try await remote.projects()
                projects = list
                if let p = list.first(where: { $0.root == root }) {
                    opened = p
                    return
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            error = "TurboKod didn't open \((root as NSString).lastPathComponent)."
        } catch {
            if connection.link == .up { self.error = error.localizedDescription }
        }
    }

    /// Where a new project goes unless the user picks another folder: where
    /// the most recent project lives (empty: the home folder).
    private var defaultLocation: String {
        recent.first.map { ($0.root as NSString).deletingLastPathComponent } ?? ""
    }

    private func load() async {
        guard let remote = connection.remote else { return }
        do {
            async let p = remote.projects()
            async let r = remote.recentProjects()
            (projects, recent) = try await (p, r)
            loaded = true
            connection.showInWidget(projects)
            keychain = try? await remote.keychain()
            stats = try? await remote.stats()
            error = nil
        } catch {
            if connection.link == .up { self.error = error.localizedDescription }
        }
    }
}

/// Folders on the Mac, from its home folder, to open one as a project.
struct FolderPicker: View {
    @ObservedObject var connection: Connection
    /// What picking does: opening a project ("Open", and a checkout opens
    /// from its row), or choosing where one goes.
    var action = "Open"
    let pick: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            FolderView(connection: connection, dir: "", action: action, pick: pick)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                }
                .navigationDestination(for: String.self) {
                    FolderView(connection: connection, dir: $0, action: action, pick: pick)
                }
        }
    }
}

struct FolderView: View {
    @ObservedObject var connection: Connection
    /// Empty: the home folder.
    let dir: String
    var action = "Open"
    let pick: (String) -> Void
    @State private var folder: Folder?
    @State private var error: String?

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            if let folder {
                if folder.entries.isEmpty {
                    Text("No folders here.").foregroundStyle(.secondary)
                }
                ForEach(folder.entries) { e in
                    let path = (folder.dir as NSString).appendingPathComponent(e.name)
                    NavigationLink(value: path) {
                        HStack {
                            Label(e.name, systemImage: e.git ? "folder.fill.badge.gearshape" : "folder")
                            Spacer()
                            // A checkout is most likely what's wanted: open
                            // it from the row.
                            if e.git && action == "Open" {
                                Button("Open") { pick(path) }
                                    .buttonStyle(.borderless)
                            }
                        }
                    }
                }
            } else if error == nil {
                ProgressView()
            }
        }
        .linkBanner(connection)
        .navigationTitle(folder.map { ($0.dir as NSString).lastPathComponent } ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let folder {
                ToolbarItem(placement: .confirmationAction) {
                    Button(action) { pick(folder.dir) }
                }
            }
        }
        .task {
            guard let remote = connection.remote else { return }
            do {
                folder = try await remote.browse(dir)
            } catch {
                if connection.link == .up { self.error = error.localizedDescription }
            }
        }
    }
}

/// A repository's tasks: the main checkout and every worktree.
struct RepoView: View {
    @ObservedObject var connection: Connection
    let repo: RepoInfo
    @Environment(\.tappedProject) private var tapped
    @State private var tasks: [TaskInfo] = []
    @State private var loaded = false
    @State private var error: String?
    @State private var newTask = false
    @State private var created: ProjectInfo?

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            if !loaded && error == nil { LoadingRow(connection: connection) }
            ForEach(tasks) { t in
                if t.live {
                    NavigationLink(value: t.project(group: repo.group)) { TaskRow(task: t, current: false) }
                        .closeProjectActions("Close") { close(t) }
                } else {
                    TaskRow(task: t, current: false)
                }
            }
            NewTaskButton(presented: $newTask)
        }
        .linkBanner(connection)
        .navigationTitle(repo.name)
        .sheet(isPresented: $newTask) {
            NewTaskSheet(connection: connection, repo: repo) { p in
                newTask = false
                created = p
            }
        }
        .navigationDestination(item: $created) { ProjectView(connection: connection, project: $0) }
        .onChange(of: newTask) { tapped?.waiting = nil }
        .refreshable { await load() }
        .task { await poll(every: 3) { await load() } }
    }

    /// Close the task's window on the Mac, as its close box does.
    private func close(_ task: TaskInfo) {
        guard let remote = connection.remote else { return }
        Task {
            do {
                _ = try await remote.closeProject(task.path)
                await load()
            } catch {
                if connection.link == .up { self.error = error.localizedDescription }
            }
        }
    }

    private func load() async {
        guard let remote = connection.remote else { return }
        do {
            tasks = try await remote.tasks(group: repo.group)
            loaded = true
            error = nil
        } catch {
            if connection.link == .up { self.error = error.localizedDescription }
        }
    }
}

struct ProjectView: View {
    @ObservedObject var connection: Connection
    let project: ProjectInfo
    @State private var terminals: [TerminalInfo] = []
    @State private var chats: [ChatInfo] = []
    @State private var startedChat: ChatInfo?
    @State private var editors: [EditorInfo] = []
    /// The Mac has answered: no terminals means none.
    @State private var loaded = false
    @State private var tasks: [TaskInfo] = []
    @State private var error: String?
    @State private var newTask = false
    @State private var created: ProjectInfo?
    @State private var claudeSheet = false
    @State private var keychain: KeychainState?
    @State private var startingPane = false
    /// A pane opened from here, once its session is up.
    @State private var startedPane: TerminalInfo?
    @Environment(\.tappedProject) private var tapped

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            KeychainSection(connection: connection, state: $keychain)
            Section("Claude chats") {
                if !loaded && error == nil { LoadingRow(connection: connection) }
                ForEach(chats) { chat in
                    NavigationLink { ChatScreen(connection: connection, chat: chat) } label: { ChatRow(chat: chat) }
                }
                Button { startChat() } label: { Label("New chat", systemImage: "plus.bubble") }
                    .disabled(startingPane)
            }
            Section("Terminals") {
                if !loaded {
                    if error == nil { LoadingRow(connection: connection) }
                } else if terminals.isEmpty {
                    Text("No terminals. Only tmux-backed panes can be reached (Settings ▸ Terminal ▸ tmux on the Mac).")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(terminals) { t in
                    NavigationLink {
                        TerminalPage(connection: connection, terminal: t)
                    } label: {
                        HStack {
                            Image(systemName: t.kind == "claude" ? "sparkles" : "terminal")
                            VStack(alignment: .leading) {
                                Text(t.kind)
                                Text(t.session).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            ClaudeBadge(claude: t.claude).font(.caption)
                            if t.unseen ?? 0 > 0 { PingBell().font(.caption) }
                        }
                    }
                }
                if pingsElsewhere > 0 {
                    HStack {
                        Image(systemName: "desktopcomputer")
                        VStack(alignment: .leading) {
                            Text("On the Mac")
                            Text("The debugger, or a terminal that can't be opened here. Look at the project on the Mac to clear it.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        PingBell().font(.caption)
                    }
                }
                HStack {
                    Button { startPane(claude: false) } label: {
                        Label("New terminal", systemImage: "terminal")
                    }
                    .buttonStyle(.borderless)
                    Spacer()
                    Button { claudeSheet = true } label: {
                        Label("New Claude…", systemImage: "sparkles")
                    }
                    .buttonStyle(.borderless)
                    if startingPane { ProgressView().padding(.leading, 8) }
                }
                .disabled(startingPane)
            }
            Section("Open files") {
                if !loaded && error == nil { LoadingRow(connection: connection) }
                ForEach(editors) { e in
                    NavigationLink {
                        CodeScreen(connection: connection, project: project.root, path: e.path, row: e.row)
                    } label: {
                        HStack {
                            Text(relative(e.path))
                            if e.dirty { Text("*").bold() }
                            Spacer()
                            if e.focused { Image(systemName: "eye").foregroundStyle(.secondary) }
                        }
                    }
                }
                NavigationLink {
                    GoToView(connection: connection, project: project.root)
                } label: {
                    Label("Go to file, symbol or text…", systemImage: "magnifyingglass")
                }
                NavigationLink {
                    DirectoryView(connection: connection, project: project.root, dir: "")
                } label: {
                    Label("Browse…", systemImage: "folder")
                }
                NavigationLink {
                    GitView(connection: connection, project: project.root)
                } label: {
                    Label("Local changes", systemImage: "arrow.triangle.branch")
                }
            }
            Section("Tasks") {
                if tasks.count > 1 {
                    ForEach(tasks) { t in
                        if t.live && t.path != project.root {
                            NavigationLink(value: t.project(group: project.group)) {
                                TaskRow(task: t, current: false)
                            }
                        } else {
                            TaskRow(task: t, current: t.path == project.root)
                        }
                    }
                }
                NewTaskButton(presented: $newTask)
            }
        }
        .linkBanner(connection)
        .navigationTitle(project.name)
        .sheet(isPresented: $newTask) {
            NewTaskSheet(connection: connection, repo: RepoInfo(group: project.group)) { p in
                newTask = false
                created = p
            }
        }
        .navigationDestination(item: $created) { ProjectView(connection: connection, project: $0) }
        .sheet(isPresented: $claudeSheet) {
            NewClaudeSheet { prompt in
                claudeSheet = false
                startPane(claude: true, prompt: prompt)
            }
        }
        .onChange(of: newTask || claudeSheet || startingPane) { tapped?.waiting = nil }
        .navigationDestination(item: $startedChat) { ChatScreen(connection: connection, chat: $0) }
        .navigationDestination(item: $startedPane) { TerminalPage(connection: connection, terminal: $0) }
        .refreshable { await load() }
        .task { await poll(every: 3) { await load() } }
    }

    /// The project's unseen pings that no terminal listed here raised. None
    /// when the terminals come from a Mac too old to say.
    private var pingsElsewhere: Int {
        guard terminals.allSatisfy({ $0.unseen != nil }) else { return 0 }
        let all = tasks.first { $0.path == project.root }?.unseen ?? 0
        return max(0, all - chats.reduce(0) { $0 + $1.unseen } - terminals.reduce(0) { $0 + ($1.unseen ?? 0) })
    }

    /// Open a chat on the Mac (`new_chat`) and go to it.
    private func startChat() {
        guard let remote = connection.remote else { return }
        startingPane = true
        error = nil
        Task {
            defer { startingPane = false }
            do { startedChat = try await remote.newChat(project: project.root) } catch {
                self.error = error.localizedDescription
            }
        }
    }

    /// Open a pane on the Mac (`new_terminal`) and go to it once its tmux
    /// session is up.
    private func startPane(claude: Bool, prompt: String = "") {
        guard let remote = connection.remote else { return }
        startingPane = true
        error = nil
        Task {
            defer { startingPane = false }
            do {
                let pane = try await remote.newTerminal(project: project.root, claude: claude, prompt: prompt)
                for _ in 0..<50 {
                    let list = try await remote.terminals(project: project.root)
                    terminals = list
                    if let t = list.first(where: { $0.session == pane.session }) {
                        startedPane = t
                        return
                    }
                    try await Task.sleep(for: .milliseconds(200))
                }
                error = "The Mac opened the pane, but its tmux session \(pane.session) never came up."
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func relative(_ path: String) -> String {
        path.hasPrefix(project.root + "/") ? String(path.dropFirst(project.root.count + 1)) : path
    }

    private func load() async {
        guard let remote = connection.remote else { return }
        do {
            async let t = remote.terminals(project: project.root)
            async let e = remote.editors(project: project.root)
            async let k = remote.tasks(group: project.group)
            async let c = remote.chats(project: project.root)
            (terminals, editors, tasks) = try await (t, e, k)
            chats = await c
            loaded = true
            keychain = try? await remote.keychain()
            error = nil
        } catch {
            if connection.link == .up { self.error = error.localizedDescription }
        }
    }
}

/// A terminal, as a screen of its own.
struct TerminalPage: View {
    let connection: Connection
    let terminal: TerminalInfo

    var body: some View {
        TerminalScreen(connection: connection, terminal: terminal)
            .ignoresSafeArea(.keyboard)
            .linkBanner(connection)
            .navigationTitle(terminal.kind)
            .navigationBarTitleDisplayMode(.inline)
    }
}

struct DirectoryView: View {
    @ObservedObject var connection: Connection
    let project: String
    let dir: String
    /// Nil until the Mac has answered.
    @State private var entries: [Entry]?
    @State private var error: String?

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            if let entries {
                if entries.isEmpty { Text("This folder is empty.").foregroundStyle(.secondary) }
            } else if error == nil {
                LoadingRow(connection: connection)
            }
            ForEach(entries ?? []) { e in
                let path = dir.isEmpty ? e.name : dir + "/" + e.name
                NavigationLink {
                    if e.dir {
                        DirectoryView(connection: connection, project: project, dir: path)
                    } else {
                        CodeScreen(connection: connection, project: project, path: path)
                    }
                } label: {
                    Label(e.name, systemImage: e.dir ? "folder" : "doc.text")
                }
            }
        }
        .linkBanner(connection)
        .navigationTitle(dir.isEmpty ? (project as NSString).lastPathComponent : (dir as NSString).lastPathComponent)
        .task {
            guard let remote = connection.remote else { return }
            do { entries = try await remote.ls(project: project, dir: dir) } catch {
                if connection.link == .up { self.error = error.localizedDescription }
            }
        }
    }
}
