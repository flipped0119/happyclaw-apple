import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Conversation list top bar.
///
/// - iPhone: avatar on the left, the scope title menu centred, 更多 / inbox / new conversation on the right.
/// - iPad sidebar column (#300): the bar keeps only the avatar, 更多 (inbox inside, badged while it
///   has pending items) and new conversation beside the split view's own sidebar toggle; the scope
///   title moves to a full-width leading row under the bar (`scopeHeader`). In the ~300pt bar iOS
///   otherwise moved the title and new conversation into its own overflow "•••".
///
/// `HCConversationListToolbarLayout` decides what goes where.
extension SessionsListContentView {
    /// The list fills a split view's sidebar column (unfolded Duo, iPad split/full screen,
    /// iPad on Mac). Decided by the container, not `horizontalSizeClass` or `userInterfaceIdiom`:
    /// SwiftUI reports the sidebar column itself as compact. Only the compact `NavigationStack`
    /// passes `onOpenCompactSession`.
    var isSidebarColumn: Bool {
        HCShellChromePolicy.isSidebarColumn(inCompactStack: onOpenCompactSession != nil)
    }

    /// A detail column sits beside the list (any split view).
    var hasDetailColumn: Bool { HCShellChromePolicy.hasDetailColumn(inCompactStack: onOpenCompactSession != nil) }

    var toolbarLayout: HCConversationListToolbarLayout {
        HCConversationListToolbarLayout(
            pendingInboxCount: store.pendingInboxBadgeCount,
            isSidebarColumn: isSidebarColumn
        )
    }

    var showsScopeHeader: Bool { toolbarLayout.scopeTitlePlacement == .sidebarHeader }
    /// Compact iPhone shows avatar + More menu in the top bar; the regular unified sidebar moves
    /// avatar/settings to the single bottom footer row and secondary actions into `scopeTitleMenu`,
    /// leaving only the system collapse toggle and pinned New Session button in the top bar.
    var showsTopBarAvatarAndMoreMenu: Bool { usesCardFeed && !isSidebarColumn }

