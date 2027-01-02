import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Pure on-demand search visibility and toggle rules for the minimalist expanded sidebar (FLP-498).
enum SidebarOnDemandSearchPolicy {
    static func isSearchVisible(isPresented: Bool, query: String) -> Bool {
        isPresented || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func toggle(currentlyPresented: Bool, query: String) -> (presented: Bool, clearsQuery: Bool) {
        if isSearchVisible(isPresented: currentlyPresented, query: query) {
            return (presented: false, clearsQuery: true)
        }
        return (presented: true, clearsQuery: false)
    }
}

/// Compact inline on-demand search bar revealed at the top of the expanded sidebar ONLY when
/// triggered from the bottom-left `🔍` glass capsule or collapsed rail search button.
struct SidebarOnDemandSearchBar: View {
    @Environment(\.hcPalette) private var palette
    @Binding var query: String
    @Binding var isPresented: Bool
    let prompt: String
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(palette.textMuted)
                TextField(prompt, text: $query)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                    .foregroundStyle(palette.textPrimary)
                    .focused($isFieldFocused)
                    .submitLabel(.search)
                    .accessibilityIdentifier("sidebar-ondemand-search-field")
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(palette.textMuted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空搜索")
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 34)
            .hcLiquidGlass(in: Capsule(), interactive: true)

            Button("取消") {
                HCHaptics.light()
                query = ""
                isFieldFocused = false
                isPresented = false
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(palette.textSecondary)
            .buttonStyle(.plain)
            .accessibilityIdentifier("sidebar-ondemand-search-cancel")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .onAppear {
            isFieldFocused = true
        }
        .onChange(of: isPresented) { _, presented in
            if presented {
                isFieldFocused = true
            } else {
                isFieldFocused = false
            }
        }
    }
}

/// Pure layout metrics for the floating drawer's minimalist top header row (FLP-533 / FLP-561).
enum HCSidebarHeaderMetrics {
    static let controlTargetSize: CGFloat = 44
    static let itemSpacing: CGFloat = 6
    static let outerLeadingInset: CGFloat = 6
    static let outerTrailingInset: CGFloat = 6
    static let topPadding: CGFloat = 4
    static let bottomPadding: CGFloat = 2
}

/// Pure presentation rules for the expanded sidebar bottom dual glass capsules (FLP-533):
/// keeps `[ ✎ 新建 ]` in the exact same restrained translucent native `.glass` finish as `[ 🔍 | ⚙ ]`
/// instead of a high-saturation accent fill.
enum HCSidebarFooterCapsuleStylePolicy {
    static let newSessionUsesProminentGlass = false
    static let newSessionUsesAccentTint = false
}

/// Minimalist single-line header row at the top of the expanded sidebar (FLP-498 / FLP-502 / FLP-533):
/// optional inline `sidebar.leading` collapse button (in floating overlay drawer mode),
/// leading scope switcher, optional dismissible active workspace/status filter pills, and trailing compact filter menu.
struct SidebarMinimalHeaderRow<ScopeTitle: View>: View {
    @Environment(\.hcSidebarCollapseAction) private var collapseSidebarAction
    let palette: HappyClawPalette
    let leadingInset: CGFloat
    let grouped: Bool
    let isWorkspaceFiltered: Bool
    let statusFilter: SessionStatusFilter
    let statusCounts: SessionStatusCounts
    let directoryFilterMode: HCWorkspaceSidebarFilterMode
    let onClearWorkspaceFilter: () -> Void
    let onClearStatusFilter: () -> Void
    let onClearDirectoryFilter: () -> Void
    let onSelectGrouped: (Bool) -> Void
    let onSelectStatus: (SessionStatusFilter) -> Void
    let onSelectDirectoryFilter: (HCWorkspaceSidebarFilterMode) -> Void
    @ViewBuilder let scopeTitle: () -> ScopeTitle

    private var activeFilterPillTitle: String? {
        if grouped {
            return directoryFilterMode == .all ? nil : directoryFilterMode.label
        }
        return statusFilter == .all ? nil : statusFilter.title
    }

