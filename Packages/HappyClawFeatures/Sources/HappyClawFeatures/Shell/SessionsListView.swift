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
    @Binding var preferredCompactColumn: NavigationSplitViewColumn
    var onOpenCompactSession: ((String, String) -> Void)?

    @State var feedModel: SessionFeedModel
    /// Alternate view (B): sessions grouped under their workspace. The flat inbox (A) is the default.
    /// Kept in `SceneSession`: the section shell remounts this list on every section switch (#300).
    var showWorkspaceDirectoryMode: Bool {
        get { scene.conversationListGroupedByWorkspace }
        nonmutating set { scene.conversationListGroupedByWorkspace = newValue }
    }
    @State var workspacePendingDelete: WorkspaceGroup?
    @State var workspacePendingRename: WorkspaceGroup?
    @State var workspaceRenameDraft = ""
    @State var workspaceForFiles: WorkspaceGroup?
    @State var settingsWorkspace: WorkspaceGroup?
    @State var directoryFilterMode: HCWorkspaceSidebarFilterMode = .all
    @State var workItemGroupExpandedByWorkspace: [String: Bool] = [:]
    @State var workItemGroupLimitByWorkspace: [String: Int] = [:]
    @State var directoryFilterBarManualOpen = false
    @State var archivedSectionExpanded = false
    @State var workspaceForIconPicker: WorkspaceGroup?
    var workspaceSidebarPrefs: WorkspaceSidebarPrefsStore? { scene.accountSession?.workspaceSidebarPrefs }
    /// Width of the list, used to cap the card column on wide iPad windows.
    @State var listWidth: CGFloat = 0

    @State var sessionPendingDelete: (workspaceJid: String, session: SessionInfo)?
    @State var sessionPendingRename: (workspaceJid: String, session: SessionInfo)?
    @State var sessionRenameDraft = ""
    /// This list's claim on the (possibly shared) feed model's observation.
    @State private var observationToken = UUID()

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
        self._feedModel = State(initialValue: Self.feedModel(store: store, scene: scene))
    }

    /// The window's feed model, reused across remounts (section switches, size-class changes) so
    /// the list comes back as it was left; a new one for another account's store.
    static func feedModel(store: AppStore, scene: SceneSession) -> SessionFeedModel {
        if let kept = scene.conversationFeedModel, kept.store === store { return kept }
        let model = SessionFeedModel(store: store, sceneSession: scene, promotePinned: promotesPinned)
        scene.conversationFeedModel = model
        return model
    }

    /// Search covers session names, workspace names and each session's latest message preview.
    static let searchPrompt = "搜索会话、工作区、最近消息"

    var searchText: String {
        feedModel.query
    }

    var trimmedQuery: String {
        feedModel.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var activeTargetWorkspaceForNewSession: WorkspaceGroup? {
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
                Task { [account = scene.accountSession] in await account?.stopWorkItemFromList(id: itemId) }
            },
            onOpenWorkItemQueue: { scene.openPlatformDestination(.workItems) },
            onPressPrefetch: { row in
                scene.prefetchSessionOnPress(workspaceJid: row.workspaceJid, sessionId: row.sessionId)
            }
        )
    }

    private var workItemFoldCallbacks: WorkItemFoldCallbacks {
        WorkItemFoldCallbacks(
            onToggleFold: { feedModel.toggleWorkItemFold($0) },
            onToggleEnded: { feedModel.toggleWorkItemEndedFold($0) },
            onOpenChild: { openSession(workspaceJid: $0.workspaceJid, sessionId: $0.sessionId) },
            onStopChild: { child in
                Task { [account = scene.accountSession] in await account?.stopWorkItemFromList(id: child.itemId) }
            },
            onOpenQueue: { scene.openPlatformDestination(.workItems) },
            onPrefetchChild: { child in
                scene.prefetchSessionOnPress(workspaceJid: child.workspaceJid, sessionId: child.sessionId)
            }
        )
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
            if !feedModel.isSearching { cardControls }
            if showWorkspaceDirectoryMode {
                workspaceDirectorySections
            } else {
                minimalConversationSections
            }
        }
        .accessibilityIdentifier("sidebar-list")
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
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            guard let width = HCMarkdownTablePolicy.sanitizedWidth(width) else { return }
            listWidth = width
        }
        .hcSoftScrollEdge()
        .background(palette.groupedBackground)
        .tint(palette.accent)
    }
    #endif

    private var activeWorkItemWorkspace: String? {
        guard showWorkspaceDirectoryMode, let session = scene.selectedSession,
              HCWorkItemSidebarGroupPolicy.isFoldableWorkItem(session) else { return nil }
        return scene.selectedWorkspaceJid
    }

    var body: some View {
        @Bindable var bindableFeed = feedModel

        sidebarList
        .hcListDensity()
        .onChange(of: activeWorkItemWorkspace) { previous, jid in
            guard let jid else { return }
            workItemGroupExpandedByWorkspace[jid] = HCWorkItemSidebarGroupPolicy.expansionAfterSelectionChange(
                userExpanded: workItemGroupExpandedByWorkspace[jid], previouslyActive: previous == jid, containsActive: true
            )
        }
        .searchable(text: $bindableFeed.query, prompt: SessionsListContentView.searchPrompt)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .navigationTitle(showWorkspaceDirectoryMode ? "工作区" : feedModel.scopeTitle)
        // Sidebar column: the title has its own row (`scopeHeader`), not the narrow bar.
        .toolbar(removing: showsScopeHeader ? .title : nil)
        .safeAreaInset(edge: .top, spacing: 0) {
            // Hidden while searching: results span every scope and the field needs the room.
            if showsScopeHeader && !feedModel.isSearching { scopeHeader }
        }
        .refreshable {
            await store.refreshWorkspaces()
            feedModel.restart()
            feedModel.sync()
        }
        .toolbar { conversationListToolbar }
        .onAppear {
            feedModel.start()
            feedModel.beginObserving(observationToken)
        }
        .onDisappear {
            feedModel.endObserving(observationToken)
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
        // The selected worker only stays drawn beside a detail column. Not the size class: the
        // split view's sidebar column reports compact on an iPad too.
        .onAppear { feedModel.keepsSelectedWorkerVisible = hasDetailColumn }
        .sheet(item: $workspaceForIconPicker) { ws in
            if let account = scene.accountSession, ws.readOnly != true {
                WorkspaceIconPickerSheet(workspace: ws, account: account)
            }
        }
        .sheet(item: $workspaceForFiles) { ws in
            WorkspaceFilesBrowserSheet(workspace: ws, sessionId: nil)
        }
        .openWebRoute(on: $settingsWorkspace) { HCWebRoute.workspaceSettings(folder: $0.folder) }
    }

    // MARK: - Minimal Time-Sectioned Conversation Feed (#121 Plan A v2)

    private var cardControls: some View {
        Section {
            SessionListModeToggleBar(grouped: showWorkspaceDirectoryMode, palette: palette) {
                showWorkspaceDirectoryMode = $0
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)

            if !showWorkspaceDirectoryMode {
                let chips = SessionStatusFilter.visibleChips(counts: feedModel.statusCounts, selected: feedModel.statusFilter)
                if !chips.isEmpty {
                    SessionStatusFilterBar(
                        chips: chips,
                        selected: feedModel.statusFilter,
                        counts: feedModel.statusCounts,
                        palette: palette
                    ) { filter in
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
    }

    @ViewBuilder
    private var minimalConversationSections: some View {
        let sections = feedModel.statusFilter == .all && !feedModel.isSearching
            ? SessionFeedRenderedSection.liftingWaiting(feedModel.renderedSections)
            : feedModel.renderedSections
        let callbacks = rowCallbacks
        let foldCallbacks = workItemFoldCallbacks
        let triggerId = feedModel.prefetchTriggerId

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
            // Keep the `if usesCardFeed` branch outside `ForEach(sections)` so each `ForEach` emits
            // a single fixed `Section` type and `List` stays lazy (PM-541).
            if usesCardFeed {
                ForEach(sections) { section in
                    Section {
                        sectionEntries(section, callbacks: callbacks, foldCallbacks: foldCallbacks, triggerId: triggerId)
                    } header: {
                        sectionHeader(section)
                            .accessibilityIdentifier("chat-list-section-\(section.bucket.rawValue)")
                            .accessibilityAddTraits(.isHeader)
                    }
                }
            } else {
                ForEach(sections) { section in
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

    private func sectionEntries(
        _ section: SessionFeedRenderedSection,
        callbacks: SessionListRowCallbacks,
        foldCallbacks: WorkItemFoldCallbacks,
        triggerId: String?
    ) -> some View {
        // Every element of `ForEach` emits one concrete `SessionFeedListRow` (no `switch`/`if`
        // or `.id(...)` on the row), preserving SwiftUI `List` lazy cell materialization.
        ForEach(section.entries) { entry in
            SessionFeedListRow(
                entry: entry,
                palette: palette,
                feedRowBackground: feedRowBackground,
                isCompactDesktop: !usesCardFeed,
                hasDetailColumn: hasDetailColumn,
                callbacks: callbacks,
                foldCallbacks: foldCallbacks,
                onToggleAutomationGroup: { feedModel.toggleGroup($0) },
                prefetchTriggerId: triggerId,
                onTriggerRowAppear: { feedModel.handleRowAppear($0) }
            )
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
