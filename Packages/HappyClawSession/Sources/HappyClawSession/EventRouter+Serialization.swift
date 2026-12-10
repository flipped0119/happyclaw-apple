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

    // MARK: - Connection Lifecycle

    /// A fresh (non-resuming) connection starts a new server sequence for this client: the next
    /// sequenced frame becomes the baseline instead of being compared with the persisted cursor.
    /// The full domain resync triggered by `.socketConnected` covers anything missed meanwhile.
    public func beginFreshConnection() {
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
    public func consume(socketFrame frame: HappyClawSocketFrame) async {
        if case .connected(resuming: false) = frame.event {
            beginFreshConnection()
        }
        do {
            try await route(socketFrame: frame)
        } catch {
            HCDiagnosticSink.record(
                category: .websocket,
                level: .error,
                title: "EventRouter failed to route WebSocket frame",
                detail: "seq=\(frame.seq.map(String.init) ?? "nil") error=\(error.localizedDescription)"
            )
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
        cursor = 0
        streamId = nil
        adoptNextSequenceAsBaseline = true
        let detachedTail = serialWriteTail
        serialWriteTail = nil
        localStore = temporaryStore
        return detachedTail
    }

    /// Atomically drains any pending writes targeting `memoryStore`, migrates all rows accumulated
    /// in `memoryStore` during an async disk reset into `reopenedStore` in causal FIFO order ahead
    /// of subsequent writes, and switches `localStore` to `reopenedStore`.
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

        // Synchronously switch `self.localStore` and chain the snapshot + migration commit onto
        // `serialWriteTail` in the same `@MainActor` turn so:
        // 1. Every write enqueued before this point captured `memoryStore` and is in `previousTail`.
        // 2. Zero writes enqueued after this point can ever target `memoryStore`.
        // 3. Every write enqueued after this point targets `reopenedStore` and runs strictly AFTER
        //    `migrationCommit` finishes populating `reopenedStore`.
        let previousTail = serialWriteTail
        self.localStore = reopenedStore
        let migrationCommit = Task<Result<LocalSyncState, any Error>, Never> { @MainActor in
            await previousTail?.value
            do {
                if memoryStore.isClosed || reopenedStore.isClosed {
                    throw LocalStoreError.storeClosed
                }
                let snapshot = try await memoryStore.reader.snapshotAllContentsForCutover()
                if snapshot.hasMutations {
                    try await reopenedStore.writer.commitEventBatch(snapshot)
                }
                let syncState = try await reopenedStore.reader.fetchSyncState()
                return .success(syncState)
            } catch {
                return .failure(error)
            }
        }
        serialWriteTail = Task { @MainActor in _ = await migrationCommit.value }

        switch await migrationCommit.value {
        case let .success(syncState):
            if self.localStore === reopenedStore {
                if let persistedCursor = syncState.cursor, persistedCursor > self.cursor {
                    self.cursor = persistedCursor
                }
                if let persistedStream = syncState.streamId, !persistedStream.isEmpty, self.streamId == nil {
                    self.streamId = persistedStream
                }
            }
            return true
        case let .failure(error):
            if self.localStore === reopenedStore {
                self.localStore = memoryStore
            }
            HCDiagnosticSink.record(
                category: .app,
                level: .error,
                title: "EventRouter failed to cut over temporary in-memory LocalStore to disk",
                detail: error.localizedDescription
            )
            throw error
        }
    }
}
