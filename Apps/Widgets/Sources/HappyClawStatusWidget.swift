import AppIntents
import Foundation
import HappyClawCore
import HappyClawKit
import SwiftUI
import WidgetKit

// MARK: - Status Widget Configuration Intent (RFC-0002 §4.2)

/// Parameter-only configuration intent for `HappyClawStatus` (no `perform()` needed).
struct HCStatusWidgetIntent: WidgetConfigurationIntent {
    nonisolated static let title: LocalizedStringResource = "HappyClaw 状态"
    nonisolated static let description = IntentDescription("查看运行任务、待处理事项与最近会话，支持按工作区筛选。")

    @Parameter(title: "工作区", default: HCWorkspaceEntity.all)
    var workspace: HCWorkspaceEntity

    @Parameter(title: "显示最近会话", default: true)
    var showRecentSessions: Bool

    nonisolated init() {}
}

// MARK: - Timeline Entry & Provider

struct HCStatusWidgetEntry: TimelineEntry, Sendable {
    let date: Date
    let snapshot: HCSystemSnapshot?
    let workspace: HCWorkspaceEntity
    let showRecentSessions: Bool
    let isStale: Bool
    let isRedacted: Bool
    let isPlaceholder: Bool
    let relevanceScore: Float

    var relevance: TimelineEntryRelevance? {
        TimelineEntryRelevance(score: relevanceScore)
    }
}

