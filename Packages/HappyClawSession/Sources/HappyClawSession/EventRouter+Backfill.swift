import Foundation
import HappyClawCore
import HappyClawKit

@MainActor
extension EventRouter {
    // MARK: - Resync Buffering & Budgeted Gap Backfill

    /// Switches the router into resync buffering mode so real-time frames arriving while REST
    /// backfill is in flight are queued and replayed after REST data commits.
    public func beginResyncBuffering(
        targetCursor: Int64? = nil,
        targetStreamId: String? = nil,
        resetsStreamEpoch: Bool = false,
        preservedBackfilledSessions: Set<String> = [],
        preserveDroppedFrameFence: Bool = false
    ) {
        let normalizedTargetStream = EventSequenceClassifier.normalizedNonEmpty(targetStreamId)
        let isSamePendingResetTarget: Bool = {
            guard isBufferingForResync, resyncIsStreamReset else { return false }
            if let incoming = normalizedTargetStream, let pending = pendingResyncTargetStreamId {
                return incoming == pending
            }
            if normalizedTargetStream == nil && pendingResyncTargetStreamId == nil,
               let incomingCursor = targetCursor,
               let pendingCursor = pendingResyncTargetCursor {
                return incomingCursor >= pendingCursor
            }
            return false
        }()
        let streamChangedWhileBuffering = isBufferingForResync && !isSamePendingResetTarget && (
            resetsStreamEpoch
            || (normalizedTargetStream != nil && pendingResyncTargetStreamId != nil && normalizedTargetStream != pendingResyncTargetStreamId)
            || (normalizedTargetStream != nil && streamId != nil && normalizedTargetStream != streamId && !resyncIsStreamReset)
        )
        let wasBuffering = isBufferingForResync
        if !isBufferingForResync {
            isBufferingForResync = true
            resyncContiguousSeq = nil
            resyncSequenceFrozen = preserveDroppedFrameFence
            resyncBufferDroppedFrame = preserveDroppedFrameFence
            resyncIsStreamReset = resetsStreamEpoch
            resyncBackfilledSessions = preservedBackfilledSessions
            seedResyncRunTrackingFromLiveRuns()
            resyncGeneration += 1
            armResyncWatchdog(generation: resyncGeneration)
        } else if streamChangedWhileBuffering {
            // Stream epoch changed mid-buffering: discard superseded-stream buffered mutations,
            // run tracking, and bump `resyncGeneration` so any in-flight backfill for the old
            // epoch is immediately fenced and cannot commit stale data onto the new stream.
            resyncBuffer.removeAll()
            resyncBufferDroppedFrame = preserveDroppedFrameFence
            resyncBackfilledSessions = preservedBackfilledSessions
            resyncIsStreamReset = true
            resyncContiguousSeq = nil
            resyncSequenceFrozen = preserveDroppedFrameFence
            pendingResyncTargetCursor = nil
            resyncFollowUpTargetCursor = nil
            seedResyncRunTrackingFromLiveRuns()
            resyncGeneration += 1
            armResyncWatchdog(generation: resyncGeneration)
        }
        if let targetCursor {
            // Never advance an already-established buffering episode's target cursor on a repeated
            // handshake (including episodes started by a live sequence jump where targetCursor was
            // nil): frames past the current episode's range were neither buffered nor covered by an
            // already-started REST fetch. Record the higher target for an immediate follow-up pass.
            if !wasBuffering || streamChangedWhileBuffering {
                pendingResyncTargetCursor = targetCursor
            } else if targetCursor > (resyncContiguousSeq ?? pendingResyncTargetCursor ?? cursor) {
                resyncFollowUpTargetCursor = max(resyncFollowUpTargetCursor ?? targetCursor, targetCursor)
            }
        }
        if let normalizedTargetStream {
            pendingResyncTargetStreamId = normalizedTargetStream
        }
    }

    /// `SyncCoordinator`'s executor brackets each resync (pull and backfill) with these calls.
    public func resyncDidStart() { resyncInFlightCount += 1 }
    public func resyncDidFinish() { resyncInFlightCount = max(0, resyncInFlightCount - 1) }

