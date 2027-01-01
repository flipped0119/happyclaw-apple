import Foundation
import HappyClawCore
import HappyClawKit

/// Single-writer event router owned by `AccountSession` (RFC-0001 Amendment 1 §4 / #111).
///
/// Architectural invariants:
/// 1. Sole writer to `LocalStore` (`LocalStoreWriter` is accessed exclusively here and in
///    `LocalStoreLegacyImporter`; Features/Shell/Extensions only see `LocalStoreReader`).
/// 2. Every persistent WebSocket frame and REST backfill commits asynchronously on GRDB's serial
///    background writer queue — zero SQLite writes on `@MainActor`.
/// 3. In-memory `(cursor, streamId)` advances ONLY AFTER the SQLite transaction commits.
/// 4. High-frequency streaming deltas (`text_delta`, `thinking_delta`, `tool_progress`) NEVER
///    touch SQLite; they are coalesced per `sessionKey` within `streamBatchInterval` (≤ 50 ms)
///    and flushed before any terminal event commits.
/// 5. During gap resync, incoming live frames are held in a bounded buffer, REST backfill runs
///    within `ResyncBackfillBudget` (leaving uncovered holes in `coverage` rather than silently
///    skipping history), and buffered frames replay afterwards with `server_message_id` deduplication.
@MainActor
public final class EventRouter: AccountSessionEventRouterHook {
    /// Upper bound on streaming delta coalescing interval (RFC-0001 Amendment 2 §5.1).
    public static let maxStreamBatchInterval: Duration = .milliseconds(50)

    struct CompletedCutoverRedirect {
        let sourceStoreID: ObjectIdentifier
        weak var targetStore: LocalStore?
    }

    var localStore: LocalStore?
    var completedCutoverRedirect: CompletedCutoverRedirect?
    let streamBatchInterval: Duration
    let sleep: @Sendable (Duration) async throws -> Void
    let now: @Sendable () -> Date

    public let budget: ResyncBackfillBudget
    public weak var projectionSink: (any EventRouterProjectionSink)?

    public internal(set) var cursor: Int64 = 0
    public internal(set) var streamId: String?
    public internal(set) var isBufferingForResync: Bool = false
    public internal(set) var isStopped: Bool = false
    public internal(set) var droppedDuplicateFrameCount: Int = 0
    public internal(set) var bufferedFrameOverflowCount: Int = 0

