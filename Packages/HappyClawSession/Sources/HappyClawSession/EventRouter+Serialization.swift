import Foundation
import HappyClawCore
import HappyClawKit

@MainActor
extension EventRouter {
    // MARK: - Routing Gate (FIFO, re-entrancy safe)

    func acquireRouteGate() async {
        guard routeGateHeld else {
            routeGateHeld = true
            return
        }
        await withCheckedContinuation { routeGateWaiters.append($0) }
    }

    func releaseRouteGate() {
        if routeGateWaiters.isEmpty {
            routeGateHeld = false
        } else {
            // Hand the gate straight to the next waiter so ordering stays FIFO.
            routeGateWaiters.removeFirst().resume()
        }
    }

    // MARK: - Ordered Transport Cursor Mutations & Stream/Run Epoch Helpers

    func enqueueTransportCursorCommit() {
        transportCursorGeneration &+= 1
        let gen = transportCursorGeneration
        let seq = cursor
        let sid = streamId
        guard let handler = onTransportCursorMutation else { return }
        let previous = transportCursorTaskTail
        transportCursorTaskTail = Task { @MainActor in
            await previous?.value
            await handler(seq, sid, gen)
        }
    }

    func enqueueTransportCursorInvalidation() {
        transportCursorGeneration &+= 1
        let gen = transportCursorGeneration
        guard let handler = onTransportCursorMutation else { return }
        let previous = transportCursorTaskTail
        transportCursorTaskTail = Task { @MainActor in
            await previous?.value
            await handler(nil, nil, gen)
        }
    }

    public func drainTransportCursorMutations() async {
        while let tail = transportCursorTaskTail {
            await tail.value
            if transportCursorTaskTail == tail {
                transportCursorTaskTail = nil
                break
            }
        }
    }

    func appendToResyncBuffer(_ frame: SequencedSocketFrame) {
        if resyncBuffer.count >= budget.maxBufferedFrames {
            bufferedFrameOverflowCount += 1
            resyncBufferDroppedFrame = true
            resyncBuffer.removeFirst()
            HCDiagnosticSink.record(
                category: .websocket,
                level: .warning,
                title: "EventRouter resync buffer reached capacity",
                detail: "maxBufferedFrames=\(budget.maxBufferedFrames) droppedOldest=\(bufferedFrameOverflowCount)"
            )
        }
        let epoch = Self.runBoundarySessionKey(for: frame.event).flatMap { resyncRunEpochBySessionKey[$0] } ?? 0
        resyncBuffer.append((frame: frame, runEpoch: epoch))
    }

    enum BufferedEpochAction {
        case dropStale
        case keepCurrent
        case switchedEpoch(expected: String, actual: String)
    }

    /// Evaluates stream epoch compatibility for a frame arriving while buffering.
    func handleBufferedStreamEpoch(seq: Int64?, streamId incomingStreamId: String?) -> BufferedEpochAction {
        if let incoming = EventSequenceClassifier.normalizedNonEmpty(incomingStreamId),
           let target = pendingResyncTargetStreamId,
           incoming != target {
            if incoming == streamId {
                // Stale frame from the pre-reset stream; drop before buffering or projection.
                return .dropStale
            }
            // Newer stream epoch arrived mid-buffering: discard superseded-stream buffer & epochs
            // and bump `resyncGeneration` so any in-flight backfill for the old epoch is fenced,
            // then caller signals `eventRouterDidDetectGap` so a replacement backfill drains it.
            resyncBuffer.removeAll()
            resyncBufferDroppedFrame = false
            resyncBackfilledSessions.removeAll()
            pendingResyncTargetStreamId = incoming
            pendingResyncTargetCursor = nil
            resyncFollowUpTargetCursor = nil
            resyncIsStreamReset = true
            resyncContiguousSeq = seq
            resyncSequenceFrozen = false
            seedResyncRunTrackingFromLiveRuns()
            resyncGeneration += 1
            armResyncWatchdog(generation: resyncGeneration)
            return .switchedEpoch(expected: target, actual: incoming)
        }
        if let seq {
            observeBufferedSequence(seq, streamId: incomingStreamId)
        }
        return .keepCurrent
    }

