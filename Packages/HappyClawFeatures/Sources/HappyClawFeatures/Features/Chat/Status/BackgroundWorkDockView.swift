import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Isolated 1Hz elapsed-duration leaf view for SDK background tasks.
/// Running tasks tick on a 1s periodic `TimelineView`; ended tasks render static text with zero timer.
/// Placing `TimelineView` in this leaf ensures 1Hz ticks never invalidate the Dock or Sheet list.
struct BackgroundTaskElapsedLabel: View {
    @Environment(\.hcPalette) private var palette
    let startedAtMs: Int64
    let endedAtMs: Int64?
    let isRunning: Bool

    private var startedAtDate: Date {
        Date(timeIntervalSince1970: Double(startedAtMs) / 1000.0)
    }

    var body: some View {
        if startedAtMs <= 0 {
            EmptyView()
        } else if !isRunning {
            if let endMs = endedAtMs {
                let deltaMs = endMs > startedAtMs ? (endMs - startedAtMs) : 0
                let seconds = Int(clamping: deltaMs / 1000)
                label(seconds: seconds)
            } else {
                EmptyView()
            }
        } else {
            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                let seconds = max(0, Int(context.date.timeIntervalSince(startedAtDate)))
                label(seconds: seconds)
            }
        }
    }

    private func label(seconds: Int) -> some View {
        Text(UnifiedBackgroundWorkPolicy.formatElapsed(seconds: seconds))
            .font(.caption2.monospacedDigit().weight(.medium))
            .foregroundStyle(palette.textMuted)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }
}

