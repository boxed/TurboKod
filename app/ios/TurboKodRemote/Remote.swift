import Foundation

// What the running TurboKod answers (src/turbokod/remote_api.mojo,
// docs/remote.md). Keys are snake_case on the wire.

struct Hello: Decodable {
    var app: String
    var `protocol`: Int
    var tmux: String
    var tmuxSocket: String
    /// The Mac app's `rg`, for text search; nil from an older app.
    var rg: String?
    /// The Mac's `gethostname`, which its Handoff activity names it by.
    var hostname: String?
}

struct ProjectInfo: Decodable, Identifiable, Hashable {
    var root: String
    var name: String
    var group: String
    var claude: String
    var unseen: Int
    var dirty: Bool
    var unpushed: Int
    var editors: Int
    var id: String { root }
}

struct TaskInfo: Decodable, Identifiable, Hashable {
    var path: String
    var name: String
    var main: Bool
    var live: Bool
    var claude: String?
    var unseen: Int?
    var dirty: Bool?
    var unpushed: Int?
    var id: String { path }
}

struct TerminalInfo: Decodable, Identifiable, Hashable {
    var session: String
    var kind: String
    var command: String
    var runTarget: String
    var tests: Bool
    var shown: Bool
    var claude: String
    /// Pings from it the user hasn't seen; nil from an older app.
    var unseen: Int?
    var id: String { session }
}

/// How much what a Claude is doing wants the user, the most first: a
/// question, then a failure, then a finished turn.
func waitingRank(_ claude: String) -> Int {
    ["blocked", "failed", "idle"].firstIndex(of: claude) ?? 3
}

/// Whether Claude, doing `claude` with `unseen` pings, is "Needs you": it
/// asks something, or its turn ended (finished or failed) and nobody has
/// looked since. One waiting that the user has seen is theirs to pick up
/// when they like, not news.
func needsYou(_ claude: String, unseen: Int) -> Bool {
    claude == "blocked" || ((claude == "idle" || claude == "failed") && unseen > 0)
}

struct EditorInfo: Decodable, Identifiable, Hashable {
    var path: String
    var dirty: Bool
    var row: Int
    var col: Int
    var focused: Bool
    var id: String { path }
}

/// Where the project's focused editor is on the Mac (`follow`).
struct FollowState: Decodable {
    /// Empty while no editor has the focus.
    var path: String
    var change: Int?
    var row: Int?
    var col: Int?
    var anchorRow: Int?
    var anchorCol: Int?
    /// The buffer line at the top of the Mac's view.
    var top: Int?
    /// The text, when the copy asked about is out of date.
    var file: FileText?
}

/// A Claude pane on the Mac (`claude_sessions`).
struct ClaudeSession: Decodable, Hashable {
    var root: String
    var name: String
    var group: String
    var session: String
    /// `idle`, `working`, `blocked` or `failed`.
    var claude: String
    /// Its pings nobody has looked at, on the Mac or here (nil from a Mac
    /// that doesn't say).
    var unseen: Int?
}

/// Where Claude is, in a project the Mac has open: a terminal or a chat;
/// neither for what the phone can't open.
struct ClaudePlace {
    var project: ProjectInfo
    var terminal: TerminalInfo?
    var chat: ChatInfo?
    var claude: String { chat?.claude ?? terminal?.claude ?? "" }
}

/// Identifiers from the Mac's Find Symbol index (`symbols`).
struct SymbolResults: Decodable {
    var ready: Bool
    var hits: [SymbolHit]
}

struct SymbolHit: Decodable, Hashable {
    var name: String
    var path: String
    /// 1-based, as are the columns, in bytes.
    var line: Int
    var column: Int
}

/// A row of the Mac's Project menu (`recent_projects`).
struct RecentProject: Decodable, Identifiable, Hashable {
    var root: String
    var name: String
    var open: Bool
    var id: String { root }
}

/// A folder on the Mac (`browse`): its subfolders, for picking a project.
struct Folder: Decodable {
    var dir: String
    var parent: String
    var entries: [FolderEntry]
}

struct FolderEntry: Decodable, Identifiable, Hashable {
    var name: String
    /// A git checkout: likely a project.
    var git: Bool
    var id: String { name }
}

struct Opened: Decodable {
    var root: String
}

struct Closing: Decodable {
    var closing: [String]
}

/// Whether the Mac's keys are locked away (`keychain`), by the login
/// keychain's lock or with the screen: `known` is false when macOS
/// wouldn't say.
struct KeychainState: Decodable, Equatable {
    var locked: Bool
    var known: Bool
}

