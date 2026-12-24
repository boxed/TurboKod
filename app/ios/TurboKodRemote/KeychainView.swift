import LocalAuthentication
import Security
import SwiftUI

/// Shown while the Mac's login keychain is locked (macOS can lock it with
/// the screen): Claude and `git push` in the Mac's terminals can't reach
/// their keys then. Unlocking has the Mac app unlock it
/// (`unlock_keychain`) with the Mac password: typed, or the one kept on
/// the phone behind Face ID (`MacPasswords`) after a first unlock.
struct KeychainSection: View {
    @ObservedObject var connection: Connection
    /// The screen's refresh keeps it (`RemoteClient.keychain`).
    @Binding var state: KeychainState?
    @State private var unlocking = false
    @State private var saved = false
    @State private var working = false
    @Environment(\.tappedProject) private var tapped
    /// Why the sheet opened on its own: the saved password didn't work.
    @State private var note: String?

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
                if saved {
                    Button(action: unlockWithSaved) {
                        HStack {
                            Label("Unlock with \(MacPasswords.biometryName)", systemImage: MacPasswords.biometryIcon)
                            Spacer()
                            if working { ProgressView() }
                        }
                    }
                    .disabled(working)
                    Button("Use Password…") { note = nil; unlocking = true }
                        .disabled(working)
                } else {
                    Button { note = nil; unlocking = true } label: {
                        Label("Unlock Keychain…", systemImage: "lock.open")
                    }
                }
            }
            .task(id: state) { saved = MacPasswords.has(connection.host.id) }
            .onChange(of: unlocking) { tapped?.waiting = nil }
            .sheet(isPresented: $unlocking, onDismiss: { saved = MacPasswords.has(connection.host.id) }) {
                UnlockKeychainSheet(connection: connection, note: note) { self.state = $0 }
            }
        }
    }

    /// Face ID, then the saved password to the Mac; the sheet asks when
    /// that doesn't do it.
    private func unlockWithSaved() {
        guard connection.remote != nil else { return }
        working = true
        Task {
            defer { working = false }
            switch await unlockWithSavedPassword(connection) {
            case .unlocked(let s):
                state = s
            case .cancelled:
                // Or the Face ID set changed: then it's gone.
                saved = MacPasswords.has(connection.host.id)
            case .wrongPassword:
                saved = false
                note = SavedUnlock.forgotten
                unlocking = true
            case .failed(let why):
                note = why
                unlocking = true
            }
        }
    }
}

/// How unlocking with the password kept on the phone went.
enum SavedUnlock {
    case unlocked(KeychainState)
    /// Face ID cancelled or failed, or nothing kept.
    case cancelled
    /// The Mac turned it down (changed since): it's forgotten.
    case wrongPassword
    case failed(String)

    static let forgotten = "The saved password didn't work: it's forgotten. Enter the current one."
}

/// Face ID, then the password kept for `connection`'s Mac sent to it. A password
/// the Mac turns down is forgotten.
@MainActor
func unlockWithSavedPassword(_ connection: Connection) async -> SavedUnlock {
    guard let remote = connection.remote else { return .failed("Not connected to \(connection.host.name).") }
    guard let password = await MacPasswords.read(connection.host.id) else { return .cancelled }
    do {
        let state = try await remote.unlockKeychain(password: password)
        NotificationRoute.clearKeychainAlerts()
        return .unlocked(state)
    } catch RemoteError.answer("wrong password") {
        MacPasswords.forget(connection.host.id)
        return .wrongPassword
    } catch {
        return .failed(error.localizedDescription)
    }
}

/// A Mac's keychain to unlock, from its "keychain locked" push (`ClaudePush`
/// on the Mac): `host` is the Mac's `gethostname`.
struct KeychainRequest: Identifiable {
    let id = UUID()
    var host: String
}

/// What tapping the "keychain locked" push opens, over wherever the app
/// was: connects to that Mac and unlocks with Face ID when a password is
/// kept for it, else asks for the password.
struct KeychainUnlockScreen: View {
    let request: KeychainRequest
    @EnvironmentObject private var store: HostStore
    @Environment(\.dismiss) private var dismiss

    private enum Step {
        case working(String)
        case asking(Connection, note: String?)
        case done(String)
        case failed(String)
    }
    @State private var step = Step.working("Connecting…")

