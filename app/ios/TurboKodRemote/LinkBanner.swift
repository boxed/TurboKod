import SwiftUI

/// In a list whose content the Mac hasn't sent yet. A list says it's empty
/// only once the Mac has said so.
struct LoadingRow: View {
    @ObservedObject var connection: Connection

    var body: some View {
        if case .down = connection.link {
            Text("Not loaded: there's no connection.").foregroundStyle(.secondary)
        } else {
            HStack(spacing: 8) {
                ProgressView()
                Text("Loading…").foregroundStyle(.secondary)
            }
        }
    }
}

/// What happened to the link to the Mac, on top of every screen under it:
/// the countdown to each reconnect attempt, then, once they're spent, why
/// and a button to try again (`Connection.Link`).
struct LinkBanner: View {
    @ObservedObject var connection: Connection

    var body: some View {
        switch connection.link {
        case .up:
            EmptyView()
        case .retrying(let attempt, let wait, let reason):
            row(color: .orange) {
                Text("Connection lost: \(reason)")
                Text(wait > 0
                     ? "Reconnecting in \(wait) s (attempt \(attempt) of \(connection.backoff.count))"
                     : "Reconnecting… (attempt \(attempt) of \(connection.backoff.count))")
                    .monospacedDigit()
            } trailing: {
                if wait == 0 { ProgressView() }
            }
        case .down(let reason):
            row(color: .red) {
                Text("Disconnected")
                Text(reason)
            } trailing: {
                Button("Reconnect") { connection.reconnect() }
                    .buttonStyle(.borderedProminent)
                    .tint(.white.opacity(0.25))
            }
        }
    }

    private func row<L: View, T: View>(color: Color, @ViewBuilder lines: () -> L,
                                       @ViewBuilder trailing: () -> T) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) { lines() }
                .font(.footnote)
                .frame(maxWidth: .infinity, alignment: .leading)
            trailing()
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(color)
    }
}

extension View {
    /// The link's state on top of this screen (`LinkBanner`).
    func linkBanner(_ connection: Connection) -> some View {
        safeAreaInset(edge: .top, spacing: 0) { LinkBanner(connection: connection) }
    }
}