    var pendingResyncTargetCursor: Int64?
    var pendingResyncTargetStreamId: String?
    var resyncFollowUpTargetCursor: Int64?
    var resyncIsStreamReset = false
    var resyncBuffer: [(frame: SequencedSocketFrame, runEpoch: UInt64)] = []
    var resyncRunEpochBySessionKey: [String: UInt64] = [:]
    var resyncObservedRunIdBySessionKey: [String: String] = [:]
    var resyncSeenRunIdsBySessionKey: [String: Set<String>] = [:]
    var recentLiveRunIdsBySessionKey: [String: [String]] = [:]
    var resyncBackfilledSessions: Set<String> = []
    var transportCursorGeneration: UInt64 = 0
    var transportCursorTaskTail: Task<Void, Never>?
    /// Single ordered sink for transport resume-cursor updates (`seq != nil`) and invalidations (`seq == nil`).
    public var onTransportCursorMutation: (@MainActor (_ seq: Int64?, _ streamId: String?, _ generation: UInt64) async -> Void)?
    var pendingStreamDeltasBySession: [String: [StreamEventPayload]] = [:]
    var lastStreamFlushAtBySession: [String: Date] = [:]
    var streamFlushTask: Task<Void, Never>?
    var serialWriteTail: Task<Void, Never>?
    /// FIFO gate so `route(frame:)`, `handleResumeAck(_:)` and the final backfill commit never
    /// interleave across `await` suspension points (the MainActor is re-entrant).
    var routeGateHeld = false
    var routeGateWaiters: [CheckedContinuation<Void, Never>] = []
    /// Set on a fresh (non-resuming) connection: the next sequenced frame starts a new sequence
    /// baseline instead of being compared with a cursor from an earlier connection.
    var adoptNextSequenceAsBaseline = false
    /// End of the contiguous run of sequences seen while buffering, including frames applied
    /// immediately (lifecycle, stream deltas). The backfill commits the cursor only this far.
    var resyncContiguousSeq: Int64?
    /// A second jump arrived while buffering; the contiguous run no longer advances.
    var resyncSequenceFrozen = false
    /// Resyncs started by `SyncCoordinator` that have not finished yet (pull + backfill). While
    /// one is running the router never re-signals the gap and the watchdog does not fire.
    public internal(set) var resyncInFlightCount = 0
    /// A durable frame was evicted from a full buffer: the backfill must not advance the cursor
    /// past it, so the next frame re-detects the gap instead of silently skipping history.
    var resyncBufferDroppedFrame = false
    /// Identifies one buffering episode for the watchdog; bumped on every begin/abort/epoch reset.
    public internal(set) var resyncGeneration = 0
    /// Generation currently executing `performResyncBackfill`, or nil when idle.
    var activeBackfillGeneration: Int?
    var isBackfillRunning: Bool { activeBackfillGeneration != nil }
    var resyncWatchdogTask: Task<Void, Never>?
    /// How long buffering may wait for a backfill to take over before the router gives up and
    /// asks for a resync again. Injectable so tests drive the watchdog without real sleeps.
    public var resyncWatchdogDelay: @Sendable () async throws -> Void = {
        try await Task.sleep(for: .seconds(30))
    }

    public var localStoreReader: LocalStoreReader? {
        localStore?.reader
    }

    public func isAttached(to store: LocalStore) -> Bool {
        localStore === store
    }

    public var bufferedFrameCount: Int {
        resyncBuffer.count
    }

    public var pendingStreamDeltaSessionKeys: Set<String> {
        Set(pendingStreamDeltasBySession.keys)
    }

    /// Monotonic revision bumped synchronously on every WS `agent_status` entering `EventRouter`
    /// (before SQLite commit) so concurrent REST session upserts cannot overwrite an in-flight or
    /// recently completed removal. Completed records are retired once no active REST sync holds an
    /// earlier revision.
    private var sessionMutationRevision: UInt64 = 0
    var pendingRemovalKeys: Set<String> = []
    var completedRemovalRevisionByKey: [String: UInt64] = [:]
    private var activeSessionSyncRevisions: [UUID: UInt64] = [:]
    public var onBeforeSessionRemovalPersist: (@MainActor () -> Void)?

    public func currentSessionMutationRevision() -> UInt64 {
        sessionMutationRevision
    }

    public func beginSessionSyncRevision() -> (token: UUID, revision: UInt64) {
        let token = UUID()
        let rev = sessionMutationRevision
        activeSessionSyncRevisions[token] = rev
        return (token, rev)
    }

    public func endSessionSyncRevision(_ token: UUID) {
        activeSessionSyncRevisions.removeValue(forKey: token)
        pruneCompletedRemovalRevisions()
    }

    private func pruneCompletedRemovalRevisions() {
        guard let minActive = activeSessionSyncRevisions.values.min() else {
            completedRemovalRevisionByKey.removeAll(keepingCapacity: false)
            return
        }
        completedRemovalRevisionByKey = completedRemovalRevisionByKey.filter { $0.value > minActive }
    }

    func recordCommittedSessionRemoval(for sessionKey: String) {
        sessionMutationRevision &+= 1
        if !activeSessionSyncRevisions.isEmpty {
            completedRemovalRevisionByKey[sessionKey] = sessionMutationRevision
        }
    }

    func recordSessionRecreation(for sessionKey: String) {
        sessionMutationRevision &+= 1
        pendingRemovalKeys.remove(sessionKey)
        completedRemovalRevisionByKey.removeValue(forKey: sessionKey)
    }