    var body: some View {
        if case .asking(let connection, let note) = step {
            UnlockKeychainSheet(connection: connection, note: note) { _ in }
        } else {
            NavigationStack {
                Group {
                    switch step {
                    case .working(let what):
                        ProgressView(what)
                    case .done(let what):
                        ContentUnavailableView(what, systemImage: "lock.open.fill")
                    case .failed(let why):
                        ContentUnavailableView("Can't unlock the keychain", systemImage: "exclamationmark.triangle",
                                               description: Text(why))
                    case .asking:
                        EmptyView()
                    }
                }
                .navigationTitle("Unlock Keychain")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                }
            }
            .presentationDetents([.medium])
            .task { await run() }
        }
    }

    private func run() async {
        let connection: Connection
        switch await Handoff.connect(to: request.host, hosts: store.hosts) {
        case .failure(let why):
            step = .failed(why.message)
            return
        case .success(let c):
            connection = c
        }
        guard let remote = connection.remote, let state = try? await remote.keychain(), state.known else {
            step = .failed("\(connection.host.name) didn't say whether its keychain is locked.")
            return
        }
        guard state.locked else {
            NotificationRoute.clearKeychainAlerts()
            await finish("Already unlocked")
            return
        }
        guard MacPasswords.has(connection.host.id) else {
            step = .asking(connection, note: nil)
            return
        }
        step = .working("Unlocking…")
        switch await unlockWithSavedPassword(connection) {
        case .unlocked:
            await finish("Unlocked")
        case .cancelled:
            step = .asking(connection, note: nil)
        case .wrongPassword:
            step = .asking(connection, note: SavedUnlock.forgotten)
        case .failed(let why):
            step = .asking(connection, note: why)
        }
    }

    /// Say so for a moment, then go.
    private func finish(_ what: String) async {
        step = .done(what)
        try? await Task.sleep(for: .seconds(1))
        dismiss()
    }
}

struct UnlockKeychainSheet: View {
    @ObservedObject var connection: Connection
    var note: String?
    let unlocked: (KeychainState) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var remember = MacPasswords.biometryAvailable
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
                if MacPasswords.biometryAvailable {
                    Section {
                        Toggle("Remember with \(MacPasswords.biometryName)", isOn: $remember)
                    } footer: {
                        Text("Kept in this iPhone's keychain, for this Mac only, readable only after \(MacPasswords.biometryName). Not synced or backed up.")
                    }
                }
                if let message = error ?? note {
                    Section { Text(message).foregroundStyle(.red) }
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
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(working)
    }

    private func unlock() {
        guard let remote = connection.remote, !password.isEmpty else { return }
        working = true
        error = nil
        Task {
            defer { working = false }
            do {
                let state = try await remote.unlockKeychain(password: password)
                // Only a password the Mac took is kept.
                if remember {
                    if !MacPasswords.save(password, for: connection.host.id) {
                        error = "Unlocked, but the password couldn't be saved on this iPhone."
                    }
                } else {
                    MacPasswords.forget(connection.host.id)
                }
                password = ""
                NotificationRoute.clearKeychainAlerts()
                unlocked(state)
                if error == nil { dismiss() }
            } catch {
                password = ""
                self.error = error.localizedDescription
                focused = true
            }
        }
    }
}

/// Mac login passwords kept on the phone, one per Mac (by host id), in
/// the iOS keychain: this device only, never synced or backed up, and
/// only while a passcode is set; reading one takes Face ID (Touch ID) of
/// the faces enrolled now, so re-enrolling makes it unreadable.
/// `biometric: false` (the tests: the simulator has no passcode) drops
/// the Face ID and passcode requirement.
enum MacPasswords {
    static let service = "net.kodare.turbokod.mac-password"

    static var biometryAvailable: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    static var biometryName: String {
        let c = LAContext()
        _ = c.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return c.biometryType == .touchID ? "Touch ID" : "Face ID"
    }

    static var biometryIcon: String {
        biometryName == "Touch ID" ? "touchid" : "faceid"
    }

    private static func query(_ host: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: host.uuidString]
    }

    /// Keep `password` for `host`, replacing what was kept.
    @discardableResult
    static func save(_ password: String, for host: UUID, biometric: Bool = true) -> Bool {
        forget(host)
        var q = query(host)
        q[kSecValueData as String] = Data(password.utf8)
        if biometric {
            guard let access = SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .biometryCurrentSet, nil
            ) else { return false }
            q[kSecAttrAccessControl as String] = access
        } else {
            q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        }
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    /// Whether one is kept for `host`, without asking for Face ID.
    static func has(_ host: UUID) -> Bool {
        let context = LAContext()
        context.interactionNotAllowed = true
        var q = query(host)
        q[kSecUseAuthenticationContext as String] = context
        q[kSecReturnAttributes as String] = true
        let status = SecItemCopyMatching(q as CFDictionary, nil)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    /// The password kept for `host`, after Face ID; nil when there's none,
    /// or Face ID was cancelled or failed.
    static func read(_ host: UUID) async -> String? {
        await Task.detached {
            let context = LAContext()
            context.localizedReason = "Unlock the Mac's keychain"
            var q = query(host)
            q[kSecUseAuthenticationContext as String] = context
            q[kSecReturnData as String] = true
            var out: CFTypeRef?
            guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
                  let data = out as? Data else { return nil }
            return String(decoding: data, as: UTF8.self)
        }.value
    }

    static func forget(_ host: UUID) {
        SecItemDelete(query(host) as CFDictionary)
    }
}
