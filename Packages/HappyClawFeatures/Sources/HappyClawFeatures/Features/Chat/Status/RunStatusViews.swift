import PhotosUI
import HappyClawChatUI
import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit


/// Compact delegated background tasks strip docked at the bottom of a multi-task session above the composer.
struct DelegatedTasksStripView: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Manual toggle override scoped to the active session; `nil` follows `HCMultiTaskDelegationPolicy.shouldDefaultExpand`.
    @State private var expandedOverride: Bool?
    @State private var itemPendingStop: WorkItem?

    private static let maxExpandedListHeight: CGFloat = 220
    private static let inlineScrollThreshold = 3

    var body: some View {
        let account = scene.accountSession
        let items = scene.activeSessionDelegations
        let loadError = scene.workspaceWorkItemsError
        if !items.isEmpty || loadError != nil {
            let isExpanded = expandedOverride ?? HCMultiTaskDelegationPolicy.shouldDefaultExpand(items: items)
            let summaryText = HCMultiTaskDelegationPolicy.stripSummaryText(items: items)
            let hasOpen = items.contains { !WorkItemPolicy.isEnded($0) }
            let orderedItems = isExpanded ? HCMultiTaskDelegationPolicy.orderedForStripDisplay(items) : []
            VStack(alignment: .leading, spacing: isExpanded || loadError != nil ? 6 : 0) {
                HStack(spacing: 6) {
                    Button {
                        withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                            expandedOverride = !isExpanded
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "square.stack.3d.up.fill")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(palette.accent)
                            Text("后台任务")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.textSecondary)
                                .fixedSize()
                            if let summaryText {
                                Text("· \(summaryText)")
                                    .font(.caption2.monospacedDigit().weight(.medium))
                                    .foregroundStyle(hasOpen ? palette.accent : palette.textMuted)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            Spacer(minLength: 4)
                            if !items.isEmpty {
                                Image(systemName: "chevron.right")
                                    .hcFont(.micro, weight: .semibold)
                                    .foregroundStyle(palette.textMuted)
                                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            }
                        }
                        .frame(minHeight: 32)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(items.isEmpty)
                    .accessibilityLabel(isExpanded ? "收起后台任务列表" : "展开后台任务列表")

                    Button {
                        HCHaptics.light()
                        scene.openPlatformDestination(.workItems)
                    } label: {
                        Text("全部")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.accent)
                            .padding(.horizontal, 6)
                            .frame(minHeight: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .accessibilityLabel("打开全部工作项队列")
                }

                if let loadError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(palette.warning)
                        Text(loadError)
                            .font(.caption2)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        if let wsJid = scene.selectedWorkspaceJid {
                            Button("重试") {
                                Task { await account?.loadWorkspaceWorkItems(workspaceJid: wsJid, force: true) }
                            }
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.accent)
                            .buttonStyle(.plain)
                        }
                    }
                }

                if isExpanded && !orderedItems.isEmpty {
                    if orderedItems.count <= Self.inlineScrollThreshold {
                        VStack(spacing: 6) {
                            ForEach(orderedItems) { item in
                                delegationRow(item)
                            }
                        }
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 6) {
                                ForEach(orderedItems) { item in
                                    delegationRow(item)
                                }
                            }
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .frame(height: Self.maxExpandedListHeight)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(palette.border.opacity(0.65), lineWidth: 0.7)
                    )
            )
            .onChange(of: scene.activeSessionKey) { _, _ in
                expandedOverride = nil
                itemPendingStop = nil
            }
            .confirmationDialog(
                "停止后台任务「\(itemPendingStop?.title ?? "")」？",
                isPresented: Binding(
                    get: { itemPendingStop != nil },
                    set: { if !$0 { itemPendingStop = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("停止任务", role: .destructive) {
                    if let target = itemPendingStop {
                        itemPendingStop = nil
                        Task { await account?.actOnWorkItem(target, approve: false) }
                    }
                }
                Button("取消", role: .cancel) { itemPendingStop = nil }
            } message: {
                Text("将中止该 Worker 会话的执行并标记任务为已停止。")
            }
        }
    }

    private func delegationRow(_ item: WorkItem) -> some View {
        let presentation = WorkItemPolicy.presentation(for: item)
        let tone = WorkflowTaskCard.badgeTone(for: presentation.tone)
        let desc = presentation.previewText

        // Title, status and actions share one row so 查看 / 停止 sit next to the title; the
        // summary wraps to two lines with the full text in a tooltip (#189).
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .center, spacing: 8) {
                Text(item.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(item.title)
                HCStatusBadge(presentation.stageLabel, tone: tone, showDot: presentation.showsActivityDot)
                    .fixedSize()
                if let workerSessionId = item.agentId,
                   let wsJid = item.workspaceJid ?? scene.selectedWorkspaceJid {
                    Button("查看") {
                        HCHaptics.light()
                        Task {
                            await scene.selectSession(
                                workspaceJid: wsJid,
                                sessionId: workerSessionId,
                                switchToChat: true
                            )
                        }
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.accent)
                    .buttonStyle(.plain)
                    .fixedSize()
                }

                if !WorkItemPolicy.isEnded(item) {
                    Button("停止") {
                        HCHaptics.medium()
                        itemPendingStop = item
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.danger)
                    .buttonStyle(.plain)
                    .fixedSize()
                    .disabled(scene.accountSession?.workItemsStore.busyItemIDs.contains(item.id) ?? true)
                }
                Spacer(minLength: 0)
            }
            if let desc, !desc.isEmpty {
                Text(desc)
                    .font(.caption2)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(desc)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.canvas.opacity(palette.isDark ? 0.65 : 0.85))
        )
    }
}