    var body: some View {
        HStack(alignment: .center, spacing: HCSidebarHeaderMetrics.itemSpacing) {
            if let collapseSidebarAction {
                Button {
                    HCHaptics.light()
                    collapseSidebarAction.perform()
                } label: {
                    Image(systemName: HCDuoHomeLayoutPolicy.sidebarToggleSymbolName)
                        .hcScaledFont(size: 16, weight: .medium)
                        .foregroundStyle(palette.textPrimary.opacity(0.84))
                        .frame(
                            width: HCSidebarHeaderMetrics.controlTargetSize,
                            height: HCSidebarHeaderMetrics.controlTargetSize
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("隐藏边栏")
                .accessibilityLabel("隐藏边栏")
                .accessibilityIdentifier("sidebar-collapse-button")
            }
            scopeTitle()
                .buttonStyle(.borderless)
            if !grouped && isWorkspaceFiltered {
                Button {
                    HCHaptics.selection()
                    onClearWorkspaceFilter()
                } label: {
                    HStack(spacing: 3) {
                        Text(activeFilterPillTitle == nil ? "全部工作区" : "全部")
                        Image(systemName: "xmark")
                            .hcScaledFont(size: 8, weight: .bold)
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        Capsule().fill(
                            palette.isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.06)
                        )
                    )
                    .lineLimit(1)
                    .fixedSize()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除工作区筛选，恢复全部工作区")
                .accessibilityIdentifier("sidebar-clear-workspace-filter")
            }
            if let pillTitle = activeFilterPillTitle {
                Button {
                    HCHaptics.selection()
                    if grouped {
                        onClearDirectoryFilter()
                    } else {
                        onClearStatusFilter()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(pillTitle)
                        Image(systemName: "xmark")
                            .hcScaledFont(size: 8, weight: .bold)
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        Capsule().fill(
                            palette.isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.06)
                        )
                    )
                    .lineLimit(1)
                    .fixedSize()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除筛选：\(pillTitle)")
                .accessibilityIdentifier("sidebar-active-status-filter-pill")
            }
            Spacer(minLength: 4)
            SidebarMinimalFilterMenu(
                grouped: grouped,
                statusFilter: statusFilter,
                statusCounts: statusCounts,
                directoryFilterMode: directoryFilterMode,
                palette: palette,
                onSelectGrouped: onSelectGrouped,
                onSelectStatus: onSelectStatus,
                onSelectDirectoryFilter: onSelectDirectoryFilter
            )
        }
        .padding(.leading, collapseSidebarAction != nil ? HCSidebarHeaderMetrics.outerLeadingInset : leadingInset)
        .padding(.trailing, HCSidebarHeaderMetrics.outerTrailingInset)
        .padding(.top, HCSidebarHeaderMetrics.topPadding)
        .padding(.bottom, HCSidebarHeaderMetrics.bottomPadding)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
}

/// Compact single-button filter & grouping menu placed on the trailing edge of the sidebar's
/// minimalist 1-line header, replacing the 4-layer stacked mode/workspace/status filter wall.
struct SidebarMinimalFilterMenu: View {
    let grouped: Bool
    let statusFilter: SessionStatusFilter
    let statusCounts: SessionStatusCounts
    let directoryFilterMode: HCWorkspaceSidebarFilterMode
    let palette: HappyClawPalette
    let onSelectGrouped: (Bool) -> Void
    let onSelectStatus: (SessionStatusFilter) -> Void
    let onSelectDirectoryFilter: (HCWorkspaceSidebarFilterMode) -> Void

    private var hasActiveFilter: Bool {
        grouped ? (directoryFilterMode != .all) : (statusFilter != .all)
    }

    var body: some View {
        Menu {
            Section("显示方式") {
                Button {
                    HCHaptics.selection()
                    onSelectGrouped(false)
                } label: {
                    Label("最近对话", systemImage: grouped ? "clock" : "checkmark")
                }
                .accessibilityIdentifier("chat-list-mode-recent")

                Button {
                    HCHaptics.selection()
                    onSelectGrouped(true)
                } label: {
                    Label("按工作区分组", systemImage: grouped ? "checkmark" : "folder")
                }
                .accessibilityIdentifier("chat-list-mode-workspace")
            }

            if grouped {
                Section("筛选工作区") {
                    ForEach(HCWorkspaceSidebarFilterMode.allCases, id: \.self) { mode in
                        Button {
                            HCHaptics.selection()
                            onSelectDirectoryFilter(mode)
                        } label: {
                            Label(
                                mode.label,
                                systemImage: directoryFilterMode == mode ? "checkmark" : "circle.fill"
                            )
                        }
                        .accessibilityIdentifier("sidebar-dir-filter-\(mode.rawValue)")
                    }
                }
            } else {
                Section("状态筛选") {
                    ForEach(SessionStatusFilter.allCases) { filter in
                        let count = statusCounts[filter]
                        if filter == .all || filter == statusFilter || count > 0 {
                            Button {
                                HCHaptics.selection()
                                onSelectStatus(filter)
                            } label: {
                                let labelText = count > 0 ? "\(filter.title) (\(count))" : filter.title
                                Label(
                                    labelText,
                                    systemImage: statusFilter == filter ? "checkmark" : "circle.fill"
                                )
                            }
                            .accessibilityIdentifier(filter.accessibilityId)
                        }
                    }
                }
            }
        } label: {
            Image(systemName: hasActiveFilter ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                .hcScaledFont(size: 15, weight: .medium)
                .foregroundStyle(hasActiveFilter ? palette.accent : palette.textPrimary.opacity(0.78))
                .frame(
                    width: HCSidebarHeaderMetrics.controlTargetSize,
                    height: HCSidebarHeaderMetrics.controlTargetSize
                )
                .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .accessibilityLabel(hasActiveFilter ? "筛选与视图方式（已启用筛选）" : "筛选与视图方式")
        .accessibilityIdentifier("sidebar-header-filter-menu")
    }
}

/// Compact inline banner shown in card-feed Recent mode when the user explicitly filters to a
/// single workspace, offering a 1-tap reset back to all workspaces (FLP-505).
struct CompactWorkspaceFilterBanner: View {
    let workspaceName: String
    let palette: HappyClawPalette
    let onClear: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Label("仅显示「\(workspaceName)」", systemImage: "line.3.horizontal.decrease.circle.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            Button {
                HCHaptics.selection()
                onClear()
            } label: {
                HStack(spacing: 3) {
                    Text("全部工作区")
                    Image(systemName: "xmark")
                        .hcScaledFont(size: 8, weight: .bold)
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(palette.accent)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Capsule().fill(palette.accentSoft))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("清除工作区筛选，恢复全部工作区")
            .accessibilityIdentifier("sidebar-clear-workspace-filter")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }
}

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

/// Minimalist bottom-left dual floating native Liquid Glass capsules pinned to the expanded
/// sidebar's bottom edge via `.hcSafeAreaBar(edge: .bottom)` (FLP-498):
/// - Left accent glass capsule: `[ ✎ 新建 ]`
/// - Right dual-icon glass capsule: `[ 🔍 | ⚙ ]` (on-demand search + unified section/account menu)
struct UnifiedSidebarFooterRow: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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

    private var targetNewSessionWorkspaceJid: String? {
        HCDuoAdaptiveLayoutPolicy.resolvedRailNewSessionWorkspaceJid(
            feedTargetWorkspaceJid: scene.conversationFeedModel?.activeTargetWorkspace?.jid,
            sceneSelectedWorkspaceJid: scene.selectedWorkspace?.jid,
            storeSelectedWorkspaceJid: store.selectedWorkspace?.jid,
            firstWorkspaceJid: store.workspaces.first?.jid
        )
    }

    private var isSearchActive: Bool {
        SidebarOnDemandSearchPolicy.isSearchVisible(
            isPresented: scene.sidebarSearchPresented,
            query: scene.conversationFeedModel?.query ?? ""
        )
    }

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
        HCGlassEffectGroup(spacing: 10) {
            HStack(spacing: 10) {
                // Capsule 1: Restrained native translucent Liquid Glass `[ ✎ 新建 ]` matching `[ 🔍 | ⚙ ]` (FLP-533).
                Button {
                    guard let wsJid = targetNewSessionWorkspaceJid else { return }
                    HCHaptics.light()
                    if scene.settingsSheetPresented {
                        scene.settingsSheetPresented = false
                    }
                    if HCSidebarMenuPolicy.showsReturnToChat(activeSection: activeSection) {
                        onSelectSection(.chat)
                    }
                    scene.newSessionWorkspaceJid = wsJid
                } label: {
                    HStack(spacing: 6) {
                        if store.isCreatingSession {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(palette.textSecondary)
                        } else {
                            Image(systemName: "square.and.pencil")
                                .hcScaledFont(size: 14, weight: .medium)
                        }
                        Text("新建")
                            .hcFont(.meta, weight: .medium)
                            .lineLimit(1)
                    }
                    .foregroundStyle(palette.textPrimary)
                    .padding(.horizontal, 6)
                    .frame(minHeight: 30)
                }
                .hcNativeGlassButtonStyle(
                    prominent: HCSidebarFooterCapsuleStylePolicy.newSessionUsesProminentGlass,
                    tint: HCSidebarFooterCapsuleStylePolicy.newSessionUsesAccentTint ? palette.accent : nil,
                    shape: .capsule
                )
                .disabled(store.isCreatingSession || targetNewSessionWorkspaceJid == nil)
                .accessibilityLabel("新建会话")
                .accessibilityIdentifier("chat-list-new-session")

                Spacer(minLength: 4)

                // Capsule 2: Dual-icon native Liquid Glass `[ 🔍 | ⚙ ]`
                HStack(spacing: 0) {
                    Button {
                        HCHaptics.light()
                        let next = SidebarOnDemandSearchPolicy.toggle(
                            currentlyPresented: scene.sidebarSearchPresented,
                            query: scene.conversationFeedModel?.query ?? ""
                        )
                        withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                            if next.clearsQuery {
                                scene.conversationFeedModel?.query = ""
                            }
                            scene.sidebarSearchPresented = next.presented
                        }
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .hcScaledFont(size: 15, weight: isSearchActive ? .semibold : .medium)
                            .foregroundStyle(isSearchActive ? palette.accent : palette.textPrimary)
                            .frame(width: 42, height: 38)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isSearchActive ? "关闭搜索" : "搜索会话")
                    .accessibilityAddTraits(isSearchActive ? .isSelected : [])
                    .accessibilityIdentifier("sidebar-footer-search")

                    Rectangle()
                        .fill(palette.textPrimary.opacity(palette.isDark ? 0.14 : 0.10))
                        .frame(width: 0.5, height: 18)
                        .accessibilityHidden(true)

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

                        Divider()

                        Button {
                            HCHaptics.selection()
                            onOpenSettings()
                        } label: {
                            Label {
                                Text("设置与账号")
                                Text(displayName)
                            } icon: {
                                Image(systemName: "gearshape")
                            }
                        }
                        .accessibilityIdentifier("section-bar-platform")
                    } label: {
                        Image(systemName: "gearshape")
                            .hcScaledFont(size: 15, weight: (isOnSecondarySection || scene.settingsSheetPresented) ? .semibold : .medium)
                            .foregroundStyle(
                                (isOnSecondarySection || scene.settingsSheetPresented)
                                    ? palette.accent
                                    : palette.textPrimary
                            )
                            .frame(width: 42, height: 38)
                            .overlay(alignment: .topTrailing) {
                                if showsAlertDot {
                                    Circle()
                                        .fill(palette.danger)
                                        .frame(width: 7, height: 7)
                                        .offset(x: -7, y: 7)
                                        .allowsHitTesting(false)
                                        .accessibilityHidden(true)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .menuIndicator(.hidden)
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        showsAlertDot
                            ? "更多与设置，收件箱有 \(pendingInboxCount) 项待处理"
                            : "更多与设置，\(displayName)"
                    )
                    .accessibilityAddTraits(isOnSecondarySection ? .isSelected : [])
                    .accessibilityIdentifier("sidebar-workspace-menu")
                }
                .padding(.horizontal, 4)
                .hcLiquidGlass(in: Capsule(), interactive: true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .ignoresSafeArea(.keyboard, edges: .bottom)
    }
}