    var isResyncActive: Bool { resyncInFlightCount > 0 || isBackfillRunning }

    /// Buffering must never outlive a lost resync request: if no backfill has taken over when the
    /// watchdog fires, drop the buffer (the cursor stays put) and ask for a resync again.
    func armResyncWatchdog(generation: Int) {
        resyncWatchdogTask?.cancel()
        let delay = resyncWatchdogDelay
        resyncWatchdogTask = Task { [weak self] in
            do { try await delay() } catch { return }
            guard let self, self.resyncGeneration == generation,
                  self.isBufferingForResync, !self.isStopped else { return }
            if self.isResyncActive {
                // A slow pull or backfill is still working on it: wait another period.
                self.armResyncWatchdog(generation: generation)
                return
            }
            self.abortResyncBuffering()
            self.projectionSink?.eventRouterDidDetectGap(.sequenceJump)
        }
    }

    /// Executes a budgeted gap backfill across `sessions`, commits REST pages into `LocalStore`,
    /// then replays buffered live frames with `server_message_id` deduplication and advances
    /// `(cursor, streamId)` atomically in the final commit.
    ///
    /// When `budget.maxPages` (default 3) or `budget.maxHoles` (default 2) is exhausted, or when
    /// a session fetch fails, remaining uncovered intervals stay open in `coverage` so the UI
    /// continues offering "Load older messages" instead of silently skipping history.
    public func performResyncBackfill(
        sessions: [String],
        fetchPage: @escaping @Sendable (_ sessionKey: String, _ beforeSequence: Int?) async throws -> ResyncBackfillPage
    ) async throws -> ResyncBackfillOutcome {
        // Single flight per resync generation: a duplicate caller for the same generation exits
        // early, while a replacement resync after a stream epoch bump immediately takes ownership.
        if !isBufferingForResync {
            beginResyncBuffering()
        }
        let generation = resyncGeneration
        guard activeBackfillGeneration != generation else {
            return ResyncBackfillOutcome(
                pagesFetched: 0, holesFilled: 0, remainingGapsBySession: [:], budgetExhausted: false,
                replayedBufferedFrames: 0, deduplicatedMessageCount: 0, failedSessions: [:]
            )
        }
        let targetStore = localStore
        func checkBackfillTarget() throws {
            guard !isStopped, resyncGeneration == generation, localStore === targetStore else {
                throw CancellationError()
            }
        }
        // A thrown commit or dedup lookup must never leave live frames buffered forever.
        var finishedBuffering = false
        activeBackfillGeneration = generation
        defer {
            if activeBackfillGeneration == generation { activeBackfillGeneration = nil }
            if !finishedBuffering, resyncGeneration == generation { abortResyncBuffering() }
        }

        var pagesFetched = 0
        var holesFilled = 0
        var budgetExhausted = false
        var skippedSessionsDueToBudget = false
        var failedSessions: [String: String] = [:]
        var persistedIdsBySession: [String: Set<String>] = [:]

        // Preserve progress across budget-limited passes so >maxPages visible sessions converge
        // instead of re-fetching the first maxPages sessions indefinitely.
        let pendingSessions = sessions.filter { !resyncBackfilledSessions.contains($0) }
        let orderedSessions = pendingSessions.isEmpty ? sessions : pendingSessions
        var fetchedLatestThisPass: [String] = []

        // Phase 1: Fetch the latest page for each uncovered visible session first so historical
        // hole filling on one session never starves another visible session's latest page.
        for sessionKey in orderedSessions {
            try checkBackfillTarget()
            if pagesFetched >= budget.maxPages {
                budgetExhausted = true
                skippedSessionsDueToBudget = true
                break
            }
            do {
                let latestPage = try await fetchPage(sessionKey, nil)
                try checkBackfillTarget()
                pagesFetched += 1
                try await commitBackfillPage(latestPage)
                try checkBackfillTarget()
                for msg in latestPage.messages {
                    persistedIdsBySession[sessionKey, default: []].insert(msg.id)
                }
                fetchedLatestThisPass.append(sessionKey)
                resyncBackfilledSessions.insert(sessionKey)
            } catch let cancellation as CancellationError {
                throw cancellation
            } catch {
                try checkBackfillTarget()
                failedSessions[sessionKey] = error.localizedDescription
                HCDiagnosticSink.record(
                    category: .websocket,
                    level: .warning,
                    title: "EventRouter gap backfill failed for session",
                    detail: "session=\(sessionKey) error=\(error.localizedDescription)"
                )
            }
        }

        // Phase 2: Spend any remaining page/hole budget filling historical coverage gaps.
        if let store = targetStore {
            for sessionKey in fetchedLatestThisPass {
                try checkBackfillTarget()
                do {
                    var gaps = try await store.reader.fetchGaps(sessionKey: sessionKey)
                    try checkBackfillTarget()
                    while let newestGap = gaps.last {
                        if holesFilled >= budget.maxHoles || pagesFetched >= budget.maxPages {
                            budgetExhausted = true
                            break
                        }
                        try checkBackfillTarget()
                        let holePage = try await fetchPage(sessionKey, newestGap.toSeq + 1)
                        try checkBackfillTarget()
                        pagesFetched += 1
                        holesFilled += 1
                        guard !holePage.messages.isEmpty || holePage.coveredRange != nil else {
                            break
                        }
                        try await commitBackfillPage(holePage)
                        try checkBackfillTarget()
                        for msg in holePage.messages {
                            persistedIdsBySession[sessionKey, default: []].insert(msg.id)
                        }
                        let updatedGaps = try await store.reader.fetchGaps(sessionKey: sessionKey)
                        if updatedGaps == gaps {
                            break
                        }
                        gaps = updatedGaps
                    }
                } catch let cancellation as CancellationError {
                    throw cancellation
                } catch {
                    try checkBackfillTarget()
                    failedSessions[sessionKey] = error.localizedDescription
                    HCDiagnosticSink.record(
                        category: .websocket,
                        level: .warning,
                        title: "EventRouter gap backfill failed for session",
                        detail: "session=\(sessionKey) error=\(error.localizedDescription)"
                    )
                }
            }
        }

        // Snapshot remaining coverage gaps before replaying buffered frames.
        var remainingGapsBySession: [String: [LocalCoverageGap]] = [:]
        try checkBackfillTarget()
        if let store = targetStore {
            for sessionKey in sessions {
                do {
                    let gaps = try await store.reader.fetchGaps(sessionKey: sessionKey)
                    if !gaps.isEmpty {
                        remainingGapsBySession[sessionKey] = gaps
                    }
                } catch {
                    HCDiagnosticSink.record(
                        category: .app,
                        level: .warning,
                        title: "EventRouter failed to inspect remaining coverage gaps",
                        detail: "session=\(sessionKey) error=\(error.localizedDescription)"
                    )
                }
            }
        }

        // Replay and the final cursor commit run under the routing gate so a live frame routed
        // concurrently cannot be classified against the pre-backfill cursor.
        await acquireRouteGate()
        defer { releaseRouteGate() }
        try checkBackfillTarget()
        let buffered = resyncBuffer
        resyncBuffer.removeAll()
        let targetCursor = pendingResyncTargetCursor
        let targetStreamId = pendingResyncTargetStreamId
        let isStreamReset = resyncIsStreamReset
        let currentRunEpochBySession = resyncRunEpochBySessionKey
        pendingResyncTargetCursor = nil
        pendingResyncTargetStreamId = nil

        let resolvedFinalCursor: Int64?
        if isStreamReset {
            // Stream generation reset: anchor strictly to the new generation's confirmed cursor
            // and contiguous frames, never falling back to the superseded stream's higher cursor.
            if let targetCursor {
                resolvedFinalCursor = max(targetCursor, resyncContiguousSeq ?? targetCursor)
            } else {
                resolvedFinalCursor = resyncContiguousSeq
            }
        } else {
            let base = targetCursor.map { max($0, cursor) } ?? cursor
            resolvedFinalCursor = max(base, resyncContiguousSeq ?? base)
        }
        let droppedDurableFrame = resyncBufferDroppedFrame
        let finalStreamId: String? = targetStreamId ?? streamId
        var dedupCount = 0
        var replayedCount = 0
        var replayBatches: [LocalMessageUpsert] = []
        var replayDeletions: [LocalMessageDeletion] = []
        var replayDeletedSessionKeys: [String] = []
        var sessionsRemovedInReplay = Set<String>()
        var replayRecreatedSessionKeys = Set<String>()
        var replayOutboxMatches: [LocalOutboxRemoval] = []
        var eventsToProject: [HappyClawSocketEvent] = []
        var seenBufferedMessageIdsBySession = persistedIdsBySession

        for entry in buffered {
            let frame = entry.frame
            replayedCount += 1

            switch frame.event {
            case let .newMessage(chatJid, message):
                // Evaluate session-qualified echo acknowledgement independently of message
                // insertion deduplication so a message already committed by REST backfill still
                // clears its durable SQLite outbox entry.
                if !Self.isEphemeralMessage(message),
                   message.chatJid == chatJid,
                   message.isEligibleForOutgoingEchoMatch,
                   let clientId = message.clientMessageId, !clientId.isEmpty {
                    let match = LocalOutboxRemoval(sessionKey: chatJid, clientMessageId: clientId)
                    if !replayOutboxMatches.contains(match) {
                        replayOutboxMatches.append(match)
                    }
                }
                let alreadyInBackfill = seenBufferedMessageIdsBySession[chatJid]?.contains(message.id) == true
                // After a session removal boundary in this replay, pre-cascade SQLite rows are
                // about to be wiped by `deletedSessionKeys`; never let pre-cascade SQLite skip a
                // valid post-recreation message.
                let alreadyInStore: Bool
                if !alreadyInBackfill, !sessionsRemovedInReplay.contains(chatJid), let store = localStore {
                    alreadyInStore = try await store.reader.messageExists(
                        sessionKey: chatJid,
                        serverMessageId: message.id
                    )
                } else {
                    alreadyInStore = false
                }
                if alreadyInBackfill || alreadyInStore {
                    dedupCount += 1
                    continue
                }
                seenBufferedMessageIdsBySession[chatJid, default: []].insert(message.id)
                if !Self.isEphemeralMessage(message) {
                    replayDeletions.removeAll { $0.sessionKey == chatJid && $0.serverMessageId == message.id }
                    replayBatches.append(
                        LocalMessageUpsert(
                            sessionKey: chatJid,
                            messages: [message],
                            coveredRange: nil,
                            replaceAll: false
                        )
                    )
                }
                eventsToProject.append(frame.event)

            case let .messageDeleted(chatJid, messageId):
                // Reconcile buffered mutations in frame order: a later deletion discards any
                // earlier pending upsert for the same message so SQLite never executes deletion
                // before upsert and resurrects deleted content.
                replayBatches = replayBatches.compactMap { batch in
                    guard batch.sessionKey == chatJid else { return batch }
                    let filtered = batch.messages.filter { $0.id != messageId }
                    guard !filtered.isEmpty else { return nil }
                    return LocalMessageUpsert(
                        sessionKey: batch.sessionKey,
                        messages: filtered,
                        coveredRange: batch.coveredRange,
                        replaceAll: batch.replaceAll
                    )
                }
                seenBufferedMessageIdsBySession[chatJid]?.remove(messageId)
                replayDeletions.append(LocalMessageDeletion(sessionKey: chatJid, serverMessageId: messageId))
                eventsToProject.append(frame.event)

            case let .agentStatus(statusEvent):
                let sessionKey = SessionAddress.runtimeJid(
                    workspaceJid: statusEvent.workspaceJid,
                    sessionId: statusEvent.agentId
                )
                if statusEvent.isRemoved {
                    // Removal is an identity boundary: always cascade-delete pre-removal SQLite
                    // state (even if recreated later in the same buffer) and discard earlier
                    // pre-removal message mutations while preserving earned outbox acknowledgements.
                    sessionsRemovedInReplay.insert(sessionKey)
                    replayRecreatedSessionKeys.remove(sessionKey)
                    replayBatches.removeAll { $0.sessionKey == sessionKey }
                    replayDeletions.removeAll { $0.sessionKey == sessionKey }
                    seenBufferedMessageIdsBySession.removeValue(forKey: sessionKey)
                    if !replayDeletedSessionKeys.contains(sessionKey) {
                        replayDeletedSessionKeys.append(sessionKey)
                    }
                } else {
                    replayRecreatedSessionKeys.insert(sessionKey)
                }
                eventsToProject.append(frame.event)

            case let .agentError(chatJid, _, rawRunId):
                if EventSequenceClassifier.normalizedNonEmpty(rawRunId) == nil,
                   (currentRunEpochBySession[chatJid] ?? 0) > entry.runEpoch {
                    // A newer run started live while this untagged error was buffered; do not kill it.
                    continue
                }
                eventsToProject.append(frame.event)

            case let .runFinished(chatJid, rawRunId):
                if EventSequenceClassifier.normalizedNonEmpty(rawRunId) == nil,
                   (currentRunEpochBySession[chatJid] ?? 0) > entry.runEpoch {
                    continue
                }
                eventsToProject.append(frame.event)

            default:
                eventsToProject.append(frame.event)
            }
        }

        // Advance cursor/streamId only when backfill covered every session without errors or
        // dropped durable frames.
        try checkBackfillTarget()
        let commitCursorValue: Int64? = (failedSessions.isEmpty && !droppedDurableFrame && !skippedSessionsDueToBudget)
            ? resolvedFinalCursor
            : nil
        let shouldCommitCursor = commitCursorValue != nil
        let finalRemovedSessionKeys = Set(replayDeletedSessionKeys).subtracting(replayRecreatedSessionKeys)
        var replayPendingRemovals: Set<String> = []
        var replayRemovalCommitted = false
        if !replayDeletedSessionKeys.isEmpty {
            replayPendingRemovals = Set(replayDeletedSessionKeys)
            pendingRemovalKeys.formUnion(replayPendingRemovals)
            onBeforeSessionRemovalPersist?()
        }
        defer {
            if !replayPendingRemovals.isEmpty {
                pendingRemovalKeys.subtract(replayPendingRemovals)
                if replayRemovalCommitted {
                    for key in finalRemovedSessionKeys {
                        recordCommittedSessionRemoval(for: key)
                    }
                    for recreated in replayRecreatedSessionKeys {
                        recordSessionRecreation(for: recreated)
                    }
                }
            }
        }
        if let store = targetStore {
            let finalBatch = LocalEventWriteBatch(
                deletedSessionKeys: replayDeletedSessionKeys,
                messageBatches: replayBatches,
                deletedMessages: replayDeletions,
                removedOutboxMatches: replayOutboxMatches,
                cursorUpdate: commitCursorValue.map {
                    LocalCursorUpdate(cursor: $0, streamId: finalStreamId)
                }
            )
            if finalBatch.hasMutations {
                try await commitBatchSerialized(finalBatch, on: store)
                try checkBackfillTarget()
            }
        }
        replayRemovalCommitted = true
        if replayPendingRemovals.isEmpty {
            for recreated in replayRecreatedSessionKeys {
                recordSessionRecreation(for: recreated)
            }
        }

        let preservedBackfilledForContinuation: Set<String> = (skippedSessionsDueToBudget && failedSessions.isEmpty)
            ? resyncBackfilledSessions
            : []
        let pendingFollowUpTarget = resyncFollowUpTargetCursor
        if let finalCursor = commitCursorValue {
            cursor = finalCursor
            streamId = finalStreamId
            resyncBackfilledSessions.removeAll()
            enqueueTransportCursorCommit()
        }
        // A fresh connection or stop meanwhile started a new episode: leave it alone.
        if resyncGeneration == generation { abortResyncBuffering() }
        finishedBuffering = true
        if skippedSessionsDueToBudget && failedSessions.isEmpty {
            // Re-enter buffering and request a continuation pass for remaining uncovered sessions,
            // carrying forward only the sessions covered by this successful budget-limited pass.
            // If durable frames overflowed the buffer during this pass, retain the dropped-frame
            // fence across continuations so later passes never commit past evicted events.
            let continuationCursor = droppedDurableFrame ? nil : (resolvedFinalCursor ?? targetCursor)
            beginResyncBuffering(
                targetCursor: continuationCursor,
                targetStreamId: targetStreamId,
                resetsStreamEpoch: isStreamReset,
                preservedBackfilledSessions: preservedBackfilledForContinuation,
                preserveDroppedFrameFence: droppedDurableFrame
            )
            if let pendingFollowUpTarget {
                resyncFollowUpTargetCursor = pendingFollowUpTarget
            }
            projectionSink?.eventRouterDidDetectGap(.sequenceJump)
        } else if let pendingFollowUpTarget,
                  failedSessions.isEmpty,
                  !droppedDurableFrame,
                  pendingFollowUpTarget > cursor {
            // A repeated handshake during this pass reported a higher sequence beyond what this
            // pass covered: schedule an immediate follow-up backfill without waiting for another frame.
            beginResyncBuffering(
                targetCursor: pendingFollowUpTarget,
                targetStreamId: finalStreamId,
                resetsStreamEpoch: false
            )
            projectionSink?.eventRouterDidDetectGap(.sequenceJump)
        }

        for event in eventsToProject {
            if case let .streamEvent(chatJid, payload) = event, Self.isHighFrequencyStreamDelta(payload) {
                enqueueStreamDelta(payload, for: chatJid)
            } else {
                if let sessionKey = Self.sessionKeyRequiringStreamFlush(for: event) {
                    flushStreamDeltas(for: sessionKey, beforeTerminal: Self.isTerminalEvent(event))
                }
                projectionSink?.eventRouterDidCommitSocketEvent(event)
                if let terminalKey = Self.terminalSessionKey(for: event) {
                    projectionSink?.eventRouterDidCommitTerminalEvent(for: terminalKey, event: event)
                }
            }
        }

        return ResyncBackfillOutcome(
            pagesFetched: pagesFetched,
            holesFilled: holesFilled,
            remainingGapsBySession: remainingGapsBySession,
            budgetExhausted: budgetExhausted,
            replayedBufferedFrames: replayedCount,
            deduplicatedMessageCount: dedupCount,
            failedSessions: failedSessions
        )
    }

