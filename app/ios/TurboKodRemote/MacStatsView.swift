import SwiftUI

// How busy the Mac is (`stats`, docs/remote.md): a row at the top of its
// project list, and a screen with the details.

/// The row in a Mac's project list: CPU, the startup disk's free space and
/// the plan's limits at a glance. Its screen refreshes on its own; the row
/// goes with the list's refresh.
struct MacStatsSection: View {
    @ObservedObject var connection: Connection
    /// The list's refresh keeps it; nil from an older Mac app.
    var stats: MacStats?

    var body: some View {
        if let stats {
            Section {
                NavigationLink { MacStatsView(connection: connection, first: stats) } label: {
                    MacStatsSummary(stats: stats)
                }
            }
        }
    }
}

private struct MacStatsSummary: View {
    var stats: MacStats

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            HStack(spacing: 14) {
                Label(stats.cpu.map { percent($0 / 100) } ?? "–", systemImage: "cpu")
                    .foregroundStyle(figureColor((stats.cpu ?? 0) / 100))
                if let disk = stats.startupDisk {
                    Label(bytes(disk.free), systemImage: "internaldrive")
                        .foregroundStyle(figureColor(disk.used))
                }
                if let limits = stats.claude?.limits, !limits.isEmpty {
                    let shown = limits.filter { $0.kind == "five_hour" || $0.kind == "seven_day" }
                    let most = (shown.isEmpty ? limits : shown).map { $0.used(context.date) }
                    Label(most.map(percent).joined(separator: " · "), systemImage: "gauge.with.needle")
                        .foregroundStyle(figureColor(most.max() ?? 0))
                }
            }
            .font(.subheadline.monospacedDigit())
            .labelStyle(CompactLabel())
            .lineLimit(1)
            .minimumScaleFactor(0.7)
        }
    }
}

private struct CompactLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.font(.caption)
            configuration.title
        }
    }
}

/// The details: the CPU and the busiest processes, every volume, and the
/// plan's limits with when they reset.
struct MacStatsView: View {
    @ObservedObject var connection: Connection
    @State private var stats: MacStats
    @State private var error: String?

    init(connection: Connection, first: MacStats) {
        self.connection = connection
        _stats = State(initialValue: first)
    }

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            cpuSection
            if let top = stats.top, !top.isEmpty {
                Section {
                    ForEach(top) { process in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(process.name).lineLimit(1)
                                Text("\(process.user) · pid \(String(process.pid))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(String(format: "%.0f%%", process.cpu)).monospacedDigit()
                        }
                    }
                } header: {
                    Text("Busiest processes")
                } footer: {
                    Text("Of one core, averaged over the last minute or so, as Activity Monitor shows them.")
                }
            }
            if let disks = stats.disks, !disks.isEmpty {
                Section("Disks") {
                    ForEach(disks) { disk in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(disk.name)
                                Spacer()
                                Text("\(bytes(disk.free)) free of \(bytes(disk.total))")
                                    .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                            }
                            ProgressView(value: disk.used).tint(barColor(disk.used))
                        }
                    }
                }
            }
            claudeSection
        }
        .navigationTitle("Mac")
        .refreshable { await load() }
        .task {
            while !Task.isCancelled {
                await load()
                // The first answer after a while comes before the sampler's first sample.
                try? await Task.sleep(for: .milliseconds(stats.cpu == nil ? 600 : 2000))
            }
        }
    }

    @ViewBuilder private var cpuSection: some View {
        Section("CPU") {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(stats.cpu.map { percent($0 / 100) } ?? "–")
                        .font(.largeTitle.monospacedDigit().weight(.semibold))
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        if let cores = stats.cores { Text("\(cores) cores") }
                        if let load = stats.load, load.count == 3 {
                            Text("load " + load.map { String(format: "%.2f", $0) }.joined(separator: "  "))
                        }
                    }
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                ProgressView(value: min(max((stats.cpu ?? 0) / 100, 0), 1)).tint(barColor((stats.cpu ?? 0) / 100))
            }
        }
    }

    @ViewBuilder private var claudeSection: some View {
        Section {
            if let claude = stats.claude, !claude.limits.isEmpty {
                ForEach(claude.limits, id: \.self) { limit in
                    // Its own timeline: around a ForEach, one makes the rows one row.
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        LimitRow(limit: limit, now: context.date)
                    }
                }
            } else {
                Text("Not known yet.").foregroundStyle(.secondary)
            }
        } header: {
            Text("Claude plan usage")
        } footer: {
            if let claude = stats.claude {
                let at = Date(timeIntervalSince1970: TimeInterval(claude.at))
                Text("As of the last response in a Claude chat on the Mac, \(at.formatted(.relative(presentation: .named))).")
            } else {
                Text("The limits come with each response in TurboKod's Claude chats (File ▸ New Claude chat), not Claude in a terminal.")
            }
        }
    }

    private func load() async {
        guard let remote = connection.remote else { return }
        do {
            stats = try await remote.stats()
            error = nil
        } catch {
            if connection.link == .up { self.error = error.localizedDescription }
        }
    }
}

private struct LimitRow: View {
    var limit: ClaudeLimit
    var now: Date

    var body: some View {
        let used = limit.used(now)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(limit.label)
                Spacer()
                Text(percent(used)).monospacedDigit()
                    .foregroundStyle(limit.status == "rejected" && !limit.hasReset(now) ? .red : .primary)
            }
            ProgressView(value: used).tint(barColor(used))
            if let resets = limit.resets {
                Group {
                    if limit.hasReset(now) {
                        Text("Reset since it was reported")
                    } else if resets.timeIntervalSince(now) < 24 * 3600 {
                        Text("Resets in \(resets, style: .relative)")
                    } else {
                        Text("Resets \(resets.formatted(.dateTime.weekday(.wide).hour().minute()))")
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private func percent(_ fraction: Double) -> String {
    "\(Int((fraction * 100).rounded()))%"
}

private func bytes(_ count: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
}

/// A bar: green while there's room, orange, then red near the end.
private func barColor(_ fraction: Double) -> Color {
    fraction >= 0.9 ? .red : fraction >= 0.75 ? .orange : .green
}

/// A figure in text: plain until it nears the end.
private func figureColor(_ fraction: Double) -> Color {
    fraction >= 0.75 ? barColor(fraction) : .primary
}
