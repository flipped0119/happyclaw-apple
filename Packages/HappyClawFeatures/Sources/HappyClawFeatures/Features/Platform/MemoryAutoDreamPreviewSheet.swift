import SwiftUI
import HappyClawDesignSystem
import HappyClawKit

struct MemoryAutoDreamPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    let result: MemoryDreamRunResult

    var body: some View {
        let operations = result.run?.operations ?? []
        let proposedCount = result.run?.stats?.proposed ?? 0
        let droppedCount = max(0, result.run?.droppedOperationsCount ?? 0)
        let hasMalformed = result.run?.hasMalformedOperations == true
        let missingDryRunDetails = result.run?.status == .dryRun
            && result.run?.hasOperationsField == false
            && result.run?.stats?.hasProposedField != true
        let (summedCount, overflowed) = operations.count.addingReportingOverflow(droppedCount)
        let totalExpected = overflowed ? max(operations.count, max(0, proposedCount)) : max(summedCount, max(0, proposedCount))
        let isIncompletePreview = hasMalformed || overflowed || missingDryRunDetails || droppedCount > 0 || proposedCount > operations.count
        NavigationStack {
            List {
                Section("预览摘要") {
                    if result.run?.stats?.circuitBroken == true {
                        Label("变动量超过保护阈值，直接运行将被拦截。请先在 Web 中审阅。", systemImage: "exclamationmark.triangle")
                            .hcFont(.meta, weight: .semibold)
                    }
                    if isIncompletePreview {
                        Label(
                            operations.isEmpty
                                ? (totalExpected > 0
                                    ? "服务器报告了 \(totalExpected) 项拟议变更，但未返回可审阅明细，请先在 Web 中核对。"
                                    : "预览明细格式异常，无法确认是否有变更，请先在 Web 中核对。")
                                : "仅解析出 \(operations.count)/\(totalExpected) 项拟议变更，请在 Web 中核对完整明细。",
                            systemImage: "exclamationmark.triangle"
                        )
                        .hcFont(.meta, weight: .semibold)
                    }
                    if let summary = result.run?.summary { Text(summary).hcFont(.meta) }
                    if let stats = result.run?.stats {
                        LabeledContent("已扫描会话", value: String(stats.sessionsScanned))
                    }
                    LabeledContent("建议变更", value: String(totalExpected))
                }
                if operations.isEmpty && !isIncompletePreview {
                    ContentUnavailableView("本次预览未发现需要整理的新变更", systemImage: "checkmark.circle")
                } else if operations.isEmpty {
                    ContentUnavailableView(
                        "预览明细不完整",
                        systemImage: "exclamationmark.triangle",
                        description: Text(totalExpected > 0
                            ? "服务器报告了 \(totalExpected) 项拟议变更，但未能展示明细，请先在 Web 中确认后再应用。"
                            : "服务器返回的预览明细无法解析，请先在 Web 中核对后再应用。")
                    )
                } else {
                    Section("拟议变更") {
                        // A preview is immutable. Even identical proposals have distinct positions.
                        ForEach(Array(operations.enumerated()), id: \.offset) { _, operation in
                            DreamOperationRow(operation: operation)
                        }
                    }
                }
            }
            .hcGroupedListStyle()
            .navigationTitle("预览整理")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

private struct DreamOperationRow: View {
    let operation: MemoryDreamPlannedOperation

    private var badge: HCStatusBadge {
        switch operation.op {
        case .create: HCStatusBadge("新增", tone: .success)
        case .update: HCStatusBadge("更新", tone: .accent)
        case .supersede: HCStatusBadge("替代", tone: .warning)
        case .forget: HCStatusBadge("遗忘", tone: .danger)
        case .unknown: HCStatusBadge("其他")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                badge
                if let kind = operation.kind ?? operation.beforeKind { HCStatusBadge(kind.displayName) }
            }
            if operation.beforeTitle != nil || operation.beforeContent != nil {
                Text("整理前").hcFont(.caption, weight: .semibold)
                if let title = operation.beforeTitle { Text(title) }
                if let content = operation.beforeContent { Text(content).foregroundStyle(.secondary) }
                if operation.op != .forget { Text("整理后").hcFont(.caption, weight: .semibold) }
            }
            if let title = operation.title { Text(title).hcFont(.meta, weight: .semibold) }
            if let content = operation.content { Text(content) }
            if let reason = operation.reason {
                Label(reason, systemImage: "lightbulb").foregroundStyle(.secondary)
            }
            ForEach(Array((operation.evidence ?? []).enumerated()), id: \.offset) { _, evidence in
                Label(evidence.quote, systemImage: "text.quote").foregroundStyle(.secondary)
            }
        }
        .hcFont(.caption)
        .padding(.vertical, 4)
    }
}