/// Formats live streaming elapsed duration cleanly (`0:05`, `1:02`, `1:02:05`).
enum HCStreamingElapsedFormatter {
    static func format(seconds: Int) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3600
        let mins = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }
}

/// Floating RunStatusBar pill matching Web's live phase + elapsed timer badge above the composer.
struct RunStatusBar: View {
    @Environment(\.hcPalette) private var palette
    let status: ChatLiveRunStatusState
    var isStopping: Bool = false

    private var statusColor: Color {
        if isStopping { return palette.warning }
        if status.isInterrupted { return palette.textMuted }
        return palette.accent
    }

    private var labelText: String {
        if isStopping { return "正在停止…" }
        return status.phaseLabel
    }

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
                .fixedSize()
                .accessibilityLabel(isStopping ? "正在停止" : (status.isInterrupted ? "已停止" : "运行中"))
            Text(labelText)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            RunStatusElapsedText(startedAt: status.runStartedAt, frozenAt: status.interruptedAt)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        // Glass lives outside the 1Hz timeline: only the elapsed text is re-evaluated each tick.
        .hcLiquidGlass(in: Capsule(), interactive: false)
    }
}

/// Elapsed seconds for `RunStatusBar`. A stopped run renders static text and runs no timeline.
struct RunStatusElapsedText: View {
    @Environment(\.hcPalette) private var palette
    let startedAt: Date?
    let frozenAt: Date?

    var body: some View {
        if let frozenAt {
            label(at: frozenAt)
        } else if startedAt == nil {
            // Nothing to count yet: static text, no 1Hz timeline.
            label(at: .now)
        } else {
            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                label(at: context.date)
            }
        }
    }

    static func seconds(startedAt: Date?, at date: Date) -> Int {
        guard let startedAt else { return 0 }
        return max(0, Int(date.timeIntervalSince(startedAt)))
    }

    private func label(at date: Date) -> some View {
        Text(HCStreamingElapsedFormatter.format(seconds: Self.seconds(startedAt: startedAt, at: date)))
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(palette.textMuted)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
    }
}

/// Isolated 1Hz elapsed-time label so `TimelineView` invalidates ONLY this tiny timer text
/// instead of re-evaluating the entire `StreamingTurnRow` and its tool steps every second.
struct HCElapsedTimerLabel: View {
    @Environment(\.hcPalette) private var palette
    let startedAt: Date
    var prefix: String? = nil

    /// Mac: the system timer text redraws only its digits (m:ss, the format of the frozen pill too); the periodic
    /// timeline re-ran this label's body every second inside the live reply row. iOS keeps its "思考中 · 12s".
    var body: some View {
        if HCPlatform.isMac {
            timerContent(Text(timerInterval: Self.interval(startedAt: startedAt), countsDown: false))
        } else {
            TimelineView(.periodic(from: .now, by: 1.0)) { ctx in
                let sec = max(0, Int(ctx.date.timeIntervalSince(startedAt)))
                if let prefix {
                    timerContent(Text(sec > 0 ? "\(prefix) · \(sec)s" : prefix), prefixed: false)
                } else {
                    timerContent(Text(HCStreamingElapsedFormatter.format(seconds: sec)))
                }
            }
        }
    }

    /// From the start (never later than now) to the far future, so the count keeps going up.
    static func interval(startedAt: Date, now: Date = .now) -> ClosedRange<Date> {
        min(startedAt, now)...Date.distantFuture
    }

    @ViewBuilder
    private func timerContent(_ timer: Text, prefixed: Bool = true) -> some View {
        if let prefix {
            Group { prefixed ? Text("\(prefix) · \(timer)") : timer }
                .font(ChatTraceStyle.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        } else {
            timer
                .font(ChatTraceStyle.caption2.weight(.medium).monospacedDigit())
                .foregroundStyle(palette.textMuted)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                // Mac: plain muted digits beside the header, no capsule.
                .padding(.horizontal, HCPlatform.isMac ? 0 : 7)
                .padding(.vertical, HCPlatform.isMac ? 0 : 3)
                .background(
                    Capsule()
                        .fill(palette.surface.opacity(palette.isDark ? 0.85 : 0.95))
                        .overlay(
                            Capsule()
                                .strokeBorder(palette.border.opacity(0.6), lineWidth: 0.5)
                        )
                        .opacity(HCPlatform.isMac ? 0 : 1)
                )
        }
    }
}

/// Pure helper resolving SwiftUI `TextField(..., axis: .vertical)` Return-key behavior on iOS:
