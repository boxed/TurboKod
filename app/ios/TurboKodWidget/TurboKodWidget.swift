import ActivityKit
import SwiftUI
import WidgetKit

/// The phone app's widgets: the Live Activity of Claude sessions waiting
/// (`ClaudeAttributes`, in the app's ClaudeActivity.swift).
@main
struct TurboKodWidgets: WidgetBundle {
    var body: some Widget {
        ClaudeLiveActivity()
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
