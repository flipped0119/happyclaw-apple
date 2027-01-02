import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// The split column lets iOS 26/27 render its native floating Liquid Glass `.sidebar` list,
/// while the compact single-column phone stack keeps `.insetGrouped` cards untouched.
struct SessionsSidebarStylePolicy: Equatable, Sendable {
    enum ListStyle: Equatable, Sendable { case sidebar, insetGrouped }
    enum RowBackground: Equatable, Sendable { case clear, groupedCard }

    let isSidebarColumn: Bool
    var listStyle: ListStyle { isSidebarColumn ? .sidebar : .insetGrouped }
    var rowBackground: RowBackground { isSidebarColumn ? .clear : .groupedCard }
    var hidesRowSeparators: Bool { isSidebarColumn }
    var sectionSpacing: CGFloat { isSidebarColumn ? 0 : SessionCardMetrics.sectionSpacing }
    var leadingInset: CGFloat { 16 }
    var filterBarHorizontalInset: CGFloat { isSidebarColumn ? 8 : 0 }
    var bottomScrollMargin: CGFloat { isSidebarColumn ? 28 : 0 }
    var directoryInsets: EdgeInsets? {
        isSidebarColumn ? EdgeInsets(top: 6, leading: leadingInset, bottom: 6, trailing: 16) : nil
    }

    func sideMargin(isiPadOnMac: Bool, listWidth: CGFloat) -> CGFloat {
        isSidebarColumn ? 0 : HCiPadOnMacChromePolicy.cardListSideMargin(isActive: isiPadOnMac, listWidth: listWidth)
    }

