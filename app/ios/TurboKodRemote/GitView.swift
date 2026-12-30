import SwiftUI

/// A changed file in `git status` (`GitChanges`).
struct GitChange: Hashable {
    /// The porcelain letter: `M`, `A`, `D`, `R`, `?` (untracked), …
    var status: Character
    var path: String
    var added: Int?
    var deleted: Int?
}

struct GitCommit: Hashable {
    var hash: String
    var author: String
    var when: String
    var subject: String
    var refs: String
}

/// `git status` and `git diff --numstat`, run over SSH on the Mac.
struct GitChanges {
    var unstaged: [GitChange] = []
    var staged: [GitChange] = []

    /// Parse `git status --porcelain=v1` and both numstats, separated by
    /// `\u{1E}S`, `\u{1E}U`, `\u{1E}C` lines.
    static func parse(_ out: String) -> GitChanges {
        var parts: [Character: [Substring]] = [:]
        for chunk in out.split(separator: "\u{1E}") {
            guard let tag = chunk.first else { continue }
            parts[tag] = chunk.dropFirst().split(separator: "\n")
        }
        func numstat(_ lines: [Substring]?) -> [String: (Int?, Int?)] {
            var m: [String: (Int?, Int?)] = [:]
            for l in lines ?? [] {
                let f = l.split(separator: "\t", maxSplits: 2)
                guard f.count == 3 else { continue }
                m[unquote(String(f[2]))] = (Int(f[0]), Int(f[1]))
            }
            return m
        }
        let u = numstat(parts["U"]), c = numstat(parts["C"])
        var r = GitChanges()
        for l in parts["S"] ?? [] where l.count > 3 {
            let x = l[l.startIndex], y = l[l.index(after: l.startIndex)]
            var path = String(l.dropFirst(3))
            if let arrow = path.range(of: " -> ") { path = String(path[arrow.upperBound...]) }
            path = unquote(path)
            if x == "?" {
                r.unstaged.append(GitChange(status: "?", path: path))
                continue
            }
            if y != " " {
                r.unstaged.append(GitChange(status: y, path: path, added: u[path]?.0, deleted: u[path]?.1))
            }
            if x != " " {
                r.staged.append(GitChange(status: x, path: path, added: c[path]?.0, deleted: c[path]?.1))
            }
        }
        return r
    }

