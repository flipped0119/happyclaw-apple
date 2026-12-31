import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Shared compact circular account avatar drawn from `HCAccountAvatarContent` (emoji or initial on
/// account color), reused by the unified sidebar footer row and the collapsed 56pt icon rail.
struct UnifiedSidebarAccountAvatar: View {
    let user: UserInfo?
    let palette: HappyClawPalette
    var size: CGFloat = 30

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

/// Lightweight primary navigation section placed at the top of the unified regular-width sidebar:
/// Chat (1-tap return with `section-bar-chat` compatibility), Agents, Automations & Work Items
/// (with live count), and Inbox (with pending red dot). Lives inside the sidebar `List` so Duo
/// landscape (669pt tall) reclaims full vertical space while scrolling conversations.
struct UnifiedSidebarNavigationSection: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    let onOpenInbox: () -> Void

    private var activeSection: AppTab {
        HCShellChromePolicy.section(for: scene.selectedTab)
    }

    private var automationsTotalCount: Int {
        guard let account = scene.accountSession, !account.isClosed else { return 0 }
        return account.automationsStore.items.count + account.workItemsStore.allItems.count
    }

    private var pendingInboxCount: Int {
        store.pendingInboxBadgeCount
    }

    private var rowMinHeight: CGFloat {
        HCShellChromePolicy.sectionButtonMinHeight(isiPadOnMac: HCiPadOnMacChromePolicy.isActive)
    }

    var body: some View {
        Section {
            VStack(spacing: 2) {
                sectionRow(
                    title: "对话",
                    systemImage: AppTab.chat.systemImage,
                    isSelected: activeSection == .chat && !scene.settingsSheetPresented,
                    badgeText: nil,
                    showsAlertDot: false,
                    identifier: "section-bar-chat"
                ) {
                    HCHaptics.selection()
                    scene.selectedTab = .chat
                }

                sectionRow(
                    title: "智能体",
                    systemImage: AppTab.agents.systemImage,
                    isSelected: activeSection == .agents && !scene.settingsSheetPresented,
                    badgeText: nil,
                    showsAlertDot: false,
                    identifier: "section-bar-agents"
                ) {
                    HCHaptics.selection()
                    scene.selectedTab = .agents
                }

                sectionRow(
                    title: "自动化与工作项",
                    systemImage: AppTab.automations.systemImage,
                    isSelected: activeSection == .automations && !scene.settingsSheetPresented,
                    badgeText: automationsTotalCount > 0 ? "\(automationsTotalCount)" : nil,
                    showsAlertDot: false,
                    identifier: "section-bar-automations"
                ) {
                    HCHaptics.selection()
                    scene.selectedTab = .automations
                }

                sectionRow(
                    title: "收件箱",
                    systemImage: "tray",
                    isSelected: scene.chatInboxPresented,
                    badgeText: pendingInboxCount > 0 ? (PendingInbox.badgeText(for: pendingInboxCount) ?? "\(pendingInboxCount)") : nil,
                    showsAlertDot: pendingInboxCount > 0,
                    identifier: "sidebar-section-inbox"
                ) {
                    HCHaptics.light()
                    onOpenInbox()
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 2)
            .padding(.bottom, 6)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        }
    }

    private func sectionRow(
        title: String,
        systemImage: String,
        isSelected: Bool,
        badgeText: String?,
        showsAlertDot: Bool,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .hcFont(.meta, weight: isSelected ? .semibold : .regular)
                    .foregroundStyle(isSelected ? palette.accent : palette.textSecondary)
                    .frame(width: 22, alignment: .center)

                Text(title)
                    .hcFont(.meta, weight: isSelected ? .semibold : .medium)
                    .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
                    .lineLimit(1)

                Spacer(minLength: 6)

                if showsAlertDot {
                    Circle()
                        .fill(palette.danger)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                }

                if let badgeText {
                    Text(badgeText)
                        .hcFont(.caption, weight: .semibold)
                        .monospacedDigit()
                        .foregroundStyle(showsAlertDot ? palette.danger : palette.textMuted)
                }
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: rowMinHeight, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? palette.accent.opacity(palette.isDark ? 0.18 : 0.11) : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityTitle(title: title, badgeText: badgeText, showsAlertDot: showsAlertDot))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }

    private func accessibilityTitle(title: String, badgeText: String?, showsAlertDot: Bool) -> String {
        if showsAlertDot, let badgeText {
            return "\(title)，\(badgeText) 项待处理"
        }
        if let badgeText {
            return "\(title)，共 \(badgeText) 项"
        }
        return title
    }
}

/// Single bottom account & settings bar pinned to the unified sidebar's bottom edge, aligned with
/// the right chat composer's `BottomLine` baseline. Tapping presents the native large Settings Sheet
/// without discarding the active chat scroll position or draft.
struct UnifiedSidebarFooterRow: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    let onOpenSettings: () -> Void

    private var displayName: String {
        let user = store.currentUser
        let candidate = user?.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let candidate, !candidate.isEmpty { return candidate }
        let username = user?.username.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return username.isEmpty ? "账号" : username
    }

    var body: some View {
        Button {
            HCHaptics.selection()
            onOpenSettings()
        } label: {
            HStack(spacing: 10) {
                UnifiedSidebarAccountAvatar(user: store.currentUser, palette: palette, size: 30)

                VStack(alignment: .leading, spacing: 1) {
                    Text(displayName)
                        .hcFont(.meta, weight: .semibold)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    Text("设置")
                        .hcFont(.caption)
                        .foregroundStyle(palette.textMuted)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Image(systemName: "gearshape")
                    .hcFont(.meta, weight: .medium)
                    .foregroundStyle(scene.settingsSheetPresented ? palette.accent : palette.textSecondary)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(.bar)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(palette.border.opacity(0.6))
                .frame(height: 0.5)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(scene.settingsSheetPresented ? [.isButton, .isSelected] : .isButton)
        .accessibilityLabel("账号与设置，\(displayName)")
        .accessibilityIdentifier("section-bar-platform")
    }
}
