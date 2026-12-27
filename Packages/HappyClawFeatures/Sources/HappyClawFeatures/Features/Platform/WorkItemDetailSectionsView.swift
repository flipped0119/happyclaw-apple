import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport
import HappyClawKit

/// Prominent Layer-1 warning shown when a delegated work item completed without verification evidence.
struct WorkItemMissingEvidenceCallout: View {
    @Environment(\.hcPalette) private var palette

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .hcFont(.body, weight: .semibold)
                .foregroundStyle(palette.warning)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text("缺少验证证据")
                    .hcFont(.meta, weight: .semibold)
                    .foregroundStyle(palette.textPrimary)
                Text("Worker 报完成时未提供实际执行的检查命令与结果，可在发起会话中要求补证。")
                    .hcFont(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

/// Layer-2 progressive-disclosure sections for `WorkItemDetailView`:
/// 1. Verification evidence (`lastEvidence`) with one-tap copy
/// 2. Artifact references (`artifacts`) with tap-to-copy per row
/// 3. Execution metadata (`model`, `effort`, `originSessionName`, `delegationDepth`)
/// 4. Recent worker messages (`recentMessages`) for fast context audit without switching sessions
struct WorkItemDetailSectionsView: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let item: WorkItem
    let recentMessages: [WorkItemMessageExcerpt]

    @State private var evidenceExpanded = true
    @State private var artifactsExpanded = false
    @State private var metadataExpanded = false
    @State private var messagesExpanded = false
    @State private var copiedKey: String?
    @State private var copyResetTask: Task<Void, Never>?

    private var trimmedEvidence: String? {
        guard let raw = item.lastEvidence?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return raw
    }

    private var nonEmptyArtifacts: [String] {
        (item.artifacts ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private var executionMetadataRows: [(label: String, value: String)] {
        var rows: [(String, String)] = []
        if let model = item.model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            rows.append(("Worker 模型", model))
        }
        if let effort = item.effort?.trimmingCharacters(in: .whitespacesAndNewlines), !effort.isEmpty {
            rows.append(("推理档位", effort))
        }
        if let originSession = item.originSessionName?.trimmingCharacters(in: .whitespacesAndNewlines), !originSession.isEmpty {
            rows.append(("发起会话", originSession))
        }
        if let depth = item.delegationDepth, depth > 0 {
            rows.append(("链式派发深度", "第 \(depth) 层"))
        }
        return rows
    }

    var body: some View {
        Group {
            if let evidence = trimmedEvidence {
                Section("验证证据") {
                    DisclosureGroup(isExpanded: $evidenceExpanded) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(evidence)
                                .hcFont(.caption)
                                .foregroundStyle(palette.textPrimary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                .background(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(palette.surface)
                                )

                            Button {
                                copyValue(evidence, key: "evidence")
                            } label: {
                                Label(
                                    copiedKey == "evidence" ? "已复制验证证据" : "复制验证证据",
                                    systemImage: copiedKey == "evidence" ? "checkmark" : "doc.on.doc"
                                )
                                .hcFont(.caption, weight: .semibold)
                            }
                            .buttonStyle(.borderless)
                            .frame(minHeight: 44)
                        }
                        .padding(.top, 4)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.shield.fill")
                                .foregroundStyle(palette.success)
                            Text("查看验证命令与结果")
                                .hcFont(.meta, weight: .medium)
                        }
                    }
                }
            }

            if !nonEmptyArtifacts.isEmpty {
                Section("产物与引用") {
                    DisclosureGroup(isExpanded: $artifactsExpanded) {
                        ForEach(Array(nonEmptyArtifacts.enumerated()), id: \.offset) { idx, artifact in
                            let key = "artifact-\(idx)"
                            Button {
                                copyValue(artifact, key: key)
                            } label: {
                                HStack(alignment: .center, spacing: 8) {
                                    Image(systemName: "doc.text")
                                        .hcFont(.caption)
                                        .foregroundStyle(palette.textMuted)
                                    Text(artifact)
                                        .hcFont(.caption)
                                        .foregroundStyle(palette.textPrimary)
                                        .multilineTextAlignment(.leading)
                                        .lineLimit(3)
                                    Spacer(minLength: 6)
                                    Image(systemName: copiedKey == key ? "checkmark" : "doc.on.doc")
                                        .hcFont(.caption)
                                        .foregroundStyle(copiedKey == key ? palette.success : palette.accent)
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("复制产物路径 \(artifact)")
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "shippingbox")
                                .foregroundStyle(palette.accent)
                            Text("产物列表（\(nonEmptyArtifacts.count)）")
                                .hcFont(.meta, weight: .medium)
                        }
                    }
                }
            }

            if !executionMetadataRows.isEmpty {
                Section("执行元数据") {
                    DisclosureGroup(isExpanded: $metadataExpanded) {
                        ForEach(executionMetadataRows, id: \.label) { row in
                            LabeledContent(row.label, value: row.value)
                                .hcFont(.caption)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "cpu")
                                .foregroundStyle(palette.textSecondary)
                            Text(executionMetadataSummary)
                                .hcFont(.meta, weight: .medium)
                                .lineLimit(1)
                        }
                    }
                }
            }

            if !recentMessages.isEmpty {
                let stackedMessagesHeader = dynamicTypeSize.isAccessibilitySize
                let headerLayout = stackedMessagesHeader
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                    : AnyLayout(HStackLayout(alignment: .center, spacing: 6))
                Section("Worker 上下文") {
                    DisclosureGroup(isExpanded: $messagesExpanded) {
                        ForEach(recentMessages) { excerpt in
                            VStack(alignment: .leading, spacing: 4) {
                                headerLayout {
                                    HCStatusBadge(
                                        Self.roleLabel(excerpt.role, senderName: excerpt.senderName),
                                        tone: Self.roleTone(excerpt.role),
                                        allowsTruncation: true
                                    )
                                    if !stackedMessagesHeader { Spacer(minLength: 4) }
                                    if !excerpt.timestamp.isEmpty {
                                        Text(LocalDateTimeFormatter.string(from: excerpt.timestamp))
                                            .hcFont(.micro)
                                            .foregroundStyle(palette.textMuted)
                                            .monospacedDigit()
                                    }
                                }
                                Text(excerpt.text)
                                    .hcFont(.caption)
                                    .foregroundStyle(palette.textPrimary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.vertical, 4)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "text.bubble")
                                .foregroundStyle(palette.accent)
                            Text("Worker 最近消息（\(recentMessages.count)）")
                                .hcFont(.meta, weight: .medium)
                        }
                    }
                }
            }
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private var executionMetadataSummary: String {
        if let short = WorkItemPolicy.shortModelLabel(model: item.model, effort: item.effort) {
            return "执行信息 · \(short)"
        }
        return "查看执行信息"
    }

    private func copyValue(_ text: String, key: String) {
        HCClipboard.copy(text)
        HCHaptics.light()
        copiedKey = key
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(1.5))
            } catch {
                return
            }
            if copiedKey == key {
                copiedKey = nil
            }
        }
    }

    static func roleLabel(_ role: String, senderName: String) -> String {
        let trimmedSender = senderName.trimmingCharacters(in: .whitespacesAndNewlines)
        switch role.lowercased() {
        case "assistant":
            return trimmedSender.isEmpty ? "Worker" : trimmedSender
        case "system":
            return "系统"
        default:
            return trimmedSender.isEmpty ? "主会话" : trimmedSender
        }
    }

    static func roleTone(_ role: String) -> HCStatusTone {
        switch role.lowercased() {
        case "assistant": return .accent
        case "system": return .warning
        default: return .neutral
        }
    }
}
