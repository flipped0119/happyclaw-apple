import AppIntents
import Foundation
import HappyClawCore
import HappyClawKit
import SwiftUI
import WidgetKit

// MARK: - Activity Widget Configuration Intent (RFC-0002 §4.2)

/// Parameter-only configuration intent for `HappyClawActivity` (no `perform()` needed).
struct HCActivityWidgetIntent: WidgetConfigurationIntent {
    nonisolated static let title: LocalizedStringResource = "HappyClaw 活跃任务"
    nonisolated static let description = IntentDescription("查看运行中的会话、Workflow 阶段进度与后台 Worker。")

    @Parameter(title: "工作区", default: HCWorkspaceEntity.all)
    var workspace: HCWorkspaceEntity

    nonisolated init() {}
}

// MARK: - Timeline Entry & Provider

struct HCActivityWidgetEntry: TimelineEntry, Sendable {
    let date: Date
    let snapshot: HCSystemSnapshot?
    let workspace: HCWorkspaceEntity
    let isStale: Bool
    let isRedacted: Bool
    let isPlaceholder: Bool
    let relevanceScore: Float

    var relevance: TimelineEntryRelevance? {
        TimelineEntryRelevance(score: relevanceScore)
    }
}

struct HCActivityTimelineProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> HCActivityWidgetEntry {
        Self.placeholderEntry()
    }

    func snapshot(for configuration: HCActivityWidgetIntent, in context: Context) async -> HCActivityWidgetEntry {
        if context.isPreview {
            return Self.placeholderEntry(workspace: configuration.workspace)
        }
        let snapshot = HCWidgetTimelineSupport.readSnapshot()
        return Self.makeEntry(at: Date(), snapshot: snapshot, configuration: configuration)
    }

    func timeline(for configuration: HCActivityWidgetIntent, in context: Context) async -> Timeline<HCActivityWidgetEntry> {
        let snapshot = HCWidgetTimelineSupport.readSnapshot()
        return HCWidgetTimelineSupport.buildTimeline(snapshot: snapshot, domain: .activity) { date in
            Self.makeEntry(at: date, snapshot: snapshot, configuration: configuration)
        }
    }

    private static func placeholderEntry(workspace: HCWorkspaceEntity = .all) -> HCActivityWidgetEntry {
        let now = Date()
        let sample = HCSystemSnapshot(
            updatedAt: now,
            activityUpdatedAt: now,
            connectionStatus: .connected,
            running: 2,
            pending: 0,
            activeTasks: [
                HCSystemSnapshotContent.ActiveTaskSummary(
                    id: "preview-wf-1",
                    kind: "working",
                    title: "运行回归测试与构建验证",
                    subtitle: "Verify · 3/5",
                    workspaceName: "happyclaw-apple",
                    workflowPhase: "Verify",
                    progressDone: 3,
                    progressTotal: 5,
                    deepLink: HCSystemRoute.pending.url.absoluteString,
                    isBackground: true
                ),
                HCSystemSnapshotContent.ActiveTaskSummary(
                    id: "preview-session-2",
                    kind: "working",
                    title: "审查小组件隐私门禁",
                    subtitle: "进行中",
                    workspaceName: "核心研发",
                    deepLink: HCSystemRoute.pending.url.absoluteString,
                    isBackground: false
                )
            ]
        )
        return HCActivityWidgetEntry(
            date: now,
            snapshot: sample,
            workspace: workspace,
            isStale: false,
            isRedacted: false,
            isPlaceholder: true,
            relevanceScore: 60
        )
    }

    private static func makeEntry(
        at date: Date,
        snapshot: HCSystemSnapshot?,
        configuration: HCActivityWidgetIntent
    ) -> HCActivityWidgetEntry {
        guard let snapshot else {
            return HCActivityWidgetEntry(
                date: date,
                snapshot: nil,
                workspace: configuration.workspace,
                isStale: true,
                isRedacted: true,
                isPlaceholder: false,
                relevanceScore: HCWidgetTimelineSupport.relevanceScore(
                    pending: 0,
                    running: 0,
                    isStale: true,
                    isSignedOutOrEmpty: true
                )
            )
        }

        let isSignedOut = snapshot.connectionStatus == .signedOut
        let allowPlaintext = !isSignedOut && HCWidgetPrivacyEvaluator.isPlaintextAllowed(for: snapshot, at: date)
        let isStale = HCWidgetTimelineDomain.activity.isStale(snapshot: snapshot, at: date)
        let scope = HCWidgetWorkspaceScope.resolve(
            selection: configuration.workspace,
            in: snapshot,
            allowPlaintext: allowPlaintext
        )

        let counts: (running: Int, pending: Int) = {
            switch scope {
            case .workspace(let summary):
                return (summary.runningCount, summary.pendingCount)
            case .all, .redacted:
                return (snapshot.running, snapshot.pending)
            case .missingSelection:
                return (0, 0)
            }
        }()

        let relevanceScore = HCWidgetTimelineSupport.relevanceScore(
            pending: counts.pending,
            running: counts.running,
            isStale: isStale,
            isSignedOutOrEmpty: isSignedOut || scope == .missingSelection
        )

        return HCActivityWidgetEntry(
            date: date,
            snapshot: snapshot,
            workspace: configuration.workspace,
            isStale: isStale,
            isRedacted: !allowPlaintext,
            isPlaceholder: false,
            relevanceScore: relevanceScore
        )
    }
}

