import SwiftUI

/// One `Connection` per Mac for the app's life, so a Mac's screens and the
/// "Needs you" list share it.
@MainActor
final class Connections {
    static let shared = Connections()
    private var byHost: [UUID: Connection] = [:]

    func connection(for host: MacHost) -> Connection {
        if let c = byHost[host.id], c.host == host { return c }
        let c = Connection(host: host)
        byHost[host.id] = c
        return c
    }

    /// Every connection that's up.
    func live() -> [Connection] {
        byHost.values.filter { c in
            if case .ready = c.state, c.link == .up { return true }
            return false
        }
    }

    /// Use `c` for its Mac (tests: one logging in with a key of its own).
    func adopt(_ c: Connection) { byHost[c.host.id] = c }

    /// The connections of `hosts` that are up, in `hosts` order.
    func live(among hosts: [MacHost]) -> [Connection] {
        hosts.compactMap { byHost[$0.id] }.filter { c in
            if case .ready = c.state, c.link == .up { return true }
            return false
        }
    }

    /// Connect, in the background, every Mac whose host key is already
    /// trusted: for "Needs you". A Mac seen for the first time waits for
    /// its screen, where the user decides about its key.
    func connectKnown(_ hosts: [MacHost]) {
        for h in hosts where KnownHosts.get(h.hostPort) != nil {
            let c = connection(for: h)
            Task { await c.start() }
        }
    }
}

/// What a Claude session's pane shows, and what can be answered to it.
struct ClaudeCard: Identifiable, Hashable {
    /// The Mac's name as the app shows it (`MacHost.name`, else its hostname).
    var hostDisplayName: String
    var session: ClaudeSession
    /// The pane's last lines, blank ones at the end dropped.
    var lines: [String]
    var id: String { hostDisplayName + "\u{1F}" + session.session }

    /// A prompt's numbered choices (`❯ 1. Yes`), from its last lines.
    var options: [(n: String, label: String)] {
        var out: [(String, String)] = []
        for line in lines.suffix(14) {
            var t = Substring(line.trimmingCharacters(in: .whitespaces))
            // A box's side and the selection mark, in either order.
            while let mark = ["❯", ">", "│", "|"].first(where: { t.hasPrefix($0) }) {
                t = t.dropFirst(mark.count).drop { $0 == " " }
            }
            guard let d = t.first, d.isNumber, t.dropFirst().hasPrefix(". ") else { continue }
            let label = t.dropFirst(3).trimmingCharacters(in: CharacterSet(charactersIn: " │|"))
            if !out.contains(where: { $0.0 == String(d) }) { out.append((String(d), label)) }
        }
        return out
    }

    static func == (a: ClaudeCard, b: ClaudeCard) -> Bool { a.id == b.id && a.lines == b.lines }
    func hash(into h: inout Hasher) { h.combine(id) }
}

/// The tmux side of answering: capture panes, send keys.
enum ClaudePanes {
    /// The last `lines` of each session's pane, one SSH command for all.
    @MainActor
    static func capture(_ connection: Connection, _ sessions: [String], lines: Int = 40) async -> [String: [String]] {
        guard let ssh = connection.ssh, let hello = connection.hello, !sessions.isEmpty else { return [:] }
        let list = sessions.map(shq).joined(separator: " ")
        let cmd = "for s in \(list); do printf '\\036%s\\n' \"$s\"; \(shq(hello.tmux)) -u -S \(shq(hello.tmuxSocket))"
            + " capture-pane -p -J -t \"=$s:\" -S -\(lines) 2>/dev/null; done"
        guard let (out, _) = try? await ssh.output(cmd, limit: 1 << 20) else { return [:] }
        var result: [String: [String]] = [:]
        for chunk in String(decoding: out, as: UTF8.self).split(separator: "\u{1E}") {
            // `-J` keeps trailing spaces; nothing here wants them.
            var rows = chunk.split(separator: "\n", omittingEmptySubsequences: false).map { row in
                String(row.reversed().drop { $0 == " " }.reversed())
            }
            guard !rows.isEmpty else { continue }
            let name = rows.removeFirst()
            while let last = rows.last, last.trimmingCharacters(in: .whitespaces).isEmpty { rows.removeLast() }
            result[name] = rows
        }
        return result
    }

