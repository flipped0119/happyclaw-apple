import Foundation
import Observation
import HappyClawCore
import HappyClawKit

/// State of one conversation list (the iOS list, the Mac sidebar): its scope, how many rows it
/// wants, the loading state shown under the rows, and the incrementally cached render sections.
///
/// The list calls `start()` when it appears and `handleRowAppear(_:)` (prefetching 5 rows from the
/// bottom) or `needMore()`. Page failures land in `loadState` (shown under the rows with a retry),
/// never in `chatError`.
@MainActor
@Observable
public final class SessionFeedModel {
    /// Lines per screen; the first screen and every `needMore()` ask for this many more. Folded
    /// automation runs do not count (`SessionFeedVisibility.takesOwnLine`).
    public static let screenful = 25
    /// Trigger `needMore()` when the row 5 positions from the bottom appears.
    public static let prefetchLeadRows = 5

    public private(set) var scope: SessionFeed.Scope = .all
    /// Search text; searching shows every loaded match (title-only) and loads no pages by itself.
    public var query = "" {
        didSet {
            guard query != oldValue else { return }
            if cachedSnapshot != nil || isObserving {
                sync()
            }
        }
    }
    /// Status chip; anything but `.all` lists every loaded match (like search), runs included.
    public var statusFilter: SessionStatusFilter = .all {
        didSet {
            guard statusFilter != oldValue else { return }
            if cachedSnapshot != nil || isObserving {
                sync()
            }
        }
    }
    /// Chip counts over the loaded rows in scope.
    public internal(set) var statusCounts = SessionStatusCounts()
    /// `false` (default): `.all` is ordered by activity, pinned rows stay in their time section.
    /// `true` puts pinned conversations first in `.all`. A workspace list always leads with them.
    public var promotePinned: Bool
    /// Lines the list wants to show.
    public private(set) var limit = SessionFeedModel.screenful
    public private(set) var loadState: SessionFeedLoadState = .idle
    /// Automation groups the user expanded. Group ids are per time section, not per scope, so
    /// switching scope (or restarting) folds them again instead of expanding another scope's runs.
    public private(set) var expandedGroupIds: Set<String> = []
    /// Parent rows whose background-task fold (and its 已结束 part) the user expanded. Unlike
    /// automation groups these are per session, so they persist per account and survive restarts.
    public internal(set) var workItemFold = WorkItemFoldExpansion()
    /// The selected worker stays drawn (in a folded group, or on its own while its parent is not
    /// drawn). Only meaningful beside a detail column: the iPhone list sets `false`, so a worker
    /// opened and closed again does not linger in its folded group.
    public var keepsSelectedWorkerVisible = true {
        didSet {
            guard keepsSelectedWorkerVisible != oldValue else { return }
            cachedSourceKey = nil
            if hasRendered { sync() }
        }
    }
    /// Expanded regular sidebar folds background subtasks into a minimalist trailing badge (`• N`)
    /// directly on the parent conversation row by default; tapping the badge expands/collapses
    /// subtask rows on demand (FLP-498).
    public var foldsWorkItemsIntoRowBadge = false {
        didSet {
            guard foldsWorkItemsIntoRowBadge != oldValue else { return }
            cachedSourceKey = nil
            if hasRendered { sync() }
        }
    }

    /// Precomputed, Equatable render sections consumed directly by SwiftUI `List` / `LazyVStack`.
    public internal(set) var renderedSections: [SessionFeedRenderedSection] = []
    /// Row id that triggers automatic prefetch on `.onAppear` (5th row from the bottom).
    public internal(set) var prefetchTriggerId: String? = nil
    /// Loaded conversations in scope ("共 N 个对话").
    public private(set) var displayedConversationCount: Int = 0
    /// Whether any workspace in scope still has unloaded server pages.
    public private(set) var hasUnloadedConversations: Bool = false
    /// Status counts and filtered rows only cover loaded pages while this is true; an active
    /// filter keeps loading pages until it turns false.
    public var statusCountsArePartial: Bool { hasUnloadedConversations }
    /// Page loading started by an active status filter (cancelled by the next one).
    private var filterContinueTask: Task<Void, Never>?
    /// Total loaded rows currently shown in search results.
    public private(set) var loadedRowCountInScope: Int = 0
    /// Whether the sidebar host displaying this model is currently revealed.
    /// While `false`, upstream state changes mark `isDirty = true` without rebuilding `renderedSections`.
    public internal(set) var isSidebarVisible: Bool = true
    /// Deferred rebuild flag set when updates arrive while the sidebar is closed/hidden;
    /// flushed synchronously on the reveal frame via `setSidebarVisible(true)`.
    public internal(set) var isDirty: Bool = false