// MARK: - Activity Widget View (Render-Time Secondary Gate Verification)

struct HappyClawActivityWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme
    let entry: HCActivityWidgetEntry

    private var onDark: Bool { colorScheme == .dark }

    var body: some View {
        content
            .containerBackground(.fill.tertiary, for: .widget)
            .widgetURL(HCSystemRoute.pending.url)
            .privacySensitive()
    }

    @ViewBuilder
    private var content: some View {
        if let snapshot = entry.snapshot {
            if snapshot.connectionStatus == .signedOut && !entry.isPlaceholder {
                signedOutView
            } else {
                // Render-time secondary privacy gate verification (RFC-0002 §4.1 / §4.2).
                let allowPlaintext = entry.isPlaceholder
                    || HCWidgetPrivacyEvaluator.isPlaintextAllowedForRender(
                        snapshot: snapshot,
                        entryDate: entry.date,
                        entryIsRedacted: entry.isRedacted
                    )
                let scope = HCWidgetWorkspaceScope.resolve(
                    selection: entry.workspace,
                    in: snapshot,
                    allowPlaintext: allowPlaintext
                )
                let tasks = filteredTasks(snapshot: snapshot, scope: scope)
                let runningCount = resolvedRunningCount(snapshot: snapshot, scope: scope)
                let freshnessDate = HCWidgetTimelineDomain.activity.updatedAt(in: snapshot)

                VStack(alignment: .leading, spacing: family == .systemLarge ? 10 : 8) {
                    headerRow(scope: scope, runningCount: runningCount, isStale: entry.isStale)

                    if scope == .missingSelection {
                        Spacer(minLength: 0)
                        Label("当前工作区已失效，长按小组件重新选择", systemImage: "exclamationmark.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    } else if !allowPlaintext {
                        Spacer(minLength: 0)
                        redactedView(runningCount: runningCount, snapshot: snapshot)
                        Spacer(minLength: 0)
                    } else if tasks.isEmpty {
                        Spacer(minLength: 0)
                        idleView
                        Spacer(minLength: 0)
                    } else {
                        let maxRows = maxVisibleRows(for: family)
                        let visibleTasks = Array(tasks.prefix(maxRows))
                        let overflow = max(0, tasks.count - visibleTasks.count)

                        VStack(alignment: .leading, spacing: family == .systemLarge ? 8 : 6) {
                            ForEach(visibleTasks) { task in
                                activeTaskRow(task, compact: family == .systemSmall)
                            }
                            if overflow > 0 {
                                Text("还有 \(overflow) 项活跃任务")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }

                    footerRow(freshnessDate: freshnessDate, isStale: entry.isStale)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        } else {
            emptySnapshotView
        }
    }

    // MARK: - Subviews

    private func headerRow(scope: HCWidgetWorkspaceScope, runningCount: Int, isStale: Bool) -> some View {
        let title: String = {
            switch scope {
            case .workspace(let summary): return summary.name
            case .all, .missingSelection, .redacted: return "活跃任务"
            }
        }()

        return HStack(spacing: 6) {
            Image(systemName: HCFleetSymbol.working)
                .font(.caption.weight(.semibold))
                .foregroundStyle(HCFleetPalette.working.text(onDark: onDark))
                .widgetAccentable()
            Text(title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .widgetAccentable()
            Spacer(minLength: 4)
            if isStale {
                Image(systemName: HCFleetSymbol.stale)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text("\(runningCount)")
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(HCFleetPalette.working.text(onDark: onDark))
                    .widgetAccentable()
            }
        }
    }

    private func activeTaskRow(_ task: HCSystemSnapshotContent.ActiveTaskSummary, compact: Bool) -> some View {
        let itemKind = HCFleetItemKind(wireKind: task.kind)
        let dotColor = HCFleetPalette.dot(for: itemKind, onDark: onDark)
        let progress = resolvedProgress(for: task)

        return Link(destination: HCWidgetTimelineSupport.safeDeepLinkURL(task.deepLink)) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                        .widgetAccentable()

                    Text(task.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if !compact && task.isBackground {
                        Text("后台")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(
                                Color.primary.opacity(renderingMode == .accented ? 0.14 : 0.08),
                                in: Capsule()
                            )
                            .fixedSize()
                    }

                    Spacer(minLength: 4)

                    if let progress {
                        Text("\(progress.done)/\(progress.total)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(HCFleetPalette.working.text(onDark: onDark))
                            .fixedSize()
                            .widgetAccentable()
                    }
                }

                if !compact || progress != nil || task.workflowPhase != nil {
                    HStack(spacing: 6) {
                        Text(secondaryLine(for: task))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if let progress {
                            HCFleetProgressBar(
                                fraction: progress.fraction,
                                tint: HCFleetPalette.working.dot(onDark: onDark),
                                onDark: onDark
                            )
                            .widgetAccentable()
                        }
                    }
                    .padding(.leading, 12)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func redactedView(runningCount: Int, snapshot: HCSystemSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(runningCount > 0 ? "\(runningCount) 项任务正在执行" : "暂无活跃任务")
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
            let reason = (snapshot.redactWhenLocked || snapshot.appLock?.enabled == true)
                ? "应用锁已开启 · 已隐藏任务详情"
                : "已开启隐私保护 · 已隐藏任务详情"
            Label(reason, systemImage: HCFleetSymbol.locked)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }

    private var idleView: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("当前空闲")
                .font(.subheadline.weight(.medium))
            Text("运行中的会话与 Workflow 会自动显示在此处")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }

    private var signedOutView: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("活跃任务", systemImage: "person.crop.circle.badge.exclamationmark")
                .font(.subheadline.weight(.semibold))
            Text("请打开 HappyClaw 登录账号")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var emptySnapshotView: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("活跃任务", systemImage: HCFleetSymbol.working)
                .font(.subheadline.weight(.semibold))
            Text("打开 HappyClaw 同步活跃任务")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func footerRow(freshnessDate: Date, isStale: Bool) -> some View {
        HStack(spacing: 4) {
            if isStale {
                Text("活动数据较旧 · 打开同步")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text(freshnessDate, style: .relative)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: - Helpers

    private func maxVisibleRows(for family: WidgetFamily) -> Int {
        switch family {
        case .systemSmall: return 2
        case .systemMedium: return 3
        case .systemLarge: return 6
        default: return 3
        }
    }

    private func resolvedRunningCount(snapshot: HCSystemSnapshot, scope: HCWidgetWorkspaceScope) -> Int {
        switch scope {
        case .workspace(let summary): return summary.runningCount
        case .all, .redacted: return snapshot.running
        case .missingSelection: return 0
        }
    }

    private func filteredTasks(
        snapshot: HCSystemSnapshot,
        scope: HCWidgetWorkspaceScope
    ) -> [HCSystemSnapshotContent.ActiveTaskSummary] {
        switch scope {
        case .all:
            return snapshot.activeTasks
        case .workspace(let summary):
            return snapshot.activeTasks.filter { $0.workspaceEntityKey == summary.entityKey }
        case .missingSelection, .redacted:
            return []
        }
    }

    private func resolvedProgress(for task: HCSystemSnapshotContent.ActiveTaskSummary) -> HCFleetProgress? {
        guard let done = task.progressDone, let total = task.progressTotal else { return nil }
        return HCFleetProgress(done: done, total: total)
    }

    private func secondaryLine(for task: HCSystemSnapshotContent.ActiveTaskSummary) -> String {
        var parts: [String] = []
        if let phase = task.workflowPhase, !phase.isEmpty {
            parts.append(phase)
        }
        if let subtitle = task.subtitle, !subtitle.isEmpty {
            parts.append(subtitle)
        } else if !task.workspaceName.isEmpty {
            parts.append(task.workspaceName)
        }
        return parts.isEmpty ? "执行中" : parts.joined(separator: " · ")
    }
}

// MARK: - Activity Widget Definition

struct HappyClawActivityWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(
            kind: "HappyClawActivity",
            intent: HCActivityWidgetIntent.self,
            provider: HCActivityTimelineProvider()
        ) { entry in
            HappyClawActivityWidgetView(entry: entry)
        }
        .configurationDisplayName("HappyClaw 活跃任务")
        .description("实时查看运行中的会话、Workflow 阶段进度与后台 Worker。")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}
