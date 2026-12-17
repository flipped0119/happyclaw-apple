import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Native sidebar listing Workspaces and Sessions inside `ChatWorkbenchView`'s `NavigationStack` /
/// `NavigationSplitView`. Uses the shared incremental `SessionFeedModel` (Plan A v2 minimal rows,
/// single-line title menu + inbox/new buttons, time sections, folded automation runs, and 5-from-end
/// auto-prefetch), while retaining the optional workspace directory mode in the title menu.
struct WorkspaceSessionSidebarView: View {
    @Environment(AppStore.self) var store
    @Environment(SceneSession.self) var scene
    @Binding var preferredCompactColumn: NavigationSplitViewColumn
    var onOpenCompactSession: ((String, String) -> Void)?

    var body: some View {
        SessionsListContentView(
            store: store,
            scene: scene,
            preferredCompactColumn: $preferredCompactColumn,
            onOpenCompactSession: onOpenCompactSession
        )
    }
}

struct SessionsListContentView: View {
    let store: AppStore
    let scene: SceneSession
    @Environment(\.hcPalette) var palette
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Binding var preferredCompactColumn: NavigationSplitViewColumn
    var onOpenCompactSession: ((String, String) -> Void)?

    @State var feedModel: SessionFeedModel
    /// Alternate view (B): sessions grouped under their workspace. The flat inbox (A) is the default.
    @State var showWorkspaceDirectoryMode = false
    @State var workspacePendingDelete: WorkspaceGroup?
    @State var workspacePendingRename: WorkspaceGroup?
    @State var workspaceRenameDraft = ""
    @State var workspaceForFiles: WorkspaceGroup?
    @State var settingsWorkspace: WorkspaceGroup?
    /// Width of the list, used to cap the card column on wide iPad windows.
    @State var listWidth: CGFloat = 0

    @State var sessionPendingDelete: (workspaceJid: String, session: SessionInfo)?
    @State var sessionPendingRename: (workspaceJid: String, session: SessionInfo)?
    @State var sessionRenameDraft = ""

    init(
        store: AppStore,
        scene: SceneSession,
        preferredCompactColumn: Binding<NavigationSplitViewColumn>,
        onOpenCompactSession: ((String, String) -> Void)?
    ) {
        self.store = store
        self.scene = scene
        self._preferredCompactColumn = preferredCompactColumn
        self.onOpenCompactSession = onOpenCompactSession
        self._feedModel = State(initialValue: SessionFeedModel(store: store, sceneSession: scene, promotePinned: Self.promotesPinned))
    }

    /// Search covers session names, workspace names and each session's latest message preview.
    static let searchPrompt = "搜索会话、工作区、最近消息"

    var searchText: String {
        feedModel.query
    }

