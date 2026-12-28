import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Pure view-model projection for the Auto Dream status card shown at the top of
/// `MemoryFeatureView`, keeping status wording and tone mapping deterministic and unit-testable.
struct MemoryAutoDreamBannerPresentation: Sendable, Equatable {
    let switchLabel: String
    let modeLabel: String
    let statusLabel: String
    let statusTone: HCStatusTone
    let showsActivityDot: Bool
    let lastConsolidatedText: String
    let detailCaption: String?
    let optInSummary: String
    let modelDisplayLabel: String
    let pendingProgressText: String?
    let latestSummaryText: String?

    static func usageSourceDisplayName(_ rawSource: String) -> String {
        switch rawSource.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "memory_dream": "自动记忆整理"
        case "chat": "对话"
        case "automation": "自动化"
        case "work_item": "后台任务"
        default: rawSource
        }
    }

    static func make(from status: WorkspaceMemoryDreamStatus) -> MemoryAutoDreamBannerPresentation {
        let switchLabel = status.config.enabled ? "已开启" : "已关闭"
        let modeLabel: String = {
            switch status.config.mode {
            case .auto: return "自动应用"
            case .propose: return "提议确认"
            case .unknown: return "自定义模式"
            }
        }()

        let effective = status.effectiveStatus
        let statusLabel: String
        let statusTone: HCStatusTone
        let showsActivityDot: Bool

        switch effective {
        case .running:
            statusLabel = "进行中"
            statusTone = .accent
            showsActivityDot = true
        case .changed:
            statusLabel = "已整理"
            statusTone = .success
            showsActivityDot = false
        case .noChange:
            statusLabel = "无变更"
            statusTone = .neutral
            showsActivityDot = false
        case .blocked:
            statusLabel = "熔断阻塞"
            statusTone = .warning
            showsActivityDot = false
        case .failed:
            statusLabel = "失败"
            statusTone = .danger
            showsActivityDot = false
        case .dryRun:
            statusLabel = "仅预览"
            statusTone = .neutral
            showsActivityDot = false
        case .unknown:
            statusLabel = "状态未知"
            statusTone = .neutral
            showsActivityDot = false
        case .none:
            statusLabel = "尚未整理"
            statusTone = .neutral
            showsActivityDot = false
        }

        let lastConsolidatedText: String = {
            if let raw = nonEmpty(status.state.lastConsolidatedAt) {
                return LocalDateTimeFormatter.string(from: raw)
            }
            return "尚未整理"
        }()

        let matchingRun: MemoryDreamRunRecord? = {
            guard let effective else { return nil }
            if let lastRunId = nonEmpty(status.state.lastRunId),
               let exact = status.runs.first(where: { $0.id == lastRunId }),
               exact.status == effective {
                return exact
            }
            if let first = status.runs.first, first.status == effective {
                return first
            }
            return nil
        }()

        let pendingProgressText = status.metrics.map { metrics in
            let progress = "待整理会话 \(metrics.pendingSessions)/\(max(1, status.config.minSessions))"
            guard let gate = metrics.gate, !gate.allowed else { return progress }
            let reason = nonEmpty(gate.reason).flatMap(localizedGateReason) ?? "暂未满足整理条件"
            return "\(progress) · \(reason)"
        }
        let latestSummaryText = nonEmpty(matchingRun?.summary)
        let detailCaption: String? = {
            if effective == .running {
                let activeRun = status.runs.first(where: { $0.status == .running })
                return nonEmpty(activeRun?.summary) ?? "正在整理工作区记忆…"
            }
            if effective == .blocked || effective == .failed {
                if let reason = nonEmpty(status.state.lastReason)
                    ?? nonEmpty(matchingRun?.reason)
                    ?? nonEmpty(matchingRun?.summary) {
                    return reason
                }
                return effective == .blocked ? "触发高变动保护熔断，请在 Web 中审阅处理" : "上次自动整理失败，请在 Web 中查看详情"
            }
            return latestSummaryText ?? nonEmpty(status.metrics?.gate?.reason).flatMap(localizedGateReason)
        }()

        return MemoryAutoDreamBannerPresentation(
            switchLabel: switchLabel,
            modeLabel: modeLabel,
            statusLabel: statusLabel,
            statusTone: statusTone,
            showsActivityDot: showsActivityDot,
            lastConsolidatedText: lastConsolidatedText,
            detailCaption: detailCaption,
            optInSummary: status.config.enabled ? "已开启 · \(modeLabel)" : "未开启（默认关闭 · \(modeLabel)）",
            modelDisplayLabel: nonEmpty(status.config.model)
                ?? nonEmpty(status.config.modelConfigId).map { "自定义配置（\($0)）" }
                ?? "默认轻量模型",
            pendingProgressText: pendingProgressText,
            latestSummaryText: latestSummaryText
        )
    }

    private static func nonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    static func localizedGateReason(_ raw: String) -> String? {
        switch raw {
        case "disabled": return "自动整理已关闭"
        case "cooldown": return "冷却期内，暂未到达下次整理窗口"
        case "failure_backoff": return "上次失败或熔断，退避等待中"
        case "conversation_busy": return "工作区会话运行中，稍后再整理"
        case "insufficient_sessions": return "新增活跃会话数未达触发阈值"
        case "no_delta": return "暂无新增对话或记忆变动"
        default: return nil
        }
    }
}