struct HCStatusTimelineProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> HCStatusWidgetEntry {
        Self.placeholderEntry()
    }

    func snapshot(for configuration: HCStatusWidgetIntent, in context: Context) async -> HCStatusWidgetEntry {
        if context.isPreview {
            return Self.placeholderEntry(workspace: configuration.workspace, showRecentSessions: configuration.showRecentSessions)
        }
        let snapshot = HCWidgetTimelineSupport.readSnapshot()
        return Self.makeEntry(at: Date(), snapshot: snapshot, configuration: configuration)
    }

    func timeline(for configuration: HCStatusWidgetIntent, in context: Context) async -> Timeline<HCStatusWidgetEntry> {
        let snapshot = HCWidgetTimelineSupport.readSnapshot()
        return HCWidgetTimelineSupport.buildTimeline(snapshot: snapshot, domain: .status) { date in
            Self.makeEntry(at: date, snapshot: snapshot, configuration: configuration)
        }
    }

    private static func placeholderEntry(
        workspace: HCWorkspaceEntity = .all,
        showRecentSessions: Bool = true
    ) -> HCStatusWidgetEntry {
        let sample = HCSystemSnapshot(
            updatedAt: Date(),
            statusUpdatedAt: Date(),
            connectionStatus: .connected,
            running: 2,
            pending: 1,
            recent: [
                HCSystemSnapshot.RecentSession(
                    workspace: "preview-ws",
                    workspaceName: "核心研发",
                    session: "preview-s1",
                    name: "检查推送与小组件更新"
                )
            ],
            pendingItems: [
                HCSystemSnapshotContent.PendingItemSummary(
                    id: "preview-p1",
                    kind: "approval",
                    title: "确认发布构建计划",
                    workspaceName: "核心研发"
                )
            ]
        )
        return HCStatusWidgetEntry(
            date: Date(),
            snapshot: sample,
            workspace: workspace,
            showRecentSessions: showRecentSessions,
            isStale: false,
            isRedacted: false,
            isPlaceholder: true,
            relevanceScore: 90
        )
    }

    private static func makeEntry(
        at date: Date,
        snapshot: HCSystemSnapshot?,
        configuration: HCStatusWidgetIntent
    ) -> HCStatusWidgetEntry {
        guard let snapshot else {
            return HCStatusWidgetEntry(
                date: date,
                snapshot: nil,
                workspace: configuration.workspace,
                showRecentSessions: configuration.showRecentSessions,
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
        let isStale = HCWidgetTimelineDomain.status.isStale(snapshot: snapshot, at: date)
        let scope = HCWidgetWorkspaceScope.resolve(
            selection: configuration.workspace,
            in: snapshot,
            allowPlaintext: allowPlaintext
        )

        let effectiveCounts: (running: Int, pending: Int) = {
            switch scope {
            case .workspace(let ws):
                return (ws.runningCount, ws.pendingCount)
            case .all, .redacted:
                return (snapshot.running, snapshot.pending)
            case .missingSelection:
                return (0, 0)
            }
        }()

        let relevanceScore = HCWidgetTimelineSupport.relevanceScore(
            pending: effectiveCounts.pending,
            running: effectiveCounts.running,
            isStale: isStale,
            isSignedOutOrEmpty: isSignedOut || scope == .missingSelection
        )

        return HCStatusWidgetEntry(
            date: date,
            snapshot: snapshot,
            workspace: configuration.workspace,
            showRecentSessions: configuration.showRecentSessions,
            isStale: isStale,
            isRedacted: !allowPlaintext,
            isPlaceholder: false,
            relevanceScore: relevanceScore
        )
    }
}

// MARK: - Status Widget View (Render-Time Secondary Gate Verification)

struct HappyClawStatusWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme
    let entry: HCStatusWidgetEntry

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
                let counts = resolvedCounts(snapshot: snapshot, scope: scope)
                let freshnessDate = HCWidgetTimelineDomain.status.updatedAt(in: snapshot)

                switch family {
                case .accessoryCircular:
                    circularView(pending: counts.pending, running: counts.running)
                case .accessoryInline:
                    inlineView(running: counts.running, pending: counts.pending, isStale: entry.isStale)
                case .accessoryRectangular:
                    rectangularView(
                        snapshot: snapshot,
                        scope: scope,
                        running: counts.running,
                        pending: counts.pending,
                        allowPlaintext: allowPlaintext
                    )
                case .systemSmall:
                    smallCard(
                        snapshot: snapshot,
                        scope: scope,
                        running: counts.running,
                        pending: counts.pending,
                        allowPlaintext: allowPlaintext,
                        freshnessDate: freshnessDate
                    )
                case .systemMedium:
                    mediumCard(
                        snapshot: snapshot,
                        scope: scope,
                        running: counts.running,
                        pending: counts.pending,
                        allowPlaintext: allowPlaintext,
                        freshnessDate: freshnessDate
                    )
                case .systemLarge:
                    largeCard(
                        snapshot: snapshot,
                        scope: scope,
                        running: counts.running,
                        pending: counts.pending,
                        allowPlaintext: allowPlaintext,
                        freshnessDate: freshnessDate
                    )
                default:
                    mediumCard(
                        snapshot: snapshot,
                        scope: scope,
                        running: counts.running,
                        pending: counts.pending,
                        allowPlaintext: allowPlaintext,
                        freshnessDate: freshnessDate
                    )
                }
            }
        } else {
            emptySnapshotView
        }
    }

    // MARK: - Accessory Families

    private func circularView(pending: Int, running: Int) -> some View {
        let total = max(1, pending + running)
        return Gauge(value: Double(pending), in: 0...Double(total)) {
            Image(systemName: pending > 0 ? HCFleetSymbol.needsYou : "tray")
        } currentValueLabel: {
            Text("\(pending)")
                .monospacedDigit()
        }
        .gaugeStyle(.accessoryCircular)
        .widgetURL(HCSystemRoute.pending.url)
    }

    private func inlineView(running: Int, pending: Int, isStale: Bool) -> some View {
        let suffix = isStale ? " · 待同步" : ""
        return Text("运行 \(running) · 待处理 \(pending)\(suffix)")
            .widgetURL(HCSystemRoute.pending.url)
    }

    private func rectangularView(
        snapshot: HCSystemSnapshot,
        scope: HCWidgetWorkspaceScope,
        running: Int,
        pending: Int,
        allowPlaintext: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: "tray.fill")
                    .font(.caption2)
                Text(headerTitle(scope: scope))
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .widgetAccentable()
            Text("运行 \(running) · 待处理 \(pending)")
                .font(.caption2.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if scope == .missingSelection {
                Text("长按重新选择工作区")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if !allowPlaintext {
                Label("已开启隐私保护", systemImage: HCFleetSymbol.locked)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if let firstPending = filteredPendingItems(snapshot: snapshot, scope: scope).first {
                Text(firstPending.title)
                    .font(.caption2)
                    .lineLimit(1)
            } else if entry.isStale {
                Text("等待服务器同步")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .widgetURL(HCSystemRoute.pending.url)
    }

    // MARK: - Home Screen Families

    private func smallCard(
        snapshot: HCSystemSnapshot,
        scope: HCWidgetWorkspaceScope,
        running: Int,
        pending: Int,
        allowPlaintext: Bool,
        freshnessDate: Date
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            headerRow(title: headerTitle(scope: scope), isStale: entry.isStale)

            HStack(spacing: 8) {
                countMetric(value: pending, label: "待处理", color: HCFleetPalette.needsYou.text(onDark: onDark))
                countMetric(value: running, label: "运行中", color: HCFleetPalette.working.text(onDark: onDark))
            }

            Spacer(minLength: 0)

            if scope == .missingSelection {
                missingWorkspaceHint
            } else if !allowPlaintext {
                redactedNotice(snapshot: snapshot)
            } else if let pendingItem = filteredPendingItems(snapshot: snapshot, scope: scope).first {
                pendingRow(pendingItem, compact: true)
            } else if entry.showRecentSessions,
                      let recent = filteredRecentSessions(snapshot: snapshot, scope: scope).first {
                recentRow(recent, compact: true)
            } else {
                Text("暂无待处理事项")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            footerRow(freshnessDate: freshnessDate, isStale: entry.isStale)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func mediumCard(
        snapshot: HCSystemSnapshot,
        scope: HCWidgetWorkspaceScope,
        running: Int,
        pending: Int,
        allowPlaintext: Bool,
        freshnessDate: Date
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                headerRow(title: headerTitle(scope: scope), isStale: entry.isStale)
                Spacer(minLength: 4)
                countPill(symbol: HCFleetSymbol.needsYou, count: pending, color: HCFleetPalette.needsYou.text(onDark: onDark))
                countPill(symbol: HCFleetSymbol.working, count: running, color: HCFleetPalette.working.text(onDark: onDark))
            }

            if scope == .missingSelection {
                Spacer(minLength: 0)
                missingWorkspaceHint
                Spacer(minLength: 0)
            } else if !allowPlaintext {
                Spacer(minLength: 0)
                redactedNotice(snapshot: snapshot)
                Spacer(minLength: 0)
            } else {
                let pendingList = Array(filteredPendingItems(snapshot: snapshot, scope: scope).prefix(2))
                let remainingSlots = max(0, 3 - pendingList.count)
                let recentList = entry.showRecentSessions
                    ? Array(filteredRecentSessions(snapshot: snapshot, scope: scope).prefix(remainingSlots))
                    : []

                if pendingList.isEmpty && recentList.isEmpty {
                    Spacer(minLength: 0)
                    Text("所有任务进展正常，暂无待处理事项")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                } else {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(pendingList) { item in
                            pendingRow(item, compact: false)
                        }
                        ForEach(recentList) { session in
                            recentRow(session, compact: false)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }

            footerRow(freshnessDate: freshnessDate, isStale: entry.isStale)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func largeCard(
        snapshot: HCSystemSnapshot,
        scope: HCWidgetWorkspaceScope,
        running: Int,
        pending: Int,
        allowPlaintext: Bool,
        freshnessDate: Date
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            headerRow(title: headerTitle(scope: scope), isStale: entry.isStale)

            HStack(spacing: 10) {
                largeStatTile(title: "待处理", count: pending, color: HCFleetPalette.needsYou.text(onDark: onDark))
                largeStatTile(title: "运行中", count: running, color: HCFleetPalette.working.text(onDark: onDark))
                if allowPlaintext, case .all = scope {
                    largeStatTile(title: "工作区", count: snapshot.workspaces.count, color: .primary)
                }
            }

            if scope == .missingSelection {
                Spacer(minLength: 0)
                missingWorkspaceHint
                Spacer(minLength: 0)
            } else if !allowPlaintext {
                Spacer(minLength: 0)
                redactedNotice(snapshot: snapshot)
                Spacer(minLength: 0)
            } else {
                let pendingList = Array(filteredPendingItems(snapshot: snapshot, scope: scope).prefix(3))
                if !pendingList.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("待处理事项")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(pendingList) { item in
                            pendingRow(item, compact: false)
                        }
                    }
                }

                if entry.showRecentSessions {
                    let recentLimit = pendingList.isEmpty ? 5 : 3
                    let recentList = Array(filteredRecentSessions(snapshot: snapshot, scope: scope).prefix(recentLimit))
                    if !recentList.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("最近会话")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(recentList) { session in
                                recentRow(session, compact: false)
                            }
                        }
                    }
                }

                if pendingList.isEmpty && (!entry.showRecentSessions || filteredRecentSessions(snapshot: snapshot, scope: scope).isEmpty) {
                    Spacer(minLength: 0)
                    Text("当前没有待处理事项或最近会话")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }

            footerRow(freshnessDate: freshnessDate, isStale: entry.isStale)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Subviews & Data Filtering

    private func headerRow(title: String, isStale: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "tray.full.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(HCFleetPalette.needsYou.text(onDark: onDark))
                .widgetAccentable()
            Text(title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .widgetAccentable()
            if isStale {
                Image(systemName: HCFleetSymbol.stale)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func countMetric(value: Int, label: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("\(value)")
                .font(.title3.weight(.bold).monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
                .widgetAccentable()
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func countPill(symbol: String, count: Int, color: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol)
                .font(.caption2.weight(.semibold))
            Text("\(count)")
                .font(.caption.weight(.bold).monospacedDigit())
        }
        .foregroundStyle(color)
        .lineLimit(1)
        .fixedSize()
        .widgetAccentable()
    }

    private func largeStatTile(title: String, count: Int, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(count)")
                .font(.title3.weight(.bold).monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
                .widgetAccentable()
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.primary.opacity(renderingMode == .accented ? 0.10 : 0.06),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
    }

    private func pendingRow(_ item: HCSystemSnapshotContent.PendingItemSummary, compact: Bool) -> some View {
        Link(destination: HCWidgetTimelineSupport.safeDeepLinkURL(item.deepLink)) {
            HStack(spacing: 6) {
                Circle()
                    .fill(HCFleetPalette.needsYou.dot(onDark: onDark))
                    .frame(width: 6, height: 6)
                    .widgetAccentable()
                Text(item.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if !compact && !item.workspaceName.isEmpty {
                    Spacer(minLength: 4)
                    Text(item.workspaceName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func recentRow(_ session: HCSystemSnapshot.RecentSession, compact: Bool) -> some View {
        Link(destination: HCSystemRoute.session(workspace: session.workspace, id: session.session).url) {
            HStack(spacing: 6) {
                Image(systemName: "bubble.left")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(compact ? session.name : "\(session.workspaceName) · \(session.name)")
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("打开会话 \(session.name)")
    }

    private func redactedNotice(snapshot: HCSystemSnapshot) -> some View {
        let message = (snapshot.redactWhenLocked || snapshot.appLock?.enabled == true)
            ? "应用锁已开启 · 已隐藏会话详情"
            : "已开启隐私保护 · 已隐藏详情"
        return Label(message, systemImage: HCFleetSymbol.locked)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
    }

    private var missingWorkspaceHint: some View {
        Label("当前工作区已失效，长按小组件重新选择", systemImage: "exclamationmark.circle")
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
    }

    private var signedOutView: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("HappyClaw", systemImage: "person.crop.circle.badge.exclamationmark")
                .font(.subheadline.weight(.semibold))
            Text("请打开 HappyClaw 登录账号")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var emptySnapshotView: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("HappyClaw", systemImage: "tray")
                .font(.subheadline.weight(.semibold))
            Text("打开 HappyClaw 更新状态")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func footerRow(freshnessDate: Date, isStale: Bool) -> some View {
        HStack(spacing: 4) {
            if isStale {
                Text("数据较旧 · 打开同步")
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

    private func headerTitle(scope: HCWidgetWorkspaceScope) -> String {
        switch scope {
        case .workspace(let summary):
            return summary.name
        case .all, .missingSelection, .redacted:
            return "HappyClaw"
        }
    }

    private func resolvedCounts(snapshot: HCSystemSnapshot, scope: HCWidgetWorkspaceScope) -> (running: Int, pending: Int) {
        switch scope {
        case .workspace(let summary):
            return (summary.runningCount, summary.pendingCount)
        case .all, .redacted:
            return (snapshot.running, snapshot.pending)
        case .missingSelection:
            return (0, 0)
        }
    }

    private func filteredPendingItems(
        snapshot: HCSystemSnapshot,
        scope: HCWidgetWorkspaceScope
    ) -> [HCSystemSnapshotContent.PendingItemSummary] {
        switch scope {
        case .all:
            return snapshot.pendingItems
        case .workspace(let summary):
            return snapshot.pendingItems.filter { $0.workspaceEntityKey == summary.entityKey }
        case .missingSelection, .redacted:
            return []
        }
    }

    private func filteredRecentSessions(
        snapshot: HCSystemSnapshot,
        scope: HCWidgetWorkspaceScope
    ) -> [HCSystemSnapshot.RecentSession] {
        switch scope {
        case .all:
            return snapshot.recent
        case .workspace(let summary):
            return snapshot.recent.filter { $0.workspace == summary.jid }
        case .missingSelection, .redacted:
            return []
        }
    }
}

// MARK: - Status Widget Definition

struct HappyClawStatusWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(
            kind: "HappyClawStatus",
            intent: HCStatusWidgetIntent.self,
            provider: HCStatusTimelineProvider()
        ) { entry in
            HappyClawStatusWidgetView(entry: entry)
        }
        .configurationDisplayName("HappyClaw 状态")
        .description("运行任务、待处理与最近会话，支持按工作区筛选。")
        .supportedFamilies([
            .systemSmall,
            .systemMedium,
            .systemLarge,
            .accessoryInline,
            .accessoryCircular,
            .accessoryRectangular
        ])
    }
}