    var trimmedQuery: String {
        feedModel.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var filteredWorkspaces: [WorkspaceGroup] {
        guard !trimmedQuery.isEmpty else { return store.workspaces }
        return store.workspaces.filter { ws in
            if ws.name.lowercased().contains(trimmedQuery) || ws.folder.lowercased().contains(trimmedQuery) {
                return true
            }
            let sessions = store.sessionsByWorkspace[ws.jid] ?? []
            return sessions.contains {
                $0.name.lowercased().contains(trimmedQuery)
                    || ($0.lastMessagePreview?.lowercased().contains(trimmedQuery) ?? false)
            }
        }
    }

    private var activeTargetWorkspaceForNewSession: WorkspaceGroup? {
        feedModel.activeTargetWorkspace
    }

    private var rowCallbacks: SessionListRowCallbacks {
        SessionListRowCallbacks(
            onOpen: { row in
                openSession(workspaceJid: row.workspaceJid, sessionId: row.sessionId)
            },
            onTogglePin: { row in
                guard let full = feedModel.session(for: row.id) else { return }
                HCHaptics.medium()
                Task { await store.togglePinSession(workspaceJid: full.workspaceJid, session: full.session) }
            },
            onRename: { row in
                guard let full = feedModel.session(for: row.id) else { return }
                sessionRenameDraft = full.session.name
                sessionPendingRename = (full.workspaceJid, full.session)
            },
            onToggleUnread: { row in
                feedModel.toggleUnread(workspaceJid: row.workspaceJid, sessionId: row.sessionId)
            },
            onOpenWorkspace: { row in
                HCHaptics.selection()
                feedModel.setScope(.workspace(row.workspaceJid))
            },
            onInterrupt: { row in
                HCHaptics.medium()
                Task { _ = await store.interruptSession(workspaceJid: row.workspaceJid, sessionId: row.sessionId) }
            },
            onDelete: { row in
                guard let full = feedModel.session(for: row.id) else { return }
                sessionPendingDelete = (full.workspaceJid, full.session)
            },
            onStopWorkItem: { itemId in
                Task { [account = scene.accountSession] in await account?.stopWorkItem(id: itemId) }
            },
            onOpenWorkItemQueue: { scene.openPlatformDestination(.workItems) }
        )
    }

    private var workItemFoldCallbacks: WorkItemFoldCallbacks {
        WorkItemFoldCallbacks(
            onToggleFold: { feedModel.toggleWorkItemFold($0) },
            onToggleEnded: { feedModel.toggleWorkItemEndedFold($0) },
            onOpenChild: { openSession(workspaceJid: $0.workspaceJid, sessionId: $0.sessionId) },
            onStopChild: { child in
                Task { [account = scene.accountSession] in await account?.stopWorkItem(id: child.itemId) }
            },
            onOpenQueue: { scene.openPlatformDestination(.workItems) }
        )
    }

    /// Single-line top bar (#121 Plan A v2):
    /// - Leading/principal: scope title menu (All + each workspace with conversation count + secondary actions)
    /// - Trailing (`primaryAction`): inbox (only when `pendingInboxCount > 0`) + new conversation
    @ToolbarContentBuilder
    private var conversationListToolbar: some ToolbarContent {
        let layout = HCConversationListToolbarLayout(pendingInboxCount: store.pendingInboxBadgeCount)
        if usesCardFeed {
            ToolbarItem(placement: .navigation) {
                accountAvatarButton
            }
        }
        ToolbarItem(placement: .principal) {
            scopeTitleMenu(layout)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if usesCardFeed {
                moreActionsMenu(layout)
            }
            ForEach(layout.barItems, id: \.self) { item in
                switch item {
                case let .action(action):
                    conversationListActionButton(action, inBar: true)
                }
            }
        }
    }

    /// Leading account avatar (iPhone / iPad card feed): opens 设置, where the account lives.
    private var accountAvatarButton: some View {
        let user = store.currentUser
        let name = user?.displayName ?? user?.username ?? ""
        return Button {
            HCHaptics.selection()
            scene.selectedTab = .platform
        } label: {
            ZStack {
                Circle().fill(palette.accent.opacity(0.18))
                if let emoji = user?.avatarEmoji, !emoji.isEmpty {
                    Text(emoji).font(.body)
                } else {
                    Text(String(name.prefix(1)).uppercased())
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.accent)
                }
            }
            .frame(width: 32, height: 32)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(name.isEmpty ? "账号与设置" : "账号与设置，\(name)")
        .accessibilityIdentifier("chat-list-account-avatar")
    }

    /// Round "更多" bar button holding the secondary actions (card feed only; the Mac sidebar keeps
    /// them inside the title menu).
    private func moreActionsMenu(_ layout: HCConversationListToolbarLayout) -> some View {
        Menu {
            ForEach(Array(layout.menuSections.enumerated()), id: \.offset) { index, section in
                if index > 0 { Divider() }
                ForEach(section, id: \.self) { action in
                    conversationListActionButton(action, inBar: false)
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("chat-list-more-menu")
    }

    /// Regular width means the iPad split-view sidebar, whose bar is only about 280pt wide.
    private var scopeTitleMaxWidth: CGFloat {
        HCiPadOnMacChromePolicy.scopeTitleMaxWidth(
            isActive: HCiPadOnMacChromePolicy.isActive,
            isRegularWidth: horizontalSizeClass == .regular
        )
    }

    private func scopeTitleMenu(_ layout: HCConversationListToolbarLayout) -> some View {
        Menu {
            Section("工作区") {
                Button {
                    HCHaptics.selection()
                    showWorkspaceDirectoryMode = false
                    feedModel.setScope(.all)
                } label: {
                    if feedModel.scope == .all && !showWorkspaceDirectoryMode {
                        Label("全部", systemImage: "checkmark")
                    } else {
                        Text("全部")
                    }
                }
                .accessibilityIdentifier("chat-list-scope-all")

                ForEach(store.workspaces) { ws in
                    let count = feedModel.conversationCount(in: ws.jid)
                    let label = count > 0 ? "\(ws.name)（\(count)）" : ws.name
                    let isCurrent = feedModel.scope == .workspace(ws.jid) && !showWorkspaceDirectoryMode
                    Button {
                        HCHaptics.selection()
                        showWorkspaceDirectoryMode = false
                        feedModel.setScope(.workspace(ws.jid))
                    } label: {
                        if isCurrent {
                            Label(label, systemImage: "checkmark")
                        } else if let emoji = ws.agentProfileAvatarEmoji, !emoji.isEmpty {
                            Text("\(emoji) \(label)")
                        } else {
                            Text(label)
                        }
                    }
                    .accessibilityIdentifier("chat-list-scope-\(ws.jid)")
                }
            }

            ForEach(Array((usesCardFeed ? [] : layout.menuSections).enumerated()), id: \.offset) { _, section in
                Divider()
                ForEach(section, id: \.self) { action in
                    conversationListActionButton(action, inBar: false)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(showWorkspaceDirectoryMode ? "工作区" : feedModel.scopeTitle)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .hcFont(.micro, weight: .semibold)
                    .foregroundStyle(palette.textSecondary)
            }
            // The bar drops a principal item that does not fit. In the narrow iPad sidebar a long
            // workspace name would push the menu out, leaving no way back to 全部, so cap its width.
            .frame(maxWidth: scopeTitleMaxWidth, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("切换工作区或更多操作，当前：\(feedModel.scopeTitle)")
        .accessibilityIdentifier("chat-list-scope-menu")
    }

    @ViewBuilder
    private func conversationListActionButton(_ action: HCConversationListToolbarLayout.Action, inBar: Bool) -> some View {
        switch action {
        case .inbox:
            if inBar {
                Button { HCHaptics.light(); scene.openInbox() } label: {
                    Image(systemName: "tray")
                        .overlay(alignment: .topTrailing) {
                            HCToolbarBadge(count: store.pendingInboxBadgeCount, palette: palette)
                                .offset(x: 9, y: -7)
                        }
                        .frame(minWidth: 44, minHeight: 44)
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
                showWorkspaceDirectoryMode.toggle()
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
                Group {
                    if store.isCreatingSession {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("新建会话", systemImage: "square.and.pencil")
                    }
                }
                .frame(minWidth: 44, minHeight: 44)
            }
            .disabled(store.isCreatingSession || activeTargetWorkspaceForNewSession == nil)
            .accessibilityLabel("新建会话")
            .accessibilityIdentifier("chat-list-new-session")
        }
    }

    #if os(macOS)
    var directoryRowBackground: Color? { nil }
    var directoryChildIndent: CGFloat { 12 }
    var feedRowBackground: Color { palette.canvas }
    /// iPhone / iPad draw the feed as grouped cards with status chips; the Mac sidebar stays dense.
    var usesCardFeed: Bool { false }
    /// The Mac sidebar keeps pinned rows in their time section.
    static var promotesPinned: Bool { false }

    @ViewBuilder
    private var sidebarList: some View {
        if showWorkspaceDirectoryMode {
            List {
                workspaceDirectorySections
            }
            .accessibilityIdentifier("sidebar-list")
            .hcSidebarListStyle()
        } else {
            List {
                minimalConversationSections
            }
            .accessibilityIdentifier("sidebar-list")
            // Background-task fold lines are compact; the default 44 pt floor would space them out.
            .environment(\.defaultMinListRowHeight, WorkItemFoldMetrics.minListRowHeight)
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(palette.canvas)
            .tint(palette.accent)
        }
    }
    #else
    var directoryRowBackground: Color? { palette.groupedCard }
    /// Rows sit inside their workspace card, so they need no indent under the header.
    var directoryChildIndent: CGFloat { 0 }
    var feedRowBackground: Color { palette.groupedCard }
    var usesCardFeed: Bool { true }
    /// The card feed lifts pinned conversations into their own section.
    static var promotesPinned: Bool { true }

    @ViewBuilder
    private var sidebarList: some View {
        // Keep a single persistent `List` on iOS/iPadOS across both feed and directory modes so
        // UIKit's `UINavigationController` / `UISearchController` / `UIRefreshControl` stay bound
        // to one `contentScrollView` and never overlap the navigation title or search bar.
        List {
            if showWorkspaceDirectoryMode {
                workspaceDirectorySections
            } else {
                minimalConversationSections
            }
        }
        .accessibilityIdentifier("sidebar-list")
        // Background-task fold lines are compact; the directory rows keep the system floor.
        .environment(\.defaultMinListRowHeight, showWorkspaceDirectoryMode ? 44 : WorkItemFoldMetrics.minListRowHeight)
        // Grouped canvas with inset cards: each section (置顶 / 今天 / a workspace) is one
        // rounded card whose rows are split by inset separators.
        .listStyle(.insetGrouped)
        .listSectionSpacing(SessionCardMetrics.sectionSpacing)
        .scrollContentBackground(.hidden)
        .contentMargins(
            .horizontal,
            HCiPadOnMacChromePolicy.cardListSideMargin(isActive: HCiPadOnMacChromePolicy.isActive, listWidth: listWidth),
            for: .scrollContent
        )
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { listWidth = $0 }
        .hcSoftScrollEdge()
        .background(palette.groupedBackground)
        .tint(palette.accent)
    }
    #endif

    var body: some View {
        @Bindable var bindableFeed = feedModel

        sidebarList
        .hcListDensity()
        .searchable(text: $bindableFeed.query, prompt: SessionsListContentView.searchPrompt)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .navigationTitle(showWorkspaceDirectoryMode ? "工作区" : feedModel.scopeTitle)
        .refreshable {
            await store.refreshWorkspaces()
            feedModel.restart()
            feedModel.sync()
        }
        .toolbar { conversationListToolbar }
        .onAppear {
            feedModel.start()
            feedModel.startObserving()
        }
        .onDisappear {
            feedModel.stopObserving()
        }
        .confirmationDialog(
            "删除工作区「\(workspacePendingDelete?.name ?? "")」？",
            isPresented: Binding(
                get: { workspacePendingDelete != nil },
                set: { if !$0 { workspacePendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("删除工作区", role: .destructive) {
                if let target = workspacePendingDelete {
                    workspacePendingDelete = nil
                    Task { await store.deleteWorkspace(jid: target.jid) }
                }
            }
            Button("取消", role: .cancel) { workspacePendingDelete = nil }
        } message: {
            Text("将永久删除该工作区及其下的全部会话记录，此操作不可撤销。")
        }
        .alert(
            "重命名工作区",
            isPresented: Binding(
                get: { workspacePendingRename != nil },
                set: { if !$0 { workspacePendingRename = nil } }
            )
        ) {
            TextField("工作区名称", text: $workspaceRenameDraft)
            Button("取消", role: .cancel) { workspacePendingRename = nil }
            Button("保存") {
                if let target = workspacePendingRename {
                    let nextName = workspaceRenameDraft
                    workspacePendingRename = nil
                    Task { await store.renameWorkspace(jid: target.jid, name: nextName) }
                }
            }
        }
        .confirmationDialog(
            "删除会话「\(sessionPendingDelete?.session.name ?? "")」？",
            isPresented: Binding(
                get: { sessionPendingDelete != nil },
                set: { if !$0 { sessionPendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("删除会话", role: .destructive) {
                if let target = sessionPendingDelete {
                    sessionPendingDelete = nil
                    Task { await store.deleteSession(workspaceJid: target.workspaceJid, sessionId: target.session.id) }
                }
            }
            Button("取消", role: .cancel) { sessionPendingDelete = nil }
        } message: {
            Text("该会话的对话记录将被删除，不会影响工作区文件与持久记忆。")
        }
        .alert(
            "重命名会话",
            isPresented: Binding(
                get: { sessionPendingRename != nil },
                set: { if !$0 { sessionPendingRename = nil } }
            )
        ) {
            TextField("会话名称（最多 40 字）", text: $sessionRenameDraft)
                .onChange(of: sessionRenameDraft) { _, value in
                    let clamped = SessionNameLimit.clamped(value)
                    if clamped != value { sessionRenameDraft = clamped }
                }
            Button("取消", role: .cancel) { sessionPendingRename = nil }
            Button("保存") {
                if let target = sessionPendingRename {
                    let nextName = sessionRenameDraft
                    sessionPendingRename = nil
                    Task {
                        await store.renameSession(
                            workspaceJid: target.workspaceJid,
                            sessionId: target.session.id,
                            name: nextName
                        )
                    }
                }
            }
        } message: {
            Text("会话名称最多 \(SessionNameLimit.maxLength) 字，输入到上限后不能再继续输入。")
        }
        .sheet(item: $workspaceForFiles) { ws in
            WorkspaceFilesBrowserSheet(workspace: ws, sessionId: nil)
        }
        .openWebRoute(on: $settingsWorkspace) { HCWebRoute.workspaceSettings(folder: $0.folder) }
    }

    // MARK: - Minimal Time-Sectioned Conversation Feed (#121 Plan A v2)

    @ViewBuilder
    private var minimalConversationSections: some View {
        let sections = feedModel.statusFilter == .all && !feedModel.isSearching
            ? SessionFeedRenderedSection.liftingWaiting(feedModel.renderedSections)
            : feedModel.renderedSections
        let callbacks = rowCallbacks
        let foldCallbacks = workItemFoldCallbacks
        let triggerId = feedModel.prefetchTriggerId

        if usesCardFeed, !feedModel.isSearching {
            let chips = SessionStatusFilter.visibleChips(counts: feedModel.statusCounts, selected: feedModel.statusFilter)
            if !chips.isEmpty {
                Section {
                    SessionStatusFilterBar(
                        chips: chips,
                        selected: feedModel.statusFilter,
                        counts: feedModel.statusCounts,
                        palette: palette
                    ) { filter in
                        HCHaptics.light()
                        feedModel.statusFilter = filter
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    if let note = SessionStatusFilter.partialCountsNote(
                        isPartial: feedModel.statusCountsArePartial,
                        filter: feedModel.statusFilter,
                        showsTooltips: SessionStatusFilter.platformShowsTooltips
                    ) {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("session-filter-partial")
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                }
            }
        }

        if feedModel.isSearching {
            Section {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(palette.textMuted)
                    Text("仅搜索已加载的 \(feedModel.loadedRowCountInScope) 个对话")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                    Spacer()
                }
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .accessibilityIdentifier("chat-list-search-scope-banner")
            }
        }

        if sections.isEmpty {
            Section {
                if feedModel.isSearching {
                    ContentUnavailableView.search(text: feedModel.query)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                } else if feedModel.statusFilter != .all {
                    ContentUnavailableView {
                        Label("没有「\(feedModel.statusFilter.title)」的对话", systemImage: "line.3.horizontal.decrease.circle")
                    } actions: {
                        Button("显示全部") { feedModel.statusFilter = .all }
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .accessibilityIdentifier("chat-list-filter-empty")
                } else if store.workspaces.isEmpty {
                    ContentUnavailableView {
                        Label("暂无工作区", systemImage: "bubble.left.and.text.bubble.right")
                    } description: {
                        Text("创建一个工作区，立即开始与 HappyClaw 对话。")
                    } actions: {
                        Button("新建工作区") {
                            HCHaptics.light()
                            scene.showCreateWorkspace = true
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(palette.accent)
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } else if feedModel.loadState == .loading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在加载对话…")
                            .font(.subheadline)
                            .foregroundStyle(palette.textSecondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 80)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } else {
                    ContentUnavailableView {
                        Label("暂无对话", systemImage: "bubble.left.and.text.bubble.right")
                    } description: {
                        Text("在当前工作区发起一个全新对话。")
                    } actions: {
                        if let targetWs = activeTargetWorkspaceForNewSession {
                            Button("在「\(targetWs.name)」新建对话") {
                                HCHaptics.light()
                                scene.newSessionWorkspaceJid = targetWs.jid
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(palette.accent)
                        }
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }
        } else {
            ForEach(sections) { section in
                if usesCardFeed {
                    Section {
                        sectionEntries(section, callbacks: callbacks, foldCallbacks: foldCallbacks, triggerId: triggerId)
                    } header: {
                        sectionHeader(section)
                            .accessibilityIdentifier("chat-list-section-\(section.bucket.rawValue)")
                            .accessibilityAddTraits(.isHeader)
                    }
                } else {
                    Section {
                        // Mac plain list: header as an ordinary row so it does not stick.
                        sectionHeader(section)
                            .accessibilityIdentifier("chat-list-section-\(section.bucket.rawValue)")
                            .accessibilityAddTraits(.isHeader)
                            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                            .listRowBackground(palette.canvas)
                            .listRowSeparator(.hidden)
                        sectionEntries(section, callbacks: callbacks, foldCallbacks: foldCallbacks, triggerId: triggerId)
                    }
                }
            }

            if !feedModel.isSearching, feedModel.loadState != .idle {
                Section {
                    SessionFeedFooterView(
                        loadState: feedModel.loadState,
                        conversationCount: feedModel.displayedConversationCount,
                        hasUnloaded: feedModel.hasUnloadedConversations,
                        palette: palette
                    ) {
                        feedModel.retry()
                    }
                    .equatable()
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }
        }
    }

    @ViewBuilder
    private func sectionEntries(
        _ section: SessionFeedRenderedSection,
        callbacks: SessionListRowCallbacks,
        foldCallbacks: WorkItemFoldCallbacks,
        triggerId: String?
    ) -> some View {
        ForEach(section.entries, id: \.id) { entry in
            switch entry {
            case .row(let rowState):
                SessionListRowView(
                    state: rowState,
                    palette: palette,
                    callbacks: callbacks
                )
                .equatable()
                // Applied outside `.equatable()`: the trait set inside the row did not
                // reach the cell, leaving rows white against the canvas headers.
                // The selection tint only means something beside the detail column (iPad split view).
                .listRowBackground(
                    // Tint on top of the card colour so a selected row stays part of its card.
                    ZStack {
                        feedRowBackground
                        if rowState.isSelected && horizontalSizeClass == .regular {
                            palette.accentSoft.opacity(0.45)
                        }
                    }
                )
                // A parent and its fold lines read as one group: no separator inside it.
                .listRowSeparator(rowState.hasWorkItemFold ? .hidden : .automatic, edges: .bottom)
                .onAppear {
                    if rowState.id == triggerId {
                        feedModel.handleRowAppear(rowState.id)
                    }
                }
            case .workItem(let line):
                WorkItemFoldEntryView(
                    state: line, palette: palette,
                    // Like the rows: the selection tint only means something beside the detail column.
                    showsSelection: horizontalSizeClass == .regular, callbacks: foldCallbacks
                )
                    .equatable()
                    .listRowInsets(WorkItemFoldMetrics.cardInsets)
                    .listRowSeparator(.hidden, edges: line.isLastInGroup ? .top : .all)
                    .listRowBackground(feedRowBackground)
            case .automationGroup(let groupState):
                AutomationGroupRowView(
                    state: groupState,
                    palette: palette
                ) {
                    feedModel.toggleGroup(groupState.id)
                }
                .equatable()
                .listRowBackground(feedRowBackground)
            }
        }
    }

    @ViewBuilder
    private func sectionHeader(_ section: SessionFeedRenderedSection) -> some View {
        if usesCardFeed {
            SessionCardSectionHeader(title: section.title, palette: palette)
        } else {
            Text(section.title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textMuted)
                .textCase(nil)
        }
    }
}
