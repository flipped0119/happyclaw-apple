import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Native sidebar listing Workspaces and Sessions inside `ChatWorkbenchView`'s `NavigationStack` / `NavigationSplitView`.
/// Uses a single persistent `.plain` List, `.searchable` cross-workspace search, collapsible sibling directory rows,
/// per-workspace session pagination (default 6 visible + "Show more"), draft indicators, and native dialogs.
struct WorkspaceSessionSidebarView: View {
    @Environment(AppStore.self) var store
    @Environment(\.hcPalette) var palette
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Binding var preferredCompactColumn: NavigationSplitViewColumn
    var onOpenCompactSession: ((String, String) -> Void)?

    @State var searchText = ""
    @State var selectedFolderFilter: String = "__all__" // "__all__", "__pinned__", or workspace.jid
    @State var showWorkspaceDirectoryMode = false
    @State var pinFeedbackTrigger = 0
    @State var workspacePendingDelete: WorkspaceGroup?
    @State var workspacePendingRename: WorkspaceGroup?
    @State var workspaceRenameDraft = ""
    @State var workspaceForFiles: WorkspaceGroup?
    @State var settingsWorkspace: WorkspaceGroup?

    @State var sessionPendingDelete: (workspaceJid: String, session: SessionInfo)?
    @State var sessionPendingRename: (workspaceJid: String, session: SessionInfo)?
    @State var sessionRenameDraft = ""

    struct StreamFeedItem: Identifiable {
        var id: String { "\(workspace.jid)#agent:\(session.id)" }
        let workspace: WorkspaceGroup
        let session: SessionInfo
    }

    var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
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

    /// Unified Telegram / Mew style flat conversation feed ordered by:
    /// 1) Pinned sessions first (newest `pinnedAt` first),
    /// 2) Then most recently active sessions across workspaces (or filtered to one workspace folder).
    var effectiveFolderFilter: String {
        if selectedFolderFilter == "__all__" || selectedFolderFilter == "__pinned__" {
            return selectedFolderFilter
        }
        return store.workspaces.contains(where: { $0.jid == selectedFolderFilter })
            ? selectedFolderFilter
            : "__all__"
    }

    private var unifiedFeedItems: [StreamFeedItem] {
        let q = trimmedQuery
        let activeFilter = effectiveFolderFilter
        var items: [StreamFeedItem] = []
        for ws in store.workspaces {
            if activeFilter != "__all__" && activeFilter != "__pinned__" && ws.jid != activeFilter {
                continue
            }
            let sessions = store.sessionsByWorkspace[ws.jid] ?? []
            for session in sessions {
                guard HCMultiTaskDelegationPolicy.shouldShowSessionInFeed(session, isSearching: !q.isEmpty) else {
                    continue
                }
                if activeFilter == "__pinned__" && !session.isPinned {
                    continue
                }
                if !q.isEmpty {
                    let hit = session.name.lowercased().contains(q)
                        || (session.lastMessagePreview?.lowercased().contains(q) ?? false)
                        || ws.name.lowercased().contains(q)
                    if !hit { continue }
                }
                items.append(StreamFeedItem(workspace: ws, session: session))
            }
        }
        return UnifiedFeedOrdering.sorted(items, workspace: \.workspace, session: \.session, id: \.id)
    }

    private var activeTargetWorkspaceForNewSession: WorkspaceGroup? {
        if selectedFolderFilter != "__all__" && selectedFolderFilter != "__pinned__",
           let ws = store.workspaces.first(where: { $0.jid == selectedFolderFilter }) {
            return ws
        }
        return store.selectedWorkspace ?? store.workspaces.first
    }

    /// The conversation list keeps one or two actions in the bar, as the Claude / ChatGPT iOS apps
    /// do: "new conversation" as the primary action, the inbox only while it has pending items,
    /// and everything else (command palette, workspace files, layout, new workspace) in "⋯".
    /// `HCConversationListToolbarLayout` decides what goes where; this only renders it.
    ///
    /// One `ToolbarItemGroup` with a view-level `ForEach`, not a toolbar-level `ForEach` of
    /// `ToolbarItem`s: SwiftUI keeps toolbar-level `ForEach` items whose data is unchanged, so the
    /// "⋯" menu kept the entries it was first built with and the layout toggle showed its old title.
    @ToolbarContentBuilder
    private var conversationListToolbar: some ToolbarContent {
        let layout = HCConversationListToolbarLayout(pendingInboxCount: store.pendingInboxCount)
        ToolbarItemGroup(placement: .primaryAction) {
            ForEach(layout.barItems, id: \.self) { item in
                switch item {
                case let .action(action):
                    conversationListActionButton(action, inBar: true)
                case .moreMenu:
                    conversationListMoreMenu(layout)
                }
            }
        }
    }