    #if DEBUG
    /// Diagnostic counters verifying that scrolling/streaming take incremental fast paths.
    @ObservationIgnored public private(set) var fullRebuildCount = 0
    @ObservationIgnored public private(set) var incrementalAppendCount = 0
    @ObservationIgnored public private(set) var livePatchCount = 0
    @ObservationIgnored public private(set) var syncCallCount = 0
    #endif

    @ObservationIgnored let store: AppStore
    @ObservationIgnored weak var sceneSession: SceneSession?
    @ObservationIgnored public var customGroupPrefsOverride: WorkspaceSidebarPrefsStore? = nil
    @ObservationIgnored let userDefaults: UserDefaults
    @ObservationIgnored private var fillTask: Task<Void, Never>?
    @ObservationIgnored private var fillGeneration = 0
    @ObservationIgnored var didRestoreSavedScope = false
    @ObservationIgnored var isObserving = false
    @ObservationIgnored var observationGeneration: UInt64 = 0
    @ObservationIgnored var observationPassGeneration: UInt64 = 0
    @ObservationIgnored var observationThrottleTask: Task<Void, Never>?
    @ObservationIgnored var lastObservationSyncUptime: TimeInterval?
    @ObservationIgnored var lastObservedSelectionKey: String?
    @ObservationIgnored var observationThrottleInterval: TimeInterval = SidebarObservationThrottlePolicy.defaultIntervalSeconds
    @ObservationIgnored var dayChangeTask: Task<Void, Never>?
    @ObservationIgnored var cachedIdentityNamespace: String = ""
    /// Views showing this model, by token.
    @ObservationIgnored var observers: Set<UUID> = []

    // Incremental build caches (kept outside Observation to avoid spurious invalidations)
    @ObservationIgnored var cachedSnapshot: SessionFeed.Snapshot?
    @ObservationIgnored var cachedOrderedRows: [SessionFeed.Row] = []
    @ObservationIgnored var cachedHasOutOfCutExceptions = false
    @ObservationIgnored var cachedPrefixRows: [SessionFeed.Row] = []
    @ObservationIgnored var cachedRowById: [String: SessionFeed.Row] = [:]
    @ObservationIgnored private var cachedSourceKey: SourceKey?
    @ObservationIgnored private var cachedLimit: Int = 0
    @ObservationIgnored private var cachedLiveInput = SessionRowLiveInput()
    @ObservationIgnored private var cachedBoundaries: SessionTimeDisplay.Boundaries?
    @ObservationIgnored var cachedMinuteBucket: Int = -1
    @ObservationIgnored private var cachedCalendar: Calendar = .current
    /// The last full rebuild listed worker rows (folded or tagged), so the tail-append path,
    /// which knows neither, must not run.
    @ObservationIgnored var cachedHasWorkerRows = false
    @ObservationIgnored var cachedWorkItemIndex = WorkItemSessionFolding.Index()
    /// Revision and store instance of `cachedWorkItemIndex`: an account switch brings a new store
    /// whose revisions start over.
    @ObservationIgnored var cachedWorkItemIndexRevision: UInt64?
    @ObservationIgnored weak var cachedWorkItemsStore: WorkItemsStore?
    /// Runtime keys of every folded child; a live change to one rebuilds instead of patching.
    @ObservationIgnored var cachedFoldRuntimeKeys: Set<String> = []
    @ObservationIgnored var loadedWorkItemFoldNamespace: String?
    /// Work-item requests this list made because a listed worker had no known item: when, and
    /// whether the load was answered (`nil` while in flight). See `requestMissingWorkItems`.
    @ObservationIgnored var workItemRequests: [String: WorkItemRequest] = [:]
    /// Loads one workspace's work items and says whether the load went through; `nil` uses the
    /// scene's account session. A load that did not go through is asked again on a later rebuild.
    @ObservationIgnored var workItemsLoader: (@MainActor (String) async -> Bool)?

