import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Mutually exclusive 56pt collapsed leading icon rail for regular-width windows (iPad portrait,
/// narrow Stage Manager, unfolded iPhone Duo) when the unified sidebar is hidden
/// (`columnVisibility == .detailOnly`).
///
/// Uses a single `HCGlassEffectGroup` with genuine native iOS 26/27 circular `.glass` / `.glassProminent`
/// buttons: Expand Sidebar, New Chat, Search, the single unified section `Menu` (with quiet pending
/// inbox red dot), and bottom Account / Settings avatar.
struct CollapsedLeadingSectionRail: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let activeSection: AppTab
    let onExpandSidebar: () -> Void
    let onSelectSection: (AppTab) -> Void
    let onOpenInbox: () -> Void
    let onNewSession: () -> Void
    let onSearch: () -> Void
    let onOpenSettings: () -> Void

    private var canCreateSession: Bool {
        !store.isCreatingSession && HCDuoAdaptiveLayoutPolicy.resolvedRailNewSessionWorkspaceJid(
            feedTargetWorkspaceJid: scene.conversationFeedModel?.activeTargetWorkspace?.jid,
            sceneSelectedWorkspaceJid: scene.selectedWorkspace?.jid,
            storeSelectedWorkspaceJid: store.selectedWorkspace?.jid,
            firstWorkspaceJid: store.workspaces.first?.jid
        ) != nil
    }

    var body: some View {
        HCGlassEffectGroup(spacing: 10) {
            VStack(spacing: 0) {
                ScrollView(.vertical) {
                    VStack(spacing: 10) {
                        railActionButton(
                            symbol: "sidebar.leading",
                            label: "展开导航栏",
                            identifier: "collapsed-rail-expand",
                            action: onExpandSidebar
                        )

                        railActionButton(
                            symbol: "square.and.pencil",
                            label: "新建会话",
                            identifier: "collapsed-rail-new-session",
                            disabled: !canCreateSession,
                            action: onNewSession
                        )

                        railActionButton(
                            symbol: "magnifyingglass",
                            label: "搜索会话",
                            identifier: "collapsed-rail-search",
                            action: onSearch
                        )

                        UnifiedSidebarSectionMenu(
                            activeSection: activeSection,
                            onSelectSection: onSelectSection,
                            onOpenInbox: onOpenInbox
                        )
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 10)
                    .padding(.bottom, 8)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)

                settingsRailButton
                    .padding(.top, 6)
                    .padding(.bottom, 8)
            }
        }
        .frame(width: HCShellChromePolicy.collapsedLeadingRailWidth)
        .frame(maxHeight: .infinity)
        .background {
            if reduceTransparency || palette.reduceGlassEffects {
                palette.surface.ignoresSafeArea()
            } else {
                Rectangle()
                    .fill(.bar)
                    .ignoresSafeArea()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("折叠导航栏")
        .accessibilityIdentifier("collapsed-leading-section-rail")
    }

    private func railActionButton(
        symbol: String,
        label: String,
        identifier: String,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            HCHaptics.light()
            action()
        } label: {
            Image(systemName: symbol)
                .hcScaledFont(size: 16, weight: .medium)
                .foregroundStyle(disabled ? palette.textMuted : palette.textPrimary)
                .frame(width: 24, height: 24)
        }
        .hcNativeGlassButtonStyle(prominent: false, shape: .circle)
        .disabled(disabled)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }

    private var settingsRailButton: some View {
        let user = store.currentUser
        let name = user?.displayName ?? user?.username ?? "设置"
        return Button {
            HCHaptics.selection()
            onOpenSettings()
        } label: {
            UnifiedSidebarAccountAvatar(user: user, palette: palette, size: 24)
        }
        .hcNativeGlassButtonStyle(
            prominent: scene.settingsSheetPresented,
            tint: scene.settingsSheetPresented ? palette.accent : nil,
            shape: .circle
        )
        .help("账号与设置")
        .accessibilityLabel("账号与设置，\(name)")
        .accessibilityAddTraits(scene.settingsSheetPresented ? .isSelected : [])
        .accessibilityIdentifier("section-bar-platform")
    }
}