    /// Hoists `#available` out of `@ToolbarContentBuilder` to avoid Xcode 27.2 Release `-O`
    /// `ToolbarContentBuilder.buildLimitedAvailability` link failures (see `ChatTraceStyle.swift`).
    @ViewBuilder
    func applyingConversationListToolbar<V: View>(to view: V) -> some View {
        let managed = applyingWorkspaceScopeManager(to: view)
        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, *) {
            managed.toolbar { conversationListToolbar27 }
        } else if #available(iOS 26.0, macOS 26.0, *) {
            managed.toolbar { conversationListToolbar26 }
        } else {
            managed.toolbar { conversationListToolbar }
        }
        #else
        if #available(iOS 26.0, macOS 26.0, *) {
            managed.toolbar { conversationListToolbar26 }
        } else {
            managed.toolbar { conversationListToolbar }
        }
        #endif
    }

    private var workspaceScopeExtraActions: [HCConversationListToolbarLayout.Action] {
        showsTopBarAvatarAndMoreMenu ? [] : toolbarLayout.overflowActions.filter {
            $0 != .layoutToggle && $0 != .inbox && ($0 != .workspaceFiles || activeTargetWorkspaceForNewSession != nil)
        }
    }

    private func performWorkspaceScopeAction(_ action: WorkspaceScopeAction) {
        switch action {
        case .select(let selection):
            showWorkspaceDirectoryMode = false
            feedModel.setScope(selection)
        case .icon(let workspace): workspaceForIconPicker = workspace
        case .session(let jid): scene.newSessionWorkspaceJid = jid
        case .toolbar(let item):
            switch item {
            case .layoutToggle: setWorkspaceDirectoryMode(!showWorkspaceDirectoryMode)
            case .newWorkspace: scene.showCreateWorkspace = true
            case .workspaceFiles: workspaceForFiles = activeTargetWorkspaceForNewSession
            case .commandPalette:
                scene.commandPaletteSearchOnly = false
                scene.commandPalettePresented = true
            case .inbox: scene.openInbox()
            case .newSession: scene.newSessionWorkspaceJid = activeTargetWorkspaceForNewSession?.jid
            }
        }
    }

    private var supportsSidebarNavigationPush: Bool {
        #if canImport(UIKit)
        true
        #else
        false
        #endif
    }

    private func applyingWorkspaceScopeManager<V: View>(to view: V) -> some View {
        @Bindable var bindableUIState = uiState
        let scope: SessionFeed.Scope? = showWorkspaceDirectoryMode ? nil : feedModel.scope
        let presentation = HCWorkspaceScopeMenuPolicy.managerPresentation(
            isSidebarColumn: isSidebarColumn,
            supportsSidebarNavigationPush: supportsSidebarNavigationPush
        )
        return view.modifier(
            WorkspaceScopeManagerModifier(
                isPresented: $bindableUIState.showWorkspaceScopeManager,
                presentation: presentation,
                store: store,
                scene: scene,
                feed: feedModel,
                scope: scope,
                extraActions: workspaceScopeExtraActions,
                perform: performWorkspaceScopeAction
            )
        )
    }

    #if compiler(>=6.4)
    /// SDK 27.0+ toolbar: pins the new-session action trailing on UIKit so narrow iPhone Duo /
    /// iPad split sidebars never overflow it. In the regular unified sidebar, only the system
    /// sidebar toggle and pinned New Session button occupy the top bar.
    @available(iOS 27.0, macOS 27.0, *)
    @ToolbarContentBuilder
    var conversationListToolbar27: some ToolbarContent {
        let layout = toolbarLayout
        let secondaryBarItems = layout.barItems.filter { $0 != .action(.newSession) }
        // Regular expanded sidebar moves New Session into the bottom-left floating glass capsule
        // (`UnifiedSidebarFooterRow`), removing the isolated top-bar button (FLP-498).
        let hasNewSessionBarItem = !isSidebarColumn && layout.barItems.contains(.action(.newSession))

        if showsTopBarAvatarAndMoreMenu {
            ToolbarItem(placement: .navigation) {
                accountAvatarButton
            }
            .contentMarginsRemoved()
            .sharedBackgroundVisibility(.hidden)
            .visibilityPriority(.high)
        }
        if layout.scopeTitlePlacement == .principal {
            ToolbarItem(placement: .principal) {
                scopeTitleMenu(layout, style: .bar)
            }
            .visibilityPriority(.high)
        }
        if showsTopBarAvatarAndMoreMenu || !secondaryBarItems.isEmpty {
            ToolbarItemGroup(placement: .primaryAction) {
                if showsTopBarAvatarAndMoreMenu {
                    moreActionsMenu(layout)
                }
                ForEach(secondaryBarItems, id: \.self) { item in
                    switch item {
                    case let .action(action):
                        conversationListActionButton(action, inBar: true)
                    }
                }
            }
            .visibilityPriority(.low)
        }
        if hasNewSessionBarItem {
            #if canImport(UIKit)
            ToolbarItem(placement: .topBarPinnedTrailing) {
                conversationListActionButton(.newSession, inBar: true)
            }
            #else
            if showsTopBarAvatarAndMoreMenu || !secondaryBarItems.isEmpty {
                ToolbarSpacer(.fixed, placement: .primaryAction)
            }
            ToolbarItem(placement: .primaryAction) {
                conversationListActionButton(.newSession, inBar: true)
            }
            .visibilityPriority(.high)
            #endif
        }
    }
    #endif

    @available(iOS 26.0, macOS 26.0, *)
    @ToolbarContentBuilder
    var conversationListToolbar26: some ToolbarContent {
        let layout = toolbarLayout
        let secondaryBarItems = layout.barItems.filter { $0 != .action(.newSession) }
        // Regular expanded sidebar moves New Session into the bottom-left floating glass capsule
        // (`UnifiedSidebarFooterRow`), removing the isolated top-bar button (FLP-498).
        let hasNewSessionBarItem = !isSidebarColumn && layout.barItems.contains(.action(.newSession))

        if showsTopBarAvatarAndMoreMenu {
            ToolbarItem(placement: .navigation) {
                accountAvatarButton
            }
            .sharedBackgroundVisibility(.hidden)
        }
        if layout.scopeTitlePlacement == .principal {
            ToolbarItem(placement: .principal) {
                scopeTitleMenu(layout, style: .bar)
            }
        }
        if showsTopBarAvatarAndMoreMenu || !secondaryBarItems.isEmpty {
            ToolbarItemGroup(placement: .primaryAction) {
                if showsTopBarAvatarAndMoreMenu {
                    moreActionsMenu(layout)
                }
                ForEach(secondaryBarItems, id: \.self) { item in
                    switch item {
                    case let .action(action):
                        conversationListActionButton(action, inBar: true)
                    }
                }
            }
        }
        if hasNewSessionBarItem && (showsTopBarAvatarAndMoreMenu || !secondaryBarItems.isEmpty) {
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }
        if hasNewSessionBarItem {
            ToolbarItem(placement: .primaryAction) {
                conversationListActionButton(.newSession, inBar: true)
            }
        }
    }

    @ToolbarContentBuilder
    var conversationListToolbar: some ToolbarContent {
        let layout = toolbarLayout
        if showsTopBarAvatarAndMoreMenu {
            ToolbarItem(placement: .navigation) {
                accountAvatarButton
            }
        }
        if layout.scopeTitlePlacement == .principal {
            ToolbarItem(placement: .principal) {
                scopeTitleMenu(layout, style: .bar)
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if showsTopBarAvatarAndMoreMenu {
                moreActionsMenu(layout)
            }
            ForEach(layout.barItems.filter { !isSidebarColumn || $0 != .action(.newSession) }, id: \.self) { item in
                switch item {
                case let .action(action):
                    conversationListActionButton(action, inBar: true)
                }
            }
        }
    }

    /// Full-width scope row under the sidebar bar: title and ▾, leading aligned. No count: the
    /// filter chips right below already show one (with background workers counted).
    var scopeHeader: some View {
        scopeTitleMenu(toolbarLayout, style: .header)
            .padding(.horizontal, sidebarStyle.leadingInset)
            .padding(.top, 2)
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSidebarColumn ? Color.clear : palette.groupedBackground)
    }

    /// Leading account avatar (iPhone / iPad card feed): opens 设置, where the account lives.
    /// Draws the user's emoji, or their initial on the account colour (`HCAccountAvatarContent`).
    var accountAvatarButton: some View {
        let user = store.currentUser
        let name = user?.displayName ?? user?.username ?? ""
        let content = HCAccountAvatarContent(emoji: user?.avatarEmoji, displayName: user?.displayName, username: user?.username)
        let fill = HCAccountAvatarContent.normalizedHexColor(user?.avatarColor).map { RGBColorToken(hex: $0) }
        return Button {
            HCHaptics.selection()
            scene.selectedTab = .platform
        } label: {
            ZStack {
                if let fill {
                    Circle().fill(Color(red: fill.red, green: fill.green, blue: fill.blue))
                } else {
                    Circle().fill(palette.accent.opacity(0.18))
                }
                switch content {
                case .emoji(let emoji):
                    Text(emoji).font(.body)
                case .initial(let initial):
                    Text(initial)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(fill.map { HCAccountAvatarContent.prefersDarkText(on: $0.relativeLuminance) ? Color.black : Color.white }
                            ?? palette.accent)
                }
            }
            .frame(width: 32, height: 32)
            .contentShape(Circle())
        }
        .accessibilityLabel(name.isEmpty ? "账号与设置" : "账号与设置，\(name)")
        .accessibilityIdentifier("chat-list-account-avatar")
    }

    /// Round "更多" bar button holding the secondary actions (card feed only; the Mac sidebar keeps
    /// them inside the title menu).
    func moreActionsMenu(_ layout: HCConversationListToolbarLayout) -> some View {
        Menu {
            ForEach(Array(layout.menuSections.enumerated()), id: \.offset) { index, section in
                if index > 0 { Divider() }
                ForEach(section, id: \.self) { action in
                    conversationListActionButton(action, inBar: false)
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .overlay(alignment: .topTrailing) {
                    if layout.badgesOverflowButton {
                        HCToolbarBadge(count: store.pendingInboxBadgeCount, palette: palette)
                            .offset(x: 9, y: -7)
                    }
                }
        }
        .accessibilityLabel(layout.badgesOverflowButton ? "更多操作，收件箱 \(store.pendingInboxBadgeCount) 项待处理" : "更多操作")
        .accessibilityIdentifier("chat-list-more-menu")
    }

    enum ScopeTitleStyle { case bar, header, compactPill, minimalHeader }

    func scopeTitleMenu(_ layout: HCConversationListToolbarLayout, style: ScopeTitleStyle) -> some View {
        let title = showWorkspaceDirectoryMode ? "工作区" : feedModel.scopeTitle
        let scope: SessionFeed.Scope? = showWorkspaceDirectoryMode ? nil : feedModel.scope
        let interaction = HCWorkspaceScopeMenuPolicy.triggerInteraction(
            isSidebarColumn: isSidebarColumn,
            supportsSidebarNavigationPush: supportsSidebarNavigationPush
        )
        let disclosureSymbol = HCWorkspaceScopeMenuPolicy.triggerDisclosureSymbolName(interaction: interaction)
        return WorkspaceScopeTrigger(
            store: store, scene: scene, feed: feedModel, scope: scope, sidebar: isSidebarColumn,
            supportsSidebarNavigationPush: supportsSidebarNavigationPush,
            extraActions: showsTopBarAvatarAndMoreMenu ? [] : layout.overflowActions.filter {
                $0 != .layoutToggle && $0 != .inbox && ($0 != .workspaceFiles || activeTargetWorkspaceForNewSession != nil)
            },
            onOpenManager: { uiState.showWorkspaceScopeManager = true },
            perform: performWorkspaceScopeAction
        ) { hasAttention in
            switch style {
            case .bar:
                CompactScopeBarTitleLabel(
                    title: title,
                    hasAttention: hasAttention,
                    listWidth: listWidth,
                    hasInlineInboxButton: layout.barItems.contains(.action(.inbox))
                )
            case .header:
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(title)
                        .hcScaledFont(size: 20, weight: .bold)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .truncationMode(.middle)
                        .layoutPriority(1)
                    if hasAttention {
                        Circle().fill(palette.accent).frame(width: 6, height: 6).fixedSize()
                    }
                    Image(systemName: disclosureSymbol)
                        .hcFont(.caption, weight: .semibold)
                        .foregroundStyle(palette.textSecondary)
                }
                .frame(minHeight: 36)
                .contentShape(Rectangle())
            case .compactPill:
                HStack(spacing: 4) {
                    Text(title)
                        .hcFont(.caption, weight: .medium)
                        .foregroundStyle(palette.isDark ? palette.textPrimary.opacity(0.88) : palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if hasAttention {
                        Circle().fill(palette.accent).frame(width: 6, height: 6).fixedSize()
                    }
                    Image(systemName: disclosureSymbol)
                        .hcFont(.micro, weight: .semibold)
                        .foregroundStyle(palette.textMuted)
                        .fixedSize()
                }
                .padding(.horizontal, 6)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            case .minimalHeader:
                HStack(alignment: .center, spacing: 5) {
                    Text(title)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if hasAttention {
                        Circle().fill(palette.warning.opacity(0.85)).frame(width: 5.5, height: 5.5).fixedSize()
                    }
                    Image(systemName: disclosureSymbol)
                        .hcFont(.micro, weight: .semibold)
                        .foregroundStyle(palette.textMuted)
                        .fixedSize()
                }
                .frame(minHeight: HCSidebarHeaderMetrics.controlTargetSize)
                .contentShape(Rectangle())
            }
        }
    }

    @ViewBuilder
    func conversationListActionButton(_ action: HCConversationListToolbarLayout.Action, inBar: Bool) -> some View {
        switch action {
        case .inbox:
            if inBar {
                Button { HCHaptics.light(); scene.openInbox() } label: {
                    Image(systemName: "tray")
                        .overlay(alignment: .topTrailing) {
                            HCToolbarBadge(count: store.pendingInboxBadgeCount, palette: palette)
                                .offset(x: 9, y: -7)
                        }
                }
                .accessibilityLabel("收件箱，\(store.pendingInboxBadgeCount) 项待处理")
                .accessibilityIdentifier("chat-inbox-button")
            } else {
                Button { HCHaptics.light(); scene.openInbox() } label: {
                    Label("收件箱", systemImage: "tray")
                }
                .accessibilityLabel("收件箱")
                .accessibilityIdentifier("chat-inbox-button")
            }
        case .commandPalette:
            Button { scene.commandPaletteSearchOnly = false; scene.commandPalettePresented = true } label: {
                Label("命令面板", systemImage: "command")
            }
            .accessibilityLabel("打开命令面板")
        case .workspaceFiles:
            if let targetWs = activeTargetWorkspaceForNewSession {
                Button {
                    HCHaptics.light()
                    workspaceForFiles = targetWs
                } label: {
                    Label("浏览工作区文件", systemImage: "folder")
                }
            }
        case .layoutToggle:
            Button {
                HCHaptics.selection()
                // Toggle synchronously without `withAnimation` so swapping the section set inside
                // the persistent List never desyncs UISearchController / UIRefreshControl insets.
                setWorkspaceDirectoryMode(!showWorkspaceDirectoryMode)
            } label: {
                Label(
                    showWorkspaceDirectoryMode ? "平铺显示对话" : "按工作区分组",
                    systemImage: showWorkspaceDirectoryMode ? "list.bullet" : "list.bullet.indent"
                )
            }
        case .newWorkspace:
            Button {
                HCHaptics.light()
                scene.showCreateWorkspace = true
            } label: {
                Label("新建工作区", systemImage: "folder.badge.plus")
            }
        case .newSession:
            Button {
                if let wsJid = activeTargetWorkspaceForNewSession?.jid {
                    HCHaptics.light()
                    scene.newSessionWorkspaceJid = wsJid
                }
            } label: {
                if store.isCreatingSession {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Label("新建会话", systemImage: "square.and.pencil")
                }
            }
            .disabled(store.isCreatingSession || activeTargetWorkspaceForNewSession == nil)
            .accessibilityLabel("新建会话")
            .accessibilityIdentifier("chat-list-new-session")
        }
    }
}

private struct CompactScopeBarTitleLabel: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge

    let title: String
    let hasAttention: Bool
    let listWidth: CGFloat
    let hasInlineInboxButton: Bool

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
                .hcFont(.title, weight: .semibold)
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .truncationMode(.middle)
            if hasAttention {
                Circle().fill(palette.accent).frame(width: 6, height: 6).fixedSize()
            }
            Image(systemName: "chevron.down")
                .hcFont(.micro, weight: .semibold)
                .foregroundStyle(palette.textSecondary)
        }
        // The bar drops a principal item that does not fit; cap it so a long workspace
        // name never pushes the menu (the only way back to 全部) out of the bar, while
        // reclaiming horizontal width when iOS 27 relocates trailing buttons into a vertical bar.
        .frame(
            maxWidth: HCDuoOuterLayoutPolicy.compactScopeTitleMaxWidth(
                listWidth: listWidth,
                baseMinWidth: HCShellChromePolicy.compactScopeTitleMaxWidth,
                hasVerticalToolbar: toolbarVerticalEdge != nil,
                hasInlineInboxButton: hasInlineInboxButton
            ),
            minHeight: 44
        )
        .contentShape(Rectangle())
    }
}
