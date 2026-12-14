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
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .hcFont(.micro, weight: .semibold)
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
            quickPromptList
                .frame(maxWidth: 560)
                .padding(.top, 12)
        }
    }

    /// Suggestions as one inset-grouped list (Persona / ChatGPT): one surface, hairline
    /// separators aligned with the text, a tinted glyph per row instead of four bordered cards.
    private var quickPromptList: some View {
        VStack(spacing: 0) {
            ForEach(Array(quickPrompts.enumerated()), id: \.offset) { index, item in
                Button {
                    HCHaptics.light()
                    Task { await scene.sendCurrentDraft(overrideText: item.prompt) }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: item.icon)
                            .hcScaledFont(size: 15, weight: .semibold)
                            .foregroundStyle(palette.accent)
                            .frame(width: 22)
                        Text(item.prompt)
                            .font(.body)
                            .foregroundStyle(palette.textPrimary)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(HCTactileButtonStyle(.card))
                if index < quickPrompts.count - 1 {
                    Divider().overlay(palette.border.opacity(0.5)).padding(.leading, 50)
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(palette.surface))
    }

    private var quickPrompts: [(icon: String, prompt: String)] {
        [
            ("list.bullet.clipboard", "总结这个工作区的进展和待办"),
            ("clock.badge.checkmark", "检查自动化任务和 IM 渠道状态"),
            ("brain", "检索工作区记忆里的关键决策"),
            ("checklist", "审查最近的变更并给出改进建议"),
        ]
    }
}
