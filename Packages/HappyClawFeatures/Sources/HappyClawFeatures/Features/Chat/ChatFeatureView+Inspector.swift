import SwiftUI
import HappyClawDesignSystem
import HappyClawFeatureSupport

extension ChatFeatureView {
    func inspectorToolbarButton() -> some View {
        ChatInspectorToolbarButton(action: toggleInspector)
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
}

/// 检查器工具栏按钮。图标和朗读文案跟随 `inspectorPresented`，放在独立视图里，
/// 切换检查器时只重算这个按钮，不连带重算整个对话页（长会话的消息列表）。
private struct ChatInspectorToolbarButton: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: scene.inspectorPresented ? "info.circle.fill" : "info.circle")
                .foregroundStyle(palette.textPrimary)
        }
        .help(scene.inspectorPresented ? "收起会话详情（⌥⌘I）" : "会话详情（⌥⌘I）")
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
