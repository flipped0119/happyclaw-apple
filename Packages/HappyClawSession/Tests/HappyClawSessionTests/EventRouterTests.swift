import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawSession

private final class LockedDiagnosticEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [HCDiagnosticEvent] = []

    func append(_ event: HCDiagnosticEvent) {
        lock.withLock { storage.append(event) }
    }

    var events: [HCDiagnosticEvent] {
        lock.withLock { storage }
    }
}

@MainActor
private final class RecordingProjectionSink: EventRouterProjectionSink {
    private(set) var streamBatches: [LiveTurnStreamBatch] = []
    private(set) var committedEvents: [HappyClawSocketEvent] = []
    private(set) var terminalEvents: [(sessionKey: String, event: HappyClawSocketEvent)] = []
    private(set) var detectedGaps: [WSGapReason] = []
    private(set) var eventOrder: [String] = []

    func eventRouterDidEmitStreamBatch(_ batch: LiveTurnStreamBatch) {
        streamBatches.append(batch)
        eventOrder.append("stream:\(batch.sessionKey):\(batch.events.count):preTerminal=\(batch.flushedBeforeTerminal)")
    }

    func eventRouterDidCommitSocketEvent(_ event: HappyClawSocketEvent) {
        committedEvents.append(event)
        switch event {
        case let .newMessage(jid, msg):
            eventOrder.append("commit:newMessage:\(jid):\(msg.id)")
        case let .runFinished(jid, _):
            eventOrder.append("commit:runFinished:\(jid)")
        case let .agentError(jid, _, _):
            eventOrder.append("commit:agentError:\(jid)")
        default:
            eventOrder.append("commit:other")
        }
    }

    func eventRouterDidCommitTerminalEvent(for sessionKey: String, event: HappyClawSocketEvent) {
        terminalEvents.append((sessionKey, event))
        eventOrder.append("terminal:\(sessionKey)")
    }

    func eventRouterDidDetectGap(_ reason: WSGapReason) {
        detectedGaps.append(reason)
        eventOrder.append("gap")
    }
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.current = start
    }

    var now: Date { lock.withLock { current } }

    func advance(by seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

private final class SleepGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [CheckedContinuation<Void, Error>] = []

    func wait() async throws {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                continuations.append(continuation)
            }
        }
    }

    func releaseAll() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            let copy = continuations
            continuations.removeAll()
            return copy
        }
        for c in pending {
            c.resume(returning: ())
        }
    }
}

@Suite("EventRouter Single-Writer & Cursor Semantics (#111)")
@MainActor
struct EventRouterTests {
    private func makeMessage(
        id: String,
        sessionKey: String,
        content: String,
        isFromMe: Bool = false,
        ingestSequence: Int? = nil,
        sourceKind: String? = nil,
        timestamp: String = "2026-12-09T10:00:00Z"
    ) -> ChatMessage {
        ChatMessage(
            id: id,
            chatJid: sessionKey,
            sender: isFromMe ? "assistant" : "alice",
            senderName: isFromMe ? "HappyClaw" : "Alice",
            content: content,
            timestamp: timestamp,
            isFromMe: isFromMe,
            sourceKind: sourceKind,
            ingestSequence: ingestSequence
        )
    }

    private func loadServerWSFixture(_ name: String) throws -> WSResumeAckPayload {
        // Resolve Packages/HappyClawKit/Tests/HappyClawKitTests/Fixtures/server/ws/<name>
        // relative to this test file's compile-time path.
        let thisFile = URL(fileURLWithPath: #filePath)
        let packagesRoot = thisFile
            .deletingLastPathComponent() // HappyClawSessionTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // HappyClawSession
            .deletingLastPathComponent() // Packages
        let fixtureURL = packagesRoot
            .appendingPathComponent("HappyClawKit/Tests/HappyClawKitTests/Fixtures/server/ws/\(name)")
        let data = try Data(contentsOf: fixtureURL)
        return try JSONDecoder().decode(WSResumeAckPayload.self, from: data)
    }

    @Test("Three-way frame classification: seq <= cursor drops, seq == cursor + 1 commits & advances, seq > cursor + 1 enters gap")
    func threeWayFrameClassificationAndCursorAdvancement() async throws {
        let account = try AccountIdentityKey(serverURL: "https://claw.example", userId: "alice")
        let store = try LocalStore.openInMemory(account: account)
        defer { try? store.close() }

        let sink = RecordingProjectionSink()
        let router = EventRouter(localStore: store)
        router.projectionSink = sink
        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s1")

        // Seed stream epoch via initial ack fixture.
        let initialAck = try loadServerWSFixture("ack.stream-initial.json")
        let initialDecision = try await router.handleResumeAck(initialAck)
        #expect(initialDecision == .inSync(cursor: 0, streamId: initialAck.streamId))

        // seq == 1 == cursor + 1 -> contiguous, persisted + cursor committed atomically.
        let m1 = makeMessage(id: "m1", sessionKey: key, content: "hello", ingestSequence: 1)
        let c1 = try await router.route(frame: SequencedSocketFrame(
            seq: 1,
            streamId: initialAck.streamId,
            event: .newMessage(chatJid: key, message: m1)
        ))
        #expect(c1 == .contiguous(nextSeq: 1))
        #expect(router.cursor == 1)
        #expect(try await store.reader.fetchSyncState().cursor == 1)
        #expect(try await store.reader.fetchMessages(sessionKey: key).map(\.id) == ["m1"])

        // seq <= cursor (duplicate seq 1) -> dropped with zero DB writes or projection.
        let dup = makeMessage(id: "m1-dup", sessionKey: key, content: "dup", ingestSequence: 1)
        let cDup = try await router.route(frame: SequencedSocketFrame(
            seq: 1,
            streamId: initialAck.streamId,
            event: .newMessage(chatJid: key, message: dup)
        ))
        #expect(cDup == .alreadyApplied(seq: 1, cursor: 1))
        #expect(router.droppedDuplicateFrameCount == 1)
        #expect(try await store.reader.fetchMessages(sessionKey: key).map(\.id) == ["m1"])
        #expect(sink.committedEvents.count == 1)

        // seq == 4 > cursor + 1 -> gap, enters resync buffering mode.
        let m4 = makeMessage(id: "m4", sessionKey: key, content: "jumped", ingestSequence: 4)
        let cGap = try await router.route(frame: SequencedSocketFrame(
            seq: 4,
            streamId: initialAck.streamId,
            event: .newMessage(chatJid: key, message: m4)
        ))
        #expect(cGap == .gap(expectedSeq: 2, receivedSeq: 4, reason: .sequenceJump))
        #expect(router.isBufferingForResync)
        #expect(router.bufferedFrameCount == 1)
        #expect(router.cursor == 1)
        #expect(sink.detectedGaps == [.sequenceJump])
    }

    @Test("streamId mismatch (ack.restart-ahead & ack.user-evicted fixtures) and latestSeq < afterSeq second line of defense")
    func streamIdFixturesAndLatestSeqRegressionDefense() async throws {
        let initial = try loadServerWSFixture("ack.stream-initial.json")
        let sameStreamOk = try loadServerWSFixture("ack.same-stream-ok.json")
        let restartAhead = try loadServerWSFixture("ack.restart-ahead.json")
        let userEvicted = try loadServerWSFixture("ack.user-evicted.json")

        let streamA = try #require(initial.streamId)
        let streamB = try #require(restartAhead.streamId)
        let streamC = try #require(userEvicted.streamId)

        // 1. Initial -> inSync at cursor 0 on streamA.
        #expect(
            EventSequenceClassifier.classifyResumeAck(initial, currentCursor: 0, currentStreamId: nil)
                == .inSync(cursor: 0, streamId: streamA)
        )

        // 2. Same stream replay -> inSync advancing to latestSeq 4.
        #expect(
            EventSequenceClassifier.classifyResumeAck(sameStreamOk, currentCursor: 1, currentStreamId: streamA)
                == .inSync(cursor: 4, streamId: streamA)
        )