    // MARK: - Unified REST & Mutation Write Methods (Sole LocalStoreWriter Gateway)

    /// Persists workspaces and session lists returned by REST into `LocalStore`.
    public func commitWorkspacesAndSessions(
        workspaces: [WorkspaceGroup]? = nil,
        sessions: [LocalSessionRow],
        replacedWorkspaceJids: Set<String> = []
    ) async throws {
        guard !isStopped, let store = localStore else { return }
        let batch = LocalEventWriteBatch(
            upsertedSessions: sessions,
            replacedWorkspaceJids: replacedWorkspaceJids,
            workspacesSnapshotUpdate: workspaces
        )
        try await commitBatchSerialized(batch, on: store)
    }

    /// Fire-and-forget wrapper that records diagnostics instead of silently swallowing errors.
    /// When `sinceSessionMutationRevision` is provided, strips any session rows superseded by a
    /// newer in-flight WS removal inside `EventRouter` and enforces their deletion in SQLite.
    public func enqueueWorkspacesAndSessionsCommit(
        workspaces: [WorkspaceGroup]? = nil,
        sessions: [LocalSessionRow],
        replacedWorkspaceJids: Set<String> = [],
        deletedSessionKeys: [String] = [],
        sinceSessionMutationRevision: UInt64? = nil
    ) {
        guard !isStopped, let store = localStore else { return }
        let filteredSessions: [LocalSessionRow]
        var effectiveDeleted = deletedSessionKeys
        if !pendingRemovalKeys.isEmpty || (sinceSessionMutationRevision != nil && !completedRemovalRevisionByKey.isEmpty) {
            var kept: [LocalSessionRow] = []
            kept.reserveCapacity(sessions.count)
            for row in sessions {
                let isPendingRemoval = pendingRemovalKeys.contains(row.sessionKey)
                let isCompletedNewerRemoval = sinceSessionMutationRevision.flatMap { sinceRev in
                    completedRemovalRevisionByKey[row.sessionKey].map { $0 > sinceRev }
                } ?? false
                if isCompletedNewerRemoval {
                    effectiveDeleted.append(row.sessionKey)
                } else if isPendingRemoval {
                    // Suppress stale upsert while removal transaction is in flight without
                    // independently cascading an uncommitted deletion.
                    continue
                } else {
                    kept.append(row)
                }
            }
            filteredSessions = kept
        } else {
            filteredSessions = sessions
        }
        // Downgrade destructive workspace replacement to upsert-only for any workspace with an
        // unresolved pending removal so filtering out the pending row never cascades deletions
        // before the removal transaction commits.
        let workspacesWithPendingRemovals: Set<String> = Set(
            pendingRemovalKeys.map { SessionAddress.split($0).workspaceJid }
        )
        let effectiveReplacedWorkspaceJids = replacedWorkspaceJids.subtracting(workspacesWithPendingRemovals)
        let batch = LocalEventWriteBatch(
            upsertedSessions: filteredSessions,
            deletedSessionKeys: effectiveDeleted,
            replacedWorkspaceJids: effectiveReplacedWorkspaceJids,
            workspacesSnapshotUpdate: workspaces
        )
        enqueueBackgroundWrite(batch, on: store, context: "workspaces-and-sessions")
    }

