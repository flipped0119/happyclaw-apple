import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Pure view-model projection for the read-only Auto Dream status card shown at the top of
/// `MemoryFeatureView`, keeping status wording and tone mapping deterministic and unit-testable.
struct MemoryAutoDreamBannerPresentation: Sendable, Equatable {
    let switchLabel: String
    let modeLabel: String
    let statusLabel: String
    let statusTone: HCStatusTone
    let showsActivityDot: Bool
    let lastConsolidatedText: String
    let detailCaption: String?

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
            if let summary = nonEmpty(matchingRun?.summary) {
                return summary
            }
            if let gateReason = nonEmpty(status.metrics?.gate?.reason),
               let localizedGate = localizedGateReason(gateReason) {
                return localizedGate
            }
            if let pending = status.metrics?.pendingSessions, pending > 0 {
                return "待整理新增会话 \(pending) 个"
            }
            return nil
        }()

        return MemoryAutoDreamBannerPresentation(
            switchLabel: switchLabel,
            modeLabel: modeLabel,
            statusLabel: statusLabel,
            statusTone: statusTone,
            showsActivityDot: showsActivityDot,
            lastConsolidatedText: lastConsolidatedText,
            detailCaption: detailCaption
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

/// Compact read-only Auto Dream status card shown at the top of `MemoryFeatureView`.
/// Editing settings, dry-run previews, applying, and undoing stay on HappyClaw Web.
struct MemoryAutoDreamBannerView: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let status: WorkspaceMemoryDreamStatus
    let workspaceJid: String

    var body: some View {
        let model = MemoryAutoDreamBannerPresentation.make(from: status)
        let stacked = dynamicTypeSize.isAccessibilitySize
        let stackedMeta = stacked || dynamicTypeSize >= .xxLarge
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

            VStack(alignment: .leading, spacing: 4) {
                if stackedMeta {
                    Text("\(model.switchLabel) · \(model.modeLabel)")
                        .hcFont(.caption, weight: .medium)
                        .foregroundStyle(palette.textSecondary)
                    Text("上次整理：\(model.lastConsolidatedText)")
                        .hcFont(.caption)
                        .foregroundStyle(palette.textMuted)
                        .monospacedDigit()
                } else {
                    HStack(spacing: 6) {
                        Text("\(model.switchLabel) · \(model.modeLabel)")
                            .hcFont(.caption, weight: .medium)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                        Text("·")
                            .hcFont(.caption)
                            .foregroundStyle(palette.textMuted)
                            .accessibilityHidden(true)
                        Text("上次整理：\(model.lastConsolidatedText)")
                            .hcFont(.caption)
                            .foregroundStyle(palette.textMuted)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }

                if let caption = model.detailCaption, !caption.isEmpty {
                    Text(caption)
                        .hcFont(.caption)
                        .foregroundStyle(
                            model.statusTone == .warning || model.statusTone == .danger
                                ? palette.textPrimary
                                : palette.textSecondary
                        )
                        .lineLimit(stacked ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()

            OpenInWebButton(
                title: "在 Web 中配置或执行整理",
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
