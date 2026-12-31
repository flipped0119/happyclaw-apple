import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// The split column already provides the outer boundary. Keep the touch row's own
/// 12/16pt insets, including room for the workspace badge and trailing status.
struct SessionsSidebarStylePolicy: Equatable, Sendable {
    enum ListStyle: Equatable, Sendable { case plain, insetGrouped }
    enum RowBackground: Equatable, Sendable { case groupedBackground, groupedCard }

    let isSidebarColumn: Bool
    var listStyle: ListStyle { isSidebarColumn ? .plain : .insetGrouped }
    var rowBackground: RowBackground { isSidebarColumn ? .groupedBackground : .groupedCard }
    var sectionSpacing: CGFloat { isSidebarColumn ? 0 : SessionCardMetrics.sectionSpacing }
    var leadingInset: CGFloat { isSidebarColumn ? 12 : 16 }
    var filterBarHorizontalInset: CGFloat { isSidebarColumn ? leadingInset : 0 }
    var directoryInsets: EdgeInsets? {
        isSidebarColumn ? EdgeInsets(top: 6, leading: leadingInset, bottom: 6, trailing: 16) : nil
    }

    func sideMargin(isiPadOnMac: Bool, listWidth: CGFloat) -> CGFloat {
        isSidebarColumn ? 0 : HCiPadOnMacChromePolicy.cardListSideMargin(isActive: isiPadOnMac, listWidth: listWidth)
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
    @Environment(\.hcDuoTrailingActionRailShown) var duoTrailingActionRailShown
    @Binding var preferredCompactColumn: NavigationSplitViewColumn
    var onOpenCompactSession: ((String, String) -> Void)?

    @State var feedModel: SessionFeedModel
    /// Alternate view (B): sessions grouped under their workspace. The flat inbox (A) is the default.
    /// Kept in `SceneSession`: a size-class transition can remount this list.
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
    @State var sessionProtectedFromDelete: (workspaceJid: String, session: SessionInfo, groupName: String)?
    @State var sessionPendingCreateGroup: (workspaceJid: String, session: SessionInfo)?
    @State var newCustomGroupNameDraft = ""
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
        sidebarStyle.rowBackground == .groupedCard ? palette.groupedCard : palette.groupedBackground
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

    @ViewBuilder
    private var sidebarList: some View {
        // Only the column layout can change the List style. Mode switches keep search and
        // refresh attached to the same scroll view.
        let style = sidebarStyle
        let list = List {
            #if canImport(UIKit)
            if isSidebarColumn && !feedModel.isSearchActive {
                UnifiedSidebarNavigationSection {
                    scene.openInbox()
                }
            }
            if !feedModel.isSearchActive { cardControls }
            #endif
            if showWorkspaceDirectoryMode {
                workspaceDirectorySections
                    .listRowInsets(style.directoryInsets)
            } else {
                minimalConversationSections
            }
        }
        .accessibilityIdentifier("sidebar-list")
        .scrollContentBackground(.hidden)
        .tint(palette.accent)

        #if canImport(UIKit)
        let styled = list
            .listSectionSpacing(style.sectionSpacing)
            .contentMargins(
                .horizontal,
                style.sideMargin(isiPadOnMac: HCiPadOnMacChromePolicy.isActive, listWidth: listWidth),
                for: .scrollContent
            )
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                guard let width = HCMarkdownTablePolicy.sanitizedWidth(width) else { return }
                listWidth = width
            }
            .hcSoftScrollEdge()
            .background(palette.groupedBackground)
        switch style.listStyle {
        case .plain: styled.listStyle(.plain)
        case .insetGrouped: styled.listStyle(.insetGrouped)
        }
        #else
        list.listStyle(.plain).background(palette.canvas)
        #endif
    }

    private var activeWorkItemWorkspace: String? {
        guard showWorkspaceDirectoryMode, let session = scene.selectedSession,
              HCWorkItemSidebarGroupPolicy.isFoldableWorkItem(session) else { return nil }
        return scene.selectedWorkspaceJid
    }

