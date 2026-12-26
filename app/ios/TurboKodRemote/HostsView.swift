import SwiftUI

struct HostsView: View {
    @EnvironmentObject var store: HostStore
    @State private var editing: MacHost?
    @State private var showKey = false
    /// The Macs connected, for "Needs you".
    @State private var live: [UUID] = []
    @State private var showSettings = false
    @StateObject private var inbox = Inbox()

    var body: some View {
        let conns = Connections.shared.live(among: store.hosts)
        return List {
            // What Claude needs, on every Mac this phone is connected to.
            if !live.isEmpty {
                InboxSection(inbox: inbox, conns: conns, showHost: store.hosts.count > 1)
            }
            if store.hosts.isEmpty {
                Text("Add your Mac: its name or address, and your user on it. The Mac needs Remote Login on (System Settings ▸ General ▸ Sharing), TurboKod running, and this phone's key in ~/.ssh/authorized_keys.")
                    .foregroundStyle(.secondary)
            }
            ForEach(store.hosts) { host in
                NavigationLink(value: host) {
                    VStack(alignment: .leading) {
                        Text(host.displayName)
                        Text("\(host.user)@\(host.hostname)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .swipeActions {
                    Button("Delete", role: .destructive) {
                        store.hosts.removeAll { $0.id == host.id }
                    }
                    Button("Edit") { editing = host }
                }
            }
        }
        .inbox(inbox, conns)
        .navigationTitle("TurboKod")
        .navigationDestination(for: MacHost.self) { ConnectionView(host: $0) }
        .task { Connections.shared.connectKnown(store.hosts) }
        // Which Macs are up isn't observed: look again while on screen.
        .task { await poll(every: 2) { live = Connections.shared.live(among: store.hosts).map(\.host.id) } }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { showKey = true } label: { Label("This phone's key", systemImage: "key") }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { editing = MacHost(name: "", hostname: "", user: "") } label: {
                    Label("Add Mac", systemImage: "plus")
                }
            }
        }
        .sheet(item: $editing) { host in
            NavigationStack { HostEditView(host: host) }
        }
        .sheet(isPresented: $showKey) {
            NavigationStack { KeyView() }
        }
        .sheet(isPresented: $showSettings) {
            NavigationStack { SettingsView() }
        }
    }
}

struct HostEditView: View {
    @EnvironmentObject var store: HostStore
    @Environment(\.dismiss) private var dismiss
    @State var host: MacHost

    var body: some View {
        Form {
            TextField("Name", text: $host.name)
            TextField("Host name or address", text: $host.hostname)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .keyboardType(.URL)
            TextField("User", text: $host.user)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            TextField("Port", value: $host.port, format: .number.grouping(.never))
                .keyboardType(.numberPad)
        }
        .navigationTitle(host.hostname.isEmpty ? "Add Mac" : host.hostname)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    if let index = store.hosts.firstIndex(where: { $0.id == host.id }) {
                        store.hosts[index] = host
                    } else {
                        store.hosts.append(host)
                    }
                    dismiss()
                }
                .disabled(host.hostname.isEmpty || host.user.isEmpty)
            }
        }
    }
}

struct KeyView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var line = ""

    var body: some View {
        Form {
            Section {
                Text(line).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
            } footer: {
                Text("Append this line to ~/.ssh/authorized_keys on the Mac. The private key stays in this phone's Secure Enclave and can't be copied.")
            }
            Section {
                Button("Copy") { UIPasteboard.general.string = line }
                ShareLink(item: line)
            }
        }
        .navigationTitle("This phone's key")
        .toolbar { Button("Done") { dismiss() } }
        .task { line = Identity.publicKeyLine() }
    }
}

/// A connected Mac: its open projects.
struct ConnectionView: View {
    @ObservedObject private var connection: Connection

    init(host: MacHost) { connection = Connections.shared.connection(for: host) }

    var body: some View {
        Group {
            switch connection.state {
            case .connecting:
                ProgressView("Connecting to \(connection.host.hostname)…")
            case .trust(let key):
                VStack(spacing: 16) {
                    Text("First connection to \(connection.host.hostname)").font(.headline)
                    Text("Its host key is\n\(KnownHosts.fingerprint(key))")
                        .font(.system(.footnote, design: .monospaced)).multilineTextAlignment(.center)
                    Text("Compare with `ssh-keygen -lf /etc/ssh/ssh_host_ecdsa_key.pub` (or the ed25519 one) on the Mac.")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("Trust and connect") { Task { await connection.trust(key) } }
                        .buttonStyle(.borderedProminent)
                }
                .padding()
            case .failed(let message):
                VStack(spacing: 16) {
                    Text(message).multilineTextAlignment(.center)
                    Button("Retry") { Task { await connection.connect() } }
                }
                .padding()
            case .ready:
                ProjectsView(connection: connection)
            }
        }
        .navigationTitle(connection.host.displayName)
        // Here, not on the project list: the list is replaced when the
        // connection fails, and a pushed project must keep its destination.
        .navigationDestination(for: ProjectInfo.self) {
            ProjectView(connection: connection, project: $0).modifier(EndsWait(screen: $0))
        }
        .navigationDestination(for: RepoInfo.self) {
            RepoView(connection: connection, repo: $0).modifier(EndsWait(screen: $0))
        }
        .navigationDestination(for: ChatInfo.self) { ChatScreen(connection: connection, chat: $0) }
        .navigationDestination(for: TerminalInfo.self) { TerminalPage(connection: connection, terminal: $0) }
        .task { await connection.start() }
        // No disconnect on disappear: pushing a project hides this view too.
        // The connection stays: `Connections` keeps it for the app's life.
    }
}