    private struct SourceKey: Equatable {
        let sessionsRevision: UInt64
        let scope: SessionFeed.Scope
        let query: String
        let promotePinned: Bool
        let expandedGroupIds: Set<String>
        let statusFilter: SessionStatusFilter
        /// The shared data instance: a new account's starts its revisions over, so equal numbers
        /// from two instances must not reuse the old snapshot.
        let sharedData: ObjectIdentifier
        let workItemsRevision: UInt64
        let workItemFold: WorkItemFoldExpansion
        let busyWorkItemIds: Set<String>
        let customGroupsRevision: UInt64
        let foldsWorkItemsIntoRowBadge: Bool
        let humanInteractionRevision: UInt64
    }

    var activeCustomGroupPrefs: WorkspaceSidebarPrefsStore? {
        customGroupPrefsOverride ?? sceneSession?.accountSession?.workspaceSidebarPrefs
    }

    public init(
        store: AppStore,
        sceneSession: SceneSession? = nil,
        promotePinned: Bool = false,
        userDefaults: UserDefaults = .standard
    ) {
        self.store = store
        self.sceneSession = sceneSession
        self.promotePinned = promotePinned
        self.userDefaults = userDefaults
    }

    deinit {
        dayChangeTask?.cancel()
        observationThrottleTask?.cancel()
    }

    /// The list has been built or is being observed, so a state change should rebuild it.
    var hasRendered: Bool { cachedSnapshot != nil || isObserving }

    /// The list as loaded now. Kept for tests and compatibility; production views read
    /// `renderedSections` via `sync()` to stay incremental.
    public var snapshot: SessionFeed.Snapshot {
        SessionFeed.snapshot(
            workspaces: store.workspaces,
            sessions: store.sessionsByWorkspace,
            states: store.sessionPageStateByWorkspace,
            scope: scope,
            query: query,
            promotePinned: promotePinned
        )
    }

    /// Rows to render from `snapshot`, at most `limit` lines (all of them while searching).
    public func rows(of snapshot: SessionFeed.Snapshot) -> [SessionFeed.Row] {
        isSearching ? snapshot.rows : SessionFeed.prefix(snapshot.rows, lines: limit)
    }

    /// "共 N 个对话": loaded conversations in scope (a lower bound while `counts.hasUnloaded`).
    public func conversationCount(of snapshot: SessionFeed.Snapshot) -> Int {
        snapshot.counts.conversations
    }