    func observeBufferedSequence(_ seq: Int64, streamId incomingStreamId: String? = nil) {
        if let incoming = EventSequenceClassifier.normalizedNonEmpty(incomingStreamId),
           let target = pendingResyncTargetStreamId,
           incoming != target {
            if incoming == streamId { return }
            resyncBuffer.removeAll()
            resyncBufferDroppedFrame = false
            resyncBackfilledSessions.removeAll()
            pendingResyncTargetStreamId = incoming
            pendingResyncTargetCursor = nil
            resyncFollowUpTargetCursor = nil
            resyncIsStreamReset = true
            resyncContiguousSeq = seq
            resyncSequenceFrozen = false
            seedResyncRunTrackingFromLiveRuns()
            resyncGeneration += 1
            armResyncWatchdog(generation: resyncGeneration)
            return
        }
        if let run = resyncContiguousSeq {
            let (nextExpected, overflow) = run.addingReportingOverflow(1)
            if !overflow && seq == nextExpected && !resyncSequenceFrozen {
                resyncContiguousSeq = seq
            } else if overflow || seq > nextExpected {
                resyncSequenceFrozen = true
            }
            return
        }
        if let target = pendingResyncTargetCursor {
            guard seq > target else { return }
            let (nextExpected, overflow) = target.addingReportingOverflow(1)
            if !overflow && seq == nextExpected && !resyncSequenceFrozen {
                resyncContiguousSeq = seq
            } else {
                resyncSequenceFrozen = true
            }
            return
        }
        resyncContiguousSeq = seq
    }

    private static let maxRecentRunIdsPerSession = 16

    /// Registers a server-issued `runId` learned out-of-band (e.g. REST `disposition == "started"`
    /// receipt) so a delayed matching WS `run_started` during gap buffering is recognized as the
    /// same run instead of bumping the run epoch and suppressing that run's buffered terminal event.
    public func noteKnownRunId(_ runId: String?, for sessionKey: String) {
        guard let normalized = EventSequenceClassifier.normalizedNonEmpty(runId) else { return }
        rememberLiveRunId(normalized, for: sessionKey)
        if isBufferingForResync {
            resyncSeenRunIdsBySessionKey[sessionKey, default: []].insert(normalized)
            if resyncObservedRunIdBySessionKey[sessionKey] == nil {
                resyncObservedRunIdBySessionKey[sessionKey] = normalized
            }
        }
    }

    func rememberLiveRunId(_ runId: String, for chatJid: String) {
        var recent = recentLiveRunIdsBySessionKey[chatJid] ?? []
        if let idx = recent.firstIndex(of: runId) {
            recent.remove(at: idx)
        }
        recent.append(runId)
        if recent.count > Self.maxRecentRunIdsPerSession {
            recent.removeFirst(recent.count - Self.maxRecentRunIdsPerSession)
        }
        recentLiveRunIdsBySessionKey[chatJid] = recent
    }

    func seedResyncRunTrackingFromLiveRuns() {
        resyncRunEpochBySessionKey.removeAll()
        resyncObservedRunIdBySessionKey = Dictionary(
            recentLiveRunIdsBySessionKey.compactMap { key, list -> (String, String)? in
                guard let latest = list.last else { return nil }
                return (key, latest)
            },
            uniquingKeysWith: { _, latest in latest }
        )
        resyncSeenRunIdsBySessionKey = Dictionary(
            recentLiveRunIdsBySessionKey.map { ($0.key, Set($0.value)) },
            uniquingKeysWith: { existing, latest in existing.union(latest) }
        )
    }

    func recordLiveRunIdentity(for event: HappyClawSocketEvent) {
        switch event {
        case let .runStarted(chatJid, runId):
            if let normalized = EventSequenceClassifier.normalizedNonEmpty(runId) {
                rememberLiveRunId(normalized, for: chatJid)
            }
        case let .streamEvent(chatJid, payload):
            let isNested = (payload.isNested == true) || !(payload.parentToolUseId?.isEmpty ?? true)
            guard !isNested, let normalized = EventSequenceClassifier.normalizedNonEmpty(payload.runId) else { return }
            rememberLiveRunId(normalized, for: chatJid)
        case let .streamSnapshot(chatJid, runId, _):
            if let normalized = EventSequenceClassifier.normalizedNonEmpty(runId) {
                rememberLiveRunId(normalized, for: chatJid)
            }
        case let .activeRunSnapshot(runs, _, _):
            for run in runs {
                if let normalized = EventSequenceClassifier.normalizedNonEmpty(run.runId) {
                    rememberLiveRunId(normalized, for: run.chatJid)
                }
            }
        case let .runFinished(chatJid, runId), let .agentError(chatJid, _, runId):
            if let normalized = EventSequenceClassifier.normalizedNonEmpty(runId) {
                rememberLiveRunId(normalized, for: chatJid)
            }
        default:
            break
        }
    }