/// How busy the Mac is (`stats`): `ready` is false, and the rest absent,
/// until its sampler has run once; then `cpu` is the whole machine's busy
/// share, 0–100 (nil until a second sample). `claude` is the plan's usage
/// limits as a Claude chat last reported them; nil before any has.
struct MacStats: Decodable {
    var ready: Bool
    var cpu: Double?
    var cores: Int?
    var load: [Double]?
    var top: [ProcessStat]?
    var disks: [DiskStat]?
    var claude: ClaudeLimits?

    /// The startup disk.
    var startupDisk: DiskStat? { disks?.first { $0.path == "/" } }
}

/// One of the busiest processes: `cpu` is a share of one core, so a busy
/// multithreaded one goes past 100.
struct ProcessStat: Decodable, Hashable, Identifiable {
    var pid: Int
    var cpu: Double
    var user: String
    var name: String
    var id: Int { pid }
}

/// A volume: sizes in bytes; `free` without the purgeable space Finder
/// counts too.
struct DiskStat: Decodable, Hashable, Identifiable {
    var path: String
    var name: String
    var total: Int64
    var free: Int64
    var id: String { path }
    var used: Double { total > 0 ? Double(total - free) / Double(total) : 0 }
}

/// The plan's limits from the last Claude chat response, `at` unix seconds.
struct ClaudeLimits: Decodable {
    var at: Int
    var limits: [ClaudeLimit]
}

/// `kind` is the window (`five_hour`, `seven_day`, …), or `model` for a
/// limit some models have to themselves; `utilization` 0–1.
struct ClaudeLimit: Decodable, Hashable {
    var kind: String
    var utilization: Double
    var resetsAt: Int?
    var status: String?

