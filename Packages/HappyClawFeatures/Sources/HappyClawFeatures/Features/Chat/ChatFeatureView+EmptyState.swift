import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

extension ChatFeatureView {
    var isWideCanvas: Bool {
        #if os(iOS)
        return horizontalSizeClass == .regular
        #else
        return true
        #endif
    }

    var emptyConversationHero: some View {
        VStack(spacing: 16) {
            HCBrandMark(size: isWideCanvas ? 52 : 44)
                .padding(.top, isWideCanvas ? 48 : 34)
            Text("有什么可以帮你的？")
                .font((isWideCanvas ? Font.title : Font.title2).weight(.semibold))
                .foregroundStyle(palette.textPrimary)

            if let ws = scene.selectedWorkspace {
                Button {
                    HCHaptics.light()
                    scene.showWorkspaceFilesSheet = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: ws.executionMode == "container" ? "shippingbox" : "folder")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                        Text(ws.customCwd.map { ($0 as NSString).lastPathComponent } ?? ws.folder)
                            .font(.caption.monospaced())
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(palette.textMuted)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .fill(palette.surface)
                            .overlay(Capsule().strokeBorder(palette.border.opacity(0.6), lineWidth: 0.6))
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("浏览当前工作区文件与目录")
            }

            if store.workspaces.isEmpty {
                HStack {
                    Button("创建工作区") { scene.showCreateWorkspace = true }.buttonStyle(.borderedProminent)
                    Button("刷新") { Task { await store.refreshWorkspaces() } }.buttonStyle(.bordered)
                }.frame(minHeight: 44)
            }
            if isWideCanvas {
                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                    spacing: 10
                ) {
                    ForEach(quickPrompts, id: \.self) { prompt in
                        quickPromptCard(prompt)
                    }
                }
                .frame(maxWidth: 640)
                .padding(.top, 10)
            } else {
                VStack(spacing: 8) {
                    ForEach(quickPrompts, id: \.self) { prompt in
                        quickPromptCard(prompt)
                    }
                }
                .padding(.top, 8)
            }
        }
    }

    private func quickPromptCard(_ prompt: String) -> some View {
        Button {
            HCHaptics.light()
            Task { await scene.sendCurrentDraft(overrideText: prompt) }
        } label: {
            HStack(alignment: .center, spacing: 8) {
                Text(prompt)
                    .font(.subheadline)
                    .foregroundStyle(palette.textPrimary)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                Image(systemName: "arrow.up.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.textMuted)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: isWideCanvas ? 56 : nil, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(palette.border.opacity(0.55), lineWidth: 0.6)
                    )
            )
        }
        .buttonStyle(HCTactileButtonStyle(.card))
    }

    private var quickPrompts: [String] {
        [
            "总结这个工作区的当前进展和待办事项",
            "检查所有定时自动化任务和 IM 渠道健康状态",
            "帮我检索工作区记忆里的关键架构决策",
            "审查最近的变更并给出架构与测试改进建议",
        ]
    }
}
