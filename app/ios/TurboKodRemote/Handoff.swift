import SwiftUI

/// Handoff with the Mac app, both ways: one activity type (the Mac's
/// `Handoff` enum in TurboKod.swift has the same), with `file` (absolute,
/// on the Mac), `line` (1-based) and `host`, the Mac's `gethostname`.
/// Both apps have to be signed by the same team.
enum Handoff {
    static let type = "net.kodare.turbokod.file"

    /// Which saved Mac a Handoff from `name` (its `gethostname`) came from:
    /// one connected that said so in `hello`, else one saved by that name
    /// (`.local` or not), else the only one.
    static func mac(named name: String, hosts: [MacHost], helloHostnames: [UUID: String]) -> MacHost? {
        func bare(_ s: String) -> String {
            var s = s.lowercased()
            if s.hasSuffix(".") { s.removeLast() }
            if s.hasSuffix(".local") { s.removeLast(6) }
            return s
        }
        if let h = hosts.first(where: { helloHostnames[$0.id].map(bare) == bare(name) }) { return h }
        if let h = hosts.first(where: { bare($0.hostname) == bare(name) }) { return h }
        return hosts.count == 1 ? hosts[0] : nil
    }

    /// The open project holding `file`: the innermost.
    static func project(of file: String, in roots: [String]) -> String? {
        roots.filter { file == $0 || file.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
            .max { $0.count < $1.count }
    }
}

/// The file the code view shows, offered to the Mac, its line kept up to
/// date as the view scrolls.
final class HandoffOffer {
    private var activity: NSUserActivity?
    private var file = ""

    func show(file: String, line: Int, host: String) {
        if file != self.file || activity == nil {
            activity?.invalidate()
            let a = NSUserActivity(activityType: Handoff.type)
            a.title = (file as NSString).lastPathComponent
            a.isEligibleForHandoff = true
            a.addUserInfoEntries(from: ["file": file, "line": line + 1, "host": host])
            a.becomeCurrent()
            activity = a
            self.file = file
        }
    }

    /// The line at the golden-ratio line of the view (0-based).
    func line(_ line: Int) {
        guard let activity else { return }
        activity.addUserInfoEntries(from: ["line": line + 1])
        activity.needsSave = true
    }

    func stop() {
        activity?.invalidate()
        activity = nil
        file = ""
    }
}

/// A file handed off from a Mac.
struct HandoffRequest: Identifiable {
    let id = UUID()
    var file: String
    var line: Int
    var host: String

    init?(_ a: NSUserActivity) {
        guard a.activityType == Handoff.type, let file = a.userInfo?["file"] as? String else { return nil }
        self.file = file
        line = a.userInfo?["line"] as? Int ?? 1
        host = a.userInfo?["host"] as? String ?? ""
    }
}

/// The Mac's file, at its line: connects to the Mac it came from and shows
/// it in the code view, in a sheet over wherever the app was.
struct HandoffScreen: View {
    let request: HandoffRequest
    @EnvironmentObject private var store: HostStore
    @Environment(\.dismiss) private var dismiss
    @State private var target: (connection: Connection, project: String)?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Group {
                if let target {
                    CodeScreen(connection: target.connection, project: target.project, path: request.file,
                               row: max(request.line - 1, 0))
                } else if let error {
                    ContentUnavailableView("Can't open \((request.file as NSString).lastPathComponent)",
                                           systemImage: "exclamationmark.triangle", description: Text(error))
                } else {
                    ProgressView("Connecting…")
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
        }
        .task { await open() }
    }

    private func open() async {
        switch await Handoff.connect(to: request.host, hosts: store.hosts) {
        case .failure(let why):
            error = why.message
        case .success(let connection):
            guard let remote = connection.remote,
                  let roots = try? await remote.projects().map(\.root),
                  let project = Handoff.project(of: request.file, in: roots)
            else {
                error = "It isn't in a project open on \(connection.host.name)."
                return
            }
            target = (connection, project)
        }
    }
}

/// Why a Mac couldn't be reached.
struct MacUnreachable: Error {
    var message: String
}

extension Handoff {
    /// Connect to the saved Mac named `name` (its `gethostname`, as a
    /// Handoff or a push says it; see `mac(named:)`): the connection once
    /// it's ready, or why it isn't, after 15 s at most.
    @MainActor
    static func connect(to name: String, hosts: [MacHost]) async -> Result<Connection, MacUnreachable> {
        var helloHostnames: [UUID: String] = [:]
        for c in Connections.shared.live(among: hosts) { helloHostnames[c.host.id] = c.hello?.hostname }
        guard let host = mac(named: name, hosts: hosts, helloHostnames: helloHostnames) else {
            return .failure(MacUnreachable(message: "None of the Macs on this phone is \(name)."))
        }
        return await connect(to: host)
    }

    @MainActor
    static func connect(to host: MacHost) async -> Result<Connection, MacUnreachable> {
        let connection = Connections.shared.connection(for: host)
        await connection.start()
        for _ in 0..<150 {
            switch connection.state {
            case .ready:
                return .success(connection)
            case .failed(let why):
                return .failure(MacUnreachable(message: why))
            case .trust:
                return .failure(MacUnreachable(message: "Connect to \(host.name) from the app first, to trust its key."))
            case .connecting:
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        return .failure(MacUnreachable(message: "\(host.name) didn't answer."))
    }
}