    /// Time sections with folded automation runs; a workspace list leads with its pinned rows.
    public func sections(
        of snapshot: SessionFeed.Snapshot,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [SessionFeedGrouping.Section] {
        SessionFeedGrouping.sections(
            rows(of: snapshot),
            now: now,
            calendar: calendar,
            pinnedSection: showsPinnedSection,
            expandedGroupIds: expandedGroupIds
        )
    }

    /// True while the sidebar search UI is focused/presented even before the first character is typed.
    public var isSearchPresented: Bool = false

    public var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// True as soon as search is focused or has non-empty query text, preventing header/controls
    /// from jumping abruptly when the user types the first character.
    public var isSearchActive: Bool {
        isSearchPresented || isSearching
    }

    /// Pinned conversations get their own leading section in one workspace's list, and in the
    /// cross-workspace list when it promotes pins (the iOS card list).
    public var showsPinnedSection: Bool {
        if case .workspace = scope { return true }
        return promotePinned
    }

    public var showsWorkspaceTag: Bool {
        if case .workspace = scope { return false }
        return true
    }

    /// Navigation title shown in the single-line top bar scope menu.
    public var scopeTitle: String {
        switch scope {
        case .all:
            return "对话"
        case .pinned:
            return "已置顶"
        case .workspace(let jid):
            return store.workspaces.first(where: { $0.jid == jid })?.name ?? "对话"
        }
    }

    /// Active single-workspace filter name when the user explicitly narrowed the Recent feed.
    public var activeWorkspaceFilterName: String? {
        guard case .workspace(let jid) = scope else { return nil }
        return store.workspaces.first(where: { $0.jid == jid })?.name
    }

    /// True only when the Recent feed is explicitly filtered to a single workspace.
    public var isWorkspaceFiltered: Bool {
        if case .workspace = scope { return true }
        return false
    }

    /// Restores the Recent feed back to cross-workspace all-workspaces mode.
    public func clearWorkspaceFilter() {
        setScope(.all)
    }

    /// Target workspace when tapping "新建会话" from the top bar.
    public var activeTargetWorkspace: WorkspaceGroup? {
        if case .workspace(let jid) = scope,
           let ws = store.workspaces.first(where: { $0.jid == jid }) {
            return ws
        }
        return sceneSession?.selectedWorkspace ?? store.selectedWorkspace ?? store.workspaces.first
    }

    /// Visible conversation count for a single workspace menu entry.
    public func conversationCount(in workspaceJid: String) -> Int {
        SessionFeedVisibility.conversationCount(store.sessionsByWorkspace[workspaceJid] ?? [])
    }

    /// Ensures the Recent conversation feed always opens in cross-workspace `.all` mode by default
    /// instead of locking users into a stale single-workspace filter from a prior session (FLP-505).
    /// Also clears any legacy single-workspace scope persisted before FLP-505.
    public func restoreSavedScopeIfNeeded() {
        guard !didRestoreSavedScope, !store.workspaces.isEmpty else { return }
        didRestoreSavedScope = true
        if let saved = userDefaults.string(forKey: savedScopeKey), !saved.isEmpty, saved != "__all__" {
            userDefaults.removeObject(forKey: savedScopeKey)
        }
        if case .workspace = scope {
            scope = .all
        }
    }

    /// Reconciles scope if the currently selected workspace was deleted.
    public func reconcileScopeWithWorkspaces() {
        if case .workspace(let jid) = scope,
           !store.workspaces.contains(where: { $0.jid == jid }) {
            setScope(.all)
        }
    }

    /// Incrementally synchronizes `renderedSections` from `AppStore`'s coarse-grained state.
    ///
    /// Fast paths:
    /// 1. No-op when source revision, limit, live statuses, and minute bucket are unchanged.
    /// 2. Tail-append when only `limit` grew (load more): slices only the newly revealed rows
    ///    and merges them into trailing sections without re-sorting or rebuilding existing rows.
    /// 3. In-place live-status patch when only running/unread/selection changed: updates only the
    ///    affected 1–2 rows, keeping every other `SessionRowViewState` equal (0 SwiftUI body hits).
    public func sync(now: Date = Date(), calendar: Calendar = .current) {
        #if DEBUG
        syncCallCount += 1
        #endif
        reconcileScopeWithWorkspaces()
        reloadWorkItemFoldIfNeeded()

        // Explicitly read coarse-grained observable properties so SwiftUI tracks only these,
        // never `reducerBySessionKey` or `messagesBySessionKey`.
        let workspaces = store.workspaces
        let sessionsByWorkspace = store.sessionsByWorkspace
        let pageStates = store.sessionPageStateByWorkspace
        let liveInput = captureLiveInput()
        let revision = store.sharedData.sessionsRevision
        let workItemsStore = store.sharedData.workItemsStore
        let workItemsRevision = workItemsStore.allItemsRevision
        let workItemIndex = workItemIndex(revision: workItemsRevision, store: workItemsStore)
        let busyWorkItemIds = workItemsStore.busyItemIDs
        let groupPrefs = activeCustomGroupPrefs
        let customGroupsRevision = groupPrefs?.groupsRevision ?? 0
        let hasCustomGroupsOrArchived = !(groupPrefs?.customGroups.isEmpty ?? true)
            || !(groupPrefs?.archivedSessionKeys.isEmpty ?? true)

        let sourceKey = SourceKey(
            sessionsRevision: revision,
            scope: scope,
            query: query,
            promotePinned: promotePinned,
            expandedGroupIds: expandedGroupIds,
            statusFilter: statusFilter,
            sharedData: ObjectIdentifier(store.sharedData),
            workItemsRevision: workItemsRevision,
            workItemFold: workItemFold,
            busyWorkItemIds: busyWorkItemIds,
            customGroupsRevision: customGroupsRevision,
            foldsWorkItemsIntoRowBadge: foldsWorkItemsIntoRowBadge,
            humanInteractionRevision: HCSessionSwitchHistoryStore.shared.humanInteractionRevision(
                for: store,
                account: sceneSession?.accountSession
            )
        )
        let minuteBucket = Int(now.timeIntervalSince1970 / 60)
        let timeBucketChanged = minuteBucket != cachedMinuteBucket || calendar != cachedCalendar || cachedBoundaries == nil

        // Fast path 1: nothing changed at all.
        if sourceKey == cachedSourceKey,
           limit == cachedLimit,
           liveInput == cachedLiveInput,
           !timeBucketChanged,
           cachedSnapshot != nil {
            updatePrefetchTrigger()
            return
        }

        let boundaries: SessionTimeDisplay.Boundaries
        if timeBucketChanged || cachedBoundaries == nil {
            boundaries = SessionTimeDisplay.Boundaries(now: now, calendar: calendar)
            cachedBoundaries = boundaries
            cachedMinuteBucket = minuteBucket
            cachedCalendar = calendar
        } else {
            boundaries = cachedBoundaries!
        }

        // Fast path 2: only `limit` grew while source data and time bucket stayed identical.
        if sourceKey == cachedSourceKey,
           !timeBucketChanged,
           liveInput == cachedLiveInput,
           limit > cachedLimit,
           !isSearching,
           statusFilter == .all,
           !cachedHasWorkerRows,
           !cachedHasOutOfCutExceptions,
           !hasCustomGroupsOrArchived,
           cachedSnapshot != nil {
            let newPrefix = SessionFeed.prefix(cachedOrderedRows, lines: limit)
            if newPrefix.count > cachedPrefixRows.count {
                let appendedRows = Array(newPrefix[cachedPrefixRows.count...])
                appendRowsIncrementally(appendedRows, liveInput: liveInput, boundaries: boundaries, calendar: calendar)
                cachedPrefixRows = newPrefix
                cachedLimit = limit
                updatePrefetchTrigger()
                #if DEBUG
                incrementalAppendCount += 1
                #endif
                return
            } else {
                cachedLimit = limit
                updatePrefetchTrigger()
                return
            }
        }

        // Fast path 3: only live status / selection / unread changed (no sort, no re-bucketing).
        if sourceKey == cachedSourceKey,
           !timeBucketChanged,
           limit == cachedLimit,
           statusFilter == .all,
           liveInput.hasSyncedActiveRunSnapshot == cachedLiveInput.hasSyncedActiveRunSnapshot,
           liveInput.waitingAnswerKeys == cachedLiveInput.waitingAnswerKeys,
           let snap = cachedSnapshot {
            let changedRuntimeKeys = liveInput.changedRuntimeKeys(from: cachedLiveInput)
            // A folded child's lines depend on selection (a selected child stays visible), so
            // changes touching one take the full rebuild below.
            if !changedRuntimeKeys.isEmpty, changedRuntimeKeys.isDisjoint(with: cachedFoldRuntimeKeys) {
                patchLiveStatusInPlace(
                    changedRuntimeKeys: changedRuntimeKeys,
                    liveInput: liveInput,
                    boundaries: boundaries,
                    calendar: calendar
                )
                cachedLiveInput = liveInput
                setStatusCounts(liveInput.statusCounts(for: snap.rows))
                #if DEBUG
                livePatchCount += 1
                #endif
                return
            }
        }

        // Full rebuild path (source data, scope, query, expanded groups, or minute boundary changed).
        // A change of work items, fold expansion, human interaction timestamps or busy items alone
        // reuses the frontier-safe snapshot and only re-runs display ordering/folding.
        let snap: SessionFeed.Snapshot
        if let cached = cachedSnapshot, let previous = cachedSourceKey,
           previous.sessionsRevision == revision, previous.sharedData == sourceKey.sharedData,
           previous.scope == scope, previous.query == query,
           previous.promotePinned == promotePinned {
            snap = cached
        } else {
            snap = SessionFeed.snapshot(
                workspaces: workspaces,
                sessions: sessionsByWorkspace,
                states: pageStates,
                scope: scope,
                query: query,
                promotePinned: promotePinned,
                titleOnlySearch: true
            )
        }
        let orderedRows = orderedFeedRows(from: snap)
        let filter = statusFilter
        // Search and status filters stay flat; the plain list folds workers under their parent.
        var fold = WorkItemSessionFolding.Result()
        var hasOutOfCutExceptions = false
        let prefixRows: [SessionFeed.Row]
        if filter != .all {
            prefixRows = orderedRows.filter { liveInput.statusCategory(for: $0) == filter }
        } else if isSearching {
            prefixRows = orderedRows
        } else {
            let cut = SessionFeed.prefix(orderedRows, lines: limit)
            let keepsSelected = keepsSelectedWorkerVisible
            let drawnIds = buildDrawnRowIds(
                cut: cut, orderedRows: orderedRows, workItemIndex: workItemIndex,
                liveInput: liveInput, keepsSelected: keepsSelected
            )
            hasOutOfCutExceptions = drawnIds.count > cut.count
            fold = WorkItemSessionFolding.fold(
                orderedRows, index: workItemIndex, drawn: drawnIds,
                heldBackParentIDs: snap.heldBackParentIDs, hidingUnknownWorkers: true,
                alwaysDrawn: { row in
                    let key = SessionAddress.runtimeJid(workspaceJid: row.workspaceJid, sessionId: row.session.id)
                    return liveInput.waitingAnswerKeys.contains(key) || (keepsSelected && liveInput.selectedKey == key)
                }
            )
            prefixRows = fold.rows
        }
        let projectsCustomGroupsOrArchive = groupPrefs != nil
            && hasCustomGroupsOrArchived
            && filter == .all
            && !isSearching
            && scope != .pinned
        var grouped = SessionFeedGrouping.sections(
            prefixRows,
            now: now,
            calendar: calendar,
            pinnedSection: showsPinnedSection,
            expandedGroupIds: filter == .all ? expandedGroupIds : Self.allAutomationGroupIds,
            isUnfoldedRow: { [groupPrefs] row in
                let key = SessionAddress.runtimeJid(workspaceJid: row.workspaceJid, sessionId: row.session.id)
                if liveInput.waitingAnswerKeys.contains(key) { return true }
                guard projectsCustomGroupsOrArchive, let groupPrefs else { return false }
                if groupPrefs.isSessionArchived(key) { return true }
                return !row.session.isPinned && groupPrefs.customGroupId(forSessionKey: key) != nil
            },
            demoteAutomationOnlySections: filter == .all && !isSearching
        )
        if filter != .all {
            grouped = grouped.compactMap { section in
                section.removingAutomationGroupRows()
            }
        }
        let showTag = showsWorkspaceTag
        var nextRowById: [String: SessionFeed.Row] = Dictionary(minimumCapacity: prefixRows.count)
        for row in prefixRows {
            nextRowById[row.id] = row
        }
        for children in fold.children.values {
            for child in children { nextRowById[child.id] = child.row }
        }
        let foldInput = WorkItemFoldRenderInput(
            fold: fold, index: workItemIndex, expansion: workItemFold, busyItemIds: busyWorkItemIds
        )
        let builtSections: [SessionFeedRenderedSection] = grouped.map { section in
            let entries: [SessionFeedRenderedEntry] = section.entries.flatMap { entry -> [SessionFeedRenderedEntry] in
                switch entry {
                case .row(let row):
                    return renderedEntries(
                        for: row, foldInput: foldInput, liveInput: liveInput,
                        showWorkspaceTag: showTag, boundaries: boundaries, calendar: calendar
                    )
                case .automationGroup(let group, let expanded):
                    return [.automationGroup(makeAutomationGroupViewState(group: group, isExpanded: expanded, liveInput: liveInput))]
                }
            }
            return SessionFeedRenderedSection(bucket: section.bucket, entries: entries)
        }
        let nextSections: [SessionFeedRenderedSection]
        if projectsCustomGroupsOrArchive, let groupPrefs {
            nextSections = SessionFeedRenderedSection.projectingCustomGroups(
                builtSections,
                groups: groupPrefs.customGroups,
                assignedGroupId: { groupPrefs.customGroupId(forSessionKey: $0) },
                isArchived: { groupPrefs.isSessionArchived($0) }
            )
        } else {
            nextSections = builtSections
        }
        // Equivalence isolation: concurrent background-task updates that leave rendered rows/badges
        // identical must not trigger `@Observable` List redraws (FLP-498).
        if renderedSections != nextSections {
            renderedSections = nextSections
        }
        if isDirty { isDirty = false }

        cachedSnapshot = snap
        cachedOrderedRows = orderedRows
        cachedHasOutOfCutExceptions = hasOutOfCutExceptions
        cachedPrefixRows = prefixRows
        cachedRowById = nextRowById
        cachedSourceKey = sourceKey
        cachedLimit = limit
        cachedLiveInput = liveInput
        cachedHasWorkerRows = snap.counts.workItems > 0
        // Every listed worker: a live change to one can fold, unfold or draw it, so it rebuilds.
        cachedFoldRuntimeKeys = Set(snap.rows.lazy.filter { SessionFeedVisibility.isWorkItem($0.session) }.map {
            SessionAddress.runtimeJid(workspaceJid: $0.workspaceJid, sessionId: $0.session.id)
        })
        requestMissingWorkItems(in: snap.rows, index: workItemIndex, now: now)
        setStatusCounts(liveInput.statusCounts(for: snap.rows))
        if displayedConversationCount != snap.counts.conversations {
            displayedConversationCount = snap.counts.conversations
        }
        if hasUnloadedConversations != snap.counts.hasUnloaded {
            hasUnloadedConversations = snap.counts.hasUnloaded
        }
        let nextLoadedCount = snap.counts.listed + snap.counts.workItems
        if loadedRowCountInScope != nextLoadedCount {
            loadedRowCountInScope = nextLoadedCount
        }
        if !isSearching, fillTask == nil, case .idle = loadState {
            loadState = SessionFeed.settledState(snap, wanted: limit)
        }
        updatePrefetchTrigger()
        continueFilteredFillIfNeeded(hasUnloaded: snap.counts.hasUnloaded)
        #if DEBUG
        fullRebuildCount += 1
        #endif
    }

    /// Called from a row's `.onAppear`; prefetches 5 rows before the bottom without touching
    /// already rendered rows.
    public func handleRowAppear(_ rowId: String, now: Date = Date(), calendar: Calendar = .current) {
        guard rowId == prefetchTriggerId else { return }
        needMore()
        sync(now: now, calendar: calendar)
    }

    /// Expands a folded automation group, or folds it again.
    public func toggleGroup(_ id: String) {
        if expandedGroupIds.remove(id) == nil { expandedGroupIds.insert(id) }
        if cachedSnapshot != nil || isObserving { sync() }
    }

    /// Toggles the local unread marker for a session (context menu "标为未读" / "标为已读").
    public func toggleUnread(
        workspaceJid: String,
        sessionId: String,
        now: Date = Date(),
        calendar: Calendar? = nil
    ) {
        let runtimeKey = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        if store.sharedData.systemUnreadCompletedAt[runtimeKey] != nil {
            store.sharedData.systemUnreadCompletedAt.removeValue(forKey: runtimeKey)
        } else {
            store.sharedData.systemUnreadCompletedAt[runtimeKey] = now
        }
        if cachedSnapshot != nil || isObserving {
            sync(now: now, calendar: calendar ?? cachedCalendar)
        }
    }

    /// Resolves the `SessionInfo` for a row id (used lazily by context menu / swipe handlers).
    public func session(for rowId: String) -> SessionFeed.Row? {
        cachedRowById[rowId]
    }

    /// Switches the list to another scope, persists the choice per account, and loads its first screen.
    public func setScope(_ newScope: SessionFeed.Scope) {
        guard newScope != scope else { return }
        scope = newScope
        persistScope(newScope)
        restart()
        if cachedSnapshot != nil || isObserving { sync() }
    }

    /// Loads the first screen (call when the list appears or after the account's lists reload).
    public func start() {
        restoreSavedScopeIfNeeded()
        fill()
    }

    /// The prefetch row (or bottom) appeared: show the next screenful, loading pages when needed.
    /// Does nothing while loading, after a failure (use `retry()`), or once everything is shown.
    public func needMore() {
        guard !isSearching else { return }
        switch loadState {
        case .loading, .failed, .exhausted: return
        case .idle: break
        }
        let current = cachedSourceKey?.sessionsRevision == store.sharedData.sessionsRevision
            && cachedSourceKey?.scope == scope
            && cachedSourceKey?.query == query
            && cachedSourceKey?.promotePinned == promotePinned
            ? (cachedSnapshot ?? snapshot)
            : snapshot
        if current.lineCount >= limit {
            limit += Self.screenful
        }
        fill(current)
    }

    /// Retries the failed page request, continuing where it stopped (merged rows are kept by id).
    public func retry() {
        guard case .failed = loadState else { return }
        loadState = .idle
        fill()
    }

    /// Back to the first screen of the current scope (after logout, account switch or a full reload).
    public func restart() {
        fillTask?.cancel()
        fillTask = nil
        fillGeneration += 1
        limit = Self.screenful
        loadState = .idle
        expandedGroupIds = []
        cachedSnapshot = nil
        cachedOrderedRows = []
        cachedHasOutOfCutExceptions = false
        cachedSourceKey = nil
        cachedPrefixRows = []
        fill()
    }

    /// Waits for the running fill, if any (tests: no polling).
    func awaitFill() async {
        while fillTask != nil || filterContinueTask != nil {
            await filterContinueTask?.value
            await fillTask?.value
        }
    }

    /// A filtered list only matches loaded rows, so keep paging (a screenful at a time, outside
    /// this rebuild) until every page is in or a page fails.
    private func continueFilteredFillIfNeeded(hasUnloaded: Bool) {
        guard statusFilter != .all, !isSearching, hasUnloaded, fillTask == nil, filterContinueTask == nil,
              case .idle = loadState else { return }
        filterContinueTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.filterContinueTask = nil
            guard self.statusFilter != .all, !Task.isCancelled, self.fillTask == nil else { return }
            // The status filter is applied after paging, so ask past the loaded lines or fill stops at once.
            self.limit = max(self.limit, self.snapshot.lineCount) + Self.screenful
            self.fill()
        }
    }

