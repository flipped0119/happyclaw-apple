import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens

/// Pure layout & accessibility rules for `ChatTitleCapsule` so narrow columns, iPhone Duo,
/// and VoiceOver labels stay deterministic and unit-tested.
enum ChatTitleCapsuleLayout {
    /// Maximum capsule width so long titles stay generous while never colliding with leading back /
    /// sidebar controls or trailing toolbar buttons across regular and compact layouts.
    ///
    /// - Regular width (iPad / unfolded Duo): `320pt`.
    /// - Compact width with vertical system toolbar (folded Duo outer screen, where `<` and
    ///   trailing actions relocate to the vertical side rail leaving the top bar clear): `320pt`.
    /// - Standard compact iPhone (leading back + trailing buttons share the top bar): `220pt`.
    static func maxWidth(isRegularWidth: Bool, hasVerticalSystemToolbar: Bool) -> CGFloat {
        if isRegularWidth || hasVerticalSystemToolbar { return 320 }
        return 220
    }

    /// Caps the width proposed to the capsule button so long titles truncate cleanly at `maxWidth`
    /// (or narrower if the navigation bar proposes less), without ever stretching short titles.
    static func cappedProposedWidth(proposedWidth: CGFloat?, maxWidth: CGFloat) -> CGFloat {
        let safeMax = maxWidth.isFinite ? max(0, maxWidth) : 0
        guard let proposedWidth, proposedWidth.isFinite else { return safeMax }
        return min(max(0, proposedWidth), safeMax)
    }

    /// Resolves the final rendered width by hugging the child's intrinsic fit up to the capped limit.
    static func resolvedWidth(fittedWidth: CGFloat, proposedWidth: CGFloat?, maxWidth: CGFloat) -> CGFloat {
        let limit = cappedProposedWidth(proposedWidth: proposedWidth, maxWidth: maxWidth)
        let safeFitted = fittedWidth.isFinite ? max(0, fittedWidth) : 0
        return min(safeFitted, limit)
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

/// Hugs the child's intrinsic width while capping it at `min(proposed, maxWidth)`, unlike
/// `.frame(maxWidth:)` which expands short titles to fill a wider toolbar proposal.
struct ChatTitleCappedWidthLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let widthLimit = ChatTitleCapsuleLayout.cappedProposedWidth(
            proposedWidth: proposal.width,
            maxWidth: maxWidth
        )
        let fitted = subview.sizeThatFits(
            ProposedViewSize(width: widthLimit, height: proposal.height)
        )
        return CGSize(
            width: ChatTitleCapsuleLayout.resolvedWidth(
                fittedWidth: fitted.width,
                proposedWidth: proposal.width,
                maxWidth: maxWidth
            ),
            height: fitted.height
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let subview = subviews.first else { return }
        subview.place(
            at: CGPoint(x: bounds.midX, y: bounds.midY),
            anchor: .center,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

#if canImport(UIKit)
/// Native Liquid Glass navigation-bar title capsule for chat detail screens.
///
/// Uses genuine `.buttonStyle(.glass)` + `.buttonBorderShape(.capsule)` (falling back to native
/// `.bordered` under Reduce Transparency) wrapped in `ChatTitleCappedWidthLayout` so short titles
/// stay compact while long titles expand gracefully up to the layout cap without colliding with
/// system toolbar controls.
struct ChatTitleCapsule: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge

    private var isRegularWidth: Bool { horizontalSizeClass == .regular }
    private var sessionName: String { scene.selectedSession?.name ?? "新对话" }
    private var workspaceName: String { scene.selectedWorkspace?.name ?? "HappyClaw" }
    private var maxCapsuleWidth: CGFloat {
        ChatTitleCapsuleLayout.maxWidth(
            isRegularWidth: isRegularWidth,
            hasVerticalSystemToolbar: toolbarVerticalEdge != nil
        )
    }

    var body: some View {
        ChatTitleCappedWidthLayout(maxWidth: maxCapsuleWidth) {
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
                .padding(.horizontal, 4)
            }
            .hcNativeGlassButtonStyle(prominent: false, shape: .capsule)
            .controlSize(.small)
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
}
#endif