    /// Explicit `.contentMargins(.horizontal, ..., for: .scrollContent)` override, or `nil` when
    /// iOS 27's vertical toolbar / tab bar occupies a horizontal edge (`hasVerticalToolbar == true`)
    /// so `.insetGrouped` preserves the system's asymmetric safe-area insets and symmetric rounded corners.
    func scrollContentHorizontalMargin(
        isiPadOnMac: Bool,
        listWidth: CGFloat,
        hasVerticalToolbar: Bool
    ) -> CGFloat? {
        if hasVerticalToolbar { return nil }
        return sideMargin(isiPadOnMac: isiPadOnMac, listWidth: listWidth)
    }
}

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
    @Environment(\.hcIsSidebarVisible) var isSidebarVisible
    @Environment(\.hcIsSectionActive) var isSectionActive
    @Environment(\.hcToolbarVerticalEdge) var toolbarVerticalEdge
    @Environment(\.hcSidebarTransientState) private var injectedTransientState
    @Environment(\.hcSidebarModalsHoisted) private var isSidebarModalsHoisted
    @Binding var preferredCompactColumn: NavigationSplitViewColumn
    var onOpenCompactSession: ((String, String) -> Void)?

    @State var feedModel: SessionFeedModel
    @State private var fallbackTransientState = HCSidebarTransientState()
    var uiState: HCSidebarTransientState { injectedTransientState ?? fallbackTransientState }
    /// Alternate view (B): sessions grouped under their workspace. The flat inbox (A) is the default.
    /// Kept in `SceneSession`: a size-class transition can remount this list.
    var showWorkspaceDirectoryMode: Bool {
        get { scene.conversationListGroupedByWorkspace }
        nonmutating set { scene.conversationListGroupedByWorkspace = newValue }
    }
    var workspacePendingDelete: WorkspaceGroup? {
        get { uiState.workspacePendingDelete }
        nonmutating set { uiState.workspacePendingDelete = newValue }
    }
    var workspacePendingRename: WorkspaceGroup? {
        get { uiState.workspacePendingRename }
        nonmutating set { uiState.workspacePendingRename = newValue }
    }
    var workspaceRenameDraft: String {
        get { uiState.workspaceRenameDraft }
        nonmutating set { uiState.workspaceRenameDraft = newValue }
    }
    var workspaceForFiles: WorkspaceGroup? {
        get { uiState.workspaceForFiles }
        nonmutating set { uiState.workspaceForFiles = newValue }
    }
    var settingsWorkspace: WorkspaceGroup? {
        get { uiState.settingsWorkspace }
        nonmutating set { uiState.settingsWorkspace = newValue }
    }
    var directoryFilterMode: HCWorkspaceSidebarFilterMode {
        get { uiState.directoryFilterMode }
        nonmutating set { uiState.directoryFilterMode = newValue }
    }
    var workItemGroupExpandedByWorkspace: [String: Bool] {
        get { uiState.workItemGroupExpandedByWorkspace }
        nonmutating set { uiState.workItemGroupExpandedByWorkspace = newValue }
    }
    var workItemGroupLimitByWorkspace: [String: Int] {
        get { uiState.workItemGroupLimitByWorkspace }
        nonmutating set { uiState.workItemGroupLimitByWorkspace = newValue }
    }
    var directoryFilterBarManualOpen: Bool {
        get { uiState.directoryFilterBarManualOpen }
        nonmutating set { uiState.directoryFilterBarManualOpen = newValue }
    }
    var archivedSectionExpanded: Bool {
        get { uiState.archivedSectionExpanded }
        nonmutating set { uiState.archivedSectionExpanded = newValue }
    }
    var workspaceForIconPicker: WorkspaceGroup? {
        get { uiState.workspaceForIconPicker }
        nonmutating set { uiState.workspaceForIconPicker = newValue }
    }
    var workspaceSidebarPrefs: WorkspaceSidebarPrefsStore? { scene.accountSession?.workspaceSidebarPrefs }
    /// Width of the list, used to cap the card column on wide iPad windows.
    @State var listWidth: CGFloat = 0

    var sessionPendingDelete: (workspaceJid: String, session: SessionInfo)? {
        get { uiState.sessionPendingDelete }
        nonmutating set { uiState.sessionPendingDelete = newValue }
    }
    var sessionProtectedFromDelete: (workspaceJid: String, session: SessionInfo, groupName: String)? {
        get { uiState.sessionProtectedFromDelete }
        nonmutating set { uiState.sessionProtectedFromDelete = newValue }
    }
    var sessionPendingCreateGroup: (workspaceJid: String, session: SessionInfo)? {
        get { uiState.sessionPendingCreateGroup }
        nonmutating set { uiState.sessionPendingCreateGroup = newValue }
    }
    var newCustomGroupNameDraft: String {
        get { uiState.newCustomGroupNameDraft }
        nonmutating set { uiState.newCustomGroupNameDraft = newValue }
    }
    var sessionPendingRename: (workspaceJid: String, session: SessionInfo)? {
        get { uiState.sessionPendingRename }
        nonmutating set { uiState.sessionPendingRename = newValue }
    }
    var sessionRenameDraft: String {
        get { uiState.sessionRenameDraft }
        nonmutating set { uiState.sessionRenameDraft = newValue }
    }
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
        // Avoid mutating external @Observable state (`scene.conversationFeedModel`) during View.init;
        // persist/reconcile on appear instead.
        self._feedModel = State(initialValue: Self.initialFeedModel(store: store, scene: scene))
    }

    private static func initialFeedModel(store: AppStore, scene: SceneSession) -> SessionFeedModel {
        if let kept = scene.conversationFeedModel, kept.store === store { return kept }
        return SessionFeedModel(store: store, sceneSession: scene, promotePinned: promotesPinned)
    }

    /// The window's feed model, reused across size-class changes so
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
                let prefs = workspaceSidebarPrefs
                Task {
                    await SidebarCustomGroupCoordinator.togglePinSession(
                        workspaceJid: full.workspaceJid,
                        session: full.session,
                        store: store,
                        prefs: prefs
                    )
                }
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
                requestDeleteSession(workspaceJid: full.workspaceJid, session: full.session)
            },
            onStopWorkItem: { itemId in
                Task { [account = scene.accountSession] in await account?.stopWorkItemFromList(id: itemId) }
            },
            onOpenWorkItemQueue: { scene.openPlatformDestination(.workItems) },
            onPressPrefetch: { row in
                scene.prefetchSessionOnPress(workspaceJid: row.workspaceJid, sessionId: row.sessionId)
            },
            customGroups: workspaceSidebarPrefs?.customGroups ?? [],
            onMoveToGroup: { row, groupId in
                guard let full = feedModel.session(for: row.id), let prefs = workspaceSidebarPrefs else { return }
                HCHaptics.selection()
                Task {
                    await SidebarCustomGroupCoordinator.moveSessionToGroup(
                        workspaceJid: full.workspaceJid,
                        session: full.session,
                        groupId: groupId,
                        store: store,
                        prefs: prefs
                    )
                }
            },
            onCreateGroupAndMove: { row in
                guard let full = feedModel.session(for: row.id) else { return }
                newCustomGroupNameDraft = ""
                sessionPendingCreateGroup = (full.workspaceJid, full.session)
            },
            onToggleArchive: { row in
                guard let prefs = workspaceSidebarPrefs else { return }
                HCHaptics.selection()
                let nextArchived = !row.isArchived
                prefs.setSessionArchived(nextArchived, for: row.runtimeKey)
                store.showToast(nextArchived ? "已归档会话「\(row.title)」" : "已取消归档「\(row.title)」")
            },
            onToggleWorkItemFold: { parentRowId in
                feedModel.toggleWorkItemFold(parentRowId)
            }
        )
    }

    func requestDeleteSession(workspaceJid: String, session: SessionInfo) {
        switch SidebarCustomGroupCoordinator.deleteEligibility(
            workspaceJid: workspaceJid,
            session: session,
            prefs: workspaceSidebarPrefs
        ) {
        case .allowed:
            sessionPendingDelete = (workspaceJid, session)
        case let .protectedInCustomGroup(groupName):
            HCHaptics.warning()
            sessionProtectedFromDelete = (workspaceJid, session, groupName)
        }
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

    var sidebarStyle: SessionsSidebarStylePolicy {
        SessionsSidebarStylePolicy(isSidebarColumn: isSidebarColumn)
    }

    #if canImport(UIKit)
    var directoryRowBackground: Color? { feedRowBackground }
    var directoryChildIndent: CGFloat { 0 }
    var feedRowBackground: Color {
        sidebarStyle.rowBackground == .groupedCard ? palette.groupedCard : Color.clear
    }
    // The touch row, directory folding and toolbar actions are independent of the outer list style.
    var usesCardFeed: Bool { true }
    static var promotesPinned: Bool { true }
    #else
    var directoryRowBackground: Color? { nil }
    var directoryChildIndent: CGFloat { 12 }
    var feedRowBackground: Color { palette.canvas }
    var usesCardFeed: Bool { false }
    static var promotesPinned: Bool { false }
    #endif

    @inline(never)
    private func erasedRawSidebarList(style: SessionsSidebarStylePolicy) -> AnyView {
        AnyView(
            List {
                #if canImport(UIKit)
                if !feedModel.isSearchActive && !isSidebarColumn { cardControls }
                #endif
                if showWorkspaceDirectoryMode {
                    workspaceDirectorySections
                        .listRowInsets(style.directoryInsets)
                } else {
                    minimalConversationSections
                }
            }
            .accessibilityIdentifier("sidebar-list")
            .tint(palette.accent)
        )
    }

    @ViewBuilder
    private var sidebarList: some View {
        // Only the column layout can change the List style. Mode switches keep search and
        // refresh attached to the same scroll view.
        let style = sidebarStyle
        let list = erasedRawSidebarList(style: style)

        #if canImport(UIKit)
        let styled = list
            .listSectionSpacing(style.sectionSpacing)
            .contentMargins(
                .horizontal,
                style.scrollContentHorizontalMargin(
                    isiPadOnMac: HCiPadOnMacChromePolicy.isActive,
                    listWidth: listWidth,
                    hasVerticalToolbar: toolbarVerticalEdge != nil
                ),
                for: .scrollContent
            )
            .contentMargins(.bottom, style.bottomScrollMargin, for: .scrollContent)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                guard let width = HCMarkdownTablePolicy.sanitizedWidth(width) else { return }
                listWidth = width
            }
            .hcSoftScrollEdge()
        switch style.listStyle {
        case .sidebar:
            // Clear SwiftUI List's opaque backdrop so the floating drawer's native UIGlassEffect
            // refracts underlying chat content cleanly (FLP-533).
            styled
                .scrollContentBackground(.hidden)
                .listStyle(.sidebar)
        case .insetGrouped:
            styled
                .scrollContentBackground(.hidden)
                .background(palette.groupedBackground)
                .listStyle(.insetGrouped)
        }
        #else
        list
            .scrollContentBackground(.hidden)
            .listStyle(.plain)
            .background(palette.canvas)
        #endif
    }

    private var activeWorkItemWorkspace: String? {
        guard showWorkspaceDirectoryMode, let session = scene.selectedSession,
              HCWorkItemSidebarGroupPolicy.isFoldableWorkItem(session) else { return nil }
        return scene.selectedWorkspaceJid
    }

    @inline(never)
    private func erasedSidebarList() -> AnyView {
        AnyView(
            sidebarList
                .hcListDensity()
                .onChange(of: activeWorkItemWorkspace) { previous, jid in
                    guard let jid else { return }
                    workItemGroupExpandedByWorkspace[jid] = HCWorkItemSidebarGroupPolicy.expansionAfterSelectionChange(
                        userExpanded: workItemGroupExpandedByWorkspace[jid], previouslyActive: previous == jid, containsActive: true
                    )
                }
        )
    }

    @inline(never)
    private func erasedSearchConfiguredList(_ base: AnyView) -> AnyView {
        AnyView(
            applyingSidebarSearch(to: base)
                #if canImport(UIKit)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .navigationTitle(showWorkspaceDirectoryMode ? "工作区" : feedModel.scopeTitle)
                // Sidebar column: the title/scope switcher lives cleanly inline above the list, not squeezed in the top bar.
                .toolbar(removing: isSidebarColumn ? .title : nil)
                .onChange(of: scene.sidebarSearchPresented, initial: true) { _, presented in
                    if feedModel.isSearchPresented != presented {
                        feedModel.isSearchPresented = presented
                    }
                }
                .refreshable {
                    await store.refreshWorkspaces()
                    feedModel.restart()
                    feedModel.sync()
                }
        )
    }

    var body: some View {
        let configuredList = erasedSearchConfiguredList(erasedSidebarList())

        applyingConversationListToolbar(to: configuredList)
            .onAppear {
                if let kept = scene.conversationFeedModel, kept.store === store {
                    if kept !== feedModel { feedModel = kept }
                } else {
                    scene.conversationFeedModel = feedModel
                }
                feedModel.setSidebarVisible(isSidebarVisible && isSectionActive)
                feedModel.start()
                feedModel.beginObserving(observationToken)
                // The selected worker only stays drawn beside a detail column. Not the size class: the
                // split view's sidebar column reports compact on an iPad too.
                feedModel.keepsSelectedWorkerVisible = hasDetailColumn
                feedModel.foldsWorkItemsIntoRowBadge = isSidebarColumn
            }
            .onChange(of: isSidebarColumn) { _, isColumn in
                feedModel.foldsWorkItemsIntoRowBadge = isColumn
            }
            .onChange(of: isSidebarVisible && isSectionActive) { _, visible in
                feedModel.setSidebarVisible(visible)
            }
            .onDisappear {
                feedModel.endObserving(observationToken)
            }
            .background {
                // When hosted inside `UnifiedRegularSplitShell`, modals (`WorkspaceFilesBrowserSheet`,
                // rename alerts, icon picker) are hoisted above the Book Posture branch so unsaved
                // editor drafts never dismiss across hinge posture changes. Compact shells keep their local host.
                if HCSidebarModalsHostPolicy.shouldMountLocalModalsHost(modalsHoistedByShell: isSidebarModalsHoisted) {
                    @Bindable var bindableUIState = uiState
                    SessionsListModalsHost(
                        store: store,
                        scene: scene,
                        workspacePendingDelete: $bindableUIState.workspacePendingDelete,
                        workspacePendingRename: $bindableUIState.workspacePendingRename,
                        workspaceRenameDraft: $bindableUIState.workspaceRenameDraft,
                        workspaceForIconPicker: $bindableUIState.workspaceForIconPicker,
                        workspaceForFiles: $bindableUIState.workspaceForFiles,
                        settingsWorkspace: $bindableUIState.settingsWorkspace,
                        sessionPendingDelete: $bindableUIState.sessionPendingDelete,
                        sessionProtectedFromDelete: $bindableUIState.sessionProtectedFromDelete,
                        sessionPendingCreateGroup: $bindableUIState.sessionPendingCreateGroup,
                        newCustomGroupNameDraft: $bindableUIState.newCustomGroupNameDraft,
                        sessionPendingRename: $bindableUIState.sessionPendingRename,
                        sessionRenameDraft: $bindableUIState.sessionRenameDraft
                    )
                }
            }
    }

    @ViewBuilder
    private func applyingSidebarSearch<V: View>(to view: V) -> some View {
        @Bindable var bindableFeed = feedModel
        @Bindable var bindableScene = scene
        if isSidebarColumn {
            #if canImport(UIKit)
            // Pin the minimalist header row (`[ ◧ 对话 ▾  ⚟ ]`) above the scroll view via
            // `.safeAreaInset(edge: .top)` so pull-to-refresh never drags the header down (FLP-533).
            let showsSearch = SidebarOnDemandSearchPolicy.isSearchVisible(
                isPresented: scene.sidebarSearchPresented,
                query: feedModel.query
            )
            view.safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    SidebarMinimalHeaderRow(
                        palette: palette,
                        leadingInset: sidebarStyle.leadingInset,
                        grouped: showWorkspaceDirectoryMode,
                        isWorkspaceFiltered: feedModel.isWorkspaceFiltered,
                        statusFilter: feedModel.statusFilter,
                        statusCounts: feedModel.statusCounts,
                        directoryFilterMode: directoryFilterMode,
                        onClearWorkspaceFilter: { feedModel.clearWorkspaceFilter() },
                        onClearStatusFilter: { feedModel.statusFilter = .all },
                        onClearDirectoryFilter: { directoryFilterMode = .all },
                        onSelectGrouped: { setWorkspaceDirectoryMode($0) },
                        onSelectStatus: { feedModel.statusFilter = $0 },
                        onSelectDirectoryFilter: { directoryFilterMode = $0 }
                    ) {
                        scopeTitleMenu(toolbarLayout, style: .minimalHeader)
                    }
                    if showsSearch {
                        SidebarOnDemandSearchBar(
                            query: $bindableFeed.query,
                            isPresented: $bindableScene.sidebarSearchPresented,
                            prompt: SessionsListContentView.searchPrompt
                        )
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
            }
            .animation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion), value: showsSearch)
            #else
            view.searchable(
                text: $bindableFeed.query,
                isPresented: $bindableScene.sidebarSearchPresented,
                placement: .sidebar,
                prompt: SessionsListContentView.searchPrompt
            )
            #endif
        } else {
            view.searchable(
                text: $bindableFeed.query,
                prompt: SessionsListContentView.searchPrompt
            )
        }
    }

    func setWorkspaceDirectoryMode(_ grouped: Bool) {
        showWorkspaceDirectoryMode = grouped
        // FLP-505: Returning to Recent mode always shows the cross-workspace mixed feed by default
        // instead of staying trapped on a stale single-workspace filter.
        if !grouped, feedModel.isWorkspaceFiltered {
            feedModel.clearWorkspaceFilter()
        }
    }

    // MARK: - Minimal Time-Sectioned Conversation Feed (#121 Plan A v2)

    private var cardControls: some View {
        Section {
            SessionListModeToggleBar(grouped: showWorkspaceDirectoryMode, palette: palette) {
                setWorkspaceDirectoryMode($0)
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)

            if !showWorkspaceDirectoryMode, let filteredWorkspaceName = feedModel.activeWorkspaceFilterName {
                CompactWorkspaceFilterBanner(workspaceName: filteredWorkspaceName, palette: palette) {
                    feedModel.clearWorkspaceFilter()
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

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
                    .listRowInsets(EdgeInsets(
                        top: 0,
                        leading: sidebarStyle.filterBarHorizontalInset,
                        bottom: 0,
                        trailing: sidebarStyle.filterBarHorizontalInset
                    ))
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
                            .listRowInsets(nil)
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
                .listRowInsets(EdgeInsets(top: 4, leading: sidebarStyle.leadingInset, bottom: 4, trailing: 16))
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
            // Keep the header layout branch outside `ForEach(sections)` so each `ForEach` emits
            // a single fixed `Section` type and `List` stays lazy (PM-541).
            if usesCardFeed && !isSidebarColumn {
                ForEach(sections) { section in
                    Section {
                        sectionEntries(section, callbacks: callbacks, foldCallbacks: foldCallbacks, triggerId: triggerId)
                    } header: {
                        sectionHeader(section)
                            .accessibilityIdentifier(
                                section.customGroupId.map { "chat-list-section-group-\($0)" }
                                    ?? "chat-list-section-\(section.bucket.rawValue)"
                            )
                            .accessibilityAddTraits(.isHeader)
                    }
                }
            } else {
                let firstSectionID = sections.first?.id
                ForEach(sections) { section in
                    Section {
                        // Plain list: header as an ordinary row so it does not stick.
                        sectionHeader(section, isFirst: section.id == firstSectionID)
                            .accessibilityIdentifier(
                                section.customGroupId.map { "chat-list-section-group-\($0)" }
                                    ?? "chat-list-section-\(section.bucket.rawValue)"
                            )
                            .accessibilityAddTraits(.isHeader)
                            .listRowInsets(EdgeInsets(top: 0, leading: sidebarStyle.leadingInset, bottom: 0, trailing: 16))
                            .listRowBackground(feedRowBackground)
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
                isSidebarColumn: isSidebarColumn,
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
    private func sectionHeader(_ section: SessionFeedRenderedSection, isFirst: Bool = false) -> some View {
        if isSidebarColumn {
            SidebarSectionHeaderView(section: section, isFirst: isFirst, palette: palette)
        } else if usesCardFeed {
            SessionCardSectionHeader(title: section.title, palette: palette)
        } else {
            Text(section.title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textMuted)
                .textCase(nil)
        }
    }
}