    var body: some View {
        let configuredList = applyingSidebarSearch(to: sidebarList
            .hcListDensity()
            .onChange(of: activeWorkItemWorkspace) { previous, jid in
                guard let jid else { return }
                workItemGroupExpandedByWorkspace[jid] = HCWorkItemSidebarGroupPolicy.expansionAfterSelectionChange(
                    userExpanded: workItemGroupExpandedByWorkspace[jid], previouslyActive: previous == jid, containsActive: true
                )
            }
        )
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
        }
        .onChange(of: isSidebarVisible && isSectionActive) { _, visible in
            feedModel.setSidebarVisible(visible)
        }
        .onDisappear {
            feedModel.endObserving(observationToken)
        }
        .hcConfirmationDialog(
            "删除工作区「\(workspacePendingDelete?.name ?? "")」？",
            item: $workspacePendingDelete,
            titleVisibility: .visible
        ) { target in
            Button("删除工作区", role: .destructive) {
                Task { await store.deleteWorkspace(jid: target.jid) }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("将永久删除该工作区及其下的全部会话记录，此操作不可撤销。")
        }
        .hcAlert("重命名工作区", item: $workspacePendingRename) { target in
            TextField("工作区名称", text: $workspaceRenameDraft)
            Button("取消", role: .cancel) {}
            Button("保存") {
                let nextName = workspaceRenameDraft
                Task { await store.renameWorkspace(jid: target.jid, name: nextName) }
            }
        }
        .hcConfirmationDialog(
            "删除会话「\(sessionPendingDelete?.session.name ?? "")」？",
            item: $sessionPendingDelete,
            titleVisibility: .visible
        ) { target in
            Button("删除会话", role: .destructive) {
                let latestSession = store.sessionsByWorkspace[target.workspaceJid]?.first { $0.id == target.session.id } ?? target.session
                switch SidebarCustomGroupCoordinator.deleteEligibility(
                    workspaceJid: target.workspaceJid,
                    session: latestSession,
                    prefs: workspaceSidebarPrefs
                ) {
                case .allowed:
                    Task { await store.deleteSession(workspaceJid: target.workspaceJid, sessionId: target.session.id) }
                case let .protectedInCustomGroup(groupName):
                    HCHaptics.warning()
                    sessionProtectedFromDelete = (target.workspaceJid, latestSession, groupName)
                }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("该会话的对话记录将被删除，不会影响工作区文件与持久记忆。")
        }
        .hcAlert("无法删除会话", item: $sessionProtectedFromDelete) { target in
            Button("移出分组") {
                guard let prefs = workspaceSidebarPrefs else { return }
                Task {
                    await SidebarCustomGroupCoordinator.moveSessionToGroup(
                        workspaceJid: target.workspaceJid,
                        session: target.session,
                        groupId: nil,
                        store: store,
                        prefs: prefs
                    )
                }
            }
            Button("归档会话") {
                let key = SessionAddress.runtimeJid(workspaceJid: target.workspaceJid, sessionId: target.session.id)
                workspaceSidebarPrefs?.setSessionArchived(true, for: key)
                store.showToast("已归档会话「\(target.session.name)」")
            }
            Button("取消", role: .cancel) {}
        } message: { target in
            Text(HCSidebarSessionRemovalPolicy.protectionMessage(groupName: target.groupName))
        }
        .hcAlert("新建分组", item: $sessionPendingCreateGroup) { target in
            TextField("分组名称（最多 32 字）", text: $newCustomGroupNameDraft)
            Button("取消", role: .cancel) {}
            Button("创建并移入") {
                guard let prefs = workspaceSidebarPrefs,
                      let group = prefs.createCustomGroup(named: newCustomGroupNameDraft) else { return }
                Task {
                    await SidebarCustomGroupCoordinator.moveSessionToGroup(
                        workspaceJid: target.workspaceJid,
                        session: target.session,
                        groupId: group.id,
                        store: store,
                        prefs: prefs
                    )
                }
            }
        } message: { _ in
            Text("创建自定义分组并将该会话直接移入其中（若原已置顶将自动取消置顶）。")
        }
        .hcAlert("重命名会话", item: $sessionPendingRename) { target in
            TextField("会话名称（最多 40 字）", text: $sessionRenameDraft)
                .onChange(of: sessionRenameDraft) { _, value in
                    let clamped = SessionNameLimit.clamped(value)
                    if clamped != value { sessionRenameDraft = clamped }
                }
            Button("取消", role: .cancel) {}
            Button("保存") {
                let nextName = sessionRenameDraft
                Task {
                    await store.renameSession(
                        workspaceJid: target.workspaceJid,
                        sessionId: target.session.id,
                        name: nextName
                    )
                }
            }
        } message: { _ in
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

    @ViewBuilder
    private func applyingSidebarSearch<V: View>(to view: V) -> some View {
        @Bindable var bindableFeed = feedModel
        @Bindable var bindableScene = scene
        if isSidebarColumn {
            #if canImport(UIKit)
            // Keep the sidebar search field pinned in the top navigation bar drawer on both iPad
            // and unfolded iPhone Duo so iOS 26+ iPhone bottom-search placement never collides with
            // `UnifiedSidebarFooterRow` pinned to `.hcSafeAreaBar(edge: .bottom)`.
            view.searchable(
                text: $bindableFeed.query,
                isPresented: $bindableScene.sidebarSearchPresented,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: SessionsListContentView.searchPrompt
            )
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

    // MARK: - Minimal Time-Sectioned Conversation Feed (#121 Plan A v2)

    private var cardControls: some View {
        Section {
            if isSidebarColumn {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        SessionListModeToggleBar(grouped: showWorkspaceDirectoryMode, palette: palette) {
                            showWorkspaceDirectoryMode = $0
                        }
                        scopeTitleMenu(toolbarLayout, style: .compactPill)
                            .layoutPriority(1)
                            .padding(.trailing, 12)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        SessionListModeToggleBar(grouped: showWorkspaceDirectoryMode, palette: palette) {
                            showWorkspaceDirectoryMode = $0
                        }
                        scopeTitleMenu(toolbarLayout, style: .compactPill)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 4)
                    }
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else {
                SessionListModeToggleBar(grouped: showWorkspaceDirectoryMode, palette: palette) {
                    showWorkspaceDirectoryMode = $0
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
                            .listRowInsets(isSidebarColumn ? EdgeInsets(top: 2, leading: sidebarStyle.leadingInset, bottom: 2, trailing: 16) : nil)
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
                ForEach(sections) { section in
                    Section {
                        // Plain list: header as an ordinary row so it does not stick.
                        sectionHeader(section)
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