    /// Type `text` into a session's pane (literally), then press `keys`.
    /// The targets are `=name:`, the session's current window (its pane):
    /// a pane target of a bare `=name` doesn't resolve.
    @MainActor
    static func send(_ connection: Connection, _ session: String, text: String = "", keys: [String] = []) async {
        guard let ssh = connection.ssh, let hello = connection.hello else { return }
        let tmux = "\(shq(hello.tmux)) -u -S \(shq(hello.tmuxSocket))"
        var cmds: [String] = []
        if !text.isEmpty { cmds.append("\(tmux) send-keys -t \(shq("=" + session + ":")) -l -- \(shq(text))") }
        if !keys.isEmpty {
            cmds.append("\(tmux) send-keys -t \(shq("=" + session + ":")) " + keys.map(shq).joined(separator: " "))
        }
        _ = try? await ssh.output(cmds.joined(separator: " && "), limit: 4096)
    }
}

/// What `InboxSection` shows. Loaded from the list that has the section
/// (`.inbox`): the section is nothing at all until something waits, and
/// what isn't there runs no task.
@MainActor
final class Inbox: ObservableObject {
    @Published fileprivate var cards: [ClaudeCard] = []
    @Published fileprivate var working: [ClaudeCard] = []
    @Published fileprivate var chats: [(connection: Connection, chat: ChatInfo)] = []

    func load(_ conns: [Connection]) async {
        var waiting: [ClaudeCard] = []
        var busy: [ClaudeCard] = []
        var talks: [(connection: Connection, chat: ChatInfo)] = []
        for connection in conns {
            guard let remote = connection.remote,
                  let sessions = try? await remote.claudeSessions() else { continue }
            // One nothing was said in waits for nobody.
            talks += await remote.chats().filter { !$0.title.isEmpty }.map { (connection, $0) }
            let need = sessions.filter { needsYou($0.claude, unseen: $0.unseen ?? 0) }
            let panes = await ClaudePanes.capture(connection, need.map(\.session))
            for s in sessions {
                let card = ClaudeCard(hostDisplayName: connection.host.displayName, session: s, lines: panes[s.session] ?? [])
                if s.claude == "working" {
                    busy.append(card)
                } else if needsYou(s.claude, unseen: s.unseen ?? 0) {
                    waiting.append(card)
                }
            }
        }
        waiting.sort { waitingRank($0.session.claude) < waitingRank($1.session.claude) }
        cards = waiting
        chats = talks.sorted { waitingRank($0.chat.claude) < waitingRank($1.chat.claude) }
        working = busy
    }
}

extension View {
    /// Keep `inbox` up to date with the Macs of `conns` while on screen.
    func inbox(_ inbox: Inbox, _ conns: [Connection]) -> some View {
        task(id: conns.map(\.host.id)) { await poll(every: 3) { await inbox.load(conns) } }
    }
}

/// "Needs you": the Claude sessions waiting for the user on the Macs of
/// `conns` — answered here (a prompt's choices, Esc, or a reply) without
/// opening the terminal — then the ones still working.
struct InboxSection: View {
    @ObservedObject var inbox: Inbox
    let conns: [Connection]
    /// Show which Mac a session is on.
    var showHost = true

    private var cards: [ClaudeCard] { inbox.cards }
    private var working: [ClaudeCard] { inbox.working }
    private var chats: [(connection: Connection, chat: ChatInfo)] { inbox.chats }