    static func runBoundarySessionKey(for event: HappyClawSocketEvent) -> String? {
        switch event {
        case let .agentError(chatJid, _, _),
             let .runFinished(chatJid, _),
             let .runStarted(chatJid, _),
             let .agentReply(chatJid, _, _),
             let .streamSnapshot(chatJid, _, _),
             let .streamEvent(chatJid, _):
            return chatJid
        default:
            return nil
        }
    }

    func recordResyncImmediateRunBoundary(for event: HappyClawSocketEvent) {
        func advanceIfNewRun(_ rawRunId: String?, for chatJid: String, allowUntaggedAdvance: Bool) {
            if let normalized = EventSequenceClassifier.normalizedNonEmpty(rawRunId) {
                // Ignore duplicate run_started / delta for the same or already-seen run so a
                // legitimate buffered terminal event for that run is never suppressed.
                guard resyncObservedRunIdBySessionKey[chatJid] != normalized,
                      resyncSeenRunIdsBySessionKey[chatJid]?.contains(normalized) != true else {
                    return
                }
                resyncObservedRunIdBySessionKey[chatJid] = normalized
                resyncSeenRunIdsBySessionKey[chatJid, default: []].insert(normalized)
                rememberLiveRunId(normalized, for: chatJid)
                resyncRunEpochBySessionKey[chatJid, default: 0] &+= 1
            } else if allowUntaggedAdvance {
                resyncObservedRunIdBySessionKey.removeValue(forKey: chatJid)
                resyncRunEpochBySessionKey[chatJid, default: 0] &+= 1
            }
        }
        switch event {
        case let .runStarted(chatJid, runId):
            advanceIfNewRun(runId, for: chatJid, allowUntaggedAdvance: true)
        case let .streamEvent(chatJid, payload):
            let isNested = (payload.isNested == true) || !(payload.parentToolUseId?.isEmpty ?? true)
            guard !isNested else { return }
            advanceIfNewRun(payload.runId, for: chatJid, allowUntaggedAdvance: false)
        case let .streamSnapshot(chatJid, runId, _):
            advanceIfNewRun(runId, for: chatJid, allowUntaggedAdvance: false)
        case let .activeRunSnapshot(runs, _, _):
            for run in runs {
                advanceIfNewRun(run.runId, for: run.chatJid, allowUntaggedAdvance: false)
            }
        default:
            break
        }
    }

    // MARK: - Connection Lifecycle

    /// A fresh (non-resuming) connection starts a new server sequence for this client: the next
    /// sequenced frame becomes the baseline instead of being compared with the persisted cursor.
    /// The full domain resync triggered by `.socketConnected` covers anything missed meanwhile.
    public func beginFreshConnection() {
        flushAllStreamDeltas()
        resyncBackfilledSessions.removeAll()
        abortResyncBuffering()
        adoptNextSequenceAsBaseline = true
    }

    /// Leaves resync buffering without replaying. Buffered frames are dropped; the cursor keeps
    /// its last committed value, so the next sequenced frame re-detects the gap.
    public func abortResyncBuffering() {
        isBufferingForResync = false
        resyncBuffer.removeAll()
        pendingResyncTargetCursor = nil
        pendingResyncTargetStreamId = nil
        resyncFollowUpTargetCursor = nil
        resyncIsStreamReset = false
        resyncBackfilledSessions.removeAll()
        resyncRunEpochBySessionKey.removeAll()
        resyncObservedRunIdBySessionKey.removeAll()
        resyncSeenRunIdsBySessionKey.removeAll()
        resyncContiguousSeq = nil
        resyncSequenceFrozen = false
        resyncBufferDroppedFrame = false
        resyncGeneration += 1
        resyncWatchdogTask?.cancel()
        resyncWatchdogTask = nil
    }

    /// Routes one frame from `HappyClawWebSocketClient.frames()`: a `ws_resume_ack` goes through
    /// `handleResumeAck`, everything else through `route(frame:)`. An in-sync ack is projected
    /// once as `.resumed(gap: false)`; a gap ack is reported only through `eventRouterDidDetectGap`,
    /// so each reconnect triggers at most one resync.
    public func route(socketFrame frame: HappyClawSocketFrame) async throws {
        if let ack = frame.resumeAck {
            let decision = try await handleResumeAck(WSResumeAckPayload(
                afterSeq: ack.afterSeq,
                latestSeq: ack.latestSeq,
                replayed: ack.replayed,
                gap: ack.gap,
                streamId: ack.streamId
            ))
            if case .inSync = decision {
                projectCommitted(.resumed(replayed: ack.replayed, gap: false))
            }
            return
        }
        try await route(frame: SequencedSocketFrame(seq: frame.seq, streamId: frame.streamId, event: frame.event))
    }

