import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Full per-session Background Tasks Sheet displaying all delegated Workers and SDK background
/// tasks grouped into fail-visible Attention, Running, and Ended sections, with push navigation
/// into SDK output tails and subagent activity.
struct BackgroundTasksSheetView: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let request: BackgroundTasksSheetRequest

    @State private var navigationPath: [String] = []
    @State private var didApplyInitialFocus = false
    @State private var endedManualOpen: Bool?
    @State private var previewTarget: WorkItemPreviewTarget?
    @State private var itemPendingStop: WorkItem?
    @State private var activeRefreshCount = 0
    @State private var cachedSections: UnifiedBackgroundPanelSections = .empty

    private var isRefreshing: Bool {
        activeRefreshCount > 0
    }

    private struct SectionsTrigger: Equatable {
        let includeDelegated: Bool
        let workItemsRevision: UInt64
        let sdkTasksRevision: UInt64
    }

    private var sessionKey: String {
        SessionAddress.runtimeJid(workspaceJid: request.workspaceJid, sessionId: request.sessionId)
    }

    private var includeDelegated: Bool {
        guard let account = scene.accountSession, !account.isClosed else { return false }
        guard account.store.currentUser?.role != "guest" else { return false }
        if account.store.workspaces.first(where: { $0.jid == request.workspaceJid })?.workMode == "multi" {
            return true
        }
        return account.workItemsStore.hasKnownItems(in: request.workspaceJid)
    }

    private var sectionsTrigger: SectionsTrigger {
        guard let account = scene.accountSession, !account.isClosed else {
            return SectionsTrigger(includeDelegated: false, workItemsRevision: 0, sdkTasksRevision: 0)
        }
        let delegated = includeDelegated
        let workRev = delegated ? account.workItemsStore.workspaceRevisionCell(for: request.workspaceJid).revision : 0
        let sdkRev = account.backgroundTasksStore.cell(for: sessionKey).revision
        return SectionsTrigger(includeDelegated: delegated, workItemsRevision: workRev, sdkTasksRevision: sdkRev)
    }

    private func recomputeSections() {
        guard let account = scene.accountSession, !account.isClosed else {
            cachedSections = .empty
            return
        }
        let delegated = includeDelegated
        let workItems = delegated ? (account.workItemsStore.itemsByWorkspace[request.workspaceJid] ?? []) : []
        let sdkTasks = account.backgroundTasksStore.cell(for: sessionKey).tasks
        cachedSections = UnifiedBackgroundWorkPolicy.selectPanelSections(
            workItems: workItems,
            sdkTasks: sdkTasks,
            sessionId: request.sessionId,
            includeDelegated: delegated
        )
    }

    var body: some View {
        NavigationStack(path: $navigationPath) {
            contentView
                .navigationTitle("后台任务")
                #if canImport(UIKit)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .automatic) {
                        Button {
                            Task { await refreshAll(force: true) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(isRefreshing)
                        .accessibilityLabel("刷新后台任务")
                    }
                    HCSheetClose(doneOnMac: true) { dismiss() }
                }
                .navigationDestination(for: String.self) { taskId in
                    BackgroundTaskLogDetailView(
                        workspaceJid: request.workspaceJid,
                        sessionId: request.sessionId,
                        taskId: taskId
                    )
                }
        }
        .hcLargeContentSheetSizing()
        .onChange(of: sectionsTrigger, initial: true) { _, _ in
            recomputeSections()
        }
        .task {
            if !didApplyInitialFocus, let focusTaskId = request.focusTaskId, !focusTaskId.isEmpty {
                didApplyInitialFocus = true
                navigationPath = [focusTaskId]
            }
            await refreshAll(force: false)
        }
        .sheet(item: $previewTarget) { target in
            WorkItemPreviewSheet(
                itemId: target.id, fallbackItem: target.item,
                onOpenWorkerSession: { workspace, worker in
                    dismiss()
                    Task { await scene.selectSession(workspaceJid: workspace, sessionId: worker, switchToChat: true) }
                },
                onOpenFullQueue: {
                    dismiss()
                    scene.openPlatformDestination(.workItems)
                }
            )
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

    @ViewBuilder
    private var contentView: some View {
        let current = cachedSections
        if current.all.isEmpty {
            ContentUnavailableView {
                Label("暂无后台任务", systemImage: "square.stack.3d.up")
            } description: {
                Text("派发给 Worker 的任务与后台命令、监视器、子代理会统一在此实时显示。")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.canvas)
        } else {
            let hasActive = !current.attention.isEmpty || !current.running.isEmpty
            let hasEndedFailure = current.ended.contains(where: { $0.status == .failed })
            let endedDefaultOpen = !hasActive
                || hasEndedFailure
                || current.ended.count <= UnifiedBackgroundWorkPolicy.autoExpandMax
            let isEndedOpen = endedManualOpen ?? endedDefaultOpen

            List {
                if !current.attention.isEmpty {
                    Section {
                        ForEach(current.attention) { entry in
                            sheetRow(entry)
                        }
                    } header: {
                        sectionHeader(title: "等你处理", count: current.attention.count, tint: palette.warning)
                    }
                }

                if !current.running.isEmpty {
                    Section {
                        ForEach(current.running) { entry in
                            sheetRow(entry)
                        }
                    } header: {
                        sectionHeader(title: "运行中", count: current.running.count, tint: palette.accent)
                    }
                }

                if !current.ended.isEmpty {
                    Section {
                        if isEndedOpen {
                            ForEach(current.ended) { entry in
                                sheetRow(entry)
                            }
                        }
                    } header: {
                        Button {
                            HCHaptics.selection()
                            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                endedManualOpen = !isEndedOpen
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "chevron.right")
                                    .hcFont(.micro, weight: .semibold)
                                    .rotationEffect(.degrees(isEndedOpen ? 90 : 0))
                                Text("已结束")
                                Spacer(minLength: 4)
                                Text("\(current.ended.count)")
                                    .monospacedDigit()
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textSecondary)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .refreshable {
                await refreshAll(force: true)
            }
        }
    }

    private func sectionHeader(title: String, count: Int, tint: Color) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .foregroundStyle(tint)
            Spacer(minLength: 4)
            Text("\(count)")
                .monospacedDigit()
                .foregroundStyle(palette.textMuted)
        }
        .font(.caption.weight(.semibold))
    }

    @ViewBuilder
    private func sheetRow(_ entry: UnifiedBackgroundItem) -> some View {
        switch entry.kind {
        case .delegated:
            if let workItem = entry.workItem {
                delegatedRow(entry: entry, item: workItem)
            }
        case .sdk:
            if let sdkTask = entry.sdkTask {
                sdkRow(entry: entry, task: sdkTask)
            }
        }
    }

    private func delegatedRow(entry: UnifiedBackgroundItem, item: WorkItem) -> some View {
        let presentation = scene.accountSession?.workItemsStore.presentation(for: item) ?? WorkItemPolicy.presentation(for: item)
        let tone = WorkflowTaskCard.badgeTone(for: presentation.tone)
        let isBusy = scene.accountSession?.workItemsStore.busyItemIDs.contains(item.id) ?? true
        let missingEvidence = WorkItemPolicy.isMissingEvidence(item)
        let modelTag = WorkItemPolicy.shortModelLabel(model: item.model, effort: item.effort)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 6) {
                if item.seq > 0 {
                    Text("#\(item.seq)")
                        .hcFont(.micro, weight: .semibold)
                        .monospacedDigit()
                        .foregroundStyle(palette.textMuted)
                }
                Button(entry.title) {
                    HCHaptics.light()
                    previewTarget = WorkItemPreviewTarget(item: item)
                }
                .buttonStyle(.plain)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.textPrimary)
                .lineLimit(2)
                Spacer(minLength: 4)
                if !UnifiedBackgroundWorkPolicy.isBlockedWaitingInput(item) {
                    HCStatusBadge(entry.statusLabel, tone: tone, showDot: presentation.showsActivityDot)
                        .fixedSize()
                }
            }

            if UnifiedBackgroundWorkPolicy.isBlockedWaitingInput(item) {
                Text(entry.statusLabel)
                    .hcFont(.caption, weight: .medium)
                    .foregroundStyle(palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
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
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(3)
            }

            if WorkItemPreviewPolicy.canFollowup(item) {
                WorkerFollowupFormView(workItemId: item.id, isBusy: isBusy, compact: true)
            }

            HStack(spacing: 12) {
                Button("详情") {
                    HCHaptics.light()
                    previewTarget = WorkItemPreviewTarget(item: item)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.accent)
                .buttonStyle(.plain)
                if let workerSessionId = item.agentId {
                    let wsJid = item.workspaceJid ?? request.workspaceJid
                    Button("查看会话") {
                        HCHaptics.light()
                        dismiss()
                        Task {
                            await scene.selectSession(
                                workspaceJid: wsJid,
                                sessionId: workerSessionId,
                                switchToChat: true
                            )
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.accent)
                    .buttonStyle(.plain)
                }

                Button("任务队列") {
                    HCHaptics.light()
                    dismiss()
                    scene.openPlatformDestination(.workItems)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.textSecondary)
                .buttonStyle(.plain)

                if !WorkItemPolicy.isEnded(item) {
                    Spacer(minLength: 4)
                    Button("停止") {
                        HCHaptics.medium()
                        itemPendingStop = item
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.danger)
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                }
            }
            .padding(.top, 2)
        }
        .padding(.vertical, 4)
    }

    private func sdkRow(entry: UnifiedBackgroundItem, task: SessionBackgroundTask) -> some View {
        let kindLabel = UnifiedBackgroundWorkPolicy.sdkKindLabel(for: task.taskType)
        let symbolName = UnifiedBackgroundWorkPolicy.sdkKindSymbolName(for: task.taskType)
        let statusTone = BackgroundWorkDockView.statusBadgeTone(for: entry.status, rawSdkStatus: task.status)

        return NavigationLink(value: task.id) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .center, spacing: 6) {
                    Image(systemName: symbolName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(entry.status == .failed ? palette.danger : palette.accent)
                    Text(entry.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    BackgroundTaskElapsedLabel(
                        startedAtMs: task.startedAt,
                        endedAtMs: task.endedAt,
                        isRunning: task.status.isRunning
                    )
                }

                HStack(spacing: 6) {
                    Text(kindLabel)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(palette.textSecondary)
                    if task.isSubagentTask && (task.status.isRunning || task.hasSubagentTrace) {
                        Text("· 可查看活动流")
                            .font(.caption2)
                            .foregroundStyle(palette.accent)
                    } else if !task.isSubagentTask && (task.hasOutputFile || task.hasLiveOutput) {
                        Text("· 可查看输出")
                            .font(.caption2)
                            .foregroundStyle(palette.accent)
                    }
                    if let tool = task.lastToolName, !tool.isEmpty {
                        Text("· \(tool)")
                            .font(.caption2)
                            .foregroundStyle(palette.textMuted)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if let statusTone {
                        HCStatusBadge(entry.statusLabel, tone: statusTone, showDot: false)
                    }
                }

                if let summary = task.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(2)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private func refreshAll(force: Bool) async {
        guard let account = scene.accountSession, !account.isClosed else { return }
        activeRefreshCount += 1
        defer { activeRefreshCount = max(0, activeRefreshCount - 1) }
        async let sdkLoad: Void = account.loadBackgroundTasksIfStale(
            workspaceJid: request.workspaceJid,
            sessionId: request.sessionId,
            force: force
        )
        if includeDelegated {
            async let workLoad: Void = account.loadWorkspaceWorkItems(
                workspaceJid: request.workspaceJid,
                force: force,
                ignoreNotFoundOrForbidden: true
            )
            _ = await (sdkLoad, workLoad)
        } else {
            await sdkLoad
        }
    }
}