/// Unified composer-docked background work shelf merging multi-task delegated Workers and SDK
/// background tasks (`local_bash`, monitor, workflow, sub-agent).
///
/// - Data observation lives in `BackgroundWorkDockObserver`, which feeds `BackgroundWorkDockModel`
///   via versioned fingerprints so SwiftUI `body` never sorts/filters on every redraw.
/// - Bucket disclosure policy (`BackgroundDockExpandState`): `<= 2` items default-expand;
///   `>= 3` collapse to a single summary bar with a bounded scrollable drawer when expanded.
struct BackgroundWorkDockView: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var isKeyboardActive: Bool = false

    @State private var model = BackgroundWorkDockModel()
    @State private var previewTarget: WorkItemPreviewTarget?
    @State private var expandedDelegatedIDs: Set<String> = []
    @State private var followupPool = WorkerFollowupDraftPool()
    @State private var itemPendingStop: WorkItem?

    private static let maxExpandedListHeight: CGFloat = 220

    var body: some View {
        let _ = model.revision
        let snapshot = model.snapshot
        let isExpanded = model.isExpanded

        // Concrete zero-spacing VStack ensures `.background { BackgroundWorkDockObserver(...) }`
        // and lifecycle/dialog modifiers always mount even when `snapshot.isVisible == false`
        // (SwiftUI `Group` distributes modifiers to children and drops them when it has 0 children).
        // Hide non-blocking secondary summary dock while keyboard is active to maximize reading space,
        // unless an attention-required worker or an active inline worker follow-up editor needs it.
        let showDockCard = Self.shouldShowDockCard(
            snapshot: snapshot,
            isExpanded: isExpanded,
            expandedDelegatedIDs: expandedDelegatedIDs,
            isKeyboardActive: isKeyboardActive,
            activeFollowupItemID: followupPool.activeItemID
        )
        VStack(spacing: 0) {
            if showDockCard {
                dockCard(snapshot: snapshot, isExpanded: isExpanded)
                    .padding(.bottom, 6)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .background {
            BackgroundWorkDockObserver(model: model)
        }
        .onDisappear {
            model.cancelPendingWork()
        }
        .onChange(of: scene.activeSessionKey) { _, _ in
            itemPendingStop = nil
            previewTarget = nil
            expandedDelegatedIDs = []
            followupPool.resetAll()
        }
        .sheet(item: $previewTarget) { target in
            WorkItemPreviewSheet(itemId: target.id, fallbackItem: target.item)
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
                    Task { await scene.accountSession?.actOnWorkItem(target, approve: false) }
                }
            }
            Button("取消", role: .cancel) { itemPendingStop = nil }
        } message: {
            Text("将中止该 Worker 会话的执行并标记任务为已停止。")
        }
    }

    private func dockCard(snapshot: BackgroundWorkDockSnapshot, isExpanded: Bool) -> some View {
        let summary = snapshot.summary
        let items = snapshot.items

        return VStack(alignment: .leading, spacing: isExpanded || snapshot.workspaceError != nil ? 6 : 0) {
            headerBar(summary: summary, itemCount: items.count, isExpanded: isExpanded)

            if let loadError = snapshot.workspaceError {
                workspaceErrorBanner(loadError)
            }

            if isExpanded && !items.isEmpty {
                if snapshot.isOverflowList {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(items) { entry in
                                dockRow(entry)
                            }
                        }
                    }
                    .hcSwipeActionsContainer()
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: Self.maxExpandedListHeight)
                } else {
                    VStack(spacing: 6) {
                        ForEach(items) { entry in
                            dockRow(entry)
                        }
                    }
                    .hcSwipeActionsContainer()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, isExpanded ? 8 : 4)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(
                    isExpanded
                        ? palette.elevated.opacity(palette.isDark ? 0.92 : 0.96)
                        : (palette.isDark ? Color.white.opacity(0.05) : Color.black.opacity(0.03))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(
                            palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06),
                            lineWidth: 0.5
                        )
                )
        )
    }

    private func headerBar(
        summary: UnifiedBackgroundSummary,
        itemCount: Int,
        isExpanded: Bool
    ) -> some View {
        let headerTint: Color = {
            if summary.attention > 0 { return palette.warning }
            if summary.failed > 0 { return palette.danger }
            if summary.running > 0 { return palette.accent }
            return palette.textMuted
        }()

        return HStack(spacing: 6) {
            Button {
                HCHaptics.selection()
                withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                    model.toggleExpanded()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: summary.running > 0 ? "square.stack.3d.up.fill" : "square.stack.3d.up")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(headerTint)
                    Text("后台任务")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize()
                    if let summaryText = summary.summaryText {
                        Text("· \(summaryText)")
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .foregroundStyle(headerTint)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 4)
                    if itemCount > 0 {
                        Text(isExpanded ? "收起" : "展开 (\(itemCount))")
                            .hcFont(.micro, weight: .medium)
                            .foregroundStyle(palette.textMuted)
                            .monospacedDigit()
                            .fixedSize()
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
            .disabled(itemCount == 0)
            .accessibilityLabel(isExpanded ? "收起后台任务列表" : "展开后台任务列表")

            Button("全部") {
                HCHaptics.light()
                scene.openBackgroundTasksSheet()
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(palette.textSecondary)
            .buttonStyle(.borderless)
            .padding(.horizontal, 4)
            .frame(minHeight: 32)
            .fixedSize()
            .accessibilityLabel("打开全部后台任务面板")
        }
    }

    private func workspaceErrorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(palette.warning)
            Text(message)
                .font(.caption2)
                .foregroundStyle(palette.textSecondary)
                .lineLimit(2)
            Spacer(minLength: 4)
            if let wsJid = scene.selectedWorkspaceJid {
                Button("重试") {
                    Task { await scene.accountSession?.loadWorkspaceWorkItems(workspaceJid: wsJid, force: true) }
                }
                .font(.caption2.weight(.semibold))
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.mini)
                .tint(palette.accent)
            }
        }
    }

    @ViewBuilder
    private func dockRow(_ entry: UnifiedBackgroundItem) -> some View {
        switch entry.kind {
        case .delegated:
            if let workItem = entry.workItem {
                delegatedRow(entry: entry, item: workItem)
            }
        case .sdk:
            if let sdkTask = entry.sdkTask {
                sdkTaskRow(entry: entry, task: sdkTask)
            }
        }
    }

    private func delegatedRow(entry: UnifiedBackgroundItem, item: WorkItem) -> some View {
        let presentation = scene.accountSession?.workItemsStore.presentation(for: item) ?? WorkItemPolicy.presentation(for: item)
        let tone = WorkflowTaskCard.badgeTone(for: presentation.tone)
        let isBusy = scene.accountSession?.workItemsStore.busyItemIDs.contains(item.id) ?? true
        let missingEvidence = WorkItemPolicy.isMissingEvidence(item)
        let modelTag = WorkItemPolicy.shortModelLabel(model: item.model, effort: item.effort)

        let expanded = expandedDelegatedIDs.contains(item.id)
        let canFollowup = WorkItemPreviewPolicy.canFollowup(item)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Button {
                    HCHaptics.light()
                    withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                        if expanded {
                            expandedDelegatedIDs.remove(item.id)
                            followupPool.collapse(item.id)
                        } else {
                            expandedDelegatedIDs.insert(item.id)
                        }
                    }
                } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .frame(minWidth: 18, minHeight: 24)
                }
                .accessibilityLabel(expanded ? "收起任务" : "展开任务")
                .foregroundStyle(palette.textMuted)
                if item.seq > 0 {
                    Text("#\(item.seq)")
                        .monospacedDigit()
                        .foregroundStyle(palette.textMuted)
                        .fixedSize()
                }
                Button(entry.title) {
                    HCHaptics.light()
                    previewTarget = WorkItemPreviewTarget(item: item)
                }
                .hcFont(.caption, weight: .semibold)
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(entry.title)
                HCStatusBadge(presentation.stageLabel, tone: tone, showDot: presentation.showsActivityDot)
                    .fixedSize()
                Spacer(minLength: 0)
                Button("详情") {
                    HCHaptics.light()
                    previewTarget = WorkItemPreviewTarget(item: item)
                }
                .fixedSize()
                if canFollowup {
                    Button("引导") {
                        HCHaptics.light()
                        withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                            expandedDelegatedIDs.insert(item.id)
                            followupPool.activate(item.id)
                        }
                    }
                    .fixedSize()
                    .disabled(isBusy)
                }
                if let worker = item.agentId, let workspace = item.workspaceJid ?? scene.selectedWorkspaceJid {
                    Button("查看") {
                        HCHaptics.light()
                        Task { await scene.selectSession(workspaceJid: workspace, sessionId: worker, switchToChat: true) }
                    }
                    .fixedSize()
                }
                if !WorkItemPolicy.isEnded(item) {
                    Button("停止") {
                        HCHaptics.medium()
                        itemPendingStop = item
                    }
                    .foregroundStyle(palette.danger)
                    .fixedSize()
                    .disabled(isBusy)
                }
            }
            .buttonStyle(.plain)
            .hcFont(.micro, weight: .semibold)
            .foregroundStyle(palette.accent)
            if UnifiedBackgroundWorkPolicy.isBlockedWaitingInput(item) {
                Text(entry.statusLabel)
                    .hcFont(.caption, weight: .medium)
                    .foregroundStyle(palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if expanded {
                if missingEvidence || modelTag != nil {
                    HStack(spacing: 6) {
                        if missingEvidence {
                            HCStatusBadge("缺验证", tone: .warning)
                                .fixedSize()
                        }
                        if let modelTag {
                            Text(modelTag)
                                .hcFont(.micro, weight: .medium)
                                .foregroundStyle(palette.textMuted)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Spacer(minLength: 0)
                    }
                }
                if let subtitle = entry.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(subtitle)
                }
                if canFollowup {
                    WorkerFollowupFormView(
                        workItemId: item.id, isBusy: isBusy, compact: true, hideToggleWhenOpen: true,
                        poolBinding: $followupPool,
                        expandedBinding: Binding(
                            get: { followupPool.activeItemID == item.id },
                            set: { open in
                                if open { followupPool.activate(item.id) }
                                else { followupPool.collapse(item.id) }
                            }
                        )
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.canvas.opacity(palette.isDark ? 0.65 : 0.85))
        )
        .hcSwipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                HCHaptics.light()
                previewTarget = WorkItemPreviewTarget(item: item)
            } label: {
                Label("查看详情", systemImage: "doc.text.magnifyingglass")
            }
            .tint(palette.accent)
        }
        .hcSwipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !WorkItemPolicy.isEnded(item) {
                Button(role: .destructive) {
                    HCHaptics.medium()
                    itemPendingStop = item
                } label: {
                    Label("停止任务", systemImage: "stop.circle")
                }
                .tint(palette.danger)
                .disabled(isBusy)
            }
            Button {
                HCHaptics.light()
                previewTarget = WorkItemPreviewTarget(item: item)
            } label: {
                Label("查看详情", systemImage: "doc.text.magnifyingglass")
            }
            .tint(palette.accent)
        }
    }

    private func sdkTaskRow(entry: UnifiedBackgroundItem, task: SessionBackgroundTask) -> some View {
        let kindLabel = UnifiedBackgroundWorkPolicy.sdkKindLabel(for: task.taskType)
        let symbolName = UnifiedBackgroundWorkPolicy.sdkKindSymbolName(for: task.taskType)
        let statusTone = Self.statusBadgeTone(for: entry.status, rawSdkStatus: task.status)
        let actionLabel: String = {
            if task.isSubagentTask {
                return task.status.isRunning || task.hasSubagentTrace ? "活动流" : "详情"
            }
            return task.hasOutputFile || task.hasLiveOutput ? "输出" : "详情"
        }()
        let detailSubtitle: String? = {
            if let sub = entry.subtitle, !sub.isEmpty { return sub }
            if let cmd = task.command?.trimmingCharacters(in: .whitespacesAndNewlines), !cmd.isEmpty {
                return cmd
            }
            return nil
        }()

        return Button {
            HCHaptics.light()
            scene.openBackgroundTasksSheet(focusTaskId: task.id)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .center, spacing: 6) {
                    Image(systemName: symbolName)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(entry.status == .failed ? palette.danger : palette.accent)
                        .fixedSize()
                    Text(entry.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(entry.title)
                    Text(kindLabel)
                        .hcFont(.micro, weight: .medium)
                        .foregroundStyle(palette.textSecondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule().fill(palette.surface)
                        )
                        .fixedSize()
                    if let statusTone {
                        HCStatusBadge(entry.statusLabel, tone: statusTone, showDot: false)
                            .fixedSize()
                    }
                    Spacer(minLength: 4)
                    BackgroundTaskElapsedLabel(
                        startedAtMs: task.startedAt,
                        endedAtMs: task.endedAt,
                        isRunning: task.status.isRunning
                    )
                    Text(actionLabel)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.accent)
                        .fixedSize()
                }
                if let detailSubtitle {
                    Text(detailSubtitle)
                        .font(task.command == detailSubtitle ? .caption2.monospaced() : .caption2)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(detailSubtitle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.canvas.opacity(palette.isDark ? 0.65 : 0.85))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(kindLabel) \(entry.title)，查看\(actionLabel)")
        .hcSwipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button {
                HCHaptics.light()
                scene.openBackgroundTasksSheet(focusTaskId: task.id)
            } label: {
                Label("查看详情", systemImage: "doc.text.magnifyingglass")
            }
            .tint(palette.accent)
        }
    }

    static func shouldShowDockCard(
        snapshot: BackgroundWorkDockSnapshot,
        isExpanded: Bool,
        expandedDelegatedIDs: Set<String>,
        isKeyboardActive: Bool,
        activeFollowupItemID: String?
    ) -> Bool {
        guard snapshot.isVisible else { return false }
        if !isKeyboardActive || snapshot.summary.attention > 0 {
            return true
        }
        guard isExpanded,
              let activeID = activeFollowupItemID,
              expandedDelegatedIDs.contains(activeID) else {
            return false
        }
        return snapshot.items.contains { entry in
            guard let workItem = entry.workItem else { return false }
            return workItem.id == activeID && WorkItemPreviewPolicy.canFollowup(workItem)
        }
    }

    static func statusBadgeTone(
        for status: UnifiedBackgroundStatus,
        rawSdkStatus: SessionBackgroundTaskStatus? = nil
    ) -> HCStatusTone? {
        if case .unknown = rawSdkStatus {
            return .neutral
        }
        switch status {
        case .attention: return .warning
        case .failed: return .danger
        case .completed: return .success
        case .stopped: return .neutral
        case .running: return nil
        }
    }
}