    /// Persists one REST page of messages and its inferred or explicit sequence coverage range.
    public func commitMessagesPage(
        sessionKey: String,
        messages: [ChatMessage],
        coveredRange: LocalCoverageInterval? = nil,
        replaceAll: Bool = false
    ) async throws {
        guard !isStopped, let store = localStore else { return }
        let persisted = messages.filter { !Self.isEphemeralMessage($0) }
        let effectiveRange = coveredRange ?? Self.inferCoverageInterval(from: persisted)
        guard !persisted.isEmpty || replaceAll || effectiveRange != nil else { return }
        let batch = LocalEventWriteBatch(
            messageBatches: [
                LocalMessageUpsert(
                    sessionKey: sessionKey,
                    messages: persisted,
                    coveredRange: effectiveRange,
                    replaceAll: replaceAll
                ),
            ]
        )
        try await commitBatchSerialized(batch, on: store)
    }

    public func enqueueMessagesPageCommit(
        sessionKey: String,
        messages: [ChatMessage],
        coveredRange: LocalCoverageInterval? = nil,
        replaceAll: Bool = false
    ) {
        guard !isStopped, let store = localStore else { return }
        let persisted = messages.filter { !Self.isEphemeralMessage($0) }
        let effectiveRange = coveredRange ?? Self.inferCoverageInterval(from: persisted)
        guard !persisted.isEmpty || replaceAll || effectiveRange != nil else { return }
        let batch = LocalEventWriteBatch(
            messageBatches: [
                LocalMessageUpsert(
                    sessionKey: sessionKey,
                    messages: persisted,
                    coveredRange: effectiveRange,
                    replaceAll: replaceAll
                ),
            ]
        )
        enqueueBackgroundWrite(batch, on: store, context: "messages-page:\(sessionKey)")
    }

