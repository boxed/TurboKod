import ActivityKit
import SwiftUI

/// The Live Activity of Claude sessions waiting on a Mac: started, updated
/// and ended by the Mac app over APNs (`ClaudePush` in app/swift), whose
/// JSON this decodes, and drawn by the widget extension (TurboKodWidget),
/// which compiles this file too.
struct ClaudeAttributes: ActivityAttributes {
    struct Entry: Codable, Hashable {
        var name: String
        var project: String

        /// The name, and its project when that's another name.
        var label: String { name == project || project.isEmpty ? name : "\(name) · \(project)" }
    }

    struct ContentState: Codable, Hashable {
        /// How many sessions wait.
        var waiting: Int
        /// The first few of them.
        var sessions: [Entry]
        var mac: String
    }

    var mac: String
}

/// The lock screen's view of it.
struct ClaudeActivityView: View {
    let state: ClaudeAttributes.ContentState

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color(red: 0, green: 0, blue: 0.667))
                Text(">_").font(.system(.headline, design: .monospaced).bold()).foregroundStyle(.yellow)
            }
            .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(state.waiting == 1 ? "Claude needs you" : "\(state.waiting) Claude sessions need you")
                    .font(.headline)
                ForEach(state.sessions, id: \.self) { s in
                    Text(s.label)
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if state.waiting > state.sessions.count {
                    Text("and \(state.waiting - state.sessions.count) more").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            Text(state.mac).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(14)
    }
}
