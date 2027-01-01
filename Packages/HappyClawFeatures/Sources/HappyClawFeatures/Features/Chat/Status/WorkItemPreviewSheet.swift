import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

struct WorkItemPreviewTarget: Identifiable {
    let item: WorkItem
    var id: String { item.id }
}

struct WorkItemPreviewSheet: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingStop = false
    @State private var stopError: String?
    @State private var loadError: String?
    @State private var loading = true

    let itemId: String
    var fallbackItem: WorkItem?
    var onOpenWorkerSession: ((String, String) -> Void)?
    var onOpenFullQueue: (() -> Void)?

    var body: some View {
        let store = scene.accountSession?.workItemsStore
        let item = store?.detailsByID[itemId] ?? store?.item(id: itemId) ?? fallbackItem
        let busy = store?.busyItemIDs.contains(itemId) ?? true
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let item {
                        PreviewMetadata(item: item)
                        PreviewSummary(item: item)
                        if WorkItemPreviewPolicy.canFollowup(item) {
                            WorkerFollowupFormView(
                                workItemId: item.id, isBusy: busy, defaultOpen: true, hideToggleWhenOpen: true
                            )
                            .id(item.id)
                            .padding(14)
                            .hcPaperCard()
                        }
                    }
                    PreviewTimeline(
                        allEvents: store?.eventsByID[itemId] ?? [],
                        loading: loading, error: loadError,
                        retry: { Task { await load() } }
                    )
                }
                .padding()
            }
            .background(palette.canvas)
            .hcSafeAreaBar(edge: .bottom, spacing: 0) {
                if let item {
                    HStack(spacing: 10) {
                        if let worker = item.agentId, let workspace = item.workspaceJid ?? scene.selectedWorkspaceJid {
                            Button("查看 Worker 会话") {
                                HCHaptics.light()
                                dismiss()
                                if let onOpenWorkerSession {
                                    onOpenWorkerSession(workspace, worker)
                                } else {
                                    Task {
                                        await scene.selectSession(
                                            workspaceJid: workspace, sessionId: worker, switchToChat: true
                                        )
                                    }
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        Button("打开任务队列") {
                            HCHaptics.light()
                            dismiss()
                            if let onOpenFullQueue { onOpenFullQueue() }
                            else { scene.openPlatformDestination(.workItems) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Spacer(minLength: 0)
                        if !WorkItemPolicy.isEnded(item) {
                            Button("停止", role: .destructive) {
                                HCHaptics.medium()
                                confirmingStop = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(palette.danger)
                            .disabled(busy)
                            .confirmationDialog(
                                "停止后台任务「\(item.title)」？", isPresented: $confirmingStop, titleVisibility: .visible
                            ) {
                                Button("停止任务", role: .destructive) {
                                    Task {
                                        let result = await scene.accountSession?.actOnWorkItem(item, approve: false) ?? .notSent
                                        switch result {
                                        case .succeeded: break
                                        case let .failed(message): stopError = message
                                        case .busy: stopError = "任务正在处理其他请求，请稍后再试"
                                        case .notSent: stopError = "停止请求未发送，请检查连接"
                                        }
                                    }
                                }
                                Button("取消", role: .cancel) {}
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.bar)
                }
            }
            .navigationTitle("任务详情")
            #if canImport(UIKit)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { HCSheetClose(doneOnMac: true) { dismiss() } }
        }
        .hcAdaptiveSheetFrame(minWidth: 460, idealWidth: 560, minHeight: 480, idealHeight: 620)
        .alert("停止任务失败", isPresented: Binding(
            get: { stopError != nil },
            set: { if !$0 { stopError = nil } }
        )) {
            Button("好", role: .cancel) { stopError = nil }
        } message: {
            Text(stopError ?? "")
        }
        .task(id: itemId) { await load() }
    }

    private func load() async {
        loading = true
        loadError = nil
        defer { loading = false }
        switch await scene.accountSession?.loadWorkItem(id: itemId) ?? .notSent {
        case .succeeded: break
        case let .failed(message): loadError = message
        case .notSent: loadError = "未能加载任务详情，请检查连接"
        case .busy: loadError = "正在处理其他请求，请稍后重试"
        }
    }
}

private struct PreviewMetadata: View {
    @Environment(\.hcPalette) private var palette
    let item: WorkItem

    var body: some View {
        let presentation = WorkItemPolicy.presentation(for: item)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if item.seq > 0 { Text("#\(item.seq)").foregroundStyle(palette.textMuted) }
                Text(item.title).font(.headline).foregroundStyle(palette.textPrimary)
                Spacer(minLength: 0)
                HCStatusBadge(
                    presentation.stageLabel, tone: WorkflowTaskCard.badgeTone(for: presentation.tone),
                    showDot: presentation.showsActivityDot
                )
            }
            if let workspace = nonEmpty(item.workspaceName) ?? nonEmpty(item.workspaceJid) {
                LabeledContent("工作区", value: workspace)
            }
            if let origin = nonEmpty(item.originSessionName) ?? nonEmpty(item.originAgentId) {
                LabeledContent("来源会话", value: origin)
            }
            if let model = WorkItemPolicy.shortModelLabel(model: item.model, effort: item.effort) {
                LabeledContent("执行模型") { HCStatusBadge(model, tone: .neutral) }
            }
            if let created = nonEmpty(item.createdAt) {
                LabeledContent("创建", value: LocalDateTimeFormatter.string(from: created))
            }
            if let updated = nonEmpty(item.updatedAt) {
                LabeledContent("更新", value: LocalDateTimeFormatter.string(from: updated))
            }
            if let ended = nonEmpty(item.endedAt) {
                LabeledContent("结束", value: LocalDateTimeFormatter.string(from: ended))
            }
        }
        .font(.subheadline)
        .foregroundStyle(palette.textSecondary)
        .padding(14)
        .hcPaperCard()
    }

    private func nonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

private struct PreviewSummary: View {
    @Environment(\.hcPalette) private var palette
    let item: WorkItem

    var body: some View {
        let failed = WorkItemPolicy.presentation(for: item).visualState == .failed
        let summaryText = item.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let attentionText = item.attention?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        VStack(alignment: .leading, spacing: 8) {
            Text("摘要").font(.headline)
            if !summaryText.isEmpty {
                Text(summaryText).foregroundStyle(palette.textSecondary)
            } else if attentionText.isEmpty {
                Text("暂无摘要").foregroundStyle(palette.textMuted)
            }
            if !attentionText.isEmpty {
                Text(attentionText).foregroundStyle(failed ? palette.danger : palette.warning)
            }
            if WorkItemPolicy.isMissingEvidence(item) { WorkItemMissingEvidenceCallout() }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .overlay(alignment: .leading) {
            if failed || item.stage == "blocked" || !attentionText.isEmpty {
                Capsule().fill(failed ? palette.danger : palette.warning).frame(width: 3).padding(.vertical, 10)
            }
        }
        .hcPaperCard()
    }
}

private struct PreviewTimeline: View {
    @Environment(\.hcPalette) private var palette
    let allEvents: [WorkItemEvent]
    let loading: Bool
    let error: String?
    let retry: () -> Void

    var body: some View {
        let events = WorkItemPreviewPolicy.recentTimelineEvents(from: allEvents)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("时间线").font(.headline)
                if loading { ProgressView().controlSize(.small) }
            }
            if let error {
                HStack {
                    Label(error, systemImage: "exclamationmark.circle").foregroundStyle(palette.danger)
                    Button("重试", action: retry)
                }
            } else if events.isEmpty && !loading {
                Text("暂无事件").foregroundStyle(palette.textMuted)
            }
            ForEach(events) { event in
                HStack(alignment: .top, spacing: 8) {
                    Circle().fill(palette.accent).frame(width: 7, height: 7).padding(.top, 6)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(WorkItemPreviewPolicy.eventKindLabel(for: event.kind))
                                .hcFont(.caption, weight: .semibold)
                            if let state = WorkItemPreviewPolicy.reportStateLabel(for: event.state) {
                                HCStatusBadge(state, tone: .neutral)
                            }
                            Spacer(minLength: 0)
                            Text(LocalDateTimeFormatter.string(from: event.createdAt))
                                .hcFont(.micro)
                                .foregroundStyle(palette.textMuted)
                        }
                        if !event.text.isEmpty {
                            Text(event.text).font(.subheadline).foregroundStyle(palette.textSecondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            if events.count < allEvents.count {
                Text("仅显示最近 \(WorkItemPreviewPolicy.maxTimelineEvents) 条（共 \(allEvents.count) 条）")
                    .hcFont(.caption)
                    .foregroundStyle(palette.textMuted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .hcPaperCard()
    }
}