    public func enqueueSessionDeletionCommit(sessionKey: String) {
        guard !isStopped, let store = localStore else { return }
        enqueueBackgroundWrite(
            LocalEventWriteBatch(deletedSessionKeys: [sessionKey]),
            on: store,
            context: "delete-session:\(sessionKey)"
        )
    }

    public func commitOutboxUpsert(_ entry: LocalOutboxEntry) async throws {
        guard !isStopped, let store = localStore else { return }
        try await commitBatchSerialized(LocalEventWriteBatch(enqueuedOutbox: [entry]), on: store)
    }

    public func enqueueOutboxUpsert(_ entry: LocalOutboxEntry) {
        guard !isStopped, let store = localStore else { return }
        enqueueBackgroundWrite(
            LocalEventWriteBatch(enqueuedOutbox: [entry]),
            on: store,
            context: "outbox-upsert:\(entry.clientMessageId)"
        )
    }

    public func enqueueOutboxStatusUpdate(
        clientMessageId: String,
        error: String?,
        autoRetryCount: Int,
        canAutoRetry: Bool
    ) {
        guard !isStopped, let store = localStore else { return }
        enqueueSerialOperation(on: store, context: "outbox-status:\(clientMessageId)") { resolvedStore in
            try await resolvedStore.writer.updateOutboxStatus(
                clientMessageId: clientMessageId,
                error: error,
                autoRetryCount: autoRetryCount,
                canAutoRetry: canAutoRetry
            )
        }
    }

