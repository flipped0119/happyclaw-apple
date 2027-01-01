import Foundation
import HappyClawCore
import HappyClawKit
@testable import HappyClawSession
import Testing

@MainActor
private final class StabilitySink: EventRouterProjectionSink {
    var committed: [HappyClawSocketEvent] = []
    var terminalEvents: [HappyClawSocketEvent] = []
    var gaps: [WSGapReason] = []
    var committedCursors: [(Int64, String?)] = []

    func eventRouterDidEmitStreamBatch(_ batch: LiveTurnStreamBatch) {}
    func eventRouterDidCommitSocketEvent(_ event: HappyClawSocketEvent) { committed.append(event) }
    func eventRouterDidCommitTerminalEvent(for sessionKey: String, event: HappyClawSocketEvent) {
        terminalEvents.append(event)
    }
    func eventRouterDidDetectGap(_ reason: WSGapReason) { gaps.append(reason) }
}

@MainActor
private final class RecordingSyncExecutor: SyncExecuting {
    var isSignedIn = true
    var socketState: HCReconnectSocketState = .connected
    var liveBootstrapPending = false
    var visibleSessionKeys: Set<String> = []
    var resyncInvocations: [UUID] = []
    var onResync: (@MainActor (UUID) async -> Void)?

    func completeBootstrap() async {}
    func resumeSocket() async {}
    func didSuspend() {}
    func didResume() {}
    func resync(domains: Set<HCSyncDomain>, visibleSessionKeys: Set<String>, resumeID: UUID) async {
        resyncInvocations.append(resumeID)
        await onResync?(resumeID)
    }
}

private let neverFireWatchdog: @Sendable () async throws -> Void = {
    let (stream, _) = AsyncStream<Void>.makeStream()
    for await _ in stream {}
    throw CancellationError()
}

@Suite("Sync stability session regressions (FLP-489)")
@MainActor
struct SyncStabilitySessionTests {
    private let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s1")
    private let key2 = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s2")

    private func makeStore() throws -> LocalStore {
        try LocalStore.openInMemory(account: try AccountIdentityKey(serverURL: "https://claw.example", userId: "alice"))
    }

    nonisolated private func makeMessage(_ id: String, sessionKey: String? = nil, seq: Int) -> ChatMessage {
        let sk = sessionKey ?? key
        return ChatMessage(
            id: id,
            chatJid: sk,
            sender: "alice",
            senderName: "Alice",
            content: id,
            timestamp: "2026-12-09T10:00:0\(seq % 10)Z",
            isFromMe: false,
            ingestSequence: seq
        )
    }