    public init(
        localStore: LocalStore? = nil,
        budget: ResyncBackfillBudget = .default,
        streamBatchInterval: Duration = EventRouter.maxStreamBatchInterval,
        now: @escaping @Sendable () -> Date = Date.init,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.localStore = localStore
        self.budget = budget
        self.streamBatchInterval = min(streamBatchInterval, Self.maxStreamBatchInterval)
        self.now = now
        self.sleep = sleep
    }

    /// Synchronously binds `localStore` so immediate single-writer mutations can enqueue before
    /// asynchronous cursor hydration (`attach(localStore:)`) finishes.
    public func bind(localStore store: LocalStore) {
        if self.localStore !== store {
            completedCutoverRedirect = nil
        }
        self.localStore = store
    }

    /// Attaches an opened `LocalStore` and hydrates `(cursor, streamId)` from `meta`.
    public func attach(localStore store: LocalStore) async {
        if self.localStore !== store {
            completedCutoverRedirect = nil
        }
        self.localStore = store
        do {
            let syncState = try await store.reader.fetchSyncState()
            if let persistedCursor = syncState.cursor, persistedCursor >= 0 {
                self.cursor = persistedCursor
            }
            if let persistedStream = syncState.streamId, !persistedStream.isEmpty {
                self.streamId = persistedStream
            }
        } catch {
            HCDiagnosticSink.record(
                category: .app,
                level: .error,
                title: "EventRouter failed to hydrate sync cursor from LocalStore",
                detail: error.localizedDescription
            )
        }
    }

    /// Synchronously fences the router against accepting new writes or completing an in-flight
    /// temporary-to-disk cutover once `AccountSession.close` begins, while leaving `serialWriteTail`
    /// intact for `stop()` to drain cleanly.
    public func beginStopping() {
        isStopped = true
    }

    /// Stops streaming timers, clears pending deltas, and waits for every enqueued background
    /// SQLite write transaction to finish before `LocalStore.close()` runs.
    public func stop() async {
        isStopped = true
        streamFlushTask?.cancel()
        streamFlushTask = nil
        pendingStreamDeltasBySession.removeAll()
        lastStreamFlushAtBySession.removeAll()
        abortResyncBuffering()
        await drainPendingWrites()
        await drainTransportCursorMutations()
    }

    /// Waits for all background SQLite write operations enqueued so far to finish committing.
    public func drainPendingWrites() async {
        while let tail = serialWriteTail {
            await tail.value
            if serialWriteTail == tail {
                serialWriteTail = nil
                break
            }
        }
    }

    // MARK: - Sequenced WebSocket Routing (Transactional Single-Writer Path)

    /// Evaluates a `ws_resume_ack` frame. When `.inSync`, persists `(cursor, streamId)` atomically
    /// before advancing in-memory state; when `.gap`, enters resync buffering mode and retains the
    /// target `(nextCursor, streamId)` until backfill completes.
    @discardableResult
    public func handleResumeAck(_ ack: WSResumeAckPayload) async throws -> WSCursorDecision {
        await acquireRouteGate()
        defer { releaseRouteGate() }
        let adoptBaseline = adoptNextSequenceAsBaseline
        adoptNextSequenceAsBaseline = false
        let decision: WSCursorDecision
        if adoptBaseline && !ack.gap {
            // A fresh connection already requested a full sync. Its ack starts a new sequence space.
            decision = .inSync(cursor: ack.latestSeq, streamId: EventSequenceClassifier.normalizedNonEmpty(ack.streamId))
        } else {
            decision = EventSequenceClassifier.classifyResumeAck(ack, currentCursor: cursor, currentStreamId: streamId)
        }
        switch decision {
        case let .inSync(nextCursor, nextStreamId):
            if isBufferingForResync {
                // A gap is already being drained; an in-sync ack must not bypass the buffer.
                // Re-signal it only when no resync is running, so a lost request is retried
                // without cancelling one that is still pulling.
                if !isResyncActive { projectionSink?.eventRouterDidDetectGap(.sequenceJump) }
                return decision
            }
            if let store = localStore {
                let batch = LocalEventWriteBatch(
                    cursorUpdate: LocalCursorUpdate(cursor: nextCursor, streamId: nextStreamId)
                )
                try await commitBatchSerialized(batch, on: store)
            }
            cursor = nextCursor
            streamId = nextStreamId
            enqueueTransportCursorCommit()
            return decision

        case let .gap(nextCursor, nextStreamId, reason):
            let previousGeneration = resyncGeneration
            let resetsEpoch = reason.resetsStreamEpoch || nextCursor < cursor || adoptBaseline
            beginResyncBuffering(targetCursor: nextCursor, targetStreamId: nextStreamId, resetsStreamEpoch: resetsEpoch)
            if resyncGeneration != previousGeneration || !isResyncActive {
                projectionSink?.eventRouterDidDetectGap(reason)
            }
            return decision
        }
    }