        // 3. Server restart where new latestSeq (8) > old cursor (4): streamId mismatch catches it as gap!
        #expect(
            EventSequenceClassifier.classifyResumeAck(restartAhead, currentCursor: 4, currentStreamId: streamA)
                == .gap(nextCursor: 8, streamId: streamB, reason: .streamIdMismatch(expected: streamA, actual: streamB))
        )

        // 4. User LRU buffer eviction: streamId mismatch catches it as gap!
        #expect(
            EventSequenceClassifier.classifyResumeAck(userEvicted, currentCursor: 1, currentStreamId: streamA)
                == .gap(nextCursor: 8, streamId: streamC, reason: .streamIdMismatch(expected: streamA, actual: streamC))
        )

        // 5. Older server without streamId: latestSeq < afterSeq acts as second line of defense.
        let legacyRegressed = WSResumeAckPayload(afterSeq: 10, latestSeq: 3, replayed: 0, gap: false, streamId: nil)
        #expect(
            EventSequenceClassifier.classifyResumeAck(legacyRegressed, currentCursor: 10, currentStreamId: nil)
                == .gap(nextCursor: 3, streamId: nil, reason: .sequenceRegressed(afterSeq: 10, latestSeq: 3))
        )
    }

    @Test("SQLite transaction rollback does not advance in-memory or persisted cursor")
    func transactionRollbackLeavesCursorUnchanged() async throws {
        let account = try AccountIdentityKey(serverURL: "https://claw.example", userId: "alice")
        let store = try LocalStore.openInMemory(account: account)
        defer { try? store.close() }

        let sink = RecordingProjectionSink()
        let router = EventRouter(localStore: store)
        router.projectionSink = sink
        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s1")

        // Commit seq 1 with ingestSequence 10 cleanly.
        let first = makeMessage(id: "srv-1", sessionKey: key, content: "original", ingestSequence: 10)
        _ = try await router.route(frame: SequencedSocketFrame(seq: 1, streamId: "stream-1", event: .newMessage(chatJid: key, message: first)))
        #expect(router.cursor == 1)
        #expect(try await store.reader.fetchSyncState().cursor == 1)

        // Now send seq 2 with a conflicting server_message_id claiming the SAME ingestSequence 10.
        // LocalStoreWriter throws `.ingestSequenceConflict`, rolling back the entire transaction.
        let conflicting = makeMessage(id: "srv-conflict", sessionKey: key, content: "conflict", ingestSequence: 10)
        var didThrowConflict = false
        do {
            _ = try await router.route(frame: SequencedSocketFrame(
                seq: 2,
                streamId: "stream-1",
                event: .newMessage(chatJid: key, message: conflicting)
            ))
        } catch LocalStoreError.ingestSequenceConflict {
            didThrowConflict = true
        }

        #expect(didThrowConflict)
        #expect(router.cursor == 1)
        #expect(try await store.reader.fetchSyncState().cursor == 1)
        #expect(try await store.reader.fetchMessages(sessionKey: key).map(\.id) == ["srv-1"])
        #expect(sink.committedEvents.count == 1)
    }

    @Test("Streaming deltas coalesce without SQLite writes and flush atomically before terminal commit")
    func streamingDeltaBatchingNeverWritesSQLiteAndFlushesBeforeTerminal() async throws {
        let account = try AccountIdentityKey(serverURL: "https://claw.example", userId: "alice")
        let store = try LocalStore.openInMemory(account: account)
        defer { try? store.close() }

        let clock = MutableClock()
        let gate = SleepGate()
        let sink = RecordingProjectionSink()
        let router = EventRouter(
            localStore: store,
            streamBatchInterval: .milliseconds(50),
            now: { clock.now },
            sleep: { _ in try await gate.wait() }
        )
        router.projectionSink = sink
        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s1")

        // 1st delta emits immediately (leading edge for low TTFT); next 3 deltas within 50 ms batch together.
        _ = try await router.route(frame: SequencedSocketFrame(
            seq: 1,
            streamId: "s-epoch",
            event: .streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "Hello "))
        ))
        _ = try await router.route(frame: SequencedSocketFrame(
            seq: 2,
            streamId: "s-epoch",
            event: .streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "world"))
        ))
        _ = try await router.route(frame: SequencedSocketFrame(
            seq: 3,
            streamId: "s-epoch",
            event: .streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_delta", text: "thinking..."))
        ))
        _ = try await router.route(frame: SequencedSocketFrame(
            seq: 4,
            streamId: "s-epoch",
            event: .streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "tool_progress", toolName: "bash"))
        ))

        // Zero SQLite writes occurred for any delta frame; in-memory cursor tracked seq 4 while DB cursor is still nil.
        #expect(router.cursor == 4)
        #expect(try await store.reader.fetchSyncState().cursor == nil)
        #expect(try await store.reader.fetchMessages(sessionKey: key).isEmpty)
        #expect(sink.streamBatches.count == 1)
        #expect(router.pendingStreamDeltaSessionKeys == [key])

        // Terminal assistant message arrives on seq 5 -> flushes batched 3 deltas first, commits message + cursor 5 to SQLite, then emits terminal cleanup.
        let finalMsg = makeMessage(
            id: "srv-final-1",
            sessionKey: key,
            content: "Hello world",
            isFromMe: true,
            ingestSequence: 1,
            sourceKind: "sdk_final"
        )
        _ = try await router.route(frame: SequencedSocketFrame(
            seq: 5,
            streamId: "s-epoch",
            event: .newMessage(chatJid: key, message: finalMsg)
        ))

        #expect(router.pendingStreamDeltaSessionKeys.isEmpty)
        #expect(router.cursor == 5)
        #expect(try await store.reader.fetchSyncState().cursor == 5)
        #expect(try await store.reader.fetchMessages(sessionKey: key).map(\.id) == ["srv-final-1"])
        #expect(sink.streamBatches.count == 2)
        #expect(sink.streamBatches[1].events.count == 3)
        #expect(sink.streamBatches[1].flushedBeforeTerminal)
        // Strict ordering: leading delta -> pre-terminal flush -> SQLite-committed message -> terminal cleanup.
        #expect(sink.eventOrder == [
            "stream:\(key):1:preTerminal=false",
            "stream:\(key):3:preTerminal=true",
            "commit:newMessage:\(key):srv-final-1",
            "terminal:\(key)",
        ])
        gate.releaseAll()
        await router.stop()
    }

    @Test("Gap backfill replays 3 buffered frames (1 overlapping with REST page) with exact deduplication")
    func gapBackfillDeduplicatesBufferedFrames() async throws {
        let account = try AccountIdentityKey(serverURL: "https://claw.example", userId: "alice")
        let store = try LocalStore.openInMemory(account: account)
        defer { try? store.close() }

        let sink = RecordingProjectionSink()
        let router = EventRouter(localStore: store)
        router.projectionSink = sink
        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s1")

        // Server restart triggers gap via real fixture `ack.restart-ahead.json`.
        let restartAck = try loadServerWSFixture("ack.restart-ahead.json")
        let decision = try await router.handleResumeAck(restartAck)
        guard case .gap = decision else {
            Issue.record("Expected gap decision for ack.restart-ahead.json")
            return
        }
        #expect(router.isBufferingForResync)

        // While backfill is pending, 3 live frames arrive; frame 1 (m-2) duplicates a message
        // that REST backfill will return, while frames 2 (m-3) and 3 (m-4) are brand new.
        let m2Dup = makeMessage(id: "m-2", sessionKey: key, content: "from rest & live", ingestSequence: 2, timestamp: "2026-12-09T10:00:02Z")
        let m3Live = makeMessage(id: "m-3", sessionKey: key, content: "live 3", ingestSequence: 3, timestamp: "2026-12-09T10:00:03Z")
        let m4Live = makeMessage(id: "m-4", sessionKey: key, content: "live 4", ingestSequence: 4, timestamp: "2026-12-09T10:00:04Z")

        _ = try await router.route(frame: SequencedSocketFrame(seq: 9, streamId: restartAck.streamId, event: .newMessage(chatJid: key, message: m2Dup)))
        _ = try await router.route(frame: SequencedSocketFrame(seq: 10, streamId: restartAck.streamId, event: .newMessage(chatJid: key, message: m3Live)))
        _ = try await router.route(frame: SequencedSocketFrame(seq: 11, streamId: restartAck.streamId, event: .newMessage(chatJid: key, message: m4Live)))
        #expect(router.bufferedFrameCount == 3)

        let m1Rest = makeMessage(id: "m-1", sessionKey: key, content: "rest 1", ingestSequence: 1, timestamp: "2026-12-09T10:00:01Z")
        let m2Rest = makeMessage(id: "m-2", sessionKey: key, content: "from rest & live", ingestSequence: 2, timestamp: "2026-12-09T10:00:02Z")

        let outcome = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(
                sessionKey: sessionKey,
                messages: [m1Rest, m2Rest],
                hasMore: false,
                coveredRange: try LocalCoverageInterval(fromSeq: 1, toSeq: 2)
            )
        }

        #expect(!router.isBufferingForResync)
        #expect(outcome.pagesFetched == 1)
        #expect(outcome.replayedBufferedFrames == 3)
        #expect(outcome.deduplicatedMessageCount == 1)
        #expect(outcome.failedSessions.isEmpty)
        #expect(router.cursor == 11)
        #expect(router.streamId == restartAck.streamId)
        #expect(try await store.reader.fetchSyncState().cursor == 11)
        #expect(try await store.reader.fetchSyncState().streamId == restartAck.streamId)

        // Every message appears strictly once in SQLite!
        let storedIds = try await store.reader.fetchMessages(sessionKey: key).map(\.id)
        #expect(storedIds == ["m-1", "m-2", "m-3", "m-4"])
    }

    @Test("Gap backfill enforces 3-page / 2-hole budget and leaves remaining uncovered holes in coverage")
    func gapBackfillRespectsBudgetAndLeavesHole() async throws {
        let account = try AccountIdentityKey(serverURL: "https://claw.example", userId: "alice")
        let store = try LocalStore.openInMemory(account: account)
        defer { try? store.close() }

        let router = EventRouter(localStore: store, budget: .default)
        #expect(router.budget.maxPages == 3)
        #expect(router.budget.maxHoles == 2)
        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s-holes")

        // Seed 3 disjoint covered islands: [1..2], [10..11], [20..21] -> 2 existing holes ([3..9], [12..19]),
        // and the latest page [30..31] creates a 3rd hole ([22..29]).
        try await router.commitMessagesPage(
            sessionKey: key,
            messages: [
                makeMessage(id: "m1", sessionKey: key, content: "1", ingestSequence: 1),
                makeMessage(id: "m2", sessionKey: key, content: "2", ingestSequence: 2),
            ],
            coveredRange: try LocalCoverageInterval(fromSeq: 1, toSeq: 2)
        )
        try await router.commitMessagesPage(
            sessionKey: key,
            messages: [
                makeMessage(id: "m10", sessionKey: key, content: "10", ingestSequence: 10),
                makeMessage(id: "m11", sessionKey: key, content: "11", ingestSequence: 11),
            ],
            coveredRange: try LocalCoverageInterval(fromSeq: 10, toSeq: 11)
        )
        try await router.commitMessagesPage(
            sessionKey: key,
            messages: [
                makeMessage(id: "m20", sessionKey: key, content: "20", ingestSequence: 20),
                makeMessage(id: "m21", sessionKey: key, content: "21", ingestSequence: 21),
            ],
            coveredRange: try LocalCoverageInterval(fromSeq: 20, toSeq: 21)
        )

        router.beginResyncBuffering(targetCursor: 50, targetStreamId: "stream-budget")

        let outcome = try await router.performResyncBackfill(sessions: [key]) { sessionKey, beforeSeq in
            if beforeSeq == nil {
                return ResyncBackfillPage(
                    sessionKey: sessionKey,
                    messages: [
                        ChatMessage(id: "m30", chatJid: sessionKey, sender: "u", senderName: "U", content: "30", timestamp: "2026-12-09T10:30:00Z", isFromMe: false, ingestSequence: 30),
                        ChatMessage(id: "m31", chatJid: sessionKey, sender: "u", senderName: "U", content: "31", timestamp: "2026-12-09T10:31:00Z", isFromMe: false, ingestSequence: 31),
                    ],
                    hasMore: true,
                    coveredRange: try LocalCoverageInterval(fromSeq: 30, toSeq: 31)
                )
            } else if beforeSeq == 30 {
                return ResyncBackfillPage(
                    sessionKey: sessionKey,
                    messages: [
                        ChatMessage(id: "m22", chatJid: sessionKey, sender: "u", senderName: "U", content: "22", timestamp: "2026-12-09T10:22:00Z", isFromMe: false, ingestSequence: 22),
                        ChatMessage(id: "m29", chatJid: sessionKey, sender: "u", senderName: "U", content: "29", timestamp: "2026-12-09T10:29:00Z", isFromMe: false, ingestSequence: 29),
                    ],
                    hasMore: true,
                    coveredRange: try LocalCoverageInterval(fromSeq: 22, toSeq: 29)
                )
            } else {
                return ResyncBackfillPage(
                    sessionKey: sessionKey,
                    messages: [
                        ChatMessage(id: "m12", chatJid: sessionKey, sender: "u", senderName: "U", content: "12", timestamp: "2026-12-09T10:12:00Z", isFromMe: false, ingestSequence: 12),
                        ChatMessage(id: "m19", chatJid: sessionKey, sender: "u", senderName: "U", content: "19", timestamp: "2026-12-09T10:19:00Z", isFromMe: false, ingestSequence: 19),
                    ],
                    hasMore: true,
                    coveredRange: try LocalCoverageInterval(fromSeq: 12, toSeq: 19)
                )
            }
        }

        // Budget exhausted after 3 pages (1 latest + 2 holes); oldest hole [3..9] remains open for "Load older messages".
        #expect(outcome.pagesFetched == 3)
        #expect(outcome.holesFilled == 2)
        #expect(outcome.budgetExhausted)
        #expect(outcome.hasUncoveredHistory)
        #expect(outcome.remainingGapsBySession[key] == [LocalCoverageGap(fromSeq: 3, toSeq: 9)])
        #expect(try await store.reader.fetchGaps(sessionKey: key) == [LocalCoverageGap(fromSeq: 3, toSeq: 9)])
    }

    @Test("Atomic cutover carries even a metadata-only owner and leaves absent ownership unset")
    func cutoverAccountOwner() async throws {
        let account = try AccountIdentityKey(serverURL: "https://claw.example", userId: "alice")
        for owner: String? in ["server-id", nil] {
            let memory = try LocalStore.openInMemory(account: account)
            let target = try LocalStore.openInMemory(account: account)
            defer {
                try? memory.close()
                try? target.close()
            }
            let router = EventRouter(localStore: memory)
            try await router.commitAccountUserId(owner)
            #expect(try await router.cutoverTemporaryInMemoryStore(memory, to: target))
            #expect(try await target.reader.fetchAccountUserId() == owner)
        }
    }

    @Test("resetForAccountUserChange and cutoverTemporaryInMemoryStore migrate all tables and guard closed/stopped stores")
    func resetForAccountUserChangeAndAtomicCutoverMigrateAllTablesAndGuardClosedOrStoppedStores() async throws {
        #expect(!LocalEventWriteBatch().hasMutations)
        #expect(LocalEventWriteBatch(deletedSessionKeys: ["k"]).hasMutations)
        #expect(LocalEventWriteBatch(replacedWorkspaceJids: ["w"]).hasMutations)
        #expect(LocalEventWriteBatch(deletedMessages: [LocalMessageDeletion(sessionKey: "k", serverMessageId: "m")]).hasMutations)
        #expect(LocalEventWriteBatch(removedOutboxClientMessageIds: ["c"]).hasMutations)
        #expect(LocalEventWriteBatch(cursorUpdate: LocalCursorUpdate(cursor: 1, streamId: "st")).hasMutations)
        #expect(LocalEventWriteBatch(lastSelectedSessionKeyUpdate: LocalSelectionUpdate(sessionKey: "k")).hasMutations)

        let account = try AccountIdentityKey(serverURL: "https://claw.example", userId: "alice")
        let oldStore = try LocalStore.openInMemory(account: account)
        let memoryStore = try LocalStore.openInMemory(account: account)
        let reopenedStore = try LocalStore.openInMemory(account: account)
        defer {
            try? oldStore.close()
            try? memoryStore.close()
            try? reopenedStore.close()
        }

        let router = EventRouter(localStore: oldStore)
        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s-cutover")
        try await router.route(frame: SequencedSocketFrame(
            seq: 1,
            streamId: "stream-u1",
            event: .newMessage(chatJid: key, message: makeMessage(id: "u1-m1", sessionKey: key, content: "old"))
        ))
        router.beginResyncBuffering(targetCursor: 9, targetStreamId: "stream-u1")
        #expect(router.cursor == 1)
        #expect(router.streamId == "stream-u1")
        #expect(router.isBufferingForResync)

        let detachedTail = router.resetForAccountUserChange(temporaryStore: memoryStore)
        await detachedTail?.value
        #expect(router.cursor == 0)
        #expect(router.streamId == nil)
        #expect(!router.isBufferingForResync)
        #expect(router.localStore === memoryStore)

        let ws = WorkspaceGroup(jid: "web:home", name: "Home", folder: "home")
        let sessionRow = LocalSessionRow(
            workspaceJid: "web:home",
            session: SessionInfo(id: "s-cutover", name: "Cutover", createdAt: "2026-12-10T01:00:00Z")
        )
        let outboxEntry = LocalOutboxEntry(
            clientMessageId: "c-u2-1",
            sessionKey: key,
            content: "queued while wiping",
            timestamp: "2026-12-10T01:01:00Z"
        )
        let anchor = LocalReadAnchor(sessionKey: key, messageId: "u2-m5")
        try await memoryStore.writer.commitEventBatch(LocalEventWriteBatch(
            upsertedSessions: [sessionRow],
            workspacesSnapshotUpdate: [ws],
            messageBatches: [
                LocalMessageUpsert(
                    sessionKey: key,
                    messages: [makeMessage(id: "u2-m1", sessionKey: key, content: "one", ingestSequence: 1)],
                    coveredRange: try LocalCoverageInterval(fromSeq: 1, toSeq: 2)
                ),
                LocalMessageUpsert(
                    sessionKey: key,
                    messages: [makeMessage(id: "u2-m5", sessionKey: key, content: "five", ingestSequence: 5)],
                    coveredRange: try LocalCoverageInterval(fromSeq: 5, toSeq: 6)
                ),
            ],
            enqueuedOutbox: [outboxEntry],
            readAnchorUpdates: [key: anchor],
            cursorUpdate: LocalCursorUpdate(cursor: 7, streamId: "stream-u2"),
            lastSelectedSessionKeyUpdate: LocalSelectionUpdate(sessionKey: key)
        ))

        // Superseded memoryStore declines without mutating reopenedStore.
        let wrongMem = try LocalStore.openInMemory(account: account)
        defer { try? wrongMem.close() }
        #expect(try await router.cutoverTemporaryInMemoryStore(wrongMem, to: reopenedStore) == false)

        // Closed target store throws `storeClosed`, keeps `router.localStore === memoryStore` throughout,
        // records stage detail in diagnostics, and preserves concurrent writes on `memoryStore`.
        let closedTarget = try LocalStore.openInMemory(account: account)
        try closedTarget.close()
        let capturedCutoverErrors = LockedDiagnosticEvents()
        let failedCutoverTask = HCDiagnosticSink.withScopedHandler({ event in
            if event.level == .error {
                capturedCutoverErrors.append(event)
            }
        }) {
            Task { @MainActor in
                try await router.cutoverTemporaryInMemoryStore(memoryStore, to: closedTarget)
            }
        }
        await Task.yield()
        router.enqueueLastSelectedSessionKeyCommit("web:home#agent:survived-failed-cutover")
        await #expect(throws: LocalStoreError.storeClosed) {
            _ = try await failedCutoverTask.value
        }
        await router.drainPendingWrites()
        #expect(router.localStore === memoryStore)
        #expect(capturedCutoverErrors.events.contains {
            $0.title == "EventRouter failed to cut over temporary in-memory LocalStore to disk"
                && $0.detail?.contains("stage=precheck") == true
        })
        #expect(try await memoryStore.reader.fetchSyncState().lastSelectedSessionKey == "web:home#agent:survived-failed-cutover")

        // Restore expected selection key and verify valid cutover migrates all tables, disjoint coverage
        // intervals, and redirects trailing writes queued during cutover onto `reopenedStore` in FIFO order.
        router.enqueueLastSelectedSessionKeyCommit(key)
        let validCutoverTask = Task { @MainActor in
            try await router.cutoverTemporaryInMemoryStore(memoryStore, to: reopenedStore)
        }
        await Task.yield()
        let postCutoverTrailingKey = "web:home#agent:s-post-cutover"
        router.enqueueLastSelectedSessionKeyCommit(postCutoverTrailingKey)
        #expect(try await validCutoverTask.value)
        await router.drainPendingWrites()
        #expect(router.localStore === reopenedStore)
        #expect(router.cursor == 7)
        #expect(router.streamId == "stream-u2")
        #expect(try await reopenedStore.reader.fetchWorkspaces().map(\.jid) == ["web:home"])
        #expect(try await reopenedStore.reader.fetchSessions().map(\.sessionKey) == [key])
        #expect(try await reopenedStore.reader.fetchMessages(sessionKey: key).map(\.id) == ["u2-m1", "u2-m5"])
        #expect(try await reopenedStore.reader.fetchCoverage(sessionKey: key) == [
            try LocalCoverageInterval(fromSeq: 1, toSeq: 2),
            try LocalCoverageInterval(fromSeq: 5, toSeq: 6),
        ])
        #expect(try await reopenedStore.reader.fetchOutbox().map(\.clientMessageId) == ["c-u2-1"])
        #expect(try await reopenedStore.reader.fetchReadAnchor(sessionKey: key)?.messageId == "u2-m5")
        let sync = try await reopenedStore.reader.fetchSyncState()
        #expect(sync.cursor == 7)
        #expect(sync.streamId == "stream-u2")
        #expect(sync.lastSelectedSessionKey == postCutoverTrailingKey)

        // Stopped router declines further cutovers immediately.
        await router.stop()
        let postStopStore = try LocalStore.openInMemory(account: account)
        defer { try? postStopStore.close() }
        #expect(try await router.cutoverTemporaryInMemoryStore(reopenedStore, to: postStopStore) == false)
    }

    @Test("Work-item report messages sharing a clientMessageId never evict persisted outbox entries")
    func workItemReportNeverRemovesPersistedOutboxEntry() {
        let report = ChatMessage(
            id: "report-1",
            chatJid: "web:home#agent:main",
            sender: "worker",
            senderName: "代码研发",
            content: "<work_report item=\"#1\" state=\"ready\"/>\nDone",
            timestamp: "2026-12-28T00:00:00Z",
            isFromMe: false,
            clientMessageId: "shared-client-id",
            sourceKind: "work_item_input"
        )
        let reportBatch = EventRouter.makeWriteBatch(
            for: .newMessage(chatJid: report.chatJid, message: report),
            cursorUpdate: nil
        )
        #expect(reportBatch?.removedOutboxClientMessageIds.isEmpty == true)

        let userEcho = ChatMessage(
            id: "user-1",
            chatJid: "web:home#agent:main",
            sender: "u1",
            senderName: "User",
            content: "hello",
            timestamp: "2026-12-28T00:00:01Z",
            isFromMe: false,
            clientMessageId: "shared-client-id"
        )
        let userBatch = EventRouter.makeWriteBatch(
            for: .newMessage(chatJid: userEcho.chatJid, message: userEcho),
            cursorUpdate: nil
        )
        #expect(userBatch?.removedOutboxMatches == [LocalOutboxRemoval(sessionKey: userEcho.chatJid, clientMessageId: "shared-client-id")])
        #expect(userBatch?.removedOutboxClientMessageIds.isEmpty == true)

        // Reports with local-/pending-/reply- server IDs are non-ephemeral and must still persist.
        for prefixedId in ["local-report-1", "pending-report-2", "reply-report-3"] {
            let prefixedReport = ChatMessage(
                id: prefixedId,
                chatJid: "web:home#agent:main",
                sender: "worker",
                senderName: "代码研发",
                content: "<work_report state=\"ready\"/>\nPersisted",
                timestamp: "2026-12-28T00:00:02Z",
                isFromMe: false,
                clientMessageId: "shared-client-id",
                sourceKind: "work_item_input"
            )
            let batch = EventRouter.makeWriteBatch(
                for: .newMessage(chatJid: prefixedReport.chatJid, message: prefixedReport),
                cursorUpdate: nil
            )
            #expect(batch?.messageBatches.first?.messages.map(\.id) == [prefixedId])
            #expect(batch?.removedOutboxMatches.isEmpty == true)
            #expect(batch?.removedOutboxClientMessageIds.isEmpty == true)
        }
    }

    @Test("Foreign-session user echo sharing clientMessageId never deletes another session's SQLite outbox entry")
    func foreignSessionEchoPreservesSQLiteOutboxEntry() async throws {
        let identity = try AccountIdentityKey(serverURL: "https://claw.example", userId: "u1")
        let localStore = try LocalStore.openInMemory(account: identity)
        defer { try? localStore.close() }
        let router = EventRouter(localStore: localStore)
        let sessionA = "web:main#agent:a"
        let sessionB = "web:main#agent:b"
        let outboxEntry = LocalOutboxEntry(
            clientMessageId: "cid-cross",
            sessionKey: sessionA,
            content: "pending in A",
            timestamp: "2026-12-28T00:00:00Z"
        )
        router.enqueueOutboxUpsert(outboxEntry)
        await router.drainPendingWrites()
        #expect(try await localStore.reader.fetchOutbox().map(\.clientMessageId) == ["cid-cross"])

        let foreignEcho = ChatMessage(
            id: "srv-b-echo", chatJid: sessionB, sender: "u1", senderName: "Me",
            content: "echo in B", timestamp: "2026-12-28T00:00:01Z",
            isFromMe: false, clientMessageId: "cid-cross"
        )
        _ = try await router.route(frame: SequencedSocketFrame(event: .newMessage(chatJid: sessionB, message: foreignEcho)))
        await router.drainPendingWrites()
        #expect(try await localStore.reader.fetchOutbox().map(\.clientMessageId) == ["cid-cross"])

        let sameSessionEcho = ChatMessage(
            id: "srv-a-echo", chatJid: sessionA, sender: "u1", senderName: "Me",
            content: "pending in A", timestamp: "2026-12-28T00:00:02Z",
            isFromMe: false, clientMessageId: "cid-cross"
        )
        _ = try await router.route(frame: SequencedSocketFrame(event: .newMessage(chatJid: sessionA, message: sameSessionEcho)))
        await router.drainPendingWrites()
        #expect(try await localStore.reader.fetchOutbox().isEmpty)
    }

    @Test("Gap recovery persists buffered agent_status removal in SQLite and preserves pending-removal workspace history")
    func gapRecoveryPersistsAgentStatusRemovalAndPendingRemovalDowngradesReplacement() async throws {
        let wsJid = "web:main"
        let identity = try AccountIdentityKey(serverURL: "https://claw.example", userId: "u1")
        let localStore = try LocalStore.openInMemory(account: identity)
        defer { try? localStore.close() }
        let router = EventRouter(localStore: localStore)
        let session = SessionInfo(id: "gap-victim", name: "Victim", kind: "conversation", status: "idle", createdAt: "2026-12-28T00:01:00Z")
        let sessionKey = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: "gap-victim")
        try await router.commitWorkspacesAndSessions(
            workspaces: [WorkspaceGroup(jid: wsJid, name: "Main", folder: "main", isHome: true)],
            sessions: [LocalSessionRow(workspaceJid: wsJid, session: session, updatedAt: Date())]
        )
        try await router.commitMessagesPage(
            sessionKey: sessionKey,
            messages: [ChatMessage(id: "m1", chatJid: sessionKey, sender: "u1", senderName: "Me", content: "hi", timestamp: "2026-12-28T00:01:00Z", isFromMe: false, ingestSequence: 1)]
        )

        // Blocker #2: While `gap-victim` has an unresolved pending removal, a replacement commit
        // for `wsJid` must downgrade to upsert-only and NOT cascade-delete `gap-victim`'s messages.
        router.pendingRemovalKeys.insert(sessionKey)
        router.enqueueWorkspacesAndSessionsCommit(
            workspaces: nil,
            sessions: [LocalSessionRow(workspaceJid: wsJid, session: session, updatedAt: Date())],
            replacedWorkspaceJids: [wsJid],
            sinceSessionMutationRevision: router.currentSessionMutationRevision()
        )
        router.pendingRemovalKeys.remove(sessionKey)
        await router.drainPendingWrites()
        #expect((try await localStore.reader.fetchMessages(sessionKey: sessionKey)).map(\.id) == ["m1"])

        // Blocker #1 + #2 + #5: Establish cursor=1, seed an outbox entry, then trigger a sequence gap
        // with: pre-removal message echo (seq=4), removal (seq=5), recreation (seq=6), and post-recreation
        // message M (seq=7) ALSO present in REST backfill. Hold an active REST sync revision across replay.
        router.enqueueOutboxUpsert(LocalOutboxEntry(
            clientMessageId: "cid-gap-echo", sessionKey: sessionKey,
            content: "stale echo", timestamp: "2026-12-28T00:01:02Z"
        ))
        await router.drainPendingWrites()
        _ = try await router.route(frame: SequencedSocketFrame(seq: 1, streamId: "s1", event: .newMessage(
            chatJid: sessionKey,
            message: ChatMessage(id: "m2", chatJid: sessionKey, sender: "u1", senderName: "Me", content: "seed", timestamp: "2026-12-28T00:01:01Z", isFromMe: false, ingestSequence: 2)
        )))
        let activeSync = router.beginSessionSyncRevision()
        let preRemovalMsg = ChatMessage(id: "m-pre-remove", chatJid: sessionKey, sender: "u1", senderName: "Me", content: "stale echo", timestamp: "2026-12-28T00:01:02Z", isFromMe: false, clientMessageId: "cid-gap-echo", ingestSequence: 3)
        let gapClass = try await router.route(frame: SequencedSocketFrame(seq: 4, streamId: "s1", event: .newMessage(chatJid: sessionKey, message: preRemovalMsg)))
        if case .gap = gapClass {} else { Issue.record("Expected gap classification") }
        let removeEvent = AgentStatusEvent(workspaceJid: wsJid, agentId: "gap-victim", status: "idle", resultSummary: "__removed__")
        _ = try await router.route(frame: SequencedSocketFrame(seq: 5, streamId: "s1", event: .agentStatus(removeEvent)))
        let recreateEvent = AgentStatusEvent(workspaceJid: wsJid, agentId: "gap-victim", status: "running", name: "Reborn")
        _ = try await router.route(frame: SequencedSocketFrame(seq: 6, streamId: "s1", event: .agentStatus(recreateEvent)))
        let postRecreationMsg = ChatMessage(id: "m-post-recreate", chatJid: sessionKey, sender: "u1", senderName: "Me", content: "fresh after rebirth", timestamp: "2026-12-28T00:01:05Z", isFromMe: false, ingestSequence: 4)
        _ = try await router.route(frame: SequencedSocketFrame(seq: 7, streamId: "s1", event: .newMessage(chatJid: sessionKey, message: postRecreationMsg)))
        let postRecDeletedMsg = ChatMessage(id: "m-post-deleted", chatJid: sessionKey, sender: "u1", senderName: "Me", content: "will be deleted", timestamp: "2026-12-28T00:01:06Z", isFromMe: false, ingestSequence: 5)
        _ = try await router.route(frame: SequencedSocketFrame(seq: 8, streamId: "s1", event: .newMessage(chatJid: sessionKey, message: postRecDeletedMsg)))
        _ = try await router.route(frame: SequencedSocketFrame(seq: 9, streamId: "s1", event: .messageDeleted(chatJid: sessionKey, messageId: "m-post-deleted")))

        _ = try await router.performResyncBackfill(
            sessions: [sessionKey],
            fetchPage: { key, _ in ResyncBackfillPage(sessionKey: key, messages: [preRemovalMsg, postRecreationMsg], hasMore: false) }
        )
        await router.drainPendingWrites()
        // Pre-removal messages are wiped; post-recreation message M survives even though REST backfill already wrote M;
        // post-recreation message deleted at seq=9 stays absent; earned outbox echo acknowledgement survives removal!
        #expect((try await localStore.reader.fetchMessages(sessionKey: sessionKey)).map(\.id) == ["m-post-recreate"])
        #expect(try await localStore.reader.fetchOutbox().isEmpty)
        #expect(try await localStore.reader.fetchSyncState().cursor == 9)

        // Overlapping REST commit containing the recreated session row must NOT be deleted by a deferred tombstone (#2).
        let rebornSession = SessionInfo(id: "gap-victim", name: "Reborn", kind: "conversation", status: "running", createdAt: "2026-12-28T00:01:04Z")
        router.enqueueWorkspacesAndSessionsCommit(
            workspaces: nil,
            sessions: [LocalSessionRow(workspaceJid: wsJid, session: rebornSession, updatedAt: Date())],
            sinceSessionMutationRevision: activeSync.revision
        )
        router.endSessionSyncRevision(activeSync.token)
        await router.drainPendingWrites()
        #expect((try await localStore.reader.fetchSessions()).first(where: { $0.session.id == "gap-victim" })?.session.name == "Reborn")
    }

    @Test("Pending router removal blocks equal-revision REST upsert and retires completed removal records")
    func pendingRouterRemovalBlocksEqualRevisionRestUpsertAndRetiresBookkeeping() async throws {
        let wsJid = "web:main"
        let identity = try AccountIdentityKey(serverURL: "https://claw.example", userId: "u1")
        let localStore = try LocalStore.openInMemory(account: identity)
        defer { try? localStore.close() }
        let router = EventRouter(localStore: localStore)
        let invalidatedCount = LockedCounter()
        router.onBeforeSessionRemovalPersist = { invalidatedCount.increment() }
        let doomed = SessionInfo(id: "doomed", name: "Doomed", kind: "conversation", status: "idle", createdAt: "2026-12-28T00:01:00Z")
        try await router.commitWorkspacesAndSessions(
            workspaces: [WorkspaceGroup(jid: wsJid, name: "Main", folder: "main", isHome: true)],
            sessions: [LocalSessionRow(workspaceJid: wsJid, session: doomed, updatedAt: Date())]
        )

        let removeEvent = AgentStatusEvent(workspaceJid: wsJid, agentId: "doomed", status: "idle", resultSummary: "__removed__")
        let sync = router.beginSessionSyncRevision()
        _ = try await router.route(frame: SequencedSocketFrame(event: .agentStatus(removeEvent)))
        #expect(invalidatedCount.value == 1)
        let equalRev = router.currentSessionMutationRevision()
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: "doomed")
        router.pendingRemovalKeys.insert(key)
        router.enqueueWorkspacesAndSessionsCommit(
            workspaces: nil,
            sessions: [LocalSessionRow(workspaceJid: wsJid, session: doomed, updatedAt: Date())],
            sinceSessionMutationRevision: equalRev
        )
        router.pendingRemovalKeys.remove(key)
        router.endSessionSyncRevision(sync.token)
        await router.drainPendingWrites()

        let persisted = try await localStore.reader.fetchSessions()
        #expect(persisted.first(where: { $0.session.id == "doomed" }) == nil)
        #expect(router.completedRemovalRevisionByKey.isEmpty)

        // M24: A failed removal transaction (closed store) must NOT record a completed removal,
        // and a pending removal suppresses stale upserts without cascading an uncommitted deletion.
        let survivor = SessionInfo(id: "survivor", name: "Survivor", kind: "conversation", status: "idle", createdAt: "2026-12-28T00:02:00Z")
        try await router.commitWorkspacesAndSessions(
            workspaces: nil,
            sessions: [LocalSessionRow(workspaceJid: wsJid, session: survivor, updatedAt: Date())]
        )
        let survivorKey = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: "survivor")
        router.pendingRemovalKeys.insert(survivorKey)
        router.enqueueWorkspacesAndSessionsCommit(
            workspaces: nil,
            sessions: [LocalSessionRow(workspaceJid: wsJid, session: survivor, updatedAt: Date())],
            sinceSessionMutationRevision: router.currentSessionMutationRevision()
        )
        router.pendingRemovalKeys.remove(survivorKey)
        await router.drainPendingWrites()
        // Pending removal suppressed the stale upsert without independently deleting `survivor`.
        #expect((try await localStore.reader.fetchSessions()).contains(where: { $0.session.id == "survivor" }))

        let failedSync = router.beginSessionSyncRevision()
        try localStore.close()
        let failRemove = AgentStatusEvent(workspaceJid: wsJid, agentId: "survivor", status: "idle", resultSummary: "__removed__")
        do {
            _ = try await router.route(frame: SequencedSocketFrame(event: .agentStatus(failRemove)))
            Issue.record("Expected closed-store failure")
        } catch {
            // Expected failure
        }
        #expect(router.pendingRemovalKeys.isEmpty)
        #expect(router.completedRemovalRevisionByKey[survivorKey] == nil)
        router.endSessionSyncRevision(failedSync.token)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