    @Test("D4-01: server restart stream reset commits new generation cursor instead of old higher cursor")
    func streamResetBackfillCommitsNewGenerationCursorInsteadOfOldHigherCursor() async throws {
        let store = try makeStore()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFireWatchdog
        let sink = StabilitySink()
        router.projectionSink = sink

        // Establish high cursor on stream A.
        let initial = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 0, latestSeq: 10_000, replayed: 0, gap: false, streamId: "stream-A")
        )
        #expect(initial == .inSync(cursor: 10_000, streamId: "stream-A"))
        #expect(router.cursor == 10_000)
        #expect(router.streamId == "stream-A")

        // Server restarts onto stream B with low latestSeq = 5.
        let resetDecision = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 10_000, latestSeq: 5, replayed: 0, gap: false, streamId: "stream-B")
        )
        #expect(resetDecision == .gap(nextCursor: 5, streamId: "stream-B", reason: .streamIdMismatch(expected: "stream-A", actual: "stream-B")))
        #expect(router.isBufferingForResync)

        // Backfill finishes BEFORE any sequenced frame arrives on stream B (resyncContiguousSeq == nil).
        _ = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }

        // Cursor must adopt new generation's 5 (NOT old stream-A's 10_000!).
        #expect(router.cursor == 5)
        #expect(router.streamId == "stream-B")
        let persisted = try await store.reader.fetchSyncState()
        #expect(persisted.cursor == 5)
        #expect(persisted.streamId == "stream-B")

        // Next live frame seq=6 on stream B must apply contiguously instead of being dropped as alreadyApplied.
        let next = try await router.route(
            frame: SequencedSocketFrame(
                seq: 6,
                streamId: "stream-B",
                event: .newMessage(chatJid: key, message: makeMessage("m6", seq: 6))
            )
        )
        #expect(next == .contiguous(nextSeq: 6))
        #expect(router.cursor == 6)
        #expect(router.droppedDuplicateFrameCount == 0)

        // Also verify stream reset without streamId (sequenceRegressed) never falls back to higher cursor.
        let regressed = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 6, latestSeq: 2, replayed: 0, gap: true, streamId: nil)
        )
        #expect(regressed == .gap(nextCursor: 2, streamId: "stream-B", reason: .serverReportedGap))
        _ = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        #expect(router.cursor == 2)
    }

    @Test("D4-02: SQLite commit failure invalidates transport cursor and triggers persistenceFailure gap")
    func sqliteCommitFailureInvalidatesTransportCursorAndTriggersPersistenceGap() async throws {
        let store = try makeStore()
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFireWatchdog
        let sink = StabilitySink()
        router.projectionSink = sink
        router.beginFreshConnection()

        var ackedCursors: [(Int64, String?)] = []
        var invalidations = 0

        let frame1 = HappyClawSocketFrame(
            event: .newMessage(chatJid: key, message: makeMessage("m1", seq: 1)),
            seq: 1,
            streamId: "s-1"
        )
        let ok1 = await router.consume(
            socketFrame: frame1,
            acknowledgeCursor: { seq, sid in await MainActor.run { ackedCursors.append((seq, sid)) } },
            invalidateCursor: { await MainActor.run { invalidations += 1 } }
        )
        #expect(ok1)
        #expect(router.cursor == 1)
        #expect(ackedCursors.count == 1)
        #expect(ackedCursors[0].0 == 1)

        // Close the store to force SQLite write failure on frame 2 (deletion on a non-visible session).
        try store.close()

        let frame2 = HappyClawSocketFrame(
            event: .messageDeleted(chatJid: key2, messageId: "m-del-2"),
            seq: 2,
            streamId: "s-1"
        )
        let ok2 = await router.consume(
            socketFrame: frame2,
            acknowledgeCursor: { seq, sid in await MainActor.run { ackedCursors.append((seq, sid)) } },
            invalidateCursor: { await MainActor.run { invalidations += 1 } }
        )
        #expect(!ok2)
        #expect(router.cursor == 1)
        #expect(ackedCursors.count == 1)
        #expect(invalidations == 1)
        #expect(router.isBufferingForResync)
        // Failed durable frame 2 must be retained in the resync buffer for atomic replay on recovery.
        #expect(router.bufferedFrameCount == 1)
        #expect(sink.gaps == [.persistenceFailure])

        // A subsequent frame 3 arriving while buffering must NOT undo transport invalidation.
        let frame3 = HappyClawSocketFrame(
            event: .newMessage(chatJid: key2, message: makeMessage("m3", sessionKey: key2, seq: 3)),
            seq: 3,
            streamId: "s-1"
        )
        _ = await router.consume(
            socketFrame: frame3,
            acknowledgeCursor: { seq, sid in await MainActor.run { ackedCursors.append((seq, sid)) } },
            invalidateCursor: { await MainActor.run { invalidations += 1 } }
        )
        #expect(ackedCursors.count == 1)
        #expect(router.bufferedFrameCount == 2)

        // Once a fresh store is bound and backfill runs, both retained deletion 2 and message 3 replay!
        let recoveredStore = try makeStore()
        defer { try? recoveredStore.close() }
        router.bind(localStore: recoveredStore)
        _ = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        let replayedDeleted = sink.committed.contains {
            if case let .messageDeleted(chatJid, messageId) = $0 {
                return chatJid == key2 && messageId == "m-del-2"
            }
            return false
        }
        #expect(replayedDeleted)
        #expect(router.cursor == 3)
    }

    @Test("D4-03: duplicate run_started during gap does not suppress buffered untagged agent_error for same run")
    func duplicateRunStartedDuringGapDoesNotSuppressSameRunAgentError() async throws {
        let store = try makeStore()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFireWatchdog
        let sink = StabilitySink()
        router.projectionSink = sink
        router.beginFreshConnection()

        // Run A starts live before the gap.
        _ = try await router.route(
            frame: SequencedSocketFrame(seq: 1, streamId: "s-1", event: .runStarted(chatJid: key, runId: "run-A"))
        )
        // Gap opens: Run A's untagged agent_error is buffered, then a duplicate run_started(run-A) arrives.
        router.beginResyncBuffering(targetCursor: 5, targetStreamId: "s-1")
        _ = try await router.route(
            frame: SequencedSocketFrame(seq: 6, streamId: "s-1", event: .agentError(chatJid: key, message: "run-A err", runId: nil))
        )
        _ = try await router.route(
            frame: SequencedSocketFrame(seq: 7, streamId: "s-1", event: .runStarted(chatJid: key, runId: "run-A"))
        )
        _ = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        let replayedErrors = sink.committed.filter {
            if case .agentError = $0 { return true }
            return false
        }
        #expect(replayedErrors.count == 1)
    }

    @Test("D4-01: mid-buffering stream epoch change discards superseded buffered mutations and drops stale pre-reset frames")
    func midBufferingStreamResetDiscardsSupersededMutationsAndDropsStaleFrames() async throws {
        let store = try makeStore()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFireWatchdog
        let sink = StabilitySink()
        router.projectionSink = sink

        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 0, latestSeq: 100, replayed: 0, gap: false, streamId: "stream-A")
        )
        // Gap on stream-A buffers a deletion from stream-A.
        router.beginResyncBuffering(targetCursor: 110, targetStreamId: "stream-A")
        _ = try await router.route(
            frame: SequencedSocketFrame(seq: 111, streamId: "stream-A", event: .messageDeleted(chatJid: key, messageId: "old-del"))
        )
        #expect(router.bufferedFrameCount == 1)

        // Server restarts mid-buffering to stream-B (latestSeq=3): old stream-A buffer must be discarded.
        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 110, latestSeq: 3, replayed: 0, gap: false, streamId: "stream-B")
        )
        #expect(router.bufferedFrameCount == 0)

        // A late stale frame from stream-A must be dropped before buffering or projection.
        _ = try await router.route(
            frame: SequencedSocketFrame(seq: 112, streamId: "stream-A", event: .messageDeleted(chatJid: key, messageId: "stale-del"))
        )
        #expect(router.bufferedFrameCount == 0)
        #expect(router.droppedDuplicateFrameCount == 1)

        _ = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        #expect(router.cursor == 3)
        #expect(router.streamId == "stream-B")
        let projectedDeletions = sink.committed.filter {
            if case .messageDeleted = $0 { return true }
            return false
        }
        #expect(projectedDeletions.isEmpty)
    }

    @Test("D4-03: buffered untagged agent_error does not kill newer run started during gap, while un-superseded error still replays")
    func bufferedUntaggedAgentErrorDoesNotKillNewerRunStartedDuringGap() async throws {
        let store = try makeStore()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFireWatchdog
        let sink = StabilitySink()
        router.projectionSink = sink

        // Scenario A: Run A error buffered, then Run B starts live while buffering -> error suppressed.
        router.beginResyncBuffering(targetCursor: 10, targetStreamId: "s-1")
        _ = try await router.route(
            frame: SequencedSocketFrame(
                seq: 11,
                streamId: "s-1",
                event: .agentError(chatJid: key, message: "run-A failed", runId: nil)
            )
        )
        _ = try await router.route(
            frame: SequencedSocketFrame(
                seq: 12,
                streamId: "s-1",
                event: .runStarted(chatJid: key, runId: "run-B")
            )
        )
        _ = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        let projectedErrorsA = sink.committed.filter {
            if case .agentError = $0 { return true }
            return false
        }
        #expect(projectedErrorsA.isEmpty)

        // Scenario B: Untagged agent_error buffered with NO newer run -> replays normally.
        router.beginResyncBuffering(targetCursor: 15, targetStreamId: "s-1")
        _ = try await router.route(
            frame: SequencedSocketFrame(
                seq: 16,
                streamId: "s-1",
                event: .agentError(chatJid: key, message: "solo error", runId: nil)
            )
        )
        _ = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        let projectedErrorsB = sink.committed.filter {
            if case .agentError = $0 { return true }
            return false
        }
        #expect(projectedErrorsB.count == 1)
    }

    @Test("D4-08: backfill budget exhaustion preserves progress across passes and advances cursor once all sessions covered")
    func backfillBudgetExhaustionSkippingSessionDoesNotAdvanceCursor() async throws {
        let store = try makeStore()
        defer { try? store.close() }
        let router = EventRouter(
            localStore: store,
            budget: ResyncBackfillBudget(maxPages: 1, maxHoles: 0, maxBufferedFrames: 16)
        )
        router.resyncWatchdogDelay = neverFireWatchdog
        let sink = StabilitySink()
        router.projectionSink = sink

        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 0, latestSeq: 10, replayed: 0, gap: false, streamId: "s-1")
        )
        router.beginResyncBuffering(targetCursor: 20, targetStreamId: "s-1")

        var fetchedKeys: [String] = []
        let pass1 = try await router.performResyncBackfill(sessions: [key, key2]) { sessionKey, _ in
            await MainActor.run { fetchedKeys.append(sessionKey) }
            return ResyncBackfillPage(
                sessionKey: sessionKey,
                messages: [makeMessage("m-\(sessionKey)", sessionKey: sessionKey, seq: 15)],
                hasMore: false
            )
        }
        #expect(pass1.budgetExhausted)
        #expect(pass1.pagesFetched == 1)
        #expect(fetchedKeys == [key])
        // Session key2 was skipped due to budget exhaustion -> cursor stays at 10 and continuation gap is signalled.
        #expect(router.cursor == 10)
        #expect(try await store.reader.fetchSyncState().cursor == 10)
        #expect(router.isBufferingForResync)
        #expect(sink.gaps == [.sequenceJump])

        // Pass 2 skips already-covered `key`, fetches remaining `key2`, and advances cursor to 20!
        let pass2 = try await router.performResyncBackfill(sessions: [key, key2]) { sessionKey, _ in
            await MainActor.run { fetchedKeys.append(sessionKey) }
            return ResyncBackfillPage(
                sessionKey: sessionKey,
                messages: [makeMessage("m-\(sessionKey)", sessionKey: sessionKey, seq: 16)],
                hasMore: false
            )
        }
        #expect(!pass2.budgetExhausted)
        #expect(pass2.pagesFetched == 1)
        #expect(fetchedKeys == [key, key2])
        #expect(router.cursor == 20)
        #expect(try await store.reader.fetchSyncState().cursor == 20)
        #expect(!router.isBufferingForResync)
    }

    @Test("D4-01/08: stream reset with budget continuation preserves covered sessions and converges")
    func streamResetBudgetContinuationPreservesProgressAndConverges() async throws {
        let store = try makeStore()
        defer { try? store.close() }
        let router = EventRouter(
            localStore: store,
            budget: ResyncBackfillBudget(maxPages: 1, maxHoles: 0, maxBufferedFrames: 16)
        )
        router.resyncWatchdogDelay = neverFireWatchdog
        let sink = StabilitySink()
        router.projectionSink = sink

        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 0, latestSeq: 500, replayed: 0, gap: false, streamId: "stream-A")
        )
        // Server restarts onto stream-B with latestSeq=5 across 2 visible sessions (> maxPages=1).
        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 500, latestSeq: 5, replayed: 0, gap: false, streamId: "stream-B")
        )

        var fetchedKeys: [String] = []
        let pass1 = try await router.performResyncBackfill(sessions: [key, key2]) { sessionKey, _ in
            await MainActor.run { fetchedKeys.append(sessionKey) }
            return ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        #expect(pass1.budgetExhausted)
        #expect(fetchedKeys == [key])
        #expect(router.cursor == 500)
        #expect(router.isBufferingForResync)

        // Continuation pass must NOT reset progress; it fetches `key2` and commits (5, "stream-B").
        let pass2 = try await router.performResyncBackfill(sessions: [key, key2]) { sessionKey, _ in
            await MainActor.run { fetchedKeys.append(sessionKey) }
            return ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        #expect(!pass2.budgetExhausted)
        #expect(fetchedKeys == [key, key2])
        #expect(router.cursor == 5)
        #expect(router.streamId == "stream-B")
        #expect(!router.isBufferingForResync)
    }

    @Test("D4-01: mid-backfill stream epoch reset fences in-flight backfill and allows replacement to take ownership")
    func midBackfillStreamResetFencesInFlightBackfillAndLetsReplacementTakeOwnership() async throws {
        let store = try makeStore()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFireWatchdog

        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 0, latestSeq: 100, replayed: 0, gap: false, streamId: "stream-A")
        )
        router.beginResyncBuffering(targetCursor: 110, targetStreamId: "stream-A")

        let entered = AsyncStream<Void>.makeStream()
        let releaseOld = AsyncStream<Void>.makeStream()

        // Start Pass A on stream-A and suspend inside fetchPage.
        let oldPass = Task { @MainActor in
            try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
                entered.continuation.yield(())
                for await _ in releaseOld.stream { break }
                return ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
            }
        }
        var enteredIter = entered.stream.makeAsyncIterator()
        _ = await enteredIter.next()

        // While Pass A is suspended, stream-B reset arrives and bumps resyncGeneration.
        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 110, latestSeq: 4, replayed: 0, gap: false, streamId: "stream-B")
        )

        // Replacement Pass B immediately runs (not blocked by superseded Pass A) and commits stream-B.
        let newOutcome = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        #expect(newOutcome.pagesFetched == 1)
        #expect(router.cursor == 4)
        #expect(router.streamId == "stream-B")

        // Now release old Pass A: it must throw CancellationError without clobbering stream-B!
        releaseOld.continuation.yield(())
        do {
            _ = try await oldPass.value
            Issue.record("Expected old stream-A backfill to throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }
        #expect(router.cursor == 4)
        #expect(router.streamId == "stream-B")
        #expect(!router.isBufferingForResync)
    }

    @Test("D4-02: fresh connection first durable frame write failure preserves baseline reset without streamId")
    func freshConnectionFirstFrameWriteFailurePreservesBaselineResetWithoutStreamId() async throws {
        let store = try makeStore()
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFireWatchdog
        let sink = StabilitySink()
        router.projectionSink = sink

        // Old persisted cursor = 100 on an older server without streamId.
        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 0, latestSeq: 100, replayed: 0, gap: false, streamId: nil)
        )
        #expect(router.cursor == 100)

        // Fresh connection starts a new sequence space at 1; simulate SQLite failure on frame 1.
        _ = await router.consume(socketFrame: HappyClawSocketFrame(event: .connected(resuming: false)))
        try store.close()
        let ok = await router.consume(
            socketFrame: HappyClawSocketFrame(
                event: .newMessage(chatJid: key, message: makeMessage("m1", seq: 1)),
                seq: 1,
                streamId: nil
            )
        )
        #expect(!ok)
        #expect(router.isBufferingForResync)
        #expect(router.bufferedFrameCount == 1)

        // Recover SQLite and run backfill: cursor must adopt fresh baseline 1 (NOT old 100!).
        let recoveredStore = try makeStore()
        defer { try? recoveredStore.close() }
        router.bind(localStore: recoveredStore)
        _ = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        #expect(router.cursor == 1)
        let next = try await router.route(
            frame: SequencedSocketFrame(
                seq: 2,
                streamId: nil,
                event: .newMessage(chatJid: key, message: makeMessage("m2", seq: 2))
            )
        )
        #expect(next == .contiguous(nextSeq: 2))
        #expect(router.cursor == 2)
    }

    @Test("D4-08: aborted backfill episode discards covered sessions so next independent gap re-fetches all sessions")
    func abortedBackfillEpisodeDiscardsCoveredSessions() async throws {
        let store = try makeStore()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFireWatchdog

        router.beginResyncBuffering(targetCursor: 20, targetStreamId: "s-1")
        // Episode 1: key succeeds, key2 fails -> episode aborts without advancing cursor.
        let failedPass = try await router.performResyncBackfill(sessions: [key, key2]) { sessionKey, _ in
            if sessionKey == key2 { throw URLError(.timedOut) }
            return ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        #expect(!failedPass.failedSessions.isEmpty)

        // Independent Episode 2 must re-fetch BOTH key and key2 (not skip key).
        router.beginResyncBuffering(targetCursor: 30, targetStreamId: "s-1")
        var fetched: [String] = []
        _ = try await router.performResyncBackfill(sessions: [key, key2]) { sessionKey, _ in
            await MainActor.run { fetched.append(sessionKey) }
            return ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        #expect(fetched == [key, key2])
        #expect(router.cursor == 30)
    }

    @Test("D4-01: epoch change during suspended commitBackfillPage fences stale pass before marking session covered")
    func commitBackfillPageSuspensionFencesStaleEpochBeforeMarkingCovered() async throws {
        let store = try makeStore()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFireWatchdog

        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 0, latestSeq: 100, replayed: 0, gap: false, streamId: "stream-A")
        )
        router.beginResyncBuffering(targetCursor: 110, targetStreamId: "stream-A")

        // Block `serialWriteTail` so `commitBackfillPage(latestPage)` deterministically suspends.
        let commitGate = AsyncStream<Void>.makeStream()
        let writeTailEntered = AsyncStream<Void>.makeStream()
        router.serialWriteTail = Task { @MainActor in
            writeTailEntered.continuation.yield(())
            for await _ in commitGate.stream { break }
        }
        var enteredIter = writeTailEntered.stream.makeAsyncIterator()
        _ = await enteredIter.next()

        let fetchFinished = AsyncStream<Void>.makeStream()
        let oldPass = Task { @MainActor in
            try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
                fetchFinished.continuation.yield(())
                return ResyncBackfillPage(
                    sessionKey: sessionKey,
                    messages: [makeMessage("m-old-commit", sessionKey: sessionKey, seq: 105)],
                    hasMore: false
                )
            }
        }
        var fetchIter = fetchFinished.stream.makeAsyncIterator()
        _ = await fetchIter.next()
        // Yield once so `oldPass` enters `commitBackfillPage` and awaits `serialWriteTail`.
        await Task.yield()

        // Stream B reset arrives while `commitBackfillPage` is suspended!
        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 110, latestSeq: 7, replayed: 0, gap: false, streamId: "stream-B")
        )

        // Release the blocked write tail: oldPass must throw CancellationError BEFORE inserting into resyncBackfilledSessions.
        commitGate.continuation.yield(())
        do {
            _ = try await oldPass.value
            Issue.record("Expected stale backfill to throw CancellationError after commitBackfillPage")
        } catch is CancellationError {
            // Expected.
        }
        #expect(router.resyncBackfilledSessions.isEmpty)

        // Replacement backfill for stream-B must still fetch `key` and commit (7, "stream-B").
        var replacementFetched: [String] = []
        _ = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            await MainActor.run { replacementFetched.append(sessionKey) }
            return ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        #expect(replacementFetched == [key])
        #expect(router.cursor == 7)
        #expect(router.streamId == "stream-B")
    }

    @Test("D4-01: repeated resume ack for the same pending stream-B reset target preserves buffered events and progress")
    func repeatedSameEpochResetAckPreservesBufferedEventsAndProgress() async throws {
        let store = try makeStore()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFireWatchdog
        let sink = StabilitySink()
        router.projectionSink = sink

        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 0, latestSeq: 200, replayed: 0, gap: false, streamId: "stream-A")
        )
        // First reset ack moves target to stream-B (latestSeq=5), committed streamId is still stream-A.
        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 200, latestSeq: 5, replayed: 0, gap: false, streamId: "stream-B")
        )
        // Buffer a deletion event on stream-B (seq=6).
        _ = try await router.route(
            frame: SequencedSocketFrame(
                seq: 6,
                streamId: "stream-B",
                event: .messageDeleted(chatJid: key, messageId: "del-on-B")
            )
        )
        #expect(router.bufferedFrameCount == 1)
        let genBefore = router.resyncGeneration

        // Reconnect during recovery delivers a SECOND ws_resume_ack for the SAME stream-B (latestSeq=6).
        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 200, latestSeq: 6, replayed: 0, gap: false, streamId: "stream-B")
        )
        // Must NOT discard stream-B's buffered deletion or bump resyncGeneration!
        #expect(router.resyncGeneration == genBefore)
        #expect(router.bufferedFrameCount == 1)

        _ = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        let replayedDeletion = sink.committed.contains {
            if case let .messageDeleted(chatJid, messageId) = $0 {
                return chatJid == key && messageId == "del-on-B"
            }
            return false
        }
        #expect(replayedDeletion)
        #expect(router.cursor == 6)
        #expect(router.streamId == "stream-B")
    }

    @Test("D4-08: budget continuation after buffer overflow retains dropped-frame fence and never advances cursor")
    func budgetContinuationPreservesDroppedFrameOverflowFence() async throws {
        let store = try makeStore()
        defer { try? store.close() }
        let router = EventRouter(
            localStore: store,
            budget: ResyncBackfillBudget(maxPages: 1, maxHoles: 0, maxBufferedFrames: 1)
        )
        router.resyncWatchdogDelay = neverFireWatchdog
        let sink = StabilitySink()
        router.projectionSink = sink

        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 0, latestSeq: 10, replayed: 0, gap: false, streamId: "s-1")
        )
        router.beginResyncBuffering(targetCursor: 20, targetStreamId: "s-1")
        // Overflow the 1-frame buffer so durable frame 21 is evicted.
        _ = try await router.route(
            frame: SequencedSocketFrame(seq: 21, streamId: "s-1", event: .newMessage(chatJid: key, message: makeMessage("m21", seq: 21)))
        )
        _ = try await router.route(
            frame: SequencedSocketFrame(seq: 22, streamId: "s-1", event: .newMessage(chatJid: key, message: makeMessage("m22", seq: 22)))
        )
        #expect(router.bufferedFrameOverflowCount == 1)

        // Pass 1 hits maxPages=1 on [key, key2] and schedules a continuation pass.
        _ = try await router.performResyncBackfill(sessions: [key, key2]) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        #expect(router.cursor == 10)
        #expect(router.isBufferingForResync)

        // A new sequenced frame arrives during continuation Pass 2, then Pass 2 covers key2.
        _ = try await router.route(
            frame: SequencedSocketFrame(seq: 23, streamId: "s-1", event: .newMessage(chatJid: key, message: makeMessage("m23", seq: 23)))
        )
        _ = try await router.performResyncBackfill(sessions: [key, key2]) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        // Cursor MUST remain at 10 because durable frame 21 was evicted during the episode!
        #expect(router.cursor == 10)
        #expect(try await store.reader.fetchSyncState().cursor == 10)
    }

    @Test("D4-01: live frame switching to a newer stream epoch mid-buffering signals replacement backfill")
    func liveFrameMidBufferingEpochSwitchSignalsReplacementGap() async throws {
        let store = try makeStore()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFireWatchdog
        let sink = StabilitySink()
        router.projectionSink = sink

        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 0, latestSeq: 50, replayed: 0, gap: false, streamId: "stream-A")
        )
        router.beginResyncBuffering(targetCursor: 60, targetStreamId: "stream-A")
        let genBefore = router.resyncGeneration

        // Live frame arrives carrying a brand-new stream epoch "stream-B" while buffering for "stream-A".
        _ = try await router.route(
            frame: SequencedSocketFrame(
                seq: 1,
                streamId: "stream-B",
                event: .newMessage(chatJid: key, message: makeMessage("m-b1", seq: 1))
            )
        )
        #expect(router.resyncGeneration == genBefore + 1)
        #expect(router.bufferedFrameCount == 1)
        #expect(sink.gaps == [.streamIdMismatch(expected: "stream-A", actual: "stream-B")])
    }

    @Test("D4-01: repeated reset ack for the same pending stream while backfill is active does not cancel resync")
    func repeatedSameEpochResetAckWhileBackfillActiveDoesNotCancelResync() async throws {
        let store = try makeStore()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFireWatchdog
        let sink = StabilitySink()
        router.projectionSink = sink

        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 0, latestSeq: 100, replayed: 0, gap: false, streamId: "stream-A")
        )
        // First reset ack to stream-B signals gap once.
        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 100, latestSeq: 5, replayed: 0, gap: false, streamId: "stream-B")
        )
        #expect(sink.gaps.count == 1)

        // Mark resync active (as SyncCoordinator's executor does while pulling/backfilling).
        router.resyncDidStart()
        defer { router.resyncDidFinish() }

        // Repeated ack for the same pending reset target stream-B must NOT re-signal gap and cancel the active resync.
        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 100, latestSeq: 6, replayed: 0, gap: false, streamId: "stream-B")
        )
        #expect(sink.gaps.count == 1)

        // Switching to a genuinely newer stream-C MUST still signal a replacement gap!
        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 100, latestSeq: 2, replayed: 0, gap: false, streamId: "stream-C")
        )
        #expect(sink.gaps.count == 2)
    }

    @Test("D4-01: repeated handshake during active buffering does not advance targetCursor into unbackfilled range")
    func repeatedHandshakeDoesNotAdvanceTargetCursorIntoUnbackfilledRange() async throws {
        let store = try makeStore()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFireWatchdog
        let sink = StabilitySink()
        router.projectionSink = sink

        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 0, latestSeq: 100, replayed: 0, gap: false, streamId: "stream-A")
        )
        // First reset ack to stream-B at latestSeq=5.
        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 100, latestSeq: 5, replayed: 0, gap: false, streamId: "stream-B")
        )
        // Repeated handshake for stream-B reports latestSeq=12 (frames 6..12 were NOT buffered).
        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 100, latestSeq: 12, replayed: 0, gap: false, streamId: "stream-B")
        )
        let gapsBeforeBackfill = sink.gaps.count

        _ = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        // Pass 1 commits at 5 (NOT 12!), and immediately schedules a follow-up backfill for 6..12!
        #expect(router.cursor == 5)
        #expect(router.streamId == "stream-B")
        #expect(router.isBufferingForResync)
        #expect(sink.gaps.count == gapsBeforeBackfill + 1)

        // Follow-up Pass 2 covers 6..12 and advances cursor to 12 cleanly.
        _ = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        #expect(router.cursor == 12)
        #expect(!router.isBufferingForResync)
    }

    @Test("D4-03: stale run_started from an earlier finished run during gap does not swallow current run terminal event")
    func staleFinishedRunStartedDuringGapDoesNotSwallowCurrentRunTerminal() async throws {
        let store = try makeStore()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFireWatchdog
        let sink = StabilitySink()
        router.projectionSink = sink
        router.beginFreshConnection()

        // Run 1 starts and finishes; then Run 2 starts live.
        _ = try await router.route(frame: SequencedSocketFrame(seq: 1, streamId: "s-1", event: .runStarted(chatJid: key, runId: "run-1")))
        _ = try await router.route(frame: SequencedSocketFrame(seq: 2, streamId: "s-1", event: .runFinished(chatJid: key, runId: "run-1")))
        _ = try await router.route(frame: SequencedSocketFrame(seq: 3, streamId: "s-1", event: .runStarted(chatJid: key, runId: "run-2")))

        // Gap opens: Run 2's untagged agent_error is buffered, then a stale run_started(run-1) arrives.
        router.beginResyncBuffering(targetCursor: 10, targetStreamId: "s-1")
        _ = try await router.route(frame: SequencedSocketFrame(seq: 11, streamId: "s-1", event: .agentError(chatJid: key, message: "run-2 err", runId: nil)))
        _ = try await router.route(frame: SequencedSocketFrame(seq: 12, streamId: "s-1", event: .runStarted(chatJid: key, runId: "run-1")))

        _ = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        // Stale run-1 start must NOT suppress Run 2's buffered agent_error.
        let replayedErrors = sink.committed.filter {
            if case .agentError = $0 { return true }
            return false
        }
        #expect(replayedErrors.count == 1)
    }

    @Test("D4-01: live-frame epoch switch clears stale followUp target cursor from superseded stream")
    func liveFrameEpochSwitchClearsOldFollowUpCursor() async throws {
        let store = try makeStore()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFireWatchdog
        let sink = StabilitySink()
        router.projectionSink = sink

        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 0, latestSeq: 50, replayed: 0, gap: false, streamId: "stream-A")
        )
        router.beginResyncBuffering(targetCursor: 60, targetStreamId: "stream-A")
        // Repeated handshake on stream-A sets a higher followUp target (120).
        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 50, latestSeq: 120, replayed: 0, gap: true, streamId: "stream-A")
        )
        #expect(router.resyncFollowUpTargetCursor == 120)

        // Live frame switches to brand-new stream-B (seq=2): old stream-A followUp target MUST be cleared.
        _ = try await router.route(
            frame: SequencedSocketFrame(
                seq: 2,
                streamId: "stream-B",
                event: .newMessage(chatJid: key, message: makeMessage("m-b2", seq: 2))
            )
        )
        #expect(router.resyncFollowUpTargetCursor == nil)

        _ = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        #expect(router.cursor == 2)
        #expect(router.streamId == "stream-B")
        #expect(!router.isBufferingForResync)
    }

    @Test("D4-01: resume ack arriving during live-jump buffering does not advance current pass past uncovered seqs")
    func resumeAckDuringLiveJumpBufferingDoesNotSkipUncoveredSeqs() async throws {
        let store = try makeStore()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFireWatchdog
        let sink = StabilitySink()
        router.projectionSink = sink

        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 0, latestSeq: 5, replayed: 0, gap: false, streamId: "s-1")
        )
        // Live sequence jump (5 -> 10) enters buffering with pendingResyncTargetCursor == nil, resyncContiguousSeq == 10.
        _ = try await router.route(
            frame: SequencedSocketFrame(seq: 10, streamId: "s-1", event: .newMessage(chatJid: key, message: makeMessage("m10", seq: 10)))
        )
        #expect(router.isBufferingForResync)
        #expect(router.pendingResyncTargetCursor == nil)

        // Reconnect during this live-jump backfill returns ws_resume_ack(latestSeq: 25, gap: true).
        _ = try await router.handleResumeAck(
            WSResumeAckPayload(afterSeq: 5, latestSeq: 25, replayed: 0, gap: true, streamId: "s-1")
        )
        #expect(router.pendingResyncTargetCursor == nil)
        #expect(router.resyncFollowUpTargetCursor == 25)

        // Pass 1 commits at 10 (NOT 25!) and immediately schedules follow-up Pass 2 for 11..25.
        _ = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        #expect(router.cursor == 10)
        #expect(router.isBufferingForResync)

        _ = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        #expect(router.cursor == 25)
        #expect(!router.isBufferingForResync)
    }

    @Test("D4-03: REST-first known runId prevents delayed WS run_started from suppressing buffered untagged error")
    func restFirstKnownRunIdPreventsDelayedRunStartedFromSuppressingBufferedError() async throws {
        let store = try makeStore()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFireWatchdog
        let sink = StabilitySink()
        router.projectionSink = sink

        // Out-of-band REST send receipt registers run-rest-1 before WS run_started arrives.
        router.noteKnownRunId("run-rest-1", for: key)

        router.beginResyncBuffering(targetCursor: 10, targetStreamId: "s-1")
        _ = try await router.route(
            frame: SequencedSocketFrame(seq: 11, streamId: "s-1", event: .agentError(chatJid: key, message: "rest run failed", runId: nil))
        )
        // Delayed matching WS run_started(run-rest-1) arrives while buffering.
        _ = try await router.route(
            frame: SequencedSocketFrame(seq: 12, streamId: "s-1", event: .runStarted(chatJid: key, runId: "run-rest-1"))
        )

        _ = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        let replayedErrors = sink.committed.filter {
            if case .agentError = $0 { return true }
            return false
        }
        #expect(replayedErrors.count == 1)
    }

    @Test("D4-08: cancelled resync never invokes executor after replacement resync starts")
    func cancelledResyncDoesNotInvokeExecutorOrAbortReplacementResync() async {
        let executor = RecordingSyncExecutor()
        executor.visibleSessionKeys = [key]
        let coordinator = SyncCoordinator(executor: executor, sleep: { _ in })

        // Schedule Resync #1 and immediately supersede it with Resync #2 before Resync #1 executes.
        let first = coordinator.handle(.sequenceGap, visibleSessionKeys: [key])
        let second = coordinator.handle(.sequenceGap, visibleSessionKeys: [key])

        await first?.value
        await second?.value

        #expect(executor.resyncInvocations.count == 1)
    }

    @Test("D4-08: sequence classifier and resync buffer handle Int64.max without arithmetic overflow")
    func sequenceClassifierAndBufferHandleInt64MaxWithoutOverflow() {
        let already = EventSequenceClassifier.classifyFrame(
            seq: Int64.max,
            streamId: "s-1",
            currentCursor: Int64.max,
            currentStreamId: "s-1"
        )
        #expect(already == .alreadyApplied(seq: Int64.max, cursor: Int64.max))

        let mismatch = EventSequenceClassifier.classifyFrame(
            seq: 1,
            streamId: "s-2",
            currentCursor: Int64.max,
            currentStreamId: "s-1"
        )
        #expect(mismatch == .gap(expectedSeq: Int64.max, receivedSeq: 1, reason: .streamIdMismatch(expected: "s-1", actual: "s-2")))

        let router = EventRouter()
        router.resyncWatchdogDelay = neverFireWatchdog
        router.beginResyncBuffering(targetCursor: Int64.max, targetStreamId: "s-1")
        router.observeBufferedSequence(Int64.max, streamId: "s-1")
        router.resyncContiguousSeq = Int64.max
        router.observeBufferedSequence(Int64.max, streamId: "s-1")
        #expect(router.resyncSequenceFrozen)
        router.abortResyncBuffering()
    }
}
