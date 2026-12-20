import SwiftUI

/// File ▸ New task… from the phone: a name (the branch) and what to tell
/// Claude first. The Mac makes the worktree (`new_task`, the same path as
/// its New Task dialog), runs the project's setup hook and opens the task
/// in a window of its own with Claude started on the prompt; the sheet
/// waits for that window and hands the task to `done`.
struct NewTaskSheet: View {
    @ObservedObject var conn: Connection
    let repo: RepoInfo
    let done: (ProjectInfo) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var prompt = ""
    @State private var error: String?
    /// The task being made, by its worktree's name.
    @State private var making: String?
    @FocusState private var nameFocused: Bool

    /// The worktree, its setup hook and the window take a while; a setup
    /// hook installing dependencies longer still.
    private static let patience: Duration = .seconds(180)

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("fix-login-redirect", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($nameFocused)
                        .submitLabel(.next)
                } header: {
                    Text("Name")
                } footer: {
                    Text("Names the branch and its worktree, made off \(repo.name)'s default branch.")
                }
                Section("Ask Claude") {
                    TextField("optional first message", text: $prompt, axis: .vertical)
                        .lineLimit(4...12)
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
                if let making {
                    Section {
                        HStack {
                            Text("Making \(making)…")
                            Spacer()
                            ProgressView()
                        }
                    }
                }
            }
            .disabled(making != nil)
            .navigationTitle("New Task")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") { create() }
                        .disabled(making != nil || name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .linkBanner(conn)
            .onAppear { nameFocused = true }
        }
        .interactiveDismissDisabled(making != nil)
    }

    private func create() {
        guard let remote = conn.remote else { return }
        error = nil
        Task {
            do {
                let task = try await remote.newTask(group: repo.group, name: name, prompt: prompt)
                making = task.name
                defer { making = nil }
                let deadline = ContinuousClock.now + Self.patience
                while ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(500))
                    let tasks = try await remote.tasks(group: repo.group)
                    if let t = tasks.first(where: { $0.path == task.path }), t.live {
                        done(t.project(group: repo.group))
                        return
                    }
                }
                error = "\(task.name) isn't open on the Mac yet: the worktree or its setup hook may have failed (the Mac says why)."
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// The row that opens it, at the end of a repository's task list.
struct NewTaskButton: View {
    @Binding var presented: Bool

    var body: some View {
        Button { presented = true } label: {
            Label("New Task…", systemImage: "plus")
        }
    }
}

/// Terminal ▸ New Claude pane from the phone: what to ask Claude first,
/// if anything. The Mac opens the pane (`new_terminal`); `start` gets the
/// prompt.
struct NewClaudeSheet: View {
    let start: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var prompt = ""
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("optional first message", text: $prompt, axis: .vertical)
                        .lineLimit(4...12)
                        .focused($focused)
                } header: {
                    Text("Ask Claude")
                } footer: {
                    Text("Opens a Claude pane in the project on the Mac.")
                }
            }
            .navigationTitle("New Claude")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Start") { start(prompt) } }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium, .large])
    }
}

/// A new project on the Mac: a folder made in `location` (empty: the
/// home folder), a git repository of its own unless turned off, opened in
/// TurboKod (`new_project`). `done` gets its path.
struct NewProjectSheet: View {
    @ObservedObject var conn: Connection
    @State var location: String
    let done: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var git = true
    @State private var picking = false
    @State private var working = false
    @State private var error: String?
    @FocusState private var nameFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("my-project", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($nameFocused)
                }
                Section {
                    Button { picking = true } label: {
                        HStack {
                            Text("In").foregroundStyle(.primary)
                            Spacer()
                            Text(location.isEmpty ? "Home folder" : shortPath(location))
                                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                        }
                    }
                    .tint(.primary)
                    Toggle("Git repository", isOn: $git)
                } footer: {
                    Text(git ? "Runs git init, so it opens as a project of its own and can have tasks."
                             : "Inside a git checkout, a plain folder opens as that checkout.")
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .disabled(working)
            .navigationTitle("New Project")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if working {
                        ProgressView()
                    } else {
                        Button("Create") { create() }
                            .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            .linkBanner(conn)
            .onAppear { nameFocused = true }
        }
        .sheet(isPresented: $picking) {
            FolderPicker(conn: conn, action: "Choose") { dir in
                picking = false
                location = dir
            }
        }
        .interactiveDismissDisabled(working)
    }

    private func shortPath(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count > 3 && parts[1] == "Users" ? "~/" + parts[3...].joined(separator: "/") : path
    }

    private func create() {
        guard let remote = conn.remote else { return }
        working = true
        error = nil
        Task {
            defer { working = false }
            do {
                done(try await remote.newProject(dir: location, name: name, git: git))
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