    /// Routes one inbound WebSocket frame (sequenced or unsequenced) through the single writer.
    @discardableResult
    public func route(frame: SequencedSocketFrame) async throws -> WSCursorClassification? {
        guard !isStopped else { return nil }
        await acquireRouteGate()
        defer { releaseRouteGate() }
        guard !isStopped else { return nil }

        if isBufferingForResync {
            let epochAction = handleBufferedStreamEpoch(seq: frame.seq, streamId: frame.streamId)
            if case .dropStale = epochAction {
                droppedDuplicateFrameCount += 1
                return nil
            }
            // Only sequenced durable frames wait for the backfill. Lifecycle frames
            // (`.connected`, `.disconnected`, ...) and stream deltas apply now so the UI and the
            // resume handshake keep working while REST catches up.
            if frame.seq != nil, Self.isPersistentMessageEvent(frame.event) {
                if let sessionKey = Self.sessionKeyRequiringStreamFlush(for: frame.event) {
                    flushStreamDeltas(for: sessionKey, beforeTerminal: Self.isTerminalEvent(frame.event))
                }
                appendToResyncBuffer(frame)
            } else {
                recordResyncImmediateRunBoundary(for: frame.event)
                try await applyContiguousOrUnsequenced(event: frame.event, nextCursor: nil, nextStreamId: nil)
            }
            if case let .switchedEpoch(expected, actual) = epochAction {
                projectionSink?.eventRouterDidDetectGap(.streamIdMismatch(expected: expected, actual: actual))
            }
            return nil
        }

        if let seq = frame.seq, adoptNextSequenceAsBaseline {
            adoptNextSequenceAsBaseline = false
            try await applyContiguousOrUnsequenced(
                event: frame.event,
                nextCursor: seq,
                nextStreamId: frame.streamId ?? streamId
            )
            return .contiguous(nextSeq: seq)
        }

        if let seq = frame.seq {
            let classification = EventSequenceClassifier.classifyFrame(
                seq: seq,
                streamId: frame.streamId,
                currentCursor: cursor,
                currentStreamId: streamId
            )
            switch classification {
            case .alreadyApplied:
                droppedDuplicateFrameCount += 1
                return classification

            case let .gap(_, _, reason):
                beginResyncBuffering(targetCursor: nil, targetStreamId: frame.streamId, resetsStreamEpoch: reason.resetsStreamEpoch)
                resyncContiguousSeq = seq
                if Self.isPersistentMessageEvent(frame.event) {
                    if let sessionKey = Self.sessionKeyRequiringStreamFlush(for: frame.event) {
                        flushStreamDeltas(for: sessionKey, beforeTerminal: Self.isTerminalEvent(frame.event))
                    }
                    appendToResyncBuffer(frame)
                } else {
                    recordResyncImmediateRunBoundary(for: frame.event)
                    try await applyContiguousOrUnsequenced(event: frame.event, nextCursor: nil, nextStreamId: nil)
                }
                projectionSink?.eventRouterDidDetectGap(reason)
                return classification

            case let .contiguous(nextSeq):
                try await applyContiguousOrUnsequenced(
                    event: frame.event,
                    nextCursor: nextSeq,
                    nextStreamId: frame.streamId ?? streamId
                )
                return classification
            }
        }

        try await applyContiguousOrUnsequenced(
            event: frame.event,
            nextCursor: nil,
            nextStreamId: nil
        )
        return nil
    }