    public func commitOutboxRemoval(clientMessageId: String) async throws {
        guard !isStopped, let store = localStore else { return }
        try await commitBatchSerialized(
            LocalEventWriteBatch(removedOutboxClientMessageIds: [clientMessageId]),
            on: store
        )
    }

    public func enqueueOutboxRemoval(clientMessageId: String) {
        guard !isStopped, let store = localStore else { return }
        enqueueBackgroundWrite(
            LocalEventWriteBatch(removedOutboxClientMessageIds: [clientMessageId]),
            on: store,
            context: "outbox-remove:\(clientMessageId)"
        )
    }

    public func enqueueReadAnchorCommit(
        _ messageId: String?,
        for sessionKey: String,
        updatedAt: Date? = nil
    ) {
        guard !isStopped, let store = localStore else { return }
        let timestamp = updatedAt ?? now()
        let anchor = messageId.map { LocalReadAnchor(sessionKey: sessionKey, messageId: $0, updatedAt: timestamp) }
        enqueueBackgroundWrite(
            LocalEventWriteBatch(readAnchorUpdates: [sessionKey: anchor]),
            on: store,
            context: "read-anchor:\(sessionKey)"
        )
    }

    public func enqueueLastSelectedSessionKeyCommit(_ sessionKey: String?) {
        guard !isStopped, let store = localStore else { return }
        enqueueBackgroundWrite(
            LocalEventWriteBatch(lastSelectedSessionKeyUpdate: LocalSelectionUpdate(sessionKey: sessionKey)),
            on: store,
            context: "last-selected-session"
        )
    }

