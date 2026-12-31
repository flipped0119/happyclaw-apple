import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens

/// Pure layout & accessibility rules for `ChatTitleCapsule` so narrow columns, iPhone Duo,
/// and VoiceOver labels stay deterministic and unit-tested.
enum ChatTitleCapsuleLayout {
    /// Maximum capsule width so the title never collides with leading back / sidebar controls
    /// or trailing toolbar buttons across regular and compact layouts.
    static func maxWidth(isRegularWidth: Bool, hasVerticalSystemToolbar: Bool) -> CGFloat {
        if isRegularWidth { return 280 }
        return hasVerticalSystemToolbar ? 176 : 220
    }

    static func accessibilityLabel(sessionName: String?, workspaceName: String?) -> String {
        let trimmedSession = sessionName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedWorkspace = workspaceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedSession = trimmedSession.isEmpty ? "新对话" : trimmedSession
        if trimmedWorkspace.isEmpty {
            return "切换工作区与会话，当前会话：\(resolvedSession)"
        }
        return "切换工作区与会话，当前会话：\(resolvedSession)，工作区：\(trimmedWorkspace)"
    }
}

#if canImport(UIKit)
/// Alma-inspired Liquid Glass navigation-bar title capsule for chat detail screens.
///
/// Wraps the session title and connection subtitle inside a crisp interactive Liquid Glass pill
/// (falling back automatically to an opaque elevated surface under Reduce Transparency),
/// preventing scrolling prose from bleeding through bare bar typography on iPadOS and iPhone Duo.
struct ChatTitleCapsule: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var isRegularWidth: Bool { horizontalSizeClass == .regular }
    private var sessionName: String { scene.selectedSession?.name ?? "新对话" }
    private var workspaceName: String { scene.selectedWorkspace?.name ?? "HappyClaw" }
    private var usesOpaqueFallback: Bool {
        HCLiquidGlassModifier<Capsule>.shouldUseOpaqueFallback(
            reduceTransparency: reduceTransparency,
            reduceGlassEffects: palette.reduceGlassEffects
        )
    }

    private var borderStrokeColor: Color {
        if usesOpaqueFallback { return palette.border }
        return palette.isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.08)
    }

    var body: some View {
        Button {
            HCHaptics.selection()
            scene.showQuickSwitcher = true
        } label: {
            VStack(spacing: 1) {
                HStack(spacing: 4) {
                    Text(sessionName)
                        .hcFont(.meta, weight: .semibold)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.down")
                        .hcFont(.micro, weight: .semibold)
                        .foregroundStyle(palette.textMuted)
                }
                ChatConnectionSubtitle(workspaceName: workspaceName)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .frame(
                maxWidth: ChatTitleCapsuleLayout.maxWidth(
                    isRegularWidth: isRegularWidth,
                    hasVerticalSystemToolbar: toolbarVerticalEdge != nil
                )
            )
            .hcLiquidGlass(in: Capsule(), interactive: true)
            .overlay(Capsule().strokeBorder(borderStrokeColor, lineWidth: 0.75))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(
            ChatTitleCapsuleLayout.accessibilityLabel(
                sessionName: scene.selectedSession?.name,
                workspaceName: scene.selectedWorkspace?.name
            )
        )
        .accessibilityValue(store.wsConnected ? "已连接" : "重连中")
        .accessibilityIdentifier("chat-title-capsule")
    }
}
#endif
