import SwiftUI
import WidgetKit
import ActivityKit
import HappyClawKit
import HappyClawCore

struct StatusEntry: TimelineEntry {
    let date: Date
    let snapshot: HCSystemSnapshot?
}
struct StatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> StatusEntry { StatusEntry(date: Date(), snapshot: HCSystemSnapshot(running: 2, pending: 1)) }
    func getSnapshot(in context: Context, completion: @escaping (StatusEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : read())
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<StatusEntry>) -> Void) {
        completion(Timeline(entries: [read()], policy: .after(Date().addingTimeInterval(900))))
    }
    private func read() -> StatusEntry {
        do { return StatusEntry(date: Date(), snapshot: try HCSystemSnapshotStore.configured()?.read()) }
        catch { return StatusEntry(date: Date(), snapshot: nil) }
    }
}
struct StatusWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: StatusEntry
    var body: some View {
        Group {
            if let snapshot = entry.snapshot {
                if family == .accessoryCircular {
                    Gauge(value: Double(snapshot.pending), in: 0...Double(max(1, snapshot.pending))) {
                        Image(systemName: "tray")
                    } currentValueLabel: { Text("\(snapshot.pending)") }
                        .widgetURL(HCSystemRoute.pending.url)
                } else if family == .accessoryInline {
                    Text("运行 \(snapshot.running) · 待处理 \(snapshot.pending)").widgetURL(HCSystemRoute.pending.url)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Link(destination: HCSystemRoute.pending.url) {
                            Label("运行 \(snapshot.running) · 待处理 \(snapshot.pending)", systemImage: "tray")
                                .font(.headline)
                        }
                        if family != .accessoryRectangular {
                            ForEach(snapshot.recent.prefix(family == .systemSmall ? 1 : 3)) { recent in
                                Link(destination: HCSystemRoute.session(workspace: recent.workspace, id: recent.session).url) {
                                    Text(recent.workspaceName + " · " + recent.name).lineLimit(1)
                                }.accessibilityLabel("打开会话 \(recent.name)")
                            }
                        }
                        Text(snapshot.updatedAt, style: .relative).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            } else { Text("打开 HappyClaw 更新状态").widgetURL(HCSystemRoute.pending.url) }
        }
        .containerBackground(.fill.tertiary, for: .widget)
        .widgetURL(HCSystemRoute.pending.url)
        .privacySensitive()
    }
}
struct HappyClawStatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "HappyClawStatus", provider: StatusProvider()) { StatusWidgetView(entry: $0) }
            .configurationDisplayName("HappyClaw 状态")
            .description("运行任务、待处理与最近会话。由 App 运行时更新。")
            .supportedFamilies([.systemSmall, .systemMedium, .accessoryInline, .accessoryCircular, .accessoryRectangular])
    }
}
struct HappyClawLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: HappyClawActivityAttributes.self) { context in
            VStack(alignment: .leading, spacing: 6) {
                Text(context.attributes.workspace + " · " + context.attributes.session).font(.headline)
                activityStatus(context)
                if context.state.result == nil { Text(context.attributes.startedAt, style: .timer).monospacedDigit() }
            }.padding().widgetURL(context.attributes.deepLink)
                .activityBackgroundTint(context.state.needsAnswer ? .orange.opacity(0.2) : .black.opacity(0.1))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Text(context.attributes.workspace).lineLimit(1) }
                DynamicIslandExpandedRegion(.trailing) {
                    if let result = context.state.result { Text(result) }
                    else { Text(context.attributes.startedAt, style: .timer).monospacedDigit() }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack { Text(context.attributes.session).lineLimit(1); activityStatus(context) }
                }
            } compactLeading: {
                Image(systemName: context.state.needsAnswer ? "questionmark.bubble.fill" : "sparkles")
                    .foregroundStyle(context.state.needsAnswer ? Color.orange : Color.primary)
            } compactTrailing: {
                Text(context.state.result ?? (context.state.needsAnswer ? "请回答" : "运行中")).font(.caption2)
            } minimal: {
                Image(systemName: context.state.needsAnswer ? "questionmark.bubble.fill" : "sparkles")
            }.widgetURL(context.attributes.deepLink)
        }
    }
    private func activityStatus(_ context: ActivityViewContext<HappyClawActivityAttributes>) -> some View {
        Text(context.state.result ?? (context.isStale ? "状态待刷新，请打开 App" : (context.state.needsAnswer ? "需要你回答" : context.state.tool)))
            .foregroundStyle(context.state.needsAnswer ? Color.orange : Color.primary)
            .font(.subheadline.weight(.semibold))
    }
}
@main
struct HappyClawWidgetBundle: WidgetBundle {
    var body: some Widget {
        #if HAPPYCLAW_APP_GROUP_WIDGETS
        HappyClawStatusWidget()
        #endif
        HappyClawLiveActivity()
    }
}
