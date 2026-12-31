import Foundation
import Observation
import HappyClawKit
import HappyClawCore
import HappyClawSession
import HappyClawFeatureSupport

/// Account-scoped model and connection backing store owned by `AccountSession` (retired in #83).
@MainActor @Observable
final class HCSharedAppData {
    /// Resume/reconnect decisions for this account session.
    @ObservationIgnored let resume: AppResumeController
    /// Single-writer event router (`#111`) owned by this account backing store.
    @ObservationIgnored let eventRouter: EventRouter
    let preferences: PreferencesStore

    init(
        preferences: PreferencesStore,
        resume: AppResumeController = AppResumeController(),
        eventRouter: EventRouter = EventRouter(),
        preservingDraftsFrom previous: HCSharedAppData? = nil
    ) {
        self.preferences = preferences
        self.resume = resume
        self.eventRouter = eventRouter
        if let previous {
            if case .signedOut = previous.connectionState {
                self.pendingSystemRoute = previous.pendingSystemRoute
            }
            // Drafts are namespaced by `identityNamespace::sessionKey` and survive sign-out / switch.
            self.draftsBySessionKey = previous.draftsBySessionKey
            self.draftDeletions = previous.draftDeletions
        }
    }
    /// Last published pending-inbox count (RFC-0003 P0-1); see `AppStore.pendingInboxBadgeCount`.
    var pendingInboxBadgeCount = 0
    var fileRequestsByWorkspace: [String: UUID] = [:]
    var pushController: LiveActivityController?
    var apnsRegistrationRequest = UUID()
    var apnsRegistrationToken: String?
    var connectionState: AppStore.ConnectionState = .signedOut
    var serverURLString: String = ""
    var currentUser: UserPublic? = nil
    var cachedAccountUserId: String? = nil
    @ObservationIgnored var messageCacheUserEpoch: UInt64 = 0
    var wsConnected: Bool = false
    /// Monotonic counter incremented exclusively on `workspaces`, `sessionsByWorkspace`, and
    /// `sessionPageStateByWorkspace` mutations.
    ///
    /// - Important: `SceneSelectionSeedObserver` (`HappyClawRootView.swift`) is the **only SwiftUI `View`**
    ///   permitted to read `sessionsRevision` during view evaluation (alongside `SessionFeedModel`'s
    ///   non-View cache-key check). Ordinary chat/detail views must NOT read `sessionsRevision` in `body`
    ///   so directory/page updates never fan out unnecessary view invalidations.
    var sessionsRevision: UInt64 = 0
    var workspaces: [WorkspaceGroup] = [] {
        didSet { sessionsRevision &+= 1 }
    }
    var sessionsByWorkspace: [String: [SessionInfo]] = [:] {
        didSet { sessionsRevision &+= 1 }
    }
    var draftsBySessionKey: [String: SyncedDraft] = [:]
    var draftDeletions: [String: TimeInterval] = [:]
    var sessionPageStateByWorkspace: [String: SessionPageState] = [:] {
        didSet { sessionsRevision &+= 1 }
    }
    /// Paging bookkeeping and in-flight page loads live next to the rows they steer, so every window
    /// sees the same refresh epochs, browsed counts and in-flight requests (see `AppStore+SessionPaging`).
    @ObservationIgnored var sessionPaging = SessionPagingBookkeeping()
    @ObservationIgnored var sessionPageLoads: [String: SessionPageLoad] = [:]
    /// Reading positions are per session, not per window: every scene store must see the same
    /// remembered anchors, and only the owner loads them from disk.
    var lastReadAnchorBySessionKey: [String: StoredReadAnchor] = [:]
    var pendingOutgoing: [String: PendingOutgoingMessage] = [:]
    var interruptedReplyErrorOrder: [String] = []
    var interruptedReplyErrors: [String: String] = [:]
    var messagesBySessionKey: [String: [ChatMessage]] = [:]
    var hasMoreMessagesBySessionKey: [String: Bool] = [:]
    var authoritativeMessageReconcileGenBySessionKey: [String: Int] = [:]
    /// Per-session message reconciliation ledger (live-write timestamps, tombstones, fetch tickets).
    @ObservationIgnored var threadLedger = ThreadStateLedger()
    /// Timestamp of the latest WS connect handshake, used as `requestedAt` fence for handshake `stream_snapshot` frames.
    @ObservationIgnored var lastWebSocketConnectedAt: Date?
    /// Coarse-grained session keys derived incrementally on state transitions only (not scanning
    /// every reducer's steps on each 50 ms streaming token).
    var streamingSessionKeys: Set<String> = []
    var waitingQuestionSessionKeys: Set<String> = []
    /// Sessions whose reducer was interrupted; with `streamingSessionKeys` this answers
    /// `AppStore.isSessionRunning` without reading the per-token reducers.
    var interruptedSessionKeys: Set<String> = []
    /// Sessions whose active run was learned from `active_runs` without receiving a `stream_snapshot` yet.
    @ObservationIgnored var pendingStreamSnapshotSessionKeys: Set<String> = []
    /// FIFO queue of outstanding request fences for on-demand `request_stream_snapshot` frames, scoped to connection + run + invalidation generation.
    @ObservationIgnored var activeWebSocketConnectionToken = UUID()
    @ObservationIgnored var streamSnapshotInvalidationGen: UInt64 = 0
    @ObservationIgnored var streamSnapshotFencesBySessionKey: [String: [(id: UUID, requestedAt: Date, connectionToken: UUID, runId: String?, invalidationGen: UInt64)]] = [:]
    /// Per-session observable live-turn slots isolating observers from background-session deltas
    /// and unrelated reducer fields (e.g. `thinking_delta` never invalidates `todos` or `status`).
    @ObservationIgnored private var liveTurnCellsBySessionKey: [String: LiveTurnCell] = [:]
    /// Backing storage for `reducerBySessionKey` (single strong dictionary reference so background
    /// sessions keep unique ownership for in-place appends, and lazy `LiveTurnCell` creation never
    /// registers an `@Observable` dependency on the whole dictionary).
    @ObservationIgnored private var _reducerBySessionKey: [String: StreamTurnReducer] = [:]

