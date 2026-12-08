import SwiftUI
import WidgetKit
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
                            let visibleRecent = snapshot.visibleRecentSessions(at: entry.date)
                            if snapshot.shouldRedactSensitiveContent(at: entry.date) {
                                Label("应用锁已开启 · 已隐藏会话详情", systemImage: "lock.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(visibleRecent.prefix(family == .systemSmall ? 1 : 3)) { recent in
                                    Link(destination: HCSystemRoute.session(workspace: recent.workspace, id: recent.session).url) {
                                        Text(recent.workspaceName + " · " + recent.name).lineLimit(1)
                                    }.accessibilityLabel("打开会话 \(recent.name)")
                                }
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

@main
struct HappyClawWidgetBundle: WidgetBundle {
    var body: some Widget {
        HappyClawStatusWidget()
    }
}
