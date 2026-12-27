import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport
import HappyClawKit

struct BackgroundSubagentActivityView<EmptyContent: View>: View {
    @Environment(\.hcPalette) private var palette
    let snapshot: HCSubagentActivitySnapshot
    let isRunning: Bool
    let isLoading: Bool
    let onRefresh: () -> Void
    @ViewBuilder let emptyContent: () -> EmptyContent

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(isRunning ? "实时活动" : "执行记录")
                    .hcFont(.meta, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                if snapshot.isFromLiveStream && isRunning {
                    HCStatusBadge("实时流", tone: .accent, showDot: true)
                }
                Spacer(minLength: 4)
                Button {
                    HCHaptics.light()
                    onRefresh()
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                        .hcFont(.caption, weight: .semibold)
                        .foregroundStyle(palette.accent)
                }
                .buttonStyle(.plain)
                .disabled(isLoading)
            }
            if !snapshot.hasContent {
                emptyContent()
            }
            if !snapshot.activeTools.isEmpty {
                ActiveSubagentTools(tools: snapshot.activeTools)
            }
            if !snapshot.recentTools.isEmpty {
                RecentSubagentTools(tools: snapshot.recentTools)
            }
            if !snapshot.thinkingTail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                SubagentThinkingTail(text: snapshot.thinkingTail)
            }
            if let text = snapshot.primaryOutputText {
                SubagentOutput(text: text, isFinal: snapshot.finalResult != nil)
            }
        }
        .foregroundStyle(palette.textPrimary)
    }
}

private struct ActiveSubagentTools: View {
    @Environment(\.hcPalette) private var palette
    let tools: [BackgroundTaskSubagentTool]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("当前工具步")
                .hcFont(.caption, weight: .semibold)
                .foregroundStyle(palette.textSecondary)
            ForEach(tools) { tool in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "circle.fill")
                        .hcFont(.micro)
                        .foregroundStyle(palette.accent)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(tool.skillName.map { "\(tool.toolName) · \($0)" } ?? tool.toolName)
                            .hcFont(.meta, weight: .medium)
                        if let summary = tool.toolInputSummary, !summary.isEmpty {
                            Text(summary)
                                .hcFont(.caption)
                                .foregroundStyle(palette.textSecondary)
                                .textSelection(.enabled)
                        }
                    }
                    Spacer(minLength: 0)
                    if let elapsed = tool.elapsedSeconds, elapsed.isFinite, elapsed >= 0 {
                        Text("\(elapsed, format: .number.precision(.fractionLength(0...1))) 秒")
                            .hcFont(.caption)
                            .monospacedDigit()
                            .foregroundStyle(palette.textMuted)
                    }
                }
            }
        }
        .padding(12)
        .hcPaperCard(cornerRadius: 14)
    }
}

private struct RecentSubagentTools: View {
    @Environment(\.hcPalette) private var palette
    let tools: [BackgroundTaskSubagentRecentTool]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("近期工具")
                .hcFont(.caption, weight: .semibold)
                .foregroundStyle(palette.textSecondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(tools.reversed()) { tool in
                        Label(tool.text, systemImage: tool.isSkill ? "sparkles" : "wrench.and.screwdriver")
                            .hcFont(.caption)
                            .foregroundStyle(tool.isSkill ? palette.accent : palette.textPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 210)
        }
        .padding(12)
        .hcPaperCard(cornerRadius: 14)
    }
}

private struct SubagentThinkingTail: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                HCHaptics.selection()
                withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                    expanded.toggle()
                }
            } label: {
                Label("思考尾段", systemImage: expanded ? "chevron.down" : "chevron.right")
                    .hcFont(.caption, weight: .semibold)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "已展开" : "已折叠")
            if expanded {
                Text(text)
                    .hcFont(.caption)
                    .textSelection(.enabled)
            }
        }
        .foregroundStyle(palette.textSecondary)
        .padding(12)
        .hcPaperCard(cornerRadius: 14)
    }
}

private struct SubagentOutput: View {
    @Environment(\.hcPalette) private var palette
    let text: String
    let isFinal: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(isFinal ? "最终汇报" : "实时输出")
                    .foregroundStyle(palette.textSecondary)
                Spacer(minLength: 4)
                Button {
                    HCClipboard.copy(text)
                    HCHaptics.selection()
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                        .foregroundStyle(palette.accent)
                }
                .buttonStyle(.plain)
            }
            .hcFont(.caption, weight: .semibold)
            Text(text)
                .hcFont(.body)
                .textSelection(.enabled)
        }
        .padding(12)
        .hcPaperCard(cornerRadius: 14)
    }
}
