import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Pure presentation rules for the single unified sidebar section `Menu` so unit tests can verify
/// secondary-section highlighting, return-to-chat ordering, and strict pending-inbox-only red dot.
enum HCSidebarMenuPolicy {
    static func showsReturnToChat(activeSection: AppTab) -> Bool {
        HCShellChromePolicy.section(for: activeSection) != .chat
    }

    static func highlightsSecondarySection(activeSection: AppTab) -> Bool {
        let section = HCShellChromePolicy.section(for: activeSection)
        return section == .agents || section == .automations
    }

    static func showsInboxAlertDot(pendingInboxCount: Int) -> Bool {
        pendingInboxCount > 0
    }
}

/// Shared compact circular account avatar drawn from `HCAccountAvatarContent` (emoji or initial on
/// account color), reused by the unified sidebar footer row and the collapsed 56pt icon rail.
struct UnifiedSidebarAccountAvatar: View {
    let user: UserPublic?
    let palette: HappyClawPalette
    var size: CGFloat = 28

    var body: some View {
        let content = HCAccountAvatarContent(
            emoji: user?.avatarEmoji,
            displayName: user?.displayName,
            username: user?.username
        )
        let fill = HCAccountAvatarContent.normalizedHexColor(user?.avatarColor).map { RGBColorToken(hex: $0) }
        ZStack {
            if let fill {
                Circle().fill(Color(red: fill.red, green: fill.green, blue: fill.blue))
            } else {
                Circle().fill(palette.accent.opacity(0.18))
            }
            switch content {
            case .emoji(let emoji):
                Text(emoji)
                    .hcScaledFont(size: size * 0.52, weight: .regular)
            case .initial(let initial):
                Text(initial)
                    .hcScaledFont(size: size * 0.44, weight: .semibold)
                    .foregroundStyle(
                        fill.map {
                            HCAccountAvatarContent.prefersDarkText(on: $0.relativeLuminance)
                                ? Color.black
                                : Color.white
                        } ?? palette.accent
                    )
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Single native Liquid Glass circular `Menu` button consolidating secondary workspaces
/// (Agents, Automations & Work Items, Inbox, plus Return to Chat when viewing a secondary section).
/// Shared between `UnifiedSidebarFooterRow` and `CollapsedLeadingSectionRail`.
///
/// Only shows a quiet red dot when `store.pendingInboxBadgeCount > 0`; never displays raw
/// historical automation/work-item totals.
struct UnifiedSidebarSectionMenu: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette

    let activeSection: AppTab
    let onSelectSection: (AppTab) -> Void
    let onOpenInbox: () -> Void

    private var pendingInboxCount: Int {
        store.pendingInboxBadgeCount
    }

    private var isOnSecondarySection: Bool {
        HCSidebarMenuPolicy.highlightsSecondarySection(activeSection: activeSection)
    }

    private var showsAlertDot: Bool {
        HCSidebarMenuPolicy.showsInboxAlertDot(pendingInboxCount: pendingInboxCount)
    }

    private var normalizedActive: AppTab {
        HCShellChromePolicy.section(for: activeSection)
    }

    var body: some View {
        Menu {
            if HCSidebarMenuPolicy.showsReturnToChat(activeSection: activeSection) {
                Button {
                    HCHaptics.selection()
                    onSelectSection(.chat)
                } label: {
                    Label("返回对话", systemImage: AppTab.chat.systemImage)
                }
                .accessibilityIdentifier("sidebar-menu-chat")

                Divider()
            }

            Button {
                HCHaptics.selection()
                onSelectSection(.agents)
            } label: {
                Label(
                    "智能体",
                    systemImage: normalizedActive == .agents ? "checkmark" : AppTab.agents.systemImage
                )
            }
            .accessibilityIdentifier("sidebar-menu-agents")

            Button {
                HCHaptics.selection()
                onSelectSection(.automations)
            } label: {
                Label(
                    "自动化与工作项",
                    systemImage: normalizedActive == .automations ? "checkmark" : AppTab.automations.systemImage
                )
            }
            .accessibilityIdentifier("sidebar-menu-automations")

            Divider()

            Button {
                HCHaptics.light()
                onOpenInbox()
            } label: {
                if let badge = PendingInbox.badgeText(for: pendingInboxCount) {
                    Label {
                        Text("收件箱")
                        Text("\(badge) 项待处理")
                    } icon: {
                        Image(systemName: "tray")
                    }
                } else {
                    Label("收件箱", systemImage: "tray")
                }
            }
            .accessibilityIdentifier("sidebar-menu-inbox")
        } label: {
            Image(systemName: "square.grid.2x2")
                .hcScaledFont(size: 16, weight: isOnSecondarySection ? .semibold : .medium)
                .foregroundStyle(isOnSecondarySection ? palette.accent : palette.textPrimary)
                .frame(width: 24, height: 24)
                .overlay(alignment: .topTrailing) {
                    if showsAlertDot {
                        Circle()
                            .fill(palette.danger)
                            .frame(width: 7, height: 7)
                            .offset(x: 3, y: -3)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        }
        .menuIndicator(.hidden)
        .hcNativeGlassButtonStyle(
            prominent: false,
            tint: isOnSecondarySection ? palette.accent : nil,
            shape: .circle
        )
        .help("更多板块与收件箱")
        .accessibilityLabel(showsAlertDot ? "菜单，收件箱有 \(pendingInboxCount) 项待处理" : "菜单")
        .accessibilityAddTraits(isOnSecondarySection ? .isSelected : [])
        .accessibilityIdentifier("sidebar-workspace-menu")
    }
}

/// Floating Liquid Glass bottom bar pinned to the unified sidebar's bottom edge via
/// `.hcSafeAreaBar(edge: .bottom)`: left native `.glass` capsule account button (opens large
/// Settings Sheet) paired with the single right native `.glass` circular section `Menu`.
struct UnifiedSidebarFooterRow: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette

    let activeSection: AppTab
    let onSelectSection: (AppTab) -> Void
    let onOpenInbox: () -> Void
    let onOpenSettings: () -> Void

    private var displayName: String {
        let user = store.currentUser
        let candidate = user?.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let candidate, !candidate.isEmpty { return candidate }
        let username = user?.username.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return username.isEmpty ? "账号" : username
    }

    var body: some View {
        HCGlassEffectGroup(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    HCHaptics.selection()
                    onOpenSettings()
                } label: {
                    HStack(spacing: 8) {
                        UnifiedSidebarAccountAvatar(user: store.currentUser, palette: palette, size: 26)
                        Text(displayName)
                            .hcFont(.meta, weight: .semibold)
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                }
                .hcNativeGlassButtonStyle(
                    prominent: false,
                    tint: scene.settingsSheetPresented ? palette.accent : nil,
                    shape: .capsule
                )
                .accessibilityAddTraits(scene.settingsSheetPresented ? .isSelected : [])
                .accessibilityLabel("账号与设置，\(displayName)")
                .accessibilityIdentifier("section-bar-platform")

                UnifiedSidebarSectionMenu(
                    activeSection: activeSection,
                    onSelectSection: onSelectSection,
                    onOpenInbox: onOpenInbox
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .ignoresSafeArea(.keyboard, edges: .bottom)
    }
}