    var resets: Date? { resetsAt.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
    /// Its window has ended since it was reported: nothing is used of the new one.
    func hasReset(_ now: Date) -> Bool { resets.map { $0 <= now } ?? false }
    /// How much is used now, 0–1.
    func used(_ now: Date) -> Double { hasReset(now) ? 0 : min(max(utilization, 0), 1) }

    var label: String {
        switch kind {
        case "five_hour": return "Current session"
        case "seven_day": return "Current week (all models)"
        case "seven_day_opus": return "Current week (Opus)"
        case "seven_day_sonnet": return "Current week (Sonnet)"
        case "model": return "Model-specific limit"
        default: return kind.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

/// A pane the Mac opened (`new_terminal`): its tmux session.
struct NewTerminal: Decodable {
    var session: String
    var kind: String
}

/// A task the Mac started making (`new_task`): its worktree, once made.
struct NewTask: Decodable {
    var path: String
    var name: String
}

struct Entry: Decodable, Identifiable, Hashable {
    var name: String
    var dir: Bool
    var id: String { name }
}

/// The Mac's view settings a file is laid out with (`read`'s `view`).
struct ViewSettings: Decodable, Equatable {
    var wrapMode: Int
    var lineNumbers: Bool
    var smartWrapCommaThreshold: Int
    var compressKwargs: Bool
    var indentSize: Int
}

/// A file's text as the Mac has it, and where its cursor is.
struct FileText: Decodable {
    var path: String
    var open: Bool
    var dirty: Bool
    var text: String
    var row: Int
    var col: Int
    var view: ViewSettings
}

enum RemoteError: LocalizedError {
    case answer(String)
    case closed

    var errorDescription: String? {
        switch self {
        case .answer(let s): return s
        case .closed: return "The connection to TurboKod closed."
        }
    }
}

/// `tk --remote` on the Mac: requests out as JSON lines, answers matched by
/// id. Main-actor only.
@MainActor
final class RemoteClient {
    /// The `hello` protocol this app speaks (`REMOTE_PROTOCOL` on the Mac).
    static let protocolVersion = 2

    private let session: SSHSession
    private var buffer: [UInt8] = []
    private var nextID = 1
    private var waiting: [Int: (Result<Data, Error>) -> Void] = [:]
    private(set) var closed = false
    /// Why the Mac end gave up (`tk --remote`'s own error line).
    private var fatal: String?
    var onClose: (() -> Void)?

    private struct Head: Decodable {
        var id: Int
        var ok: Bool
        var error: String?
    }

    private struct Envelope<T: Decodable>: Decodable {
        var result: T
    }

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    private init(session: SSHSession) { self.session = session }

    static func open(_ connection: SSHConnection) async throws -> RemoteClient {
        var client: RemoteClient?
        var early: [[UInt8]] = []
        let session = try await connection.exec(
            "~/.local/bin/tk --remote", pty: nil,
            onData: { bytes in
                if let client { client.received(bytes) } else { early.append(bytes) }
            },
            onExit: { _ in client?.closeAll() })
        let c = RemoteClient(session: session)
        client = c
        for b in early { c.received(b) }
        return c
    }

    func request<T: Decodable>(_ op: String, _ args: [String: Any] = [:], as: T.Type) async throws -> T {
        if closed { throw fatal.map { RemoteError.answer($0) } ?? RemoteError.closed }
        let id = nextID
        nextID += 1
        var req = args
        req["id"] = id
        req["op"] = op
        var line = try JSONSerialization.data(withJSONObject: req)
        line.append(0x0A)
        let data: Data = try await withCheckedThrowingContinuation { cont in
            waiting[id] = { cont.resume(with: $0) }
            session.write(Array(line))
        }
        return try Self.decoder.decode(Envelope<T>.self, from: data).result
    }

    func hello() async throws -> Hello { try await request("hello", as: Hello.self) }
    func projects() async throws -> [ProjectInfo] { try await request("projects", as: [ProjectInfo].self) }
    func tasks(group: String) async throws -> [TaskInfo] {
        try await request("tasks", ["group": group], as: [TaskInfo].self)
    }
    func terminals(project: String) async throws -> [TerminalInfo] {
        try await request("terminals", ["project": project], as: [TerminalInfo].self)
    }
    /// The unseen pings in a repository, or its checkout `root`, the one that
    /// most wants the user first; `terminal` is nil for one that isn't from
    /// a terminal the phone can open (the debugger).
    func pinged(group: String, root: String?) async throws -> [ClaudePlace] {
        var found: [ClaudePlace] = []
        for project in try await projects() where project.unseen > 0 && project.group == group {
            if let root, project.root != root { continue }
            let terminals = try await terminals(project: project.root).filter { $0.unseen ?? 0 > 0 }
            let chats = await chats(project: project.root).filter { $0.unseen > 0 }
            found += terminals.map { ClaudePlace(project: project, terminal: $0) }
            found += chats.map { ClaudePlace(project: project, chat: $0) }
            if terminals.isEmpty && chats.isEmpty { found.append(ClaudePlace(project: project)) }
        }
        func rank(_ place: ClaudePlace) -> Int { place.claude.isEmpty ? Int.max : waitingRank(place.claude) }
        if let first = found.indices.min(by: { rank(found[$0]) < rank(found[$1]) }) {
            found.insert(found.remove(at: first), at: 0)
        }
        return found
    }
    /// The terminals where Claude is `state` (as `ClaudeSession.claude`) in a
    /// repository, or its checkout `root`; the pings when none is any more:
    /// it finished, or has a question.
    func claude(_ state: String, group: String, root: String?) async throws -> [ClaudePlace] {
        var found: [ClaudePlace] = []
        for project in try await projects() where project.group == group && project.root == root ?? project.root {
            found += try await terminals(project: project.root).filter { $0.claude == state }
                .map { ClaudePlace(project: project, terminal: $0) }
            found += await chats(project: project.root).filter { $0.claude == state }
                .map { ClaudePlace(project: project, chat: $0) }
        }
        return found.isEmpty ? try await pinged(group: group, root: root) : found
    }
    struct TerminalSeen: Decodable {}
    /// The user looked at the terminal on `session` here: its pings are
    /// seen on the Mac too, which is what the bell counts.
    func terminalSeen(session: String) async throws {
        _ = try await request("terminal_seen", ["session": session], as: TerminalSeen.self)
    }
    /// The Claude chats of `project`, of every open one when it's empty.
    /// None from a Mac too old to have chats, which refuses the request.
    func chats(project: String = "") async -> [ChatInfo] {
        (try? await request("chats", ["project": project], as: [ChatInfo].self)) ?? []
    }
    func newChat(project: String) async throws -> ChatInfo {
        try await request("new_chat", ["project": project], as: ChatInfo.self)
    }
    /// `terminalSeen` for a chat.
    func chatSeen(dir: String) async throws {
        _ = try await request("chat_seen", ["dir": dir], as: TerminalSeen.self)
    }
    func editors(project: String) async throws -> [EditorInfo] {
        try await request("editors", ["project": project], as: [EditorInfo].self)
    }
    func recentProjects() async throws -> [RecentProject] {
        try await request("recent_projects", as: [RecentProject].self)
    }
    /// `dir` empty: the Mac user's home.
    func browse(_ dir: String) async throws -> Folder {
        try await request("browse", ["dir": dir], as: Folder.self)
    }
    /// Ask the Mac to open `path` as a project; the path it opens, resolved.
    func openProject(_ path: String) async throws -> String {
        try await request("open_project", ["path": path], as: Opened.self).root
    }
    /// Ask the Mac to close the window on `root`, as its close box does, or
    /// with `repo` every window of the repository whose main checkout is
    /// `root`; the roots it closes. Unsaved edits stay drafts on the Mac.
    func closeProject(_ root: String, repo: Bool = false) async throws -> [String] {
        try await request("close_project", ["path": root, "repo": repo], as: Closing.self).closing
    }
    func keychain() async throws -> KeychainState { try await request("keychain", as: KeychainState.self) }
    func stats() async throws -> MacStats { try await request("stats", as: MacStats.self) }
    /// Unlock the Mac's login keychain, in the app's own session (where
    /// Claude and ssh-agent are); throws "wrong password" for a wrong one.
    func unlockKeychain(password: String) async throws -> KeychainState {
        try await request("unlock_keychain", ["password": password], as: KeychainState.self)
    }
    /// Make the folder `name` in `dir` (empty: the Mac user's home), a git
    /// repository unless `git` is off, and open it on the Mac; its path.
    func newProject(dir: String, name: String, git: Bool) async throws -> String {
        try await request("new_project", ["dir": dir, "name": name, "git": git], as: Opened.self).root
    }
    /// Make a task in the repository whose main checkout is `group`, as
    /// File ▸ New task… does on the Mac; Claude starts on `prompt`.
    func newTask(group: String, name: String, prompt: String) async throws -> NewTask {
        try await request("new_task", ["group": group, "name": name, "prompt": prompt], as: NewTask.self)
    }
    /// Open a terminal pane in `project` on the Mac, or a Claude pane
    /// started on `prompt`, as the Terminal menu does; only in tmux.
    func newTerminal(project: String, claude: Bool, prompt: String = "") async throws -> NewTerminal {
        try await request("new_terminal", ["project": project, "claude": claude, "prompt": prompt],
                          as: NewTerminal.self)
    }
    /// The focused editor; its text unless `path` at `change` is current.
    func follow(project: String, path: String, change: Int) async throws -> FollowState {
        try await request("follow", ["project": project, "path": path, "change": change], as: FollowState.self)
    }
    struct PushRegistered: Decodable { var phones: Int }
    /// Give the Mac this phone's push tokens (`PushRegistry`).
    func registerPush(_ tokens: [String: Any]) async throws -> PushRegistered {
        try await request("register_push", tokens, as: PushRegistered.self)
    }
    func claudeSessions() async throws -> [ClaudeSession] {
        try await request("claude_sessions", as: [ClaudeSession].self)
    }
    /// `fresh`: a new search, which refreshes the index's file list.
    func symbols(project: String, query: String, fresh: Bool) async throws -> SymbolResults {
        try await request("symbols", ["project": project, "query": query, "fresh": fresh],
                          as: SymbolResults.self)
    }
    func ls(project: String, dir: String) async throws -> [Entry] {
        try await request("ls", ["project": project, "dir": dir], as: [Entry].self)
    }
    func read(project: String, path: String) async throws -> FileText {
        try await request("read", ["project": project, "path": path], as: FileText.self)
    }

    func close() { session.close() }

    /// Why it closed, for the user.
    var closeReason: String { fatal ?? "The connection to the Mac closed." }

    private func received(_ bytes: [UInt8]) {
        buffer.append(contentsOf: bytes)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[..<newline])
            buffer.removeSubrange(...newline)
            guard let head = try? Self.decoder.decode(Head.self, from: line) else { continue }
            if head.id < 0 {
                // `tk --remote` itself: TurboKod isn't running.
                fatal = head.error ?? "TurboKod didn't answer"
                failAll(RemoteError.answer(fatal!))
                continue
            }
            guard let done = waiting.removeValue(forKey: head.id) else { continue }
            done(head.ok ? .success(line) : .failure(RemoteError.answer(head.error ?? "failed")))
        }
    }

    private func failAll(_ error: Error) {
        let all = waiting
        waiting = [:]
        for (_, done) in all { done(.failure(error)) }
    }

    private func closeAll() {
        closed = true
        failAll(fatal.map { RemoteError.answer($0) } ?? RemoteError.closed)
        onClose?()
    }
}