    /// Serial consumer for the production WebSocket loop: one frame at a time, in arrival order.
    /// A fresh connection resets the sequence baseline before its lifecycle event is routed.
    ///
    /// Transport resume-cursor updates are serialized through `onTransportCursorMutation` (or the
    /// optional standalone callbacks when `onTransportCursorMutation == nil`). A SQLite commit
    /// failure invalidates the transport cursor, retains any failed durable frame in the resync
    /// buffer so backfill replays it atomically (never advancing past it unapplied), and triggers
    /// an authoritative `.persistenceFailure` resync.
    @discardableResult
    public func consume(
        socketFrame frame: HappyClawSocketFrame,
        acknowledgeCursor: (@Sendable (Int64, String?) async -> Void)? = nil,
        invalidateCursor: (@Sendable () async -> Void)? = nil
    ) async -> Bool {
        if case .connected(resuming: false) = frame.event {
            beginFreshConnection()
        }
        let cursorBefore = cursor
        let streamBefore = streamId
        let wasAdoptingBaseline = adoptNextSequenceAsBaseline
        do {
            try await route(socketFrame: frame)
            await drainTransportCursorMutations()
            if onTransportCursorMutation == nil,
               !isBufferingForResync,
               frame.seq != nil || frame.resumeAck != nil,
               cursor != cursorBefore || streamId != streamBefore {
                await acknowledgeCursor?(cursor, streamId)
            }
            return true
        } catch {
            HCDiagnosticSink.record(
                category: .websocket,
                level: .error,
                title: "EventRouter failed to route WebSocket frame",
                detail: "seq=\(frame.seq.map(String.init) ?? "nil") error=\(error.localizedDescription)"
            )
            enqueueTransportCursorInvalidation()
            await drainTransportCursorMutations()
            if onTransportCursorMutation == nil {
                await invalidateCursor?()
            }
            if !isStopped,
               frame.seq != nil || frame.resumeAck != nil || Self.isPersistentMessageEvent(frame.event) {
                await acquireRouteGate()
                defer { releaseRouteGate() }
                if let ack = frame.resumeAck {
                    let resetsEpoch = wasAdoptingBaseline
                        || ack.latestSeq < cursor
                        || (EventSequenceClassifier.normalizedNonEmpty(ack.streamId) != nil
                            && streamId != nil
                            && EventSequenceClassifier.normalizedNonEmpty(ack.streamId) != streamId)
                    beginResyncBuffering(
                        targetCursor: ack.latestSeq,
                        targetStreamId: ack.streamId,
                        resetsStreamEpoch: resetsEpoch
                    )
                } else {
                    let incomingStream = EventSequenceClassifier.normalizedNonEmpty(frame.streamId)
                    let resetsEpoch = wasAdoptingBaseline
                        || (frame.seq.map { $0 <= cursor } ?? false)
                        || (incomingStream != nil && streamId != nil && incomingStream != streamId)
                    if !isBufferingForResync {
                        beginResyncBuffering(targetCursor: nil, targetStreamId: frame.streamId, resetsStreamEpoch: resetsEpoch)
                    }
                    if Self.isPersistentMessageEvent(frame.event) {
                        // Retain the failed durable frame in arrival order so backfill replays it
                        // atomically with subsequent frames instead of advancing the cursor past it.
                        let sequenced = SequencedSocketFrame(seq: frame.seq, streamId: frame.streamId, event: frame.event)
                        if let seq = frame.seq {
                            observeBufferedSequence(seq, streamId: frame.streamId)
                        }
                        appendToResyncBuffer(sequenced)
                    } else if frame.seq != nil {
                        // Non-persistent sequenced frame failed before commit: freeze cursor advance
                        // so recovery covers it instead of skipping ahead.
                        resyncSequenceFrozen = true
                        resyncBufferDroppedFrame = true
                    }
                }
                projectionSink?.eventRouterDidDetectGap(.persistenceFailure)
            }
            return false
        }
    }

    // MARK: - Account User-ID Recreation Reset & Atomic In-Memory -> Disk Cutover

    /// Resets transient router sequence/stream state, detaches any pending background write tail
    /// that captured the previous `LocalStore`, and binds a temporary (or `nil`) `LocalStore`
    /// synchronously when the server resolves the same `(serverURL, username)` to a new `user.id`.
    @discardableResult
    public func resetForAccountUserChange(temporaryStore: LocalStore?) -> Task<Void, Never>? {
        streamFlushTask?.cancel()
        streamFlushTask = nil
        pendingStreamDeltasBySession.removeAll()
        lastStreamFlushAtBySession.removeAll()
        abortResyncBuffering()
        resyncBackfilledSessions.removeAll()
        recentLiveRunIdsBySessionKey.removeAll()
        cursor = 0
        streamId = nil
        adoptNextSequenceAsBaseline = true
        completedCutoverRedirect = nil
        let detachedTail = serialWriteTail
        serialWriteTail = nil
        localStore = temporaryStore
        return detachedTail
    }

