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
    /// `false` (default): `.all` is ordered by activity, pinned rows stay in their time section.
    /// `true` puts pinned conversations first in `.all`. A workspace list always leads with them.
    public var promotePinned: Bool
    /// Lines the list wants to show.
    public private(set) var limit = SessionFeedModel.screenful
    public private(set) var loadState: SessionFeedLoadState = .idle
    /// Automation groups the user expanded. Group ids are per time section, not per scope, so
    /// switching scope (or restarting) folds them again instead of expanding another scope's runs.
    public private(set) var expandedGroupIds: Set<String> = []

    /// Precomputed, Equatable render sections consumed directly by SwiftUI `List` / `LazyVStack`.
    public private(set) var renderedSections: [SessionFeedRenderedSection] = []
    /// Row id that triggers automatic prefetch on `.onAppear` (5th row from the bottom).
    public private(set) var prefetchTriggerId: String? = nil
    /// Loaded conversations in scope ("共 N 个对话").
    public private(set) var displayedConversationCount: Int = 0
    /// Whether any workspace in scope still has unloaded server pages.
    public private(set) var hasUnloadedConversations: Bool = false
    /// Total loaded rows currently shown in search results.
    public private(set) var loadedRowCountInScope: Int = 0

    #if DEBUG
    /// Diagnostic counters verifying that scrolling/streaming take incremental fast paths.
    @ObservationIgnored public private(set) var fullRebuildCount = 0
    @ObservationIgnored public private(set) var incrementalAppendCount = 0
    @ObservationIgnored public private(set) var livePatchCount = 0
    #endif

    @ObservationIgnored private let store: AppStore
    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private var fillTask: Task<Void, Never>?
    @ObservationIgnored private var fillGeneration = 0
    @ObservationIgnored private var didRestoreSavedScope = false
    @ObservationIgnored private var isObserving = false
    @ObservationIgnored private var cachedIdentityNamespace: String = ""

    // Incremental build caches (kept outside Observation to avoid spurious invalidations)
    @ObservationIgnored private var cachedSnapshot: SessionFeed.Snapshot?
    @ObservationIgnored private var cachedPrefixRows: [SessionFeed.Row] = []
    @ObservationIgnored private var cachedRowById: [String: SessionFeed.Row] = [:]
    @ObservationIgnored private var cachedSourceKey: SourceKey?
    @ObservationIgnored private var cachedLimit: Int = 0
    @ObservationIgnored private var cachedLiveInput = SessionRowLiveInput()
    @ObservationIgnored private var cachedBoundaries: SessionTimeDisplay.Boundaries?
    @ObservationIgnored private var cachedMinuteBucket: Int = -1
    @ObservationIgnored private var cachedCalendar: Calendar = .current

    private struct SourceKey: Equatable {
        let sessionsRevision: UInt64
        let scope: SessionFeed.Scope
        let query: String
        let promotePinned: Bool
        let expandedGroupIds: Set<String>
    }

    public init(store: AppStore, promotePinned: Bool = false, userDefaults: UserDefaults = .standard) {
        self.store = store
        self.promotePinned = promotePinned
        self.userDefaults = userDefaults
    }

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

    public var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var showsPinnedSection: Bool {
        if case .workspace = scope { return true }
        return false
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

    /// Target workspace when tapping "新建会话" from the top bar.
    public var activeTargetWorkspace: WorkspaceGroup? {
        if case .workspace(let jid) = scope,
           let ws = store.workspaces.first(where: { $0.jid == jid }) {
            return ws
        }
        return store.selectedWorkspace ?? store.workspaces.first
    }

    /// Visible conversation count for a single workspace menu entry.
    public func conversationCount(in workspaceJid: String) -> Int {
        SessionFeedVisibility.conversationCount(store.sessionsByWorkspace[workspaceJid] ?? [])
    }

    /// Restores the user's last selected workspace scope for the current account identity.
    public func restoreSavedScopeIfNeeded() {
        guard !didRestoreSavedScope, !store.workspaces.isEmpty else { return }
        didRestoreSavedScope = true
        guard let saved = userDefaults.string(forKey: savedScopeKey), !saved.isEmpty else { return }
        if saved == "__all__" {
            scope = .all
        } else if store.workspaces.contains(where: { $0.jid == saved }) {
            scope = .workspace(saved)
        } else {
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
        reconcileScopeWithWorkspaces()

        // Explicitly read coarse-grained observable properties so SwiftUI tracks only these,
        // never `reducerBySessionKey` or `messagesBySessionKey`.
        let workspaces = store.workspaces
        let sessionsByWorkspace = store.sessionsByWorkspace
        let pageStates = store.sessionPageStateByWorkspace
        let liveInput = captureLiveInput()
        let revision = store.sharedData.sessionsRevision

        let sourceKey = SourceKey(
            sessionsRevision: revision,
            scope: scope,
            query: query,
            promotePinned: promotePinned,
            expandedGroupIds: expandedGroupIds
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
           let snap = cachedSnapshot {
            let newPrefix = SessionFeed.prefix(snap.rows, lines: limit)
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
           cachedSnapshot != nil {
            let changedRuntimeKeys = liveInput.changedRuntimeKeys(from: cachedLiveInput)
            if !changedRuntimeKeys.isEmpty {
                patchLiveStatusInPlace(
                    changedRuntimeKeys: changedRuntimeKeys,
                    liveInput: liveInput,
                    boundaries: boundaries,
                    calendar: calendar
                )
                cachedLiveInput = liveInput
                #if DEBUG
                livePatchCount += 1
                #endif
                return
            }
        }

        // Full rebuild path (source data, scope, query, expanded groups, or minute boundary changed).
        let snap = SessionFeed.snapshot(
            workspaces: workspaces,
            sessions: sessionsByWorkspace,
            states: pageStates,
            scope: scope,
            query: query,
            promotePinned: promotePinned,
            titleOnlySearch: true
        )
        let prefixRows = isSearching ? snap.rows : SessionFeed.prefix(snap.rows, lines: limit)
        let grouped = SessionFeedGrouping.sections(
            prefixRows,
            now: now,
            calendar: calendar,
            pinnedSection: showsPinnedSection,
            expandedGroupIds: expandedGroupIds
        )
        let showTag = showsWorkspaceTag
        var nextRowById: [String: SessionFeed.Row] = Dictionary(minimumCapacity: prefixRows.count)
        for row in prefixRows {
            nextRowById[row.id] = row
        }
        renderedSections = grouped.map { section in
            let entries: [SessionFeedRenderedEntry] = section.entries.map { entry in
                switch entry {
                case .row(let row):
                    return .row(
                        liveInput.makeRowViewState(
                            for: row,
                            showWorkspaceTag: showTag,
                            boundaries: boundaries,
                            calendar: calendar
                        )
                    )
                case .automationGroup(let group, let expanded):
                    return .automationGroup(AutomationGroupViewState(group: group, isExpanded: expanded))
                }
            }
            return SessionFeedRenderedSection(bucket: section.bucket, entries: entries)
        }

        cachedSnapshot = snap
        cachedPrefixRows = prefixRows
        cachedRowById = nextRowById
        cachedSourceKey = sourceKey
        cachedLimit = limit
        cachedLiveInput = liveInput
        displayedConversationCount = snap.counts.conversations
        hasUnloadedConversations = snap.counts.hasUnloaded
        loadedRowCountInScope = snap.counts.listed
        if !isSearching, fillTask == nil, case .idle = loadState {
            loadState = SessionFeed.settledState(snap, wanted: limit)
        }
        updatePrefetchTrigger()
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

    /// Begins coarse-grained observation of `AppStore` properties relevant to the session list,
    /// isolating the view tree from per-delta stream flushes and message buffer edits.
    public func startObserving() {
        guard !isObserving else { return }
        isObserving = true
        cachedIdentityNamespace = store.sharedData.identityNamespace
        restoreSavedScopeIfNeeded()
        sync()
        scheduleObservationPass()
    }

    public func stopObserving() {
        isObserving = false
    }

    private func scheduleObservationPass() {
        guard isObserving else { return }
        withObservationTracking {
            _ = store.workspaces
            _ = store.sessionsByWorkspace
            _ = store.sessionPageStateByWorkspace
            _ = store.selectedWorkspaceJid
            _ = store.selectedSessionId
            let shared = store.sharedData
            _ = shared.streamingSessionKeys
            _ = shared.waitingQuestionSessionKeys
            _ = shared.workItemWaitingAnswerKeys
            _ = shared.runnerStates
            _ = shared.stoppingSessionKeys
            _ = shared.usageLimitWaits
            _ = shared.systemUnreadCompletedAt
            _ = shared.systemRunFailures
            _ = shared.identityNamespace
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving else { return }
                let ns = self.store.sharedData.identityNamespace
                if ns != self.cachedIdentityNamespace {
                    self.cachedIdentityNamespace = ns
                    self.didRestoreSavedScope = false
                    self.restoreSavedScopeIfNeeded()
                    self.restart()
                }
                self.sync()
                self.scheduleObservationPass()
            }
        }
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
        cachedSourceKey = nil
        cachedPrefixRows = []
        fill()
    }

    /// Waits for the running fill, if any (tests: no polling).
    func awaitFill() async {
        await fillTask?.value
    }

    // MARK: - Private helpers

    private var savedScopeKey: String {
        "hc.sessions.lastScope.\(store.sharedData.identityNamespace)"
    }

    private func persistScope(_ newScope: SessionFeed.Scope) {
        switch newScope {
        case .all:
            userDefaults.set("__all__", forKey: savedScopeKey)
        case .workspace(let jid):
            userDefaults.set(jid, forKey: savedScopeKey)
        case .pinned:
            break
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
        waiting.formUnion(shared.workItemWaitingAnswerKeys)
        let failed = Set(shared.systemRunFailures.compactMap { $0.value ? $0.key : nil })
        let selectedKey: String? = {
            guard let ws = store.selectedWorkspaceJid, let sid = store.selectedSessionId else { return nil }
            return SessionAddress.runtimeJid(workspaceJid: ws, sessionId: sid)
        }()
        return SessionRowLiveInput(
            streamingKeys: shared.streamingSessionKeys,
            stoppingKeys: shared.stoppingSessionKeys,
            runningRunnerKeys: runningRunnerKeys,
            idleRunnerKeys: idleRunnerKeys,
            waitingAnswerKeys: waiting,
            usageLimitKeys: Set(shared.usageLimitWaits.keys),
            unreadKeys: Set(shared.systemUnreadCompletedAt.keys),
            failedKeys: failed,
            selectedKey: selectedKey
        )
    }

    /// Appends newly revealed tail rows into the existing `renderedSections` without touching
    /// earlier sections or rebuilding earlier `SessionRowViewState` values.
    private func appendRowsIncrementally(
        _ newRows: [SessionFeed.Row],
        liveInput: SessionRowLiveInput,
        boundaries: SessionTimeDisplay.Boundaries,
        calendar: Calendar
    ) {
        let pinnedSection = showsPinnedSection
        let showTag = showsWorkspaceTag
        var sections = renderedSections
        var newAutomationByBucket: [SessionFeedGrouping.Bucket: [SessionFeed.Row]] = [:]

        for row in newRows {
            cachedRowById[row.id] = row
            let bucket: SessionFeedGrouping.Bucket
            if pinnedSection, row.session.isPinned, row.session.kind != "spawn" {
                bucket = .pinned
            } else {
                let ts = row.activityTimestamp > 0
                    ? row.activityTimestamp
                    : SessionTimestampCache.shared.time(of: row.session)
                bucket = SessionTimeDisplay.bucket(timestamp: ts, boundaries: boundaries)
            }
            if !row.takesOwnLine {
                newAutomationByBucket[bucket, default: []].append(row)
                continue
            }
            let viewState = liveInput.makeRowViewState(
                for: row,
                showWorkspaceTag: showTag,
                boundaries: boundaries,
                calendar: calendar
            )
            if let idx = sections.firstIndex(where: { $0.bucket == bucket }) {
                // Insert before any trailing automation group in that bucket.
                if let groupIndex = sections[idx].entries.firstIndex(where: {
                    if case .automationGroup = $0 { return true }
                    return false
                }) {
                    sections[idx].entries.insert(.row(viewState), at: groupIndex)
                } else {
                    sections[idx].entries.append(.row(viewState))
                }
            } else {
                let inserted = SessionFeedRenderedSection(bucket: bucket, entries: [.row(viewState)])
                if let pos = sections.firstIndex(where: { $0.bucket > bucket }) {
                    sections.insert(inserted, at: pos)
                } else {
                    sections.append(inserted)
                }
            }
        }

        // Merge any appended automation runs into their section's single group line.
        for (bucket, runs) in newAutomationByBucket {
            let groupId = SessionFeedGrouping.AutomationGroup.id(for: bucket)
            let isExpanded = expandedGroupIds.contains(groupId)
            if let idx = sections.firstIndex(where: { $0.bucket == bucket }) {
                if let groupIdx = sections[idx].entries.firstIndex(where: {
                    if case .automationGroup = $0 { return true }
                    return false
                }) {
                    // Rebuild just this bucket's trailing automation group accurately from cachedPrefixRows + newRows.
                    let allBucketRuns = (cachedPrefixRows + newRows).filter {
                        !$0.takesOwnLine && bucketForRow($0, pinnedSection: pinnedSection, boundaries: boundaries) == bucket
                    }
                    let group = SessionFeedGrouping.AutomationGroup(bucket: bucket, rows: allBucketRuns)
                    sections[idx].entries.removeSubrange(groupIdx...)
                    sections[idx].entries.append(.automationGroup(AutomationGroupViewState(group: group, isExpanded: isExpanded)))
                    if isExpanded {
                        sections[idx].entries.append(contentsOf: allBucketRuns.map {
                            .row(liveInput.makeRowViewState(for: $0, showWorkspaceTag: showTag, boundaries: boundaries, calendar: calendar))
                        })
                    }
                } else {
                    let group = SessionFeedGrouping.AutomationGroup(bucket: bucket, rows: runs)
                    sections[idx].entries.append(.automationGroup(AutomationGroupViewState(group: group, isExpanded: isExpanded)))
                    if isExpanded {
                        sections[idx].entries.append(contentsOf: runs.map {
                            .row(liveInput.makeRowViewState(for: $0, showWorkspaceTag: showTag, boundaries: boundaries, calendar: calendar))
                        })
                    }
                }
            } else {
                let group = SessionFeedGrouping.AutomationGroup(bucket: bucket, rows: runs)
                var entries: [SessionFeedRenderedEntry] = [.automationGroup(AutomationGroupViewState(group: group, isExpanded: isExpanded))]
                if isExpanded {
                    entries.append(contentsOf: runs.map {
                        .row(liveInput.makeRowViewState(for: $0, showWorkspaceTag: showTag, boundaries: boundaries, calendar: calendar))
                    })
                }
                let inserted = SessionFeedRenderedSection(bucket: bucket, entries: entries)
                if let pos = sections.firstIndex(where: { $0.bucket > bucket }) {
                    sections.insert(inserted, at: pos)
                } else {
                    sections.append(inserted)
                }
            }
        }

        renderedSections = sections
    }

    private func bucketForRow(
        _ row: SessionFeed.Row,
        pinnedSection: Bool,
        boundaries: SessionTimeDisplay.Boundaries
    ) -> SessionFeedGrouping.Bucket {
        if pinnedSection, row.session.isPinned, row.session.kind != "spawn" {
            return .pinned
        }
        let ts = row.activityTimestamp > 0
            ? row.activityTimestamp
            : SessionTimestampCache.shared.time(of: row.session)
        return SessionTimeDisplay.bucket(timestamp: ts, boundaries: boundaries)
    }

    private func patchLiveStatusInPlace(
        changedRuntimeKeys: Set<String>,
        liveInput: SessionRowLiveInput,
        boundaries: SessionTimeDisplay.Boundaries,
        calendar: Calendar
    ) {
        let showTag = showsWorkspaceTag
        var sections = renderedSections
        var mutated = false
        for sIdx in sections.indices {
            for eIdx in sections[sIdx].entries.indices {
                if case .row(let existing) = sections[sIdx].entries[eIdx],
                   changedRuntimeKeys.contains(existing.runtimeKey),
                   let rawRow = cachedRowById[existing.id] {
                    let updated = liveInput.makeRowViewState(
                        for: rawRow,
                        showWorkspaceTag: showTag,
                        boundaries: boundaries,
                        calendar: calendar
                    )
                    if updated != existing {
                        sections[sIdx].entries[eIdx] = .row(updated)
                        mutated = true
                    }
                }
            }
        }
        if mutated {
            renderedSections = sections
        }
    }

    private func updatePrefetchTrigger() {
        guard !isSearching, loadState == .idle else {
            if prefetchTriggerId != nil { prefetchTriggerId = nil }
            return
        }
        var rowIds: [String] = []
        for section in renderedSections {
            for entry in section.entries {
                if case .row(let state) = entry {
                    rowIds.append(state.id)
                }
            }
        }
        guard !rowIds.isEmpty else {
            if prefetchTriggerId != nil { prefetchTriggerId = nil }
            return
        }
        let triggerIndex = max(0, rowIds.count - Self.prefetchLeadRows)
        let target = rowIds[triggerIndex]
        if prefetchTriggerId != target {
            prefetchTriggerId = target
        }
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
