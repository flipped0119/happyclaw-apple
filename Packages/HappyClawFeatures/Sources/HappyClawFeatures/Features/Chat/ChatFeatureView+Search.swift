import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

extension ChatFeatureView {
    func recomputeSearchMatches() -> [String] {
        let q = inChatSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else {
            cachedSearchMatchIds = []
            return []
        }
        let ids = scene.activeMessages.compactMap { msg in
            msg.content.lowercased().contains(q) ? msg.id : nil
        }
        cachedSearchMatchIds = ids
        return ids
    }

    func toggleInspector() {
        HCHaptics.light()
        if !scene.inspectorPresented {
            HCInteractionTiming.begin(.inspectorOpen, scope: scene.timingScope)
        } else {
            HCInteractionTiming.cancel(.inspectorOpen, scope: scene.timingScope)
        }
        scene.inspectorPresented.toggle()
    }

    /// 「更多」菜单里的「会话详情」入口。菜单本身也是一次呈现，收起动画结束前
    /// 设置 `inspectorPresented` 时检查器 sheet 会被系统丢弃，状态却停在 true，
    /// 于是检查器不显示、下一次点工具栏按钮反而把它「关掉」。这里只做打开，
    /// 并等菜单收起后再呈现。
    func openInspectorFromMenu() {
        HCHaptics.light()
        guard !scene.inspectorPresented else { return }
        let key = scene.activeSessionKey
        Task { @MainActor in
            await HCMenuPresentation.waitForDismissal()
            guard scene.activeSessionKey == key, !scene.inspectorPresented else { return }
            HCInteractionTiming.begin(.inspectorOpen, scope: scene.timingScope)
            scene.inspectorPresented = true
        }
    }

    func inChatSearchBar() -> some View {
        let matches = cachedSearchMatchIds
        let total = matches.count
        let clampedIndex = total > 0 ? min(max(activeSearchMatchIndex, 0), total - 1) : 0

        return HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(palette.textMuted)
                TextField("在当前会话中搜索消息…", text: $inChatSearchQuery)
                    .font(.subheadline)
                    .textFieldStyle(.plain)
                    .focused($isSearchFieldFocused)
                    .onChange(of: inChatSearchQuery) { _, _ in
                        let updated = recomputeSearchMatches()
                        activeSearchMatchIndex = max(0, updated.count - 1)
                        if let targetId = updated.last {
                            requestSearchJump(to: targetId)
                        }
                    }
                    .onChange(of: scene.activeMessages.count) { _, _ in
                        if isSearchBarVisible && !inChatSearchQuery.isEmpty {
                            _ = recomputeSearchMatches()
                        }
                    }
                if !inChatSearchQuery.isEmpty {
                    Button {
                        inChatSearchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(palette.textMuted)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(palette.border.opacity(0.65), lineWidth: 0.7)
                    )
            )

            if !inChatSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(total > 0 ? "\(clampedIndex + 1)/\(total)" : "0/0")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(palette.textSecondary)

                Button {
                    guard total > 0 else { return }
                    HCHaptics.selection()
                    let next = (clampedIndex - 1 + total) % total
                    activeSearchMatchIndex = next
                    requestSearchJump(to: matches[next])
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.caption.weight(.semibold))
                }
                .disabled(total == 0)
                .accessibilityLabel("上一条匹配消息")

                Button {
                    guard total > 0 else { return }
                    HCHaptics.selection()
                    let next = (clampedIndex + 1) % total
                    activeSearchMatchIndex = next
                    requestSearchJump(to: matches[next])
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                }
                .disabled(total == 0)
                .accessibilityLabel("下一条匹配消息")
            }

            Button("完成") {
                HCHaptics.light()
                withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                    isSearchBarVisible = false
                    inChatSearchQuery = ""
                    isSearchFieldFocused = false
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(palette.accent)
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, 8)
        .background(palette.canvas)
        .overlay(alignment: .bottom) {
            Divider().overlay(palette.border.opacity(0.5))
        }
    }

    /// A finger on the list ends following the bottom; letting go there (or coasting back to
    /// it) starts following again. Geometry buckets alone cannot tell: a drag that starts and
    /// ends far from the bottom never changes the bucket, and would leave a view parked in the
    /// history still marked as following.
}

/// 检查器工具栏按钮。图标和朗读文案跟随 `inspectorPresented`，放在独立视图里，
/// 切换检查器时只重算这个按钮，不连带重算整个对话页（长会话的消息列表）。
struct ChatInspectorToolbarButton: View {
    @Environment(SceneSession.self) var scene
    @Environment(\.hcPalette) var palette
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: scene.inspectorPresented ? "info.circle.fill" : "info.circle")
                .foregroundStyle(palette.textPrimary)
        }
        .accessibilityLabel(scene.inspectorPresented ? "收起会话详情" : "会话详情")
        .accessibilityIdentifier("chat-inspector-button")
    }
}

/// 从菜单动作里呈现 sheet 前需要等待的菜单收起时长。
enum HCMenuPresentation {
    static let dismissDelayMilliseconds = 350

    /// Waits until a menu has finished dismissing, on the given clock.
    static func waitForDismissal(clock: some Clock<Duration> = ContinuousClock()) async {
        try? await clock.sleep(for: .milliseconds(dismissDelayMilliseconds))
    }
}