    private enum CutoverCommitOutcome {
        case committed
        case declined
        case failed(error: any Error, detail: String)
    }

    /// Atomically drains any pending writes targeting `memoryStore`, migrates all rows accumulated
    /// in `memoryStore` during an async disk reset into `reopenedStore` in causal FIFO order ahead
    /// of subsequent writes, and switches `localStore` to `reopenedStore` only after the migration
    /// snapshot has committed.
    ///
    /// Returns `false` without mutating `reopenedStore` if the router was stopped or `localStore`
    /// was already superseded by a newer reset epoch (`self.localStore !== memoryStore`).
    @discardableResult
    public func cutoverTemporaryInMemoryStore(
        _ memoryStore: LocalStore,
        to reopenedStore: LocalStore
    ) async throws -> Bool {
        guard !isStopped else { return false }
        await acquireRouteGate()
        defer { releaseRouteGate() }
        guard !isStopped, self.localStore === memoryStore else { return false }

        // Keep `self.localStore` pointing at `memoryStore` until `migrationCommit` has drained
        // `previousTail` and committed the snapshot to `reopenedStore`:
        // 1. If `migrationCommit` fails, `self.localStore` was never switched to `reopenedStore`,
        //    so any REST writes enqueued during cutover remain safely targeted at `memoryStore`.
        // 2. If `migrationCommit` succeeds, it switches `self.localStore = reopenedStore` and records
        //    `completedCutoverRedirect` on `@MainActor` before returning, so any trailing writes
        //    queued behind `migrationCommit` during its suspension redirect onto `reopenedStore`
        //    strictly after the migrated snapshot.
        let previousTail = serialWriteTail
        let migrationCommit = Task<CutoverCommitOutcome, Never> { @MainActor in
            await previousTail?.value
            guard !self.isStopped, self.localStore === memoryStore else {
                return .declined
            }
            var stageDetail = "stage=precheck"
            do {
                if memoryStore.isClosed || reopenedStore.isClosed {
                    stageDetail = "stage=precheck memoryClosed=\(memoryStore.isClosed) reopenedClosed=\(reopenedStore.isClosed)"
                    throw LocalStoreError.storeClosed
                }
                stageDetail = "stage=snapshot"
                let snapshot = try await memoryStore.reader.snapshotAllContentsForCutover()
                let messageCount = snapshot.messageBatches.reduce(0) { $0 + $1.messages.count }
                let entitySummary = "hasMutations=\(snapshot.hasMutations) workspaces=\(snapshot.workspacesSnapshotUpdate?.count ?? 0) sessions=\(snapshot.upsertedSessions.count) messages=\(messageCount) outbox=\(snapshot.enqueuedOutbox.count) anchors=\(snapshot.readAnchorUpdates.count)"
                if snapshot.hasMutations {
                    stageDetail = "stage=commit \(entitySummary)"
                    try await reopenedStore.writer.commitEventBatch(snapshot)
                }
                stageDetail = "stage=fetchSyncState \(entitySummary)"
                let syncState = try await reopenedStore.reader.fetchSyncState()
                guard !self.isStopped, self.localStore === memoryStore else {
                    return .declined
                }
                self.completedCutoverRedirect = CompletedCutoverRedirect(
                    sourceStoreID: ObjectIdentifier(memoryStore),
                    targetStore: reopenedStore
                )
                self.localStore = reopenedStore
                if let persistedCursor = syncState.cursor, persistedCursor > self.cursor {
                    self.cursor = persistedCursor
                }
                if let persistedStream = syncState.streamId, !persistedStream.isEmpty, self.streamId == nil {
                    self.streamId = persistedStream
                }
                return .committed
            } catch {
                return .failed(error: error, detail: stageDetail)
            }
        }
        serialWriteTail = Task { @MainActor in _ = await migrationCommit.value }

        switch await migrationCommit.value {
        case .committed:
            return true
        case .declined:
            return false
        case let .failed(error, detail):
            HCDiagnosticSink.record(
                category: .app,
                level: .error,
                title: "EventRouter failed to cut over temporary in-memory LocalStore to disk",
                detail: "\(detail) error=\(error.localizedDescription)"
            )
            throw error
        }
    }
}
