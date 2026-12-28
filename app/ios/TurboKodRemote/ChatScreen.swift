import SwiftUI

/// A Claude chat on the Mac (`chats`), and where it is.
struct ChatInfo: Decodable, Identifiable, Hashable {
    /// Its relay's directory, which is what names it.
    var dir: String
    var root: String
    var name: String
    var group: String
    /// The first thing said in it; empty for one nothing was said in.
    var title: String
    /// What Claude asks for, or said last.
    var detail: String
    var claude: String
    var unseen: Int
    var id: String { dir }

    static func == (a: ChatInfo, b: ChatInfo) -> Bool { a.dir == b.dir }
    func hash(into hasher: inout Hasher) { hasher.combine(dir) }
}

/// A `ChatSession` over SSH: `tk --claude join` on the Mac, joined again
/// whenever it ends while the chat is on screen.
@MainActor
final class ChatLink {
    let session: ChatSession
    private let connection: Connection
    private let chat: ChatInfo
    private var channel: SSHSession?
    /// Which join is the current one: an older one's bytes are ignored.
    private var attempt = 0
    private var retry: Task<Void, Never>?
    private var visible = false

    init(connection: Connection, chat: ChatInfo) {
        self.connection = connection
        self.chat = chat
        session = ChatSession(root: chat.root)
    }

    func show() {
        guard !visible else { return }
        visible = true
        join()
        markSeen()
    }

    func hide() {
        guard visible else { return }
        visible = false
        // What pinged while it was on screen.
        markSeen()
        drop()
    }

    /// The connection to the Mac was made anew: the old channel is dead.
    func reconnected() {
        guard visible else { return }
        drop()
        join()
    }

    private func drop() {
        attempt += 1
        retry?.cancel()
        retry = nil
        channel?.close()
        channel = nil
        session.disconnected()
    }

    private func join() {
        guard visible, channel == nil, !session.gone, let ssh = connection.ssh else { return }
        attempt += 1
        let mine = attempt
        // `join`, not `attach`: a relay started from SSH would have a Claude
        // that can't log in. The app on the Mac keeps it running.
        let command = "~/.local/bin/tk --claude join \(shq(chat.dir)) --from \(session.next)"
        // What comes, and that it ended, before the channel is handed over.
        var early: [UInt8] = []
        var over = false
        Task {
            do {
                let opened = try await ssh.exec(command, pty: nil, onData: { [weak self] bytes in
                    guard let self, self.attempt == mine else { return }
                    if self.channel == nil { early += bytes } else { self.session.received(bytes) }
                }, onExit: { [weak self] _ in
                    over = true
                    guard let self, self.attempt == mine, self.channel != nil else { return }
                    self.ended()
                })
                guard attempt == mine else { opened.close(); return }
                channel = opened
                session.connected { opened.write(Array($0)) }
                if !early.isEmpty { session.received(early) }
                if over { ended() }
            } catch {
                guard attempt == mine else { return }
                session.failed(error.localizedDescription)
                again()
            }
        }
    }

    private func ended() {
        channel = nil
        session.disconnected()
        if !session.loaded && session.problem.isEmpty && !session.gone {
            session.failed("The Mac doesn't answer about this chat. Is its TurboKod up to date?")
        }
        again()
    }

    private func again() {
        guard visible, !session.gone else { return }
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { self?.join() }
        }
    }

    private func markSeen() {
        guard let remote = connection.remote else { return }
        let dir = chat.dir
        Task { try? await remote.chatSeen(dir: dir) }
    }
}

struct ChatScreen: View {
    @ObservedObject var connection: Connection
    /// The chat shown: the one opened, until another is picked from the
    /// switcher (a long press on the title).
    @State private var chat: ChatInfo
    @State private var link: ChatLink
    @State private var switching = false
    @State private var file: OpenedFile?
    @State private var ending = false
    @State private var renaming = false
    @State private var newName = ""
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase

    private struct OpenedFile: Identifiable, Hashable {
        var path: String
        var id: String { path }
    }

    init(connection: Connection, chat: ChatInfo) {
        self.connection = connection
        _chat = State(initialValue: chat)
        _link = State(initialValue: ChatLink(connection: connection, chat: chat))
    }

    /// Show `other` here instead: the old one is left as a list would.
    private func switchTo(_ other: ChatInfo) {
        switching = false
        guard other.dir != chat.dir else { return }
        link.hide()
        file = nil
        chat = other
        link = ChatLink(connection: connection, chat: other)
        link.show()
    }