    /// Enqueues a live `HappyClawSocketEvent` from a synchronous caller so streaming batching and
    /// background SQLite writes still flow exclusively through `EventRouter`.
    /// Only for Demo mode and sessions without a `LocalStore`: the production WebSocket path goes
    /// through `consume(socketFrame:)`. Here write-free events (e.g. `.runFinished`) project
    /// immediately while persisted ones project after commit, so their order is not guaranteed.
    public func routeLiveEventNonBlocking(_ event: HappyClawSocketEvent) {
        guard !isStopped else { return }

        if isBufferingForResync, Self.isPersistentMessageEvent(event) {
            appendToResyncBuffer(SequencedSocketFrame(event: event))
            return
        }

        if case let .streamEvent(chatJid, payload) = event, Self.isHighFrequencyStreamDelta(payload) {
            enqueueStreamDelta(payload, for: chatJid)
            return
        }

        if case .disconnected = event {
            flushAllStreamDeltas()
        } else if case .connected = event {
            flushAllStreamDeltas()
        } else if let sessionKey = Self.sessionKeyRequiringStreamFlush(for: event) {
            flushStreamDeltas(for: sessionKey, beforeTerminal: Self.isTerminalEvent(event))
        }

        if let store = localStore, let batch = Self.makeWriteBatch(for: event, cursorUpdate: nil) {
            // Project only once the SQLite transaction has committed (invariants 2/3).
            enqueueBackgroundWrite(batch, on: store, context: "live-socket-event") { [weak self] in
                self?.projectCommitted(event)
            }
            return
        }

        projectCommitted(event)
    }

    func projectCommitted(_ event: HappyClawSocketEvent) {
        projectionSink?.eventRouterDidCommitSocketEvent(event)
        if let terminalKey = Self.terminalSessionKey(for: event) {
            projectionSink?.eventRouterDidCommitTerminalEvent(for: terminalKey, event: event)
        }
    }

    // MARK: - Streaming Batching Channel (Zero SQLite Writes)

    /// Flushes buffered streaming deltas for a single `sessionKey` synchronously on `@MainActor`.
    public func flushStreamDeltas(for sessionKey: String, beforeTerminal: Bool = false) {
        guard let events = pendingStreamDeltasBySession.removeValue(forKey: sessionKey),
              !events.isEmpty else {
            return
        }
        lastStreamFlushAtBySession[sessionKey] = now()
        projectionSink?.eventRouterDidEmitStreamBatch(
            LiveTurnStreamBatch(
                sessionKey: sessionKey,
                events: events,
                flushedBeforeTerminal: beforeTerminal
            )
        )
    }

    /// Flushes all buffered streaming deltas across every session.
    public func flushAllStreamDeltas() {
        streamFlushTask?.cancel()
        streamFlushTask = nil
        let pending = pendingStreamDeltasBySession
        pendingStreamDeltasBySession.removeAll()
        let flushedAt = now()
        for sessionKey in pending.keys.sorted() {
            if let events = pending[sessionKey], !events.isEmpty {
                lastStreamFlushAtBySession[sessionKey] = flushedAt
                projectionSink?.eventRouterDidEmitStreamBatch(
                    LiveTurnStreamBatch(
                        sessionKey: sessionKey,
                        events: events,
                        flushedBeforeTerminal: false
                    )
                )
            }
        }
    }

    // MARK: - Internal Pipeline Helpers

