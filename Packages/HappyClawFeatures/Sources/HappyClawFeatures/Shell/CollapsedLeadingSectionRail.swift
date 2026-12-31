import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Mutually exclusive 56pt collapsed leading icon rail for regular-width windows (iPad portrait,
/// narrow Stage Manager, unfolded iPhone Duo) when the unified sidebar is hidden
/// (`columnVisibility == .detailOnly`).
///
/// Never mounted alongside the expanded sidebar so 720pt / 1024pt horizontal pixel budgets stay
/// clean while preserving 1-tap access to Expand Sidebar, New Chat, Search, Chat, Agents,
/// Automations & Work Items, Inbox, and Settings.
struct CollapsedLeadingSectionRail: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette

    let activeSection: AppTab
    let onExpandSidebar: () -> Void
    let onSelectSection: (AppTab) -> Void
    let onOpenInbox: () -> Void
    let onNewSession: () -> Void
    let onSearch: () -> Void
    let onOpenSettings: () -> Void

    private var pendingInboxCount: Int {
        store.pendingInboxBadgeCount
    }

    private var automationsActiveCount: Int {
        guard let account = scene.accountSession, !account.isClosed else { return 0 }
        return account.workItemsStore.needsMeItems.count
    }

    private var canCreateSession: Bool {
        !store.isCreatingSession && HCDuoAdaptiveLayoutPolicy.resolvedRailNewSessionWorkspaceJid(
            feedTargetWorkspaceJid: scene.conversationFeedModel?.activeTargetWorkspace?.jid,
            sceneSelectedWorkspaceJid: scene.selectedWorkspace?.jid,
            storeSelectedWorkspaceJid: store.selectedWorkspace?.jid,
            firstWorkspaceJid: store.workspaces.first?.jid
        ) != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical) {
                VStack(spacing: 6) {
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

                    Divider()
                        .padding(.horizontal, 12)
                        .padding(.vertical, 2)

                    sectionRailButton(
                        tab: .chat,
                        label: "对话",
                        systemImage: AppTab.chat.systemImage,
                        isSelected: activeSection == .chat && !scene.settingsSheetPresented,
                        badgeCount: 0,
                        identifier: "section-bar-chat"
                    )

                    sectionRailButton(
                        tab: .agents,
                        label: "智能体",
                        systemImage: AppTab.agents.systemImage,
                        isSelected: activeSection == .agents && !scene.settingsSheetPresented,
                        badgeCount: 0,
                        identifier: "section-bar-agents"
                    )

                    sectionRailButton(
                        tab: .automations,
                        label: "自动化与工作项",
                        systemImage: AppTab.automations.systemImage,
                        isSelected: activeSection == .automations && !scene.settingsSheetPresented,
                        badgeCount: automationsActiveCount,
                        identifier: "section-bar-automations"
                    )

                    inboxRailButton
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 8)
                .padding(.bottom, 6)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)

            settingsRailButton
                .padding(.top, 4)
                .padding(.bottom, 8)
        }
        .frame(width: HCShellChromePolicy.collapsedLeadingRailWidth)
        .frame(maxHeight: .infinity)
        .background {
            palette.groupedBackground.ignoresSafeArea()
        }
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(palette.border.opacity(0.6))
                .frame(width: 0.5)
                .ignoresSafeArea()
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
                .frame(width: 44, height: 44)
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }

    private func sectionRailButton(
        tab: AppTab,
        label: String,
        systemImage: String,
        isSelected: Bool,
        badgeCount: Int,
        identifier: String
    ) -> some View {
        Button {
            HCHaptics.selection()
            onSelectSection(tab)
        } label: {
            Image(systemName: systemImage)
                .hcScaledFont(size: 16, weight: isSelected ? .semibold : .regular)
                .foregroundStyle(isSelected ? palette.accent : palette.textSecondary)
                .frame(width: 38, height: 38)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isSelected ? palette.accent.opacity(palette.isDark ? 0.22 : 0.14) : Color.clear)
                )
                .overlay(alignment: .topTrailing) {
                    if badgeCount > 0 {
                        Circle()
                            .fill(palette.warning)
                            .frame(width: 7, height: 7)
                            .offset(x: -4, y: 4)
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(badgeCount > 0 ? "\(label)，\(badgeCount) 项待处理" : label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }

    private var inboxRailButton: some View {
        Button {
            HCHaptics.light()
            onOpenInbox()
        } label: {
            Image(systemName: "tray")
                .hcScaledFont(size: 16, weight: scene.chatInboxPresented ? .semibold : .regular)
                .foregroundStyle(scene.chatInboxPresented ? palette.accent : palette.textSecondary)
                .frame(width: 38, height: 38)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(scene.chatInboxPresented ? palette.accent.opacity(palette.isDark ? 0.22 : 0.14) : Color.clear)
                )
                .overlay(alignment: .topTrailing) {
                    if pendingInboxCount > 0 {
                        Circle()
                            .fill(palette.danger)
                            .frame(width: 7, height: 7)
                            .offset(x: -4, y: 4)
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("收件箱")
        .accessibilityLabel(pendingInboxCount > 0 ? "收件箱，\(pendingInboxCount) 项待处理" : "收件箱")
        .accessibilityAddTraits(scene.chatInboxPresented ? .isSelected : [])
        .accessibilityIdentifier("collapsed-rail-inbox")
    }

    private var settingsRailButton: some View {
        let user = store.currentUser
        let name = user?.displayName ?? user?.username ?? "设置"
        return Button {
            HCHaptics.selection()
            onOpenSettings()
        } label: {
            UnifiedSidebarAccountAvatar(user: user, palette: palette, size: 30)
                .overlay(
                    Circle()
                        .strokeBorder(
                            scene.settingsSheetPresented ? palette.accent : palette.border.opacity(0.6),
                            lineWidth: scene.settingsSheetPresented ? 1.5 : 0.75
                        )
                )
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("账号与设置")
        .accessibilityLabel("账号与设置，\(name)")
        .accessibilityAddTraits(scene.settingsSheetPresented ? .isSelected : [])
        .accessibilityIdentifier("section-bar-platform")
    }
}