    var body: some View {
        ChatView(session: link.session, openFile: { file = OpenedFile(path: $0) }, loadImage: { path in
            // The picture's bytes from the Mac, as `ImageScreen` has them.
            guard let ssh = connection.ssh,
                  let (out, status) = try? await ssh.output("cat -- \(shq(path))", limit: 32 << 20),
                  status == 0, out.count < 32 << 20 else { return nil }
            return Data(out)
        })
            // A new view for another chat: where it's scrolled is its own.
            .id(chat.dir)
            .linkBanner(connection)
            .modifier(ChatTitle(session: link.session, listed: chat.title) { switching = true })
            .sheet(isPresented: $switching) {
                ChatSwitcher(connection: connection, current: chat.dir) { switchTo($0) }
                    .presentationDetents([.medium, .large])
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Menu {
                    Button("Rename…", systemImage: "pencil") {
                        newName = link.session.name
                        renaming = true
                    }
                    Button("End chat…", systemImage: "xmark.circle", role: .destructive) { ending = true }
                } label: { Image(systemName: "ellipsis.circle") }
            }
            .alert("Name this chat", isPresented: $renaming) {
                TextField(link.session.title.isEmpty ? "Name" : link.session.title, text: $newName)
                Button("Cancel", role: .cancel) {}
                Button("Rename") { link.session.rename(newName) }
            } message: {
                Text("Leave it empty to call it by its first message.")
            }
            .confirmationDialog("End this chat, on the Mac too? Claude keeps its transcript.",
                                isPresented: $ending, titleVisibility: .visible) {
                Button("End chat", role: .destructive) {
                    link.session.end()
                    dismiss()
                }
            }
            .navigationDestination(item: $file) {
                CodeScreen(connection: connection, project: chat.root, path: $0.path)
            }
            .onAppear { link.show() }
            .onDisappear { link.hide() }
            .onChange(of: connection.generation) { link.reconnected() }
            // In the background iOS stops the app: come back to the log.
            .onChange(of: phase) { _, now in
                if now == .active { link.show() } else if now == .background { link.hide() }
            }
    }
}

private struct ChatTitle: ViewModifier {
    @ObservedObject var session: ChatSession
    /// What the list said, until the conversation is here.
    let listed: String
    /// A long press on the title: the other chats.
    let hold: () -> Void

    func body(content: Content) -> some View {
        let title = session.title.isEmpty ? listed : session.title
        let shown = title.isEmpty ? "Claude chat" : title
        content
            .navigationTitle(shown)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(shown).font(.headline).lineLimit(1)
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .contentShape(Rectangle())
                        .onLongPressGesture(minimumDuration: 0.35) {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            hold()
                        }
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityAction(named: "Other chats") { hold() }
                }
            }
    }
}

/// The Mac's chats, the ones that most want the user first (as the
/// widget orders its projects): Claude needs you, an unseen ping, Claude
/// working, then the rest, the ones nothing was said in last. A tap shows
/// that one instead.
struct ChatSwitcher: View {
    @ObservedObject var connection: Connection
    /// The chat shown now (its `dir`).
    let current: String
    let pick: (ChatInfo) -> Void
    @State private var chats: [ChatInfo]?

    /// Where `chat` goes: lower first.
    static func rank(_ chat: ChatInfo) -> Int {
        if chat.claude == "blocked" { return 0 }
        if chat.unseen > 0 { return 1 }
        if chat.claude == "working" { return 2 }
        return chat.title.isEmpty ? 4 : 3
    }

    /// By `rank`, the Mac's order kept within one.
    static func ordered(_ chats: [ChatInfo]) -> [ChatInfo] {
        chats.enumerated().sorted { a, b in
            let (ra, rb) = (rank(a.element), rank(b.element))
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let chats, chats.isEmpty {
                    Text("No chats on this Mac.").foregroundStyle(.secondary)
                } else if let chats {
                    List(chats) { chat in
                        Button { pick(chat) } label: {
                            HStack {
                                ChatRow(chat: chat, showProject: true)
                                if chat.dir == current {
                                    Image(systemName: "checkmark").foregroundStyle(.tint)
                                        .accessibilityLabel("Shown")
                                }
                            }
                        }
                        .tint(.primary)
                    }
                    .listStyle(.plain)
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("Chats")
            .navigationBarTitleDisplayMode(.inline)
        }
        .task { await poll(every: 3) { await load() } }
    }

    private func load() async {
        guard let remote = connection.remote else { return }
        chats = Self.ordered(await remote.chats())
    }
}

/// A chat in a list: what it's about, and what Claude wants or said last.
struct ChatRow: View {
    let chat: ChatInfo
    var showProject = false

    var body: some View {
        HStack {
            Image(systemName: "bubble.left.and.text.bubble.right")
            VStack(alignment: .leading, spacing: 2) {
                Text(chat.title.isEmpty ? "New chat" : chat.title).lineLimit(1)
                let under = showProject ? projectTitle + (chat.detail.isEmpty ? "" : " · " + chat.detail) : chat.detail
                if !under.isEmpty { Text(under).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
            }
            Spacer()
            ClaudeBadge(claude: chat.title.isEmpty && chat.claude == "idle" ? nil : chat.claude).font(.caption)
            if chat.unseen > 0 { PingBell().font(.caption) }
        }
    }

    private var projectTitle: String {
        chat.root == chat.group ? chat.name : (chat.group as NSString).lastPathComponent + " · " + chat.name
    }
}