    /// A path git quoted for its odd characters, as it was.
    static func unquote(_ text: String) -> String {
        guard text.count >= 2, text.hasPrefix("\""), text.hasSuffix("\"") else { return text }
        var bytes: [UInt8] = []
        var it = Array(text.dropFirst().dropLast().utf8).makeIterator()
        while let b = it.next() {
            guard b == UInt8(ascii: "\\"), let e = it.next() else { bytes.append(b); continue }
            switch e {
            case UInt8(ascii: "n"): bytes.append(10)
            case UInt8(ascii: "t"): bytes.append(9)
            case UInt8(ascii: "0")...UInt8(ascii: "7"):
                // Three octal digits: one byte of a UTF-8 sequence.
                var v = Int(e - UInt8(ascii: "0"))
                for _ in 0..<2 { if let d = it.next() { v = v * 8 + Int(d - UInt8(ascii: "0")) } }
                bytes.append(UInt8(truncatingIfNeeded: v))
            default: bytes.append(e)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func parseLog(_ out: String) -> [GitCommit] {
        out.split(separator: "\n").compactMap { l in
            let f = l.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
            guard f.count == 5 else { return nil }
            return GitCommit(hash: f[0], author: f[1], when: f[2], subject: f[3], refs: f[4])
        }
    }
}

/// The git view, read-only: the project's changes (unstaged, staged) with
/// line counts, its recent commits, and any of their diffs shown by the
/// phone's own editor in the diff grammar. Git runs on the Mac over SSH.
struct GitView: View {
    enum Tab: String, CaseIterable { case unstaged = "Unstaged", staged = "Staged", log = "Log" }

    @ObservedObject var connection: Connection
    let project: String
    @State private var tab = Tab.unstaged
    @State private var changes: GitChanges?
    @State private var log: [GitCommit]?
    @State private var error: String?

    private var git: String { "cd \(shq(project)) && git -c core.quotepath=on" }

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            switch tab {
            case .unstaged: changeRows(changes?.unstaged, staged: false)
            case .staged: changeRows(changes?.staged, staged: true)
            case .log: logRows
            }
        }
        .listStyle(.plain)
        .safeAreaInset(edge: .top, spacing: 0) {
            Picker("Changes", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { t in
                    switch t {
                    case .unstaged: Text(changes.map { "Unstaged \($0.unstaged.count)" } ?? "Unstaged")
                    case .staged: Text(changes.map { "Staged \($0.staged.count)" } ?? "Staged")
                    case .log: Text("Log")
                    }
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(.bar)
        }
        .linkBanner(connection)
        .navigationTitle("Local changes")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await poll(every: 5) { await load() } }
    }

    @ViewBuilder private func changeRows(_ list: [GitChange]?, staged: Bool) -> some View {
        if let list {
            if list.isEmpty { Text(staged ? "Nothing staged." : "No changes.").foregroundStyle(.secondary) }
            ForEach(list, id: \.self) { c in
                NavigationLink {
                    DiffScreen(connection: connection, title: (c.path as NSString).lastPathComponent,
                               command: diffCommand(c, staged: staged))
                } label: {
                    HStack {
                        Text(String(c.status)).font(.body.monospaced().bold())
                            .foregroundStyle(color(c.status)).frame(width: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text((c.path as NSString).lastPathComponent)
                            let dir = (c.path as NSString).deletingLastPathComponent
                            if !dir.isEmpty { Text(dir).font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        if let a = c.added { Text("+\(a)").foregroundStyle(.green) }
                        if let d = c.deleted, d > 0 { Text("−\(d)").foregroundStyle(.red) }
                    }
                    .font(.callout)
                }
            }
        } else if error == nil {
            LoadingRow(connection: connection)
        }
    }

    @ViewBuilder private var logRows: some View {
        if let log {
            if log.isEmpty { Text("No commits.").foregroundStyle(.secondary) }
        } else if error == nil {
            LoadingRow(connection: connection)
        }
        ForEach(log ?? [], id: \.self) { c in
            NavigationLink {
                DiffScreen(connection: connection, title: c.hash,
                           command: "\(git) show --stat --patch --format=fuller \(shq(c.hash))")
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(c.subject).lineLimit(2)
                    HStack(spacing: 6) {
                        Text(c.hash).font(.caption.monospaced()).foregroundStyle(.yellow)
                        if !c.refs.isEmpty {
                            Text(c.refs).font(.caption2).lineLimit(1)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.25), in: Capsule())
                        }
                        Text("\(c.author) · \(c.when)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
    }

    private func color(_ s: Character) -> Color {
        switch s {
        case "A", "?": return .green
        case "D": return .red
        case "R", "C": return .cyan
        default: return .yellow
        }
    }

    private func diffCommand(_ c: GitChange, staged: Bool) -> String {
        if c.status == "?" { return "\(git) diff --no-index -- /dev/null \(shq(c.path))" }
        return "\(git) diff\(staged ? " --cached" : "") -- \(shq(c.path))"
    }

    private func load() async {
        guard let ssh = connection.ssh else { return }
        let cmd = "\(git) status --porcelain=v1 > /dev/null && { printf '\\036S\\n'; git status --porcelain=v1;"
            + " printf '\\036U\\n'; git diff --numstat; printf '\\036C\\n'; git diff --cached --numstat; }"
        let logCmd = "\(git) log -n 60 --format='%h%x1f%an%x1f%ar%x1f%s%x1f%D'"
        do {
            let (out, status) = try await ssh.output(cmd, limit: 4 << 20)
            if status != 0 && out.isEmpty {
                error = "Not a git checkout."
                return
            }
            changes = GitChanges.parse(String(decoding: out, as: UTF8.self))
            let (l, _) = try await ssh.output(logCmd, limit: 1 << 20)
            log = GitChanges.parseLog(String(decoding: l, as: UTF8.self))
            error = nil
        } catch {
            if connection.link == .up { self.error = error.localizedDescription }
        }
    }
}

/// A diff (or `git show`) run on the Mac, shown by the phone's editor in
/// the diff grammar, as the Mac colors one.
struct DiffScreen: View {
    @ObservedObject var connection: Connection
    @ObservedObject private var settings = PhoneSettings.shared
    let title: String
    let command: String
    @State private var doc: EditorDoc?
    @State private var error: String?
    @State private var empty = false

    static let view = ViewSettings(wrapMode: 0, lineNumbers: false, smartWrapCommaThreshold: 0,
                                   compressKwargs: false, indentSize: 4)

    var body: some View {
        Group {
            if let doc {
                CodeGrid(doc: doc, view: Self.view, line: 0, jumpTo: nil, family: settings.codeFont,
                         palette: EditorCore.shared.paletteVersion, bg: EditorCore.shared.editorBg)
                    .ignoresSafeArea(edges: .bottom)
            } else if empty {
                Text("No differences.").foregroundStyle(.secondary)
            } else if let error {
                Text(error).foregroundStyle(.red).padding()
            } else {
                ProgressView()
            }
        }
        .linkBanner(connection)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        guard let ssh = connection.ssh else { return }
        do {
            let (out, _) = try await ssh.output(command, limit: 8 << 20)
            let text = String(decoding: out, as: UTF8.self)
            if text.isEmpty { empty = true; return }
            doc = await Task.detached(priority: .userInitiated) {
                let d = EditorDoc(text: text, path: "changes.diff")
                d.noSpelling()
                return d
            }.value
        } catch {
            if connection.link == .up { self.error = error.localizedDescription }
        }
    }
}