    func liveTurnCell(for key: String) -> LiveTurnCell {
        if let existing = liveTurnCellsBySessionKey[key] {
            return existing
        }
        let cell = LiveTurnCell(reducer: _reducerBySessionKey[key] ?? StreamTurnReducer())
        liveTurnCellsBySessionKey[key] = cell
        return cell
    }

    var reducerBySessionKey: [String: StreamTurnReducer] {
        get {
            access(keyPath: \.reducerBySessionKey)
            return _reducerBySessionKey
        }
        set {
            let oldValue = _reducerBySessionKey
            withMutation(keyPath: \.reducerBySessionKey) {
                _reducerBySessionKey = newValue
            }
            var nextStreaming = streamingSessionKeys
            var nextWaiting = waitingQuestionSessionKeys
            var nextInterrupted = interruptedSessionKeys

            // Handle removed keys.
            for key in oldValue.keys where _reducerBySessionKey[key] == nil {
                nextStreaming.remove(key)
                nextWaiting.remove(key)
                nextInterrupted.remove(key)
                pendingStreamSnapshotSessionKeys.remove(key)
                streamSnapshotFencesBySessionKey.removeValue(forKey: key)
                liveTurnCellsBySessionKey[key]?.update(with: StreamTurnReducer())
            }
            // Handle added or mutated keys only.
            for (key, reducer) in _reducerBySessionKey {
                let prev = oldValue[key]
                liveTurnCellsBySessionKey[key]?.update(with: reducer)
                if reducer.isInterrupted { nextInterrupted.insert(key) } else { nextInterrupted.remove(key) }
                let isNowStreaming = !reducer.isInterrupted && reducer.isStreaming
                if !isNowStreaming {
                    pendingStreamSnapshotSessionKeys.remove(key)
                    streamSnapshotFencesBySessionKey.removeValue(forKey: key)
                }
                let wasStreaming = prev.map { !$0.isInterrupted && $0.isStreaming } ?? false
                if isNowStreaming != wasStreaming {
                    if isNowStreaming { nextStreaming.insert(key) } else { nextStreaming.remove(key) }
                }
                // Only inspect steps when the step count/tail or streaming status changed.
                let prevStepsCount = prev?.steps.count ?? -1
                let prevTailStatus = prev?.steps.last?.status
                let curTailStatus = reducer.steps.last?.status
                if isNowStreaming != wasStreaming || reducer.steps.count != prevStepsCount || curTailStatus != prevTailStatus {
                    let isWaiting = isNowStreaming && reducer.steps.reversed().contains(where: {
                        $0.toolName == "AskUserQuestion" && $0.status == .running
                    })
                    if isWaiting { nextWaiting.insert(key) } else { nextWaiting.remove(key) }
                }
            }
            if nextStreaming != streamingSessionKeys { streamingSessionKeys = nextStreaming }
            if nextWaiting != waitingQuestionSessionKeys { waitingQuestionSessionKeys = nextWaiting }
            if nextInterrupted != interruptedSessionKeys { interruptedSessionKeys = nextInterrupted }
        }
    }
    var followUpsBySessionKey: [String: [QueuedFollowUp]] = [:]
    var activeRunIdBySessionKey: [String: String] = [:] {
        // A seen run start or finish supersedes any queued-send hint (ChatRunAdoption.swift).
        didSet {
            guard !steerHintRunIdBySessionKey.isEmpty else { return }
            for key in steerHintRunIdBySessionKey.keys where activeRunIdBySessionKey[key] != oldValue[key] {
                steerHintRunIdBySessionKey[key] = nil
            }
        }
    }
    var steerHintRunIdBySessionKey: [String: String] = [:]
    /// Follow-ups being steered/interrupted (key: chatJid + \u{1} + messageId), with the send time and mode. A refetch
    /// that still lists them as queued must not flip the row back before the run picks them up.
    var promotedFollowUpAt: [String: (at: Date, mode: String)] = [:]
    var turnTracesByKey: [String: TurnTraceData] = [:] {
        // `trim*` reassigns this property, so didSet re-enters once; the trim leaves 3/4 of the
        // bound, so the second pass is a no-op. Insertion order drives oldest-first eviction.
        didSet {
            turnTraceInsertionOrder = HCCacheBounds.updatedInsertionOrder(turnTraceInsertionOrder, old: oldValue, new: turnTracesByKey)
            if turnTracesByKey.count > HCCacheBounds.turnTraces { trimTurnTraces() }
        }
    }
    @ObservationIgnored var turnTraceInsertionOrder: [String] = []
    var contextUsageBySessionKey: [String: ContextUsage] = [:]
    var filesByWorkspace: [String: [WorkspaceFileEntry]] = [:]
    var currentFilesSubpathByWorkspace: [String: String] = [:]
    /// 每个（工作区、会话、子目录）最近一次读到的文件列表。重新打开检查器或回到某个目录时先显示它，
    /// 再在后台刷新，而不是先清空、转圈等网络。
    var fileListingCache: [WorkspaceFileListingKey: [WorkspaceFileEntry]] = [:] {
        // `trim*` reassigns this property, so didSet re-enters once; the trim leaves 3/4 of the
        // bound, so the second pass is a no-op. Insertion order drives oldest-first eviction.
        didSet {
            fileListingInsertionOrder = HCCacheBounds.updatedInsertionOrder(fileListingInsertionOrder, old: oldValue, new: fileListingCache)
            if fileListingCache.count > HCCacheBounds.fileListings { trimFileListings() }
        }
    }
    @ObservationIgnored var fileListingInsertionOrder: [WorkspaceFileListingKey] = []
    var autocompleteRootFilesBySessionKey: [String: [WorkspaceFileEntry]] = [:] {
        // `trim*` reassigns this property, so didSet re-enters once; the trim leaves 3/4 of the
        // bound, so the second pass is a no-op. Insertion order drives oldest-first eviction.
        didSet {
            autocompleteRootInsertionOrder = HCCacheBounds.updatedInsertionOrder(autocompleteRootInsertionOrder, old: oldValue, new: autocompleteRootFilesBySessionKey)
            if autocompleteRootFilesBySessionKey.count > HCCacheBounds.autocompleteRoots { trimAutocompleteRoots() }
        }
    }
    @ObservationIgnored var autocompleteRootInsertionOrder: [String] = []
    @ObservationIgnored var lifecycleObservers: HCAppLifecycleObservers?
    var autocompleteFileRequestsBySessionKey: [String: UUID] = [:]
    var loadingAutocompleteFileKeys: Set<String> = []
    var pinnedSessionsByKey: [String: SyncedSessionPin] = [:]
    var modelSelectionRollbackBySessionKey: [String: HCModelSelectionBaseline] = [:]
    var modelSelectionRequestGenBySessionKey: [String: Int] = [:]
    var modelOptionsByWorkspace: [String: [ModelOptionItem]] = [:]
    var modelSelectionBySessionKey: [String: SessionModelSelectionState] = [:]
    var modelSummaryBySessionKey: [String: SessionModelSummary] = [:]
    var usageLimitWaits: [String: UsageLimitWait] = [:]
    var runnerStates: [String: String] = [:]
    /// True once the server's authoritative `active_run_snapshot` has been applied on the
    /// current connection; resets on disconnect and account teardown so paginated warm-runner
    /// sessions never fall back to stale SQLite `status == "running"`.
    var hasSyncedActiveRunSnapshot: Bool = false
    // 迁移期让旧的事件、收件箱和缓存入口与 AccountSession 引用同一个领域 Store。
    let automationsStore = AutomationsStore()
    let workItemsStore = WorkItemsStore()
    let inboxQuestionsStore = InboxQuestionsStore()
    var skills: [SkillItem] = []
    var loginGeneration: UUID = UUID()
    var identityNamespace: String = "signed-out" { didSet { if oldValue != identityNamespace { threadLedger.lastFullPageAtBySessionKey.removeAll() } } }
    var apiClient: HappyClawAPIClient? = nil
    @ObservationIgnored var socketInstalled: (() -> Void)?
    var wsClient: HappyClawWebSocketClient? = nil {
        didSet { if wsClient != nil { socketInstalled?() } }
    }
    @ObservationIgnored var activeEventTransport: (any EventTransport)? = nil
    /// Whether the currently active session persists durable state (disk cache, outbox, iCloud KVS, APNs).
    /// Driven by `HappyClawTransports.persistsState` so ephemeral transports (e.g. `DemoHub`) stay isolated.
    @ObservationIgnored var activeSessionPersistsState: Bool = true
    var startedRunIdsBySessionKey: [String: [String]] = [:]
    var sendingSessionKeys: Set<String> = []
    var stagingSessionKeys: Set<String> = []
    var stoppingSessionKeys: Set<String> = []
    /// Server-issued `runId` owning the currently streaming reducer for each session (never a
    /// synthetic UUID). Retained across queued-only `active_run_snapshot` frames until the reducer
    /// itself is reset, so delayed replies and queued transitions never misattribute executions.
    @ObservationIgnored var reducerOwnerRunIdBySessionKey: [String: String] = [:]
    var interruptFallbackTasks: [String: Task<Void, Never>] = [:]
    /// Monotonic per-session generation scoping independent workflow interrupt fallback tasks to
    /// the exact interrupted execution so a delayed task from run A never mutates run B.
    @ObservationIgnored var interruptFallbackGenerationBySessionKey: [String: UInt64] = [:]
    /// Frozen workflow snapshots captured when `status:interrupted` arrives so workflow-only turns
    /// survive fallback settlement regardless of REST-vs-WS interrupt acknowledgement order.
    @ObservationIgnored var frozenInterruptWorkflowRunsBySessionKey: [String: (runId: String?, runs: [WorkflowRunSnapshot])] = [:]
    @ObservationIgnored var outboxRetryTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var outboxDrainTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var stageOutboxAttachments: @Sendable (String, [OutgoingImageAttachment], URL?) async throws -> [OutboxAttachmentRef] = { messageId, attachments, directory in
        try await HCMessageOutboxStore.stageAttachments(for: messageId, attachments: attachments, in: directory)
    }
    var outboxReadFailed = false
    var syntheticReplyIdBySessionKey: [String: String] = [:]
    var unmatchedAssistantMessageIdBySessionKey: [String: String] = [:]
    var completedReplyGenerationBySessionKey: [String: UInt64] = [:]
    var recentWebSocketMessageIdsBySessionKey: [String: [String]] = [:]
    var liveMessageGenBySessionKey: [String: UInt64] = [:]
    var liveMessageArrivalGenBySessionKey: [String: [String: UInt64]] = [:]
    var identityCleanupTask: Task<Void, Never>? = nil
    var registeredAPNsToken: String? = nil
    var apnsRegistrationTask: Task<APNsRegistrationResult, Never>? = nil
    var systemLastRunIDs: [String: String] = [:]
    var systemRunFailures: [String: Bool] = [:]
    var systemRunFailureAt: [String: Date] = [:]
    var systemAcknowledgedFailureAt: [String: Date] = [:]
    var systemUnreadCompletedAt: [String: Date] = [:]
    var pendingSystemRoute: HCSystemRoute? = nil
}

struct HCModelSelectionBaseline {
    let selection: SessionModelSelectionState?
    let summary: SessionModelSummary?
}

/// `fileListingCache` 的键：文件列表按会话区分（独立 worktree 的会话根目录不同）。
struct WorkspaceFileListingKey: Hashable, Sendable {
    let workspaceJid: String
    let sessionId: String
    let subpath: String
}