    var body: some View {
        Group {
            let waitingChats = chats.filter { needsYou($0.chat.claude, unseen: $0.chat.unseen) }
            let workingChats = chats.filter { $0.chat.claude == "working" }
            if !cards.isEmpty || !waitingChats.isEmpty {
                Section("Needs you") {
                    ForEach(waitingChats, id: \.chat.dir) { chatRow($0) }
                    ForEach(cards) { card in
                        if let connection = connection(card) {
                            ClaudeCardView(connection: connection, card: card, showHost: showHost) {
                                await inbox.load(conns)
                            }
                        }
                    }
                }
            }
            if !working.isEmpty || !workingChats.isEmpty {
                Section("Claude is working") {
                    ForEach(workingChats, id: \.chat.dir) { chatRow($0) }
                    ForEach(working) { card in
                        if let connection = connection(card) {
                            NavigationLink { terminal(connection, card) } label: {
                                HStack {
                                    ProgressView().controlSize(.small)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(title(card.session))
                                        if showHost { Text(card.hostDisplayName).font(.caption).foregroundStyle(.secondary) }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func chatRow(_ entry: (connection: Connection, chat: ChatInfo)) -> some View {
        NavigationLink { ChatScreen(connection: entry.connection, chat: entry.chat) } label: {
            ChatRow(chat: entry.chat, showProject: true)
        }
    }

    private func connection(_ card: ClaudeCard) -> Connection? {
        conns.first { $0.host.displayName == card.hostDisplayName }
    }

    private func terminal(_ connection: Connection, _ card: ClaudeCard) -> some View {
        let t = TerminalInfo(session: card.session.session, kind: "claude", command: "", runTarget: "",
                             tests: false, shown: false, claude: card.session.claude)
        return TerminalScreen(connection: connection, terminal: t)
            .ignoresSafeArea(.keyboard)
            .linkBanner(connection)
            .navigationTitle(title(card.session))
            .navigationBarTitleDisplayMode(.inline)
    }
}

/// `repo · task` for a task's worktree, the name for a main checkout.
func title(_ s: ClaudeSession) -> String {
    s.root == s.group ? s.name : (s.group as NSString).lastPathComponent + " · " + s.name
}

struct ClaudeCardView: View {
    @ObservedObject var connection: Connection
    let card: ClaudeCard
    let showHost: Bool
    /// Refresh the list after answering.
    let answered: () async -> Void
    @State private var reply = ""
    @State private var sending = false

    private var stateText: String {
        switch card.session.claude {
        case "blocked": return "asks you"
        case "failed": return "failed"
        default: return "waiting for you"
        }
    }

    private var stateColor: Color {
        switch card.session.claude {
        case "blocked": return .orange
        case "failed": return .red
        default: return .blue
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            NavigationLink {
                TerminalScreen(connection: connection, terminal: TerminalInfo(
                    session: card.session.session, kind: "claude", command: "", runTarget: "",
                    tests: false, shown: false, claude: card.session.claude))
                    .ignoresSafeArea(.keyboard)
                    .linkBanner(connection)
                    .navigationTitle(title(card.session))
                    .navigationBarTitleDisplayMode(.inline)
            } label: {
                HStack {
                    Circle().fill(stateColor).frame(width: 9, height: 9)
                    Text(title(card.session)).font(.headline)
                    Spacer()
                    Text(showHost ? "\(card.hostDisplayName) · \(stateText)" : stateText)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if !card.lines.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(card.lines.suffix(12).enumerated()), id: \.offset) { _, line in
                        // Claude's ⏺ comes out as an emoji in the system font.
                        Text(line.isEmpty ? " " : line.replacingOccurrences(of: "⏺", with: "●"))
                            .lineLimit(1).truncationMode(.tail)
                    }
                }
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Color(white: 0.9))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color.black, in: RoundedRectangle(cornerRadius: 8))
            }
            let options = card.options
            if !options.isEmpty {
                VStack(spacing: 6) {
                    ForEach(options, id: \.n) { o in
                        Button { send(text: o.n) } label: {
                            HStack(alignment: .firstTextBaseline) {
                                Text(o.n).font(.body.monospaced().bold())
                                Text(o.label).multilineTextAlignment(.leading)
                                Spacer()
                            }
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            HStack(spacing: 8) {
                TextField(options.isEmpty ? "Reply to Claude…" : "Or tell Claude…", text: $reply, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...4)
                    .submitLabel(.send)
                    .onSubmit { send(text: reply, keys: ["Enter"]) }
                if sending {
                    ProgressView()
                } else if !reply.isEmpty {
                    Button { send(text: reply, keys: ["Enter"]) } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.title2)
                    }
                } else {
                    Button("esc") { send(keys: ["Escape"]) }.buttonStyle(.bordered).font(.callout.monospaced())
                }
            }
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 6)
    }

    private func send(text: String = "", keys: [String] = []) {
        guard !text.isEmpty || !keys.isEmpty else { return }
        sending = true
        Task {
            await ClaudePanes.send(connection, card.session.session, text: text, keys: keys)
            reply = ""
            try? await Task.sleep(for: .milliseconds(700))
            await answered()
            sending = false
        }
    }
}
