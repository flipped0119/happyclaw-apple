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

/// Unified single-island Fleet Live Activity (inspired by Persona `FleetLiveActivity`).
struct HCFleetLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: HCFleetActivityAttributes.self) { context in
            HCFleetLockScreen(state: context.state, isStale: context.isStale)
                .activityBackgroundTint(.black)
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let state = context.state
            let sides = HCIslandCell.sides(state)
            let mood = HCFleetAvatarMood.resolve(phase: state.phase, isStale: context.isStale)

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HCFleetAvatarFace(
                        look: state.avatarLook,
                        mood: mood,
                        size: HCIslandMetrics.expandedFace
                    )
                    .padding(.leading, 6)
                }
                DynamicIslandExpandedRegion(.trailing, priority: 1) {
                    HCFleetCounts(state: state, onDark: true, verbose: false)
                        .padding(.trailing, 6)
                        .dynamicTypeSize(...DynamicTypeSize.large)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HCIslandExpandedBottom(state: state, isStale: context.isStale)
                        .dynamicTypeSize(...DynamicTypeSize.large)
                }
            } compactLeading: {
                HCIslandLeading(state: state, cell: sides.left, isStale: context.isStale)
                    .dynamicTypeSize(...DynamicTypeSize.large)
            } compactTrailing: {
                HCIslandTrailing(cell: sides.right)
                    .dynamicTypeSize(...DynamicTypeSize.large)
            } minimal: {
                HCIslandMinimal(state: state, isStale: context.isStale)
                    .dynamicTypeSize(...DynamicTypeSize.large)
            }
            .keylineTint(HCFleetPalette.tint(for: state.phase, onDark: true))
            .widgetURL(state.wholeDeepLinkURL)
        }
        .supplementalActivityFamilies([.small])
    }
}

/// Legacy per-session Live Activity kept registered for seamless upgrade dismissal.
struct HappyClawLegacyLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: HappyClawActivityAttributes.self) { context in
            VStack(alignment: .leading, spacing: 6) {
                Text(context.attributes.workspace + " · " + context.attributes.session).font(.headline)
                Text(context.state.result ?? (context.isStale ? "状态待刷新，请打开 App" : context.state.tool))
                    .font(.subheadline)
            }
            .padding()
            .foregroundStyle(.white)
            .activityBackgroundTint(.black)
            .widgetURL(context.attributes.deepLink)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Text(context.attributes.workspace).lineLimit(1) }
                DynamicIslandExpandedRegion(.trailing) { Text(context.state.result ?? "运行中").font(.caption) }
                DynamicIslandExpandedRegion(.bottom) { Text(context.attributes.session).lineLimit(1) }
            } compactLeading: {
                Image(systemName: "sparkles").foregroundStyle(.orange)
            } compactTrailing: {
                Text(context.state.result ?? "运行中").font(.caption2)
            } minimal: {
                Image(systemName: "sparkles").foregroundStyle(.orange)
            }
            .widgetURL(context.attributes.deepLink)
        }
    }
}

@main
struct HappyClawWidgetBundle: WidgetBundle {
    var body: some Widget {
        #if HAPPYCLAW_APP_GROUP_WIDGETS
        HappyClawStatusWidget()
        #endif
        HCFleetLiveActivity()
        HappyClawLegacyLiveActivity()
    }
}
