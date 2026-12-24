import ActivityKit
import SwiftUI
import WidgetKit

/// The phone app's widgets: the Live Activity of Claude sessions waiting
/// (`ClaudeAttributes`, in the app's ClaudeActivity.swift), and the open
/// projects with their bells and where Claude is working or needs the
/// user (the app's ProjectsWidget.swift).
@main
struct TurboKodWidgets: WidgetBundle {
    var body: some Widget {
        ProjectsWidget()
        ClaudeLiveActivity()
    }
}

struct ProjectsEntry: TimelineEntry {
    var date: Date
    var macs: [WidgetMac]
}

/// What the app last kept: it reloads the widget when that changes.
struct ProjectsProvider: TimelineProvider {
    func placeholder(in context: Context) -> ProjectsEntry { Self.example }

    func getSnapshot(in context: Context, completion: @escaping (ProjectsEntry) -> Void) {
        let macs = WidgetStore.load()
        completion(macs.isEmpty && context.isPreview ? Self.example : ProjectsEntry(date: Date(), macs: macs))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ProjectsEntry>) -> Void) {
        let macs = WidgetStore.load()
        var entries = [ProjectsEntry(date: Date(), macs: macs)]
        // A day on, the time it's from becomes a date.
        if let stale = macs.map(\.updated).min()?.addingTimeInterval(24 * 60 * 60), stale > Date() {
            entries.append(ProjectsEntry(date: stale, macs: macs))
        }
        completion(Timeline(entries: entries, policy: .never))
    }

    /// For the widget gallery.
    private static let example = ProjectsEntry(date: Date(), macs: [WidgetMac(
        host: UUID(), hostname: "", name: "Mac",
        projects: ["turbokod", "website", "notes"].map {
            WidgetProject(root: "/" + $0, group: "/" + $0, bell: $0 == "website", working: $0 == "turbokod",
                          blocked: $0 == "website")
        }, updated: Date())])
}

struct ProjectsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetStore.kind, provider: ProjectsProvider()) { entry in
            ProjectsEntryView(entry: entry)
        }
        .configurationDisplayName("Projects")
        .description("The projects open on your Mac, and where Claude needs you, has finished or is working.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

private struct ProjectsEntryView: View {
    let entry: ProjectsEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        ProjectsWidgetView(macs: entry.macs, family: family, date: entry.date)
            .widgetURL(ProjectsWidgetView.tapURL(entry.macs))
            .containerBackground(Color(red: 0, green: 0, blue: 0.667), for: .widget)
    }
}

struct ClaudeLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ClaudeAttributes.self) { context in
            ClaudeActivityView(state: context.state)
                .activityBackgroundTint(Color.black.opacity(0.75))
                .activitySystemActionForegroundColor(.yellow)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Text(">_").font(.system(.headline, design: .monospaced).bold()).foregroundStyle(.yellow)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text("\(context.state.waiting)").font(.headline)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading) {
                        ForEach(context.state.sessions, id: \.self) { s in
                            Text(s.label).font(.system(.caption, design: .monospaced)).lineLimit(1)
                        }
                    }
                }
            } compactLeading: {
                Text(">_").font(.system(.caption, design: .monospaced).bold()).foregroundStyle(.yellow)
            } compactTrailing: {
                Text("\(context.state.waiting)")
            } minimal: {
                Text("\(context.state.waiting)").foregroundStyle(.yellow)
            }
        }
    }
}