    private func conversationListMoreMenu(_ layout: HCConversationListToolbarLayout) -> some View {
        Menu {
            ForEach(Array(layout.menuSections.enumerated()), id: \.offset) { index, section in
                if index > 0 { Divider() }
                ForEach(section, id: \.self) { action in
                    conversationListActionButton(action, inBar: false)
                }
            }
        } label: {
            Label("更多操作", systemImage: "ellipsis")
                .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityIdentifier("chat-list-more-menu")
    }

    /// One conversation-list action, as a bar button (`inBar`) or as a "⋯" menu entry.
    @ViewBuilder
    private func conversationListActionButton(_ action: HCConversationListToolbarLayout.Action, inBar: Bool) -> some View {
        switch action {
        case .inbox:
            if inBar {
                Button { HCHaptics.light(); store.openInbox() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "tray")
                        Text("\(store.pendingInboxCount)").font(.caption2.bold()).monospacedDigit()
                            .foregroundStyle(palette.onAccent).padding(4)
                            .background(Capsule().fill(palette.accent))
                    }.frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("收件箱，\(store.pendingInboxCount) 项待处理")
                .accessibilityIdentifier("chat-inbox-button")
            } else {
                Button { HCHaptics.light(); store.openInbox() } label: {
                    Label("收件箱", systemImage: "tray")
                }
                .accessibilityLabel("收件箱")
                .accessibilityIdentifier("chat-inbox-button")
            }
        case .commandPalette:
            Button { store.commandPaletteSearchOnly = false; store.commandPalettePresented = true } label: {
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
                    showWorkspaceDirectoryMode ? "切换到对话流" : "按工作区目录查看",
                    systemImage: showWorkspaceDirectoryMode ? "list.bullet.below.rectangle" : "list.bullet.indent"
                )
            }
        case .newWorkspace:
            Button {
                HCHaptics.light()
                store.showCreateWorkspace = true
            } label: {
                Label("新建工作区", systemImage: "folder.badge.plus")
            }
        case .newSession:
            Button {
                if let wsJid = activeTargetWorkspaceForNewSession?.jid {
                    HCHaptics.light()
                    store.newSessionWorkspaceJid = wsJid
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

    var directoryRowBackground: Color? {
        #if os(macOS)
        return nil
        #else
        return palette.canvas
        #endif
    }

    @ViewBuilder
    private var sidebarList: some View {
        #if os(macOS)
        // macOS uses AppKit NSTableView without UIKit's UISearchController/UIRefreshControl
        // inset-desync issue, so preserve exact per-mode native styles: `.plain` + canvas for the
        // default conversation feed and `.hcSidebarListStyle()` (`.sidebar` vibrancy) for directory mode.
        if showWorkspaceDirectoryMode {
            List {
                workspaceDirectorySections
            }
            .accessibilityIdentifier("sidebar-list")
            .hcSidebarListStyle()
        } else {
            List {
                telegramConversationSections
            }
            .accessibilityIdentifier("sidebar-list")
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(palette.canvas)
            .tint(palette.accent)
        }
        #else
        // Keep a single persistent `List` on iOS/iPadOS across both feed and directory modes so
        // UIKit's `UINavigationController` / `UISearchController` / `UIRefreshControl` stay bound
        // to one `contentScrollView` and never overlap the navigation title or search bar.
        List {
            if showWorkspaceDirectoryMode {
                workspaceDirectorySections
            } else {
                telegramConversationSections
            }
        }
        .accessibilityIdentifier("sidebar-list")
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(palette.canvas)
        .tint(palette.accent)
        #endif
    }

    var body: some View {
        sidebarList
        .hcListDensity()
        .sensoryFeedback(.impact(weight: .medium), trigger: pinFeedbackTrigger)
        .searchable(text: $searchText, prompt: "搜索对话、消息或工作区")
        .task(id: !trimmedQuery.isEmpty) {
            // Search must cover sessions on server pages that are not loaded yet.
            if !trimmedQuery.isEmpty {
                await store.loadAllSessionPages()
            }
        }
        .navigationTitle("对话")
        .refreshable {
            await store.refreshWorkspaces()
        }
        .toolbar { conversationListToolbar }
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
        .onChange(of: selectedFolderFilter) { _, nextFilter in
            store.resetFeedPagination(for: nextFilter)
        }
    }

    /// Reveals more loaded rows first; once they are all shown, fetches the next server page
    /// of the workspace whose unloaded sessions bound the feed.
    private func loadMoreFeed(filter: String, localRemaining: Int, total: Int, serverJid: String?) {
        if localRemaining > 0 {
            store.loadMoreFeedSessions(for: filter, totalCount: total)
        } else if let serverJid {
            Task { await store.loadMoreSessions(workspaceJid: serverJid) }
        }
    }

    // MARK: - Modern Telegram / Mew Style Flat Conversation Feed + Folder Chips

    @ViewBuilder
    private var telegramConversationSections: some View {
        let fullFeed = unifiedFeedItems
        let activeFilter = effectiveFolderFilter
        let isSearching = !trimmedQuery.isEmpty
        // Server paging: hold back rows that unloaded sessions could still precede.
        let scopeJids = activeFilter == "__all__" || activeFilter == "__pinned__"
            ? store.workspaces.map(\.jid)
            : [activeFilter]
        let cut = isSearching
            ? (visible: fullFeed, frontierWorkspaceJid: nil, frontier: nil)
            : store.feedFrontierCut(fullFeed, session: \.session, workspaceJids: scopeJids)
        let serverMoreJid: String? = activeFilter == "__pinned__" && cut.frontier?.isPinned != true
            ? nil
            : cut.frontierWorkspaceJid
        let feed = cut.visible
        let page = store.paginatedFeedItems(feed, filterKey: activeFilter, isSearching: isSearching)
        let unloaded = isSearching || serverMoreJid == nil
            ? 0
            : scopeJids.reduce(0) { $0 + store.unloadedSessionCount(in: $1) }
        let remaining = page.remaining + unloaded
        let pinnedCount = store.pinnedSessionEntries.count

        // 1. Horizontal Telegram-style Workspace Folder Bar
        if !store.workspaces.isEmpty {
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            folderFilterChip(
                                id: "__all__",
                                title: "全部",
                                emoji: nil,
                                systemImage: "tray.full.fill",
                                badgeCount: nil,
                                isRunning: false,
                                workspace: nil
                            )
                            if pinnedCount > 0 {
                                folderFilterChip(
                                    id: "__pinned__",
                                    title: "已置顶",
                                    emoji: nil,
                                    systemImage: "pin.fill",
                                    badgeCount: pinnedCount,
                                    isRunning: false,
                                    workspace: nil
                                )
                            }
                            ForEach(store.workspaces) { ws in
                                let sessions = store.sessionsByWorkspace[ws.jid] ?? []
                                let wsRunning = sessions.contains(where: \.isRunning)
                                folderFilterChip(
                                    id: ws.jid,
                                    title: ws.name,
                                    emoji: ws.agentProfileAvatarEmoji,
                                    systemImage: nil,
                                    badgeCount: sessions.isEmpty ? nil : store.sessionTotal(in: ws.jid),
                                    isRunning: wsRunning,
                                    workspace: ws
                                )
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 2, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }

            // 2. Clean Full-Width Conversation Rows
            if feed.isEmpty {
                Section {
                    if !trimmedQuery.isEmpty {
                        ContentUnavailableView.search(text: searchText)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    } else if store.workspaces.isEmpty {
                        ContentUnavailableView {
                            Label("暂无工作区", systemImage: "bubble.left.and.text.bubble.right")
                        } description: {
                            Text("创建一个工作区，立即开始与 HappyClaw 对话。")
                        } actions: {
                            Button("新建工作区") {
                                HCHaptics.light()
                                store.showCreateWorkspace = true
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(palette.accent)
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    } else {
                        ContentUnavailableView {
                            Label(selectedFolderFilter == "__pinned__" ? "暂无置顶会话" : "暂无对话", systemImage: "bubble.left.and.bubble.right")
                        } description: {
                            Text(selectedFolderFilter == "__pinned__"
                                ? "左滑任意会话或点击对话页右上角图钉即可置顶并跨端同步。"
                                : "在当前工作区发起一个全新对话。")
                        } actions: {
                            if let targetWs = activeTargetWorkspaceForNewSession, selectedFolderFilter != "__pinned__" {
                                Button("在「\(targetWs.name)」新建对话") {
                                    HCHaptics.light()
                                    store.newSessionWorkspaceJid = targetWs.jid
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
                Section {
                    ForEach(page.visible) { item in
                        telegramConversationRow(item)
                            .accessibilityIdentifier(
                                UnifiedFeedOrdering.accessibilityIdentifier(
                                    workspaceJid: item.workspace.jid,
                                    sessionId: item.session.id
                                )
                            )
                    }

                    if remaining > 0 {
                        Button {
                            HCHaptics.light()
                            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                loadMoreFeed(filter: activeFilter, localRemaining: page.remaining, total: feed.count, serverJid: serverMoreJid)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "chevron.down.circle")
                                    .font(.caption.weight(.semibold))
                                Text("加载更多会话（剩余 \(remaining) 条）")
                                    .font(.subheadline.weight(.medium))
                            }
                            .foregroundStyle(palette.accent)
                            .frame(maxWidth: .infinity, minHeight: 40)
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(palette.canvas)
                        .listRowSeparator(.hidden)
                        .onAppear {
                            let targetFilter = activeFilter
                            let localRemaining = page.remaining
                            let total = feed.count
                            let serverJid = serverMoreJid
                            Task { @MainActor in
                                loadMoreFeed(filter: targetFilter, localRemaining: localRemaining, total: total, serverJid: serverJid)
                            }
                        }
                    }
                }
            }
    }

}