    func applyContiguousOrUnsequenced(
        event: HappyClawSocketEvent,
        nextCursor: Int64?,
        nextStreamId: String?
    ) async throws {
        // Ignored sequenced frames advance in-memory cursor/streamId without SQLite writes or UI projection.
        if case .ignoredSequencedFrame = event {
            if let nextCursor { cursor = nextCursor }
            if let nextStreamId { streamId = nextStreamId }
            if nextCursor != nil || nextStreamId != nil { enqueueTransportCursorCommit() }
            return
        }

        // High-frequency streaming deltas never write to SQLite.
        if case let .streamEvent(chatJid, payload) = event, Self.isHighFrequencyStreamDelta(payload) {
            recordLiveRunIdentity(for: event)
            enqueueStreamDelta(payload, for: chatJid)
            if let nextCursor { cursor = nextCursor }
            if let nextStreamId { streamId = nextStreamId }
            if nextCursor != nil || nextStreamId != nil { enqueueTransportCursorCommit() }
            return
        }

        // Flush pending streaming deltas before terminal, snapshot, or connection boundary events.
        if case .disconnected = event {
            flushAllStreamDeltas()
        } else if case .connected = event {
            flushAllStreamDeltas()
        } else if let sessionKey = Self.sessionKeyRequiringStreamFlush(for: event) {
            flushStreamDeltas(for: sessionKey, beforeTerminal: Self.isTerminalEvent(event))
        }

        // Record WS `agent_status` removal/recreation BEFORE suspending on SQLite commit so any
        // REST snapshot (including one starting while SQLite is suspended) cannot resurrect it.
        var pendingRemovalKeyForThisEvent: String?
        var removalCommitted = false
        if case let .agentStatus(statusEvent) = event {
            sessionMutationRevision &+= 1
            let sessionKey = SessionAddress.runtimeJid(
                workspaceJid: statusEvent.workspaceJid,
                sessionId: statusEvent.agentId
            )
            if statusEvent.isRemoved {
                pendingRemovalKeys.insert(sessionKey)
                pendingRemovalKeyForThisEvent = sessionKey
                onBeforeSessionRemovalPersist?()
            } else {
                pendingRemovalKeys.remove(sessionKey)
                completedRemovalRevisionByKey.removeValue(forKey: sessionKey)
            }
        }
        defer {
            if let key = pendingRemovalKeyForThisEvent {
                pendingRemovalKeys.remove(key)
                if removalCommitted && !activeSessionSyncRevisions.isEmpty {
                    completedRemovalRevisionByKey[key] = sessionMutationRevision
                }
            }
        }

        let cursorUpdate: LocalCursorUpdate? = nextCursor.map {
            LocalCursorUpdate(cursor: $0, streamId: nextStreamId)
        }
        if let store = localStore,
           let batch = Self.makeWriteBatch(for: event, cursorUpdate: cursorUpdate) {
            try await commitBatchSerialized(batch, on: store)
        }
        removalCommitted = true

        // Advance in-memory cursor/streamId ONLY AFTER SQLite transaction commits.
        if let nextCursor { cursor = nextCursor }
        if let nextStreamId { streamId = nextStreamId }
        if nextCursor != nil || nextStreamId != nil { enqueueTransportCursorCommit() }
        recordLiveRunIdentity(for: event)

        projectionSink?.eventRouterDidCommitSocketEvent(event)
        if let terminalKey = Self.terminalSessionKey(for: event) {
            projectionSink?.eventRouterDidCommitTerminalEvent(for: terminalKey, event: event)
        }
    }