    // MARK: - Private helpers

    private var savedScopeKey: String {
        "hc.sessions.lastScope.\(store.sharedData.identityNamespace)"
    }

    private func persistScope(_ newScope: SessionFeed.Scope) {
        // FLP-505: Single-workspace filtering in Recent mode is an explicit in-session filter and
        // must never persist across launches/re-entries to lock users out of other workspaces.
        if case .all = newScope {
            userDefaults.removeObject(forKey: savedScopeKey)
        }
    }

    private func captureLiveInput() -> SessionRowLiveInput {
        let shared = store.sharedData
        var runningRunnerKeys: Set<String> = []
        var idleRunnerKeys: Set<String> = []
        for (key, state) in shared.runnerStates {
            if state == "running" {
                runningRunnerKeys.insert(key)
            } else if state == "idle" {
                idleRunnerKeys.insert(key)
            }
        }
        var waiting = shared.waitingQuestionSessionKeys
        waiting.formUnion(shared.workItemsStore.waitingAnswerKeys)
        let failed = Set(shared.systemRunFailures.compactMap { $0.value ? $0.key : nil })
        let selectedKey: String? = sceneSession?.activeSessionKey ?? store.activeSessionKey
        return SessionRowLiveInput(
            streamingKeys: shared.streamingSessionKeys,
            stoppingKeys: shared.stoppingSessionKeys,
            runningRunnerKeys: runningRunnerKeys,
            idleRunnerKeys: idleRunnerKeys,
            hasSyncedActiveRunSnapshot: shared.hasSyncedActiveRunSnapshot,
            waitingAnswerKeys: waiting,
            usageLimitKeys: Set(shared.usageLimitWaits.keys),
            unreadKeys: Set(shared.systemUnreadCompletedAt.keys),
            failedKeys: failed,
            selectedKey: selectedKey
        )
    }

    /// Pass the snapshot the caller already built; otherwise it is built here (once).
    private func fill(_ prebuilt: SessionFeed.Snapshot? = nil) {
        guard fillTask == nil else { return }
        let wanted = limit
        let current = prebuilt ?? snapshot
        guard case .fetch = SessionFeed.nextStep(current, wanted: wanted) else {
            loadState = SessionFeed.settledState(current, wanted: wanted)
            return
        }
        loadState = .loading
        let generation = fillGeneration
        fillTask = Task { [weak self] in
            guard let self else { return }
            let state = await SessionFeed.fill(
                wanted: wanted,
                snapshot: { self.snapshot },
                // Failures are shown under the list with a retry, so they stay out of `chatError`.
                loadPage: { jid in await self.store.loadMoreSessions(workspaceJid: jid, reportsFailure: false) }
            )
            guard generation == self.fillGeneration else { return }
            self.fillTask = nil
            self.loadState = state
            if self.cachedSnapshot != nil || self.isObserving {
                self.sync()
            }
        }
    }
}