/// Zero-layout observer leaf that reads per-session store dependencies and feeds versioned inputs
/// into `BackgroundWorkDockModel`, keeping `BackgroundWorkDockView.body` completely free of
/// cross-store sorting/filtering and isolating SDK task observation strictly to `activeSessionKey`.
private struct BackgroundWorkDockObserver: View {
    @Environment(SceneSession.self) private var scene
    let model: BackgroundWorkDockModel

    private struct Trigger: Equatable {
        let sessionKey: String
        let includeDelegated: Bool
        let workItemsRevision: UInt64
        let sdkTasksRevision: UInt64
        let lastMessageId: String?
        let messageCount: Int
        let workspaceError: String?
    }

    var body: some View {
        let trigger = currentTrigger()
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                model.sync(inputs: gatherInputs())
            }
            .onChange(of: trigger, initial: true) { _, _ in
                model.sync(inputs: gatherInputs())
            }
            .task(id: scene.activeSessionKey) {
                guard let wsJid = scene.selectedWorkspaceJid,
                      let sid = scene.selectedSessionId else { return }
                await scene.accountSession?.loadBackgroundTasksIfStale(
                    workspaceJid: wsJid,
                    sessionId: sid
                )
            }
    }

    private func currentTrigger() -> Trigger {
        guard let account = scene.accountSession, !account.isClosed,
              let key = scene.activeSessionKey,
              let ws = scene.selectedWorkspace else {
            return Trigger(
                sessionKey: "",
                includeDelegated: false,
                workItemsRevision: 0,
                sdkTasksRevision: 0,
                lastMessageId: nil,
                messageCount: 0,
                workspaceError: nil
            )
        }
        let isGuest = account.store.currentUser?.role == "guest"
        let includeDelegated = !isGuest
            && (ws.workMode == "multi" || account.workItemsStore.hasKnownItems(in: ws.jid))
        let workItemsRevision = includeDelegated ? account.workItemsStore.workspaceRevisionCell(for: ws.jid).revision : 0
        let sdkCell = isGuest ? nil : account.backgroundTasksStore.cell(for: key)
        let messages = scene.activeMessages
        return Trigger(
            sessionKey: key,
            includeDelegated: includeDelegated,
            workItemsRevision: workItemsRevision,
            sdkTasksRevision: sdkCell?.revision ?? 0,
            lastMessageId: messages.last?.id,
            messageCount: messages.count,
            workspaceError: includeDelegated ? account.workItemsStore.workspaceErrors[ws.jid] : nil
        )
    }

    private func gatherInputs() -> BackgroundWorkDockInputs {
        guard let account = scene.accountSession, !account.isClosed,
              let key = scene.activeSessionKey,
              let sid = scene.selectedSessionId,
              let ws = scene.selectedWorkspace else {
            return .empty()
        }
        let isGuest = account.store.currentUser?.role == "guest"
        if isGuest {
            return .empty(sessionKey: key, sessionId: sid)
        }
        let includeDelegated = ws.workMode == "multi" || account.workItemsStore.hasKnownItems(in: ws.jid)
        let workItems = includeDelegated ? (account.workItemsStore.itemsByWorkspace[ws.jid] ?? []) : []
        let workItemsRevision = includeDelegated ? account.workItemsStore.workspaceRevisionCell(for: ws.jid).revision : 0
        let sdkCell = account.backgroundTasksStore.cell(for: key)
        let personWroteAtMs = UnifiedBackgroundWorkPolicy.lastPersonMessageAtMs(in: scene.activeMessages)
        return BackgroundWorkDockInputs(
            sessionKey: key,
            sessionId: sid,
            includeDelegated: includeDelegated,
            workItems: workItems,
            workItemsRevision: workItemsRevision,
            sdkTasks: sdkCell.tasks,
            sdkTasksRevision: sdkCell.revision,
            personWroteAtMs: personWroteAtMs,
            workspaceError: includeDelegated ? account.workItemsStore.workspaceErrors[ws.jid] : nil
        )
    }
}