    func enqueueStreamDelta(_ payload: StreamEventPayload, for sessionKey: String) {
        let current = now()
        let batchWindowSeconds = Double(streamBatchInterval.components.seconds)
            + Double(streamBatchInterval.components.attoseconds) / 1e18
        let elapsed = lastStreamFlushAtBySession[sessionKey].map { current.timeIntervalSince($0) }
        let shouldEmitImmediately = pendingStreamDeltasBySession[sessionKey] == nil
            && elapsed.map { $0 >= batchWindowSeconds || $0 < 0 } ?? true

        if shouldEmitImmediately {
            lastStreamFlushAtBySession[sessionKey] = current
            projectionSink?.eventRouterDidEmitStreamBatch(
                LiveTurnStreamBatch(
                    sessionKey: sessionKey,
                    events: [payload],
                    flushedBeforeTerminal: false
                )
            )
            return
        }

        pendingStreamDeltasBySession[sessionKey, default: []].append(payload)
        guard streamFlushTask == nil else { return }
        let delay = streamBatchInterval
        let sleepFn = self.sleep
        streamFlushTask = Task { @MainActor [weak self] in
            do {
                try await sleepFn(delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, !self.isStopped else { return }
            self.streamFlushTask = nil
            self.flushAllStreamDeltas()
        }
    }

    func resolveWriteTargetStore(captured: LocalStore) -> LocalStore {
        if let redirect = completedCutoverRedirect,
           ObjectIdentifier(captured) == redirect.sourceStoreID,
           let target = redirect.targetStore,
           self.localStore === target {
            return target
        }
        return captured
    }

    func commitBatchSerialized(
        _ batch: LocalEventWriteBatch,
        on store: LocalStore
    ) async throws {
        try await commitSerialized(on: store) { target in
            try await target.writer.commitEventBatch(batch)
        }
    }

    /// Persists the server user ID for this account. Passing nil or an empty ID clears it.
    public func commitAccountUserId(_ userId: String?) async throws {
        guard !isStopped, let store = localStore else { return }
        try await commitSerialized(on: store) { target in
            try await target.writer.setAccountUserId(userId)
        }
    }

    private func commitSerialized(
        on store: LocalStore,
        operation: @escaping @Sendable (LocalStore) async throws -> Void
    ) async throws {
        // Chained onto the same serial tail as background writes, so ordering stays strictly FIFO.
        let previous = serialWriteTail
        let commit = Task<Result<Void, any Error>, Never> { @MainActor in
            await previous?.value
            let targetStore = self.resolveWriteTargetStore(captured: store)
            do {
                try await operation(targetStore)
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        serialWriteTail = Task { @MainActor in _ = await commit.value }
        if case let .failure(error) = await commit.value {
            HCDiagnosticSink.record(
                category: .app,
                level: .error,
                title: "EventRouter SQLite commit failed; transaction rolled back",
                detail: error.localizedDescription
            )
            throw error
        }
    }

    func enqueueBackgroundWrite(
        _ batch: LocalEventWriteBatch,
        on store: LocalStore,
        context: String,
        onCommitted: (@MainActor () -> Void)? = nil
    ) {
        enqueueSerialOperation(on: store, context: context, onSuccess: onCommitted) { resolvedStore in
            try await resolvedStore.writer.commitEventBatch(batch)
        }
    }

    func enqueueSerialOperation(
        on store: LocalStore,
        context: String,
        onSuccess: (@MainActor () -> Void)? = nil,
        operation: @escaping @Sendable (LocalStore) async throws -> Void
    ) {
        let previous = serialWriteTail
        let next = Task<Void, Never> { @MainActor in
            await previous?.value
            let targetStore = self.resolveWriteTargetStore(captured: store)
            do {
                try await operation(targetStore)
                onSuccess?()
            } catch {
                HCDiagnosticSink.record(
                    category: .app,
                    level: .error,
                    title: "EventRouter background SQLite write failed",
                    detail: "context=\(context) error=\(error.localizedDescription)"
                )
            }
        }
        serialWriteTail = next
    }

    // MARK: - Event Classification Helpers

    public static func isHighFrequencyStreamDelta(_ payload: StreamEventPayload) -> Bool {
        payload.eventType == "text_delta"
            || payload.eventType == "thinking_delta"
            || payload.eventType == "tool_progress"
    }

    static func isEphemeralMessage(_ message: ChatMessage) -> Bool {
        message.isEphemeralLocalPlaceholder
    }

    static func isPersistentMessageEvent(_ event: HappyClawSocketEvent) -> Bool {
        switch event {
        case .newMessage, .messageDeleted, .messageTrace, .agentReply, .runFinished, .agentError, .agentStatus:
            return true
        default:
            return false
        }
    }

    static func isTerminalEvent(_ event: HappyClawSocketEvent) -> Bool {
        terminalSessionKey(for: event) != nil
    }

    static func terminalSessionKey(for event: HappyClawSocketEvent) -> String? {
        switch event {
        case let .newMessage(chatJid, message) where message.isFromMe && isTerminalAssistantSourceKind(message.sourceKind):
            return chatJid
        case let .runFinished(chatJid, _):
            return chatJid
        case let .agentError(chatJid, _, _):
            return chatJid
        default:
            return nil
        }
    }

    static func sessionKeyRequiringStreamFlush(for event: HappyClawSocketEvent) -> String? {
        switch event {
        case let .newMessage(chatJid, message) where message.isFromMe:
            return chatJid
        case let .agentReply(chatJid, _, _),
             let .runFinished(chatJid, _),
             let .agentError(chatJid, _, _),
             let .streamSnapshot(chatJid, _, _),
             let .runStarted(chatJid, _):
            return chatJid
        case let .streamEvent(chatJid, payload) where !isHighFrequencyStreamDelta(payload):
            return chatJid
        default:
            return nil
        }
    }

    static func isTerminalAssistantSourceKind(_ sourceKind: String?) -> Bool {
        guard let sourceKind, !sourceKind.isEmpty else { return true }
        switch sourceKind {
        case "sdk_final",
             "proactive_sdk_fallback",
             "interrupt_partial",
             "overflow_partial",
             "compact_partial",
             "scheduled_task_result",
             "legacy":
            return true
        default:
            return false
        }
    }

    static func makeWriteBatch(
        for event: HappyClawSocketEvent,
        cursorUpdate: LocalCursorUpdate?
    ) -> LocalEventWriteBatch? {
        var batch = LocalEventWriteBatch(cursorUpdate: cursorUpdate)
        var hasMutation = cursorUpdate != nil

        switch event {
        case let .newMessage(chatJid, message):
            if !isEphemeralMessage(message) {
                let coveredRange = inferCoverageInterval(from: [message])
                batch.messageBatches.append(
                    LocalMessageUpsert(
                        sessionKey: chatJid,
                        messages: [message],
                        coveredRange: coveredRange,
                        replaceAll: false
                    )
                )
                if message.chatJid == chatJid, message.isEligibleForOutgoingEchoMatch,
                   let clientId = message.clientMessageId, !clientId.isEmpty {
                    batch.removedOutboxMatches.append(
                        LocalOutboxRemoval(sessionKey: chatJid, clientMessageId: clientId)
                    )
                }
                hasMutation = true
            }

        case let .messageDeleted(chatJid, messageId):
            batch.deletedMessages.append(LocalMessageDeletion(sessionKey: chatJid, serverMessageId: messageId))
            hasMutation = true

        case let .agentStatus(statusEvent) where statusEvent.isRemoved:
            let sessionKey = SessionAddress.runtimeJid(
                workspaceJid: statusEvent.workspaceJid,
                sessionId: statusEvent.agentId
            )
            batch.deletedSessionKeys.append(sessionKey)
            hasMutation = true

        default:
            break
        }

        return hasMutation ? batch : nil
    }

    nonisolated public static func inferCoverageInterval(from messages: [ChatMessage]) -> LocalCoverageInterval? {
        let sequences = messages.compactMap(\.ingestSequence)
        guard let minSeq = sequences.min(), let maxSeq = sequences.max() else {
            return nil
        }
        return LocalCoverageInterval(uncheckedFrom: minSeq, to: maxSeq)
    }
}
