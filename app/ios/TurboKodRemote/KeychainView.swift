import SwiftUI

/// Shown while the Mac's login keychain is locked (macOS can lock it with
/// the screen): Claude and `git push` in the Mac's terminals can't reach
/// their keys then. Unlock asks for the Mac password and has the Mac app
/// unlock it (`unlock_keychain`); the password isn't kept anywhere.
struct KeychainSection: View {
    @ObservedObject var conn: Connection
    /// The screen's refresh keeps it (`RemoteClient.keychain`).
    @Binding var state: KeychainState?
    @State private var unlocking = false

    var body: some View {
        if let state, state.locked {
            Section {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "lock.fill").foregroundStyle(.orange).font(.title3)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("The Mac's keychain is locked").font(.headline)
                        Text("Claude and git push in its terminals can't get at their keys.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Button { unlocking = true } label: {
                    Label("Unlock Keychain…", systemImage: "lock.open")
                }
            }
            .sheet(isPresented: $unlocking) {
                UnlockKeychainSheet(conn: conn) { self.state = $0 }
            }
        }
    }
}

struct UnlockKeychainSheet: View {
    @ObservedObject var conn: Connection
    let unlocked: (KeychainState) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var working = false
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .focused($focused)
                        .submitLabel(.go)
                        .onSubmit(unlock)
                } header: {
                    Text("Mac login password")
                } footer: {
                    Text("Sent over SSH to TurboKod on the Mac, which unlocks the login keychain with it and forgets it.")
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .disabled(working)
            .navigationTitle("Unlock Keychain")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if working {
                        ProgressView()
                    } else {
                        Button("Unlock", action: unlock).disabled(password.isEmpty)
                    }
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium])
        .interactiveDismissDisabled(working)
    }

    private func unlock() {
        guard let remote = conn.remote, !password.isEmpty else { return }
        working = true
        error = nil
        Task {
            defer { working = false }
            do {
                let state = try await remote.unlockKeychain(password: password)
                password = ""
                unlocked(state)
                dismiss()
            } catch {
                password = ""
                self.error = error.localizedDescription
                focused = true
            }
        }
    }
}