    /// Runs the one-time legacy `HCStateCache` import into the attached `LocalStore` on the
    /// background write queue, preserving old blobs as a one-release rollback point.
    public func importLegacyCacheIfNeeded(
        cacheDirectory: URL,
        messageCacheKeyForSession: @escaping @Sendable (String) -> String,
        now overrideNow: Date? = nil
    ) async -> LocalStoreLegacyImportOutcome {
        guard !isStopped, let store = localStore else {
            return .nothingToImport
        }
        await drainPendingWrites()
        let outcome = await LocalStoreLegacyImporter.importOnceIfNeeded(
            into: store,
            cacheDirectory: cacheDirectory,
            messageCacheKeyForSession: messageCacheKeyForSession,
            now: overrideNow ?? now()
        )
        if case let .failedFallbackToLegacyBlob(reason) = outcome {
            HCDiagnosticSink.record(
                category: .app,
                level: .warning,
                title: "LocalStore legacy HCStateCache import failed; falling back to legacy blob",
                detail: reason
            )
        }
        return outcome
    }

    private func commitBackfillPage(_ page: ResyncBackfillPage) async throws {
        guard let store = localStore else { return }
        let persisted = page.messages.filter { !Self.isEphemeralMessage($0) }
        let range = page.coveredRange ?? Self.inferCoverageInterval(from: persisted)
        guard !persisted.isEmpty || page.replaceAll || range != nil else { return }
        let batch = LocalEventWriteBatch(
            messageBatches: [
                LocalMessageUpsert(
                    sessionKey: page.sessionKey,
                    messages: persisted,
                    coveredRange: range,
                    replaceAll: page.replaceAll
                ),
            ]
        )
        try await commitBatchSerialized(batch, on: store)
    }
}