struct MemoryAutoDreamBannerView: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let status: WorkspaceMemoryDreamStatus
    let workspaceJid: String
    let screen: WorkspaceMemoryScreenModel
    let account: AccountSession?

    var body: some View {
        let model = MemoryAutoDreamBannerPresentation.make(from: status)
        let stacked = dynamicTypeSize.isAccessibilitySize
        let headerLayout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 8))

        VStack(alignment: .leading, spacing: 10) {
            headerLayout {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .hcFont(.meta, weight: .semibold)
                        .foregroundStyle(status.config.enabled ? palette.accent : palette.textMuted)
                        .accessibilityHidden(true)
                    Text("自动记忆整理")
                        .hcFont(.meta, weight: .semibold)
                        .foregroundStyle(palette.textPrimary)
                }
                if !stacked { Spacer(minLength: 4) }
                HCStatusBadge(
                    model.statusLabel,
                    tone: model.statusTone,
                    showDot: model.showsActivityDot
                )
                .fixedSize()
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(model.optInSummary)
                    .hcFont(.caption, weight: .medium)
                Text("上次整理：\(model.lastConsolidatedText)")
                    .monospacedDigit()
                    .foregroundStyle(palette.textMuted)
                Text("整理模型：\(model.modelDisplayLabel)")
                if let progress = model.pendingProgressText {
                    Text(progress)
                        .monospacedDigit()
                }
                if let detail = model.detailCaption, detail != model.latestSummaryText,
                   model.showsActivityDot || model.statusTone == .warning || model.statusTone == .danger {
                    Text(detail)
                        .foregroundStyle(palette.textPrimary)
                }
                if let summary = model.latestSummaryText {
                    Text("最近摘要：\(summary)")
                        .foregroundStyle(palette.textPrimary)
                }
            }
            .hcFont(.caption)
            .foregroundStyle(palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)

            Divider()

            if screen.canWriteDream {
                MemoryDreamControls(
                    screen: screen, account: account, jid: workspaceJid, config: status.config,
                    isDisabled: screen.isMutatingDream || screen.isDreamRunning
                )
            }
            if screen.isMutatingDream { ProgressView().controlSize(.small) }
            if let notice = screen.dreamActionNotice {
                Text(notice).hcFont(.caption).foregroundStyle(palette.textSecondary)
            }
            if let error = screen.dreamActionError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .hcFont(.caption, weight: .medium)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let run = screen.blockedRun, run.summary == nil || run.summary != model.latestSummaryText {
                Text(run.summary ?? "请在 Web 中审阅变更后再试。").hcFont(.caption)
            }

            OpenInWebButton(
                title: "在 Web 中配置",
                route: .memory(workspaceJid: workspaceJid),
                systemImage: "safari"
            )
            .buttonStyle(.borderless)
            .hcFont(.caption, weight: .semibold)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .hcPaperCard(cornerRadius: 14)
    }
}

private struct MemoryDreamControls: View {
    let screen: WorkspaceMemoryScreenModel
    let account: AccountSession?
    let jid: String
    let config: MemoryDreamConfig
    let isDisabled: Bool
    @State private var undoRun: MemoryDreamRunRecord?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("自动整理", isOn: Binding(get: { config.enabled }, set: { enabled in
                guard enabled != config.enabled else { return }
                HCHaptics.light()
                Task { await screen.updateDreamConfig(for: account, workspaceJid: jid, enabled: enabled) }
            }))
            Picker("整理模式", selection: Binding(get: { config.mode }, set: { mode in
                guard mode != config.mode, mode != .unknown else { return }
                HCHaptics.light()
                Task { await screen.updateDreamConfig(for: account, workspaceJid: jid, mode: mode) }
            })) {
                Text("提议确认").tag(MemoryDreamMode.propose)
                Text("自动应用").tag(MemoryDreamMode.auto)
                if config.mode == .unknown { Text("其他").tag(MemoryDreamMode.unknown) }
            }
            .pickerStyle(.segmented)

            HStack {
                Button("预览整理") {
                    HCHaptics.light()
                    Task { await screen.previewDream(for: account, workspaceJid: jid) }
                }
                Button("立即整理") {
                    HCHaptics.light()
                    Task { await screen.runDreamNow(for: account, workspaceJid: jid) }
                }
            }
            .buttonStyle(.bordered)
            if let run = screen.latestUndoableRun {
                Button("撤回上次整理") { undoRun = run }
                    .buttonStyle(.borderless)
            }
        }
        .disabled(isDisabled)
        .controlSize(.small)
        .hcFont(.meta)
        .confirmationDialog("撤回这次整理？", isPresented: Binding(
            get: { undoRun != nil }, set: { if !$0 { undoRun = nil } }
        ), titleVisibility: .visible, presenting: undoRun) { run in
            Button("撤回整理", role: .destructive) {
                HCHaptics.medium()
                Task { await screen.undoDreamRun(runId: run.id, for: account, workspaceJid: jid) }
            }
            Button("取消", role: .cancel) {}
        } message: { run in
            let rawStamp = (run.finishedAt ?? run.startedAt)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail: String = {
                guard let rawStamp, !rawStamp.isEmpty else { return "" }
                return "批次 \(LocalDateTimeFormatter.string(from: rawStamp))："
            }()
            Text("\(detail)将恢复整理前的记忆。如有后续手动编辑，服务器会停止撤回。")
        }
        .sheet(isPresented: Binding(
            get: { screen.dryRunPreview != nil }, set: { if !$0 { screen.dryRunPreview = nil } }
        )) {
            if let preview = screen.dryRunPreview {
                MemoryAutoDreamPreviewSheet(result: preview)
            }
        }
    }
}
