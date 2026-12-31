import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawSession

/// Wires `EventRouter` gaps into a real `SyncCoordinator`, exactly like
/// `AccountSession.eventRouterDidDetectGap` → `resume.handle(.sequenceGap)`.
@MainActor
private final class GapToCoordinatorSink: EventRouterProjectionSink {
    var coordinator: SyncCoordinator?
    var committed: [HappyClawSocketEvent] = []
    var streamBatches: [LiveTurnStreamBatch] = []
    var gaps: [WSGapReason] = []
    var resyncTasks: [Task<Void, Never>] = []

    func eventRouterDidEmitStreamBatch(_ batch: LiveTurnStreamBatch) { streamBatches.append(batch) }
    func eventRouterDidCommitSocketEvent(_ event: HappyClawSocketEvent) { committed.append(event) }
    func eventRouterDidCommitTerminalEvent(for sessionKey: String, event: HappyClawSocketEvent) {}
    func eventRouterDidDetectGap(_ reason: WSGapReason) {
        gaps.append(reason)
        if let task = coordinator?.handle(.sequenceGap) { resyncTasks.append(task) }
    }
}

/// Executes `resync` by running the router's budgeted backfill, like `AppStoreSyncExecutor`.
@MainActor
private final class BackfillingExecutor: SyncExecuting {
    var isSignedIn = true
    var socketState: HCReconnectSocketState = .connected
    var liveBootstrapPending = false
    var visibleSessionKeys: Set<String>
    let router: EventRouter
    let page: @Sendable (String) -> ResyncBackfillPage
    private(set) var resyncCount = 0

    init(router: EventRouter, visible: Set<String>, page: @escaping @Sendable (String) -> ResyncBackfillPage) {
        self.router = router
        self.visibleSessionKeys = visible
        self.page = page
    }

    func completeBootstrap() async {}
    func resumeSocket() async {}
    func didSuspend() {}
    func didResume() {}
    func resync(domains: Set<HCSyncDomain>, visibleSessionKeys: Set<String>, resumeID: UUID) async {
        resyncCount += 1
        guard router.isBufferingForResync else { return }
        let page = self.page
        _ = try? await router.performResyncBackfill(sessions: Array(visibleSessionKeys).sorted()) { key, _ in
            page(key)
        }
    }
}

/// A watchdog delay that only ends on cancellation (no wall-clock sleep in tests).
private let neverFires: @Sendable () async throws -> Void = {
    let (stream, _) = AsyncStream<Void>.makeStream()
    for await _ in stream {}
    throw CancellationError()
}

@Suite("EventRouter live gap recovery through SyncCoordinator (#111/#80)")
@MainActor
struct EventRouterGapRecoveryTests {
    private let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s1")

    private func message(_ id: String, seq: Int) -> ChatMessage {
        ChatMessage(
            id: id, chatJid: key, sender: "alice", senderName: "Alice", content: id,
            timestamp: "2026-12-09T10:00:0\(seq % 10)Z", isFromMe: false, ingestSequence: seq
        )
    }

    private func frame(_ id: String, seq: Int64) -> SequencedSocketFrame {
        SequencedSocketFrame(seq: seq, streamId: nil, event: .newMessage(chatJid: key, message: message(id, seq: Int(seq))))
    }

    private func store() throws -> LocalStore {
        try LocalStore.openInMemory(account: try AccountIdentityKey(serverURL: "https://claw.example", userId: "alice"))
    }

    @Test(arguments: [Int64(0), 5], ["new-stream", "", nil] as [String?])
    func freshAckReplacesPersistedBaseline(latest: Int64, stream: String?) async throws {
        let store = try store()
        defer { try? store.close() }
        let previous = EventRouter(localStore: store)
        try await previous.handleResumeAck(WSResumeAckPayload(latestSeq: 42, streamId: "old-stream"))
        let router = EventRouter()
        await router.attach(localStore: store)
        #expect(router.cursor == 42)
        #expect(router.streamId == "old-stream")
        let sink = GapToCoordinatorSink()
        router.projectionSink = sink
        router.beginFreshConnection()

        let ack = WSResumeAckPayload(afterSeq: latest, latestSeq: latest, replayed: 0, gap: false, streamId: stream)
        let decision = try await router.handleResumeAck(ack)
        let expectedStream = stream == "" ? nil : stream
        #expect(decision == .inSync(cursor: latest, streamId: expectedStream))
        #expect(router.cursor == latest)
        #expect(router.streamId == expectedStream)
        let persisted = try await store.reader.fetchSyncState()
        #expect(persisted.cursor == latest)
        #expect(persisted.streamId == expectedStream)
        #expect(!router.isBufferingForResync)
        let next = try await router.route(frame: frame("next", seq: latest + 1))
        #expect(next == .contiguous(nextSeq: latest + 1))
        #expect(sink.gaps.isEmpty)
    }

    @Test func freshAckStillRespectsExplicitGap() async throws {
        let router = EventRouter()
        let sink = GapToCoordinatorSink()
        router.projectionSink = sink
        router.beginFreshConnection()
        defer { router.abortResyncBuffering() }
        let decision = try await router.handleResumeAck(WSResumeAckPayload(latestSeq: 5, gap: true))
        #expect(decision == .gap(nextCursor: 5, streamId: nil, reason: .serverReportedGap))
        #expect(router.isBufferingForResync)
        #expect(sink.gaps == [.serverReportedGap])
    }

    @Test("In-connection jump 7 → 8 → 11 requests a resync that backfills, drains the buffer and projects 11")
    func liveGapDrivesCoordinatorBackfill() async throws {
        let store = try store()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFires
        let sink = GapToCoordinatorSink()
        router.projectionSink = sink
        let backfilled = [message("m9", seq: 9), message("m10", seq: 10)]
        let executor = BackfillingExecutor(router: router, visible: [key]) { sessionKey in
            ResyncBackfillPage(
                sessionKey: sessionKey, messages: backfilled, hasMore: false,
                coveredRange: EventRouter.inferCoverageInterval(from: backfilled)
            )
        }
        let coordinator = SyncCoordinator(executor: executor, sleep: { _ in })
        sink.coordinator = coordinator
        router.beginFreshConnection()

        _ = try await router.route(frame: frame("m7", seq: 7))
        _ = try await router.route(frame: frame("m8", seq: 8))
        #expect(coordinator.awaitingResumeAck == false)  // not a reconnect handshake
        _ = try await router.route(frame: frame("m11", seq: 11))

        #expect(sink.gaps.count == 1)
        let task = try #require(sink.resyncTasks.first)
        await task.value

        #expect(executor.resyncCount == 1)
        #expect(!router.isBufferingForResync)
        #expect(router.bufferedFrameCount == 0)
        #expect(router.cursor == 11)
        #expect(try await store.reader.fetchSyncState().cursor == 11)
        #expect(try await store.reader.fetchMessages(sessionKey: key).map(\.id).sorted() == ["m10", "m11", "m7", "m8", "m9"])
        let projectedIds = sink.committed.compactMap { event -> String? in
            if case let .newMessage(_, msg) = event { return msg.id }
            return nil
        }
        #expect(projectedIds.contains("m11"))
    }

    @Test("While buffering, lifecycle frames apply immediately and do not enter the buffer")
    func lifecycleFramesBypassBuffer() async throws {
        let store = try store()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFires
        let sink = GapToCoordinatorSink()
        router.projectionSink = sink
        router.beginResyncBuffering(targetCursor: 3)

        _ = try await router.route(frame: SequencedSocketFrame(seq: nil, streamId: nil, event: .connected(resuming: true)))
        _ = try await router.route(frame: frame("m5", seq: 5))
        await router.drainPendingWrites()

        #expect(router.bufferedFrameCount == 1)
        #expect(sink.committed.contains { if case .connected = $0 { return true }; return false })
    }

    @Test("A buffer overflow drops durable frames, so the backfill must not advance the cursor")
    func overflowKeepsCursor() async throws {
        let store = try store()
        defer { try? store.close() }
        let router = EventRouter(localStore: store, budget: ResyncBackfillBudget(maxBufferedFrames: 2))
        router.resyncWatchdogDelay = neverFires
        router.beginFreshConnection()
        _ = try await router.route(frame: frame("m1", seq: 1))
        _ = try await router.route(frame: frame("m3", seq: 3))  // gap → buffering
        _ = try await router.route(frame: frame("m4", seq: 4))
        _ = try await router.route(frame: frame("m5", seq: 5))  // evicts m3
        #expect(router.bufferedFrameCount == 2)

        _ = try await router.performResyncBackfill(sessions: []) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        #expect(!router.isBufferingForResync)
        #expect(router.cursor == 1)
        #expect(try await store.reader.fetchSyncState().cursor == 1)
    }

    @Test("Watchdog aborts buffering nobody drains and re-signals the gap")
    func watchdogAbortsStuckBuffer() async throws {
        let router = EventRouter()
        let sink = GapToCoordinatorSink()
        router.projectionSink = sink
        let (stream, fire) = AsyncStream<Void>.makeStream()
        router.resyncWatchdogDelay = { for await _ in stream { return } }
        router.beginResyncBuffering(targetCursor: 3)
        _ = try await router.route(frame: frame("m5", seq: 5))
        #expect(router.isBufferingForResync)

        fire.yield()
        while router.isBufferingForResync { await Task.yield() }
        #expect(router.bufferedFrameCount == 0)
        #expect(sink.gaps == [.sequenceJump])
    }

    @Test("An in-sync resume ack while buffering re-signals the gap instead of leaving it stuck")
    func inSyncAckWhileBufferingResignals() async throws {
        let router = EventRouter()
        router.resyncWatchdogDelay = neverFires
        let sink = GapToCoordinatorSink()
        router.projectionSink = sink
        router.beginResyncBuffering(targetCursor: 3)
        _ = try await router.handleResumeAck(WSResumeAckPayload(afterSeq: 0, latestSeq: 0, replayed: 0, gap: false, streamId: nil))
        #expect(sink.gaps == [.sequenceJump])
        #expect(router.isBufferingForResync)
    }

    @Test("While a resync is in flight, an in-sync ack and the watchdog leave it alone")
    func activeResyncIsNotInterrupted() async throws {
        let router = EventRouter()
        let sink = GapToCoordinatorSink()
        router.projectionSink = sink
        let (stream, fire) = AsyncStream<Void>.makeStream()
        var fired = 0
        router.resyncWatchdogDelay = {
            for await _ in stream { return }
            throw CancellationError()
        }
        router.beginResyncBuffering(targetCursor: 3)
        _ = try await router.route(frame: frame("m5", seq: 5))
        router.resyncDidStart()

        _ = try await router.handleResumeAck(WSResumeAckPayload(afterSeq: 3, latestSeq: 3))
        fire.yield()
        fired += 1
        for _ in 0..<50 { await Task.yield() }

        #expect(sink.gaps.isEmpty)
        #expect(router.isBufferingForResync)
        #expect(router.bufferedFrameCount == 1)
        #expect(fired == 1)

        // Once the resync is gone, the re-armed watchdog may recover a lost request.
        router.resyncDidFinish()
        fire.yield()
        while router.isBufferingForResync { await Task.yield() }
        #expect(sink.gaps == [.sequenceJump])
    }

    @Test("A second backfill while one is draining is a no-op: one replay, cursor monotonic, no frame lost")
    func backfillIsSingleFlight() async throws {
        let store = try store()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFires
        router.beginFreshConnection()
        _ = try await router.route(frame: frame("m1", seq: 1))
        _ = try await router.route(frame: frame("m3", seq: 3))  // gap → buffering
        _ = try await router.route(frame: frame("m4", seq: 4))

        let (gate, open) = AsyncStream<Void>.makeStream()
        let backfilled = [message("m2", seq: 2)]
        let first = Task { @MainActor in
            try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
                for await _ in gate { break }
                return ResyncBackfillPage(
                    sessionKey: sessionKey, messages: backfilled, hasMore: false,
                    coveredRange: EventRouter.inferCoverageInterval(from: backfilled)
                )
            }
        }
        while !router.isBackfillRunning { await Task.yield() }

        let second = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        #expect(second.replayedBufferedFrames == 0)
        #expect(router.isBufferingForResync)
        #expect(router.cursor == 1)

        open.yield()
        let outcome = try await first.value
        #expect(outcome.replayedBufferedFrames == 2)
        #expect(router.cursor == 4)
        #expect(try await store.reader.fetchSyncState().cursor == 4)
        #expect(try await store.reader.fetchMessages(sessionKey: key).map(\.id).sorted() == ["m1", "m2", "m3", "m4"])
    }

    @Test("A second jump inside the buffer stops the cursor before it, so that gap is re-detected")
    func secondJumpWhileBufferingKeepsCursorBeforeIt() async throws {
        let store = try store()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFires
        let sink = GapToCoordinatorSink()
        router.projectionSink = sink
        router.beginFreshConnection()
        _ = try await router.route(frame: frame("m1", seq: 1))
        _ = try await router.route(frame: frame("m3", seq: 3))  // gap → buffering
        _ = try await router.route(frame: frame("m4", seq: 4))
        _ = try await router.route(frame: frame("m7", seq: 7))  // second jump, never pulled

        _ = try await router.performResyncBackfill(sessions: []) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        #expect(router.cursor == 4)
        #expect(try await store.reader.fetchSyncState().cursor == 4)
        #expect(try await store.reader.fetchMessages(sessionKey: key).map(\.id).sorted() == ["m1", "m3", "m4", "m7"])

        _ = try await router.route(frame: frame("m8", seq: 8))
        #expect(sink.gaps.count == 2)
        #expect(router.isBufferingForResync)
    }

    @Test("Ignored sequenced frames advance EventRouter cursor contiguously without triggering false gaps")
    func ignoredSequencedFrameAdvancesCursorWithoutTriggeringGap() async throws {
        let store = try store()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFires
        let sink = GapToCoordinatorSink()
        router.projectionSink = sink
        router.beginFreshConnection()

        _ = try await router.route(frame: frame("m1", seq: 1))
        _ = try await router.route(frame: SequencedSocketFrame(seq: 2, streamId: nil, event: .ignoredSequencedFrame(type: "future_broadcast")))
        _ = try await router.route(frame: frame("m3", seq: 3))

        #expect(sink.gaps.isEmpty)
        #expect(!router.isBufferingForResync)
        #expect(router.cursor == 3)
        let committedMessageIds = sink.committed.compactMap { event -> String? in
            if case let .newMessage(_, msg) = event { return msg.id }
            return nil
        }
        #expect(committedMessageIds == ["m1", "m3"])
    }

    @Test("A stream delta that triggers a sequence gap applies immediately in order instead of buffering behind later deltas")
    func gapTriggeringStreamDeltaAppliesInOrderWithoutBufferingBehindLaterDeltas() async throws {
        let store = try store()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFires
        let sink = GapToCoordinatorSink()
        router.projectionSink = sink
        router.beginFreshConnection()

        _ = try await router.route(frame: frame("m1", seq: 1))
        let deltaA = StreamEventPayload(eventType: "text_delta", text: "first-chunk-", runId: "run-1")
        let deltaB = StreamEventPayload(eventType: "text_delta", text: "second-chunk", runId: "run-1")
        _ = try await router.route(frame: SequencedSocketFrame(seq: 3, streamId: nil, event: .streamEvent(chatJid: key, payload: deltaA)))
        _ = try await router.route(frame: SequencedSocketFrame(seq: 4, streamId: nil, event: .streamEvent(chatJid: key, payload: deltaB)))
        router.flushAllStreamDeltas()

        #expect(sink.gaps == [.sequenceJump])
        #expect(router.isBufferingForResync)
        #expect(router.bufferedFrameCount == 0)
        let streamedText = sink.streamBatches.flatMap(\.events).compactMap(\.text).joined()
        #expect(streamedText == "first-chunk-second-chunk")
    }

    @Test("Backfill deduplication suppresses stale buffered new_message while replaying run_finished")
    func backfillDedupSuppressesStaleBufferedMessageWhileReplayingRunFinished() async throws {
        let store = try store()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFires
        let sink = GapToCoordinatorSink()
        router.projectionSink = sink
        router.beginFreshConnection()

        _ = try await router.route(frame: frame("m1", seq: 1))
        let wsAssistantReply = ChatMessage(
            id: "msg-final-1", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "完整回复内容（WS 旧版），结尾包含模拟器截图验收及 codex_review。",
            timestamp: "2026-12-09T10:00:05Z", isFromMe: true, sourceKind: "sdk_final", ingestSequence: 5
        )
        let restAuthoritativeReply = wsAssistantReply.with {
            $0.content = "完整回复内容（REST 权威修订版），结尾包含模拟器截图验收及 codex_review。"
        }
        _ = try await router.route(frame: SequencedSocketFrame(seq: 5, streamId: nil, event: .newMessage(chatJid: key, message: wsAssistantReply)))
        _ = try await router.route(frame: SequencedSocketFrame(seq: 6, streamId: nil, event: .runFinished(chatJid: key, runId: "run-1")))

        let outcome = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(
                sessionKey: sessionKey,
                messages: [restAuthoritativeReply],
                hasMore: false,
                coveredRange: EventRouter.inferCoverageInterval(from: [restAuthoritativeReply])
            )
        }

        #expect(outcome.deduplicatedMessageCount == 1)
        let stored = try await store.reader.fetchMessages(sessionKey: key)
        #expect(stored.map(\.id) == ["m1", "msg-final-1"])
        #expect(stored.last?.content == restAuthoritativeReply.content)
        let replayKinds = sink.committed.dropFirst().map { event -> String in
            switch event {
            case let .newMessage(_, msg): return "new:\(msg.id)"
            case let .runFinished(_, runId): return "finished:\(runId ?? "")"
            default: return "other"
            }
        }
        // Deduplicated new_message is never re-projected (preventing stale REST/WS overwrite);
        // run_finished still replays so SocketEventProjector settles against live memory.
        #expect(replayKinds == ["finished:run-1"])
    }

    @Test("Disconnect, fresh connection, and buffered terminal frames flush pending coalesced stream deltas immediately")
    func disconnectFreshConnectionAndBufferedTerminalFlushPendingDeltas() async throws {
        let store = try store()
        defer { try? store.close() }
        let fixedNow = Date(timeIntervalSince1970: 1_767_144_200)
        let router = EventRouter(
            localStore: store,
            streamBatchInterval: .milliseconds(50),
            now: { fixedNow },
            sleep: { _ in try await neverFires() }
        )
        router.resyncWatchdogDelay = neverFires
        let sink = GapToCoordinatorSink()
        router.projectionSink = sink
        router.beginFreshConnection()

        // 1. First delta emits immediately; second delta within 50ms window buffers in pendingStreamDeltasBySession.
        let d1 = StreamEventPayload(eventType: "text_delta", text: "first-", runId: "run-1")
        let d2 = StreamEventPayload(eventType: "text_delta", text: "tail", runId: "run-1")
        _ = try await router.route(frame: SequencedSocketFrame(seq: 1, streamId: nil, event: .streamEvent(chatJid: key, payload: d1)))
        _ = try await router.route(frame: SequencedSocketFrame(seq: 2, streamId: nil, event: .streamEvent(chatJid: key, payload: d2)))
        #expect(router.pendingStreamDeltaSessionKeys == [key])

        // Routing `.disconnected` flushes pending deltas before disconnect so the timer cannot leak into the next run.
        _ = try await router.route(frame: SequencedSocketFrame(seq: nil, streamId: nil, event: .disconnected(reason: "drop", closeCode: 1006)))
        #expect(router.pendingStreamDeltaSessionKeys.isEmpty)
        #expect(sink.streamBatches.flatMap(\.events).compactMap(\.text) == ["first-", "tail"])

        // 2. Direct `beginFreshConnection()` also flushes any buffered delta before resetting the connection.
        let d3 = StreamEventPayload(eventType: "text_delta", text: "stale-pending", runId: "run-2")
        _ = try await router.route(frame: SequencedSocketFrame(seq: 3, streamId: nil, event: .streamEvent(chatJid: key, payload: d3)))
        #expect(router.pendingStreamDeltaSessionKeys == [key])
        router.beginFreshConnection()
        #expect(router.pendingStreamDeltaSessionKeys.isEmpty)
        #expect(sink.streamBatches.flatMap(\.events).compactMap(\.text).last == "stale-pending")

        // 3. During resync buffering, buffering a persistent terminal frame flushes pending deltas first.
        _ = try await router.route(frame: frame("m1", seq: 10))
        let d4 = StreamEventPayload(eventType: "text_delta", text: "gap-tail", runId: "run-3")
        _ = try await router.route(frame: SequencedSocketFrame(seq: 12, streamId: nil, event: .streamEvent(chatJid: key, payload: d4)))
        #expect(router.isBufferingForResync)
        #expect(router.pendingStreamDeltaSessionKeys == [key])
        _ = try await router.route(frame: SequencedSocketFrame(seq: 13, streamId: nil, event: .runFinished(chatJid: key, runId: "run-3")))
        #expect(router.pendingStreamDeltaSessionKeys.isEmpty)
        #expect(sink.streamBatches.flatMap(\.events).compactMap(\.text).last == "gap-tail")
    }

    @Test("Backfill deduplication does not re-project historical SQLite or pre-user-turn assistant rows")
    func backfillDedupDoesNotReprojectHistoricalOrPreUserTurnAssistantRows() async throws {
        let store = try store()
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        router.resyncWatchdogDelay = neverFires
        let sink = GapToCoordinatorSink()
        router.projectionSink = sink
        router.beginFreshConnection()

        // Seed an older assistant reply in SQLite before the gap.
        let oldAssistant = ChatMessage(
            id: "msg-old-assistant", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "旧轮回复", timestamp: "2026-12-09T09:50:00Z", isFromMe: true, sourceKind: "sdk_final", ingestSequence: 1
        )
        _ = try await router.route(frame: SequencedSocketFrame(seq: 1, streamId: nil, event: .newMessage(chatJid: key, message: oldAssistant)))

        // Gap occurs; buffered replay contains the old SQLite assistant row followed by a run_finished.
        _ = try await router.route(frame: SequencedSocketFrame(seq: 5, streamId: nil, event: .newMessage(chatJid: key, message: oldAssistant)))
        _ = try await router.route(frame: SequencedSocketFrame(seq: 6, streamId: nil, event: .runFinished(chatJid: key, runId: "run-old")))

        // Latest REST page has a newer user turn (and does not even include oldAssistant in the current turn tail).
        let newerUser = ChatMessage(
            id: "msg-user-2", chatJid: key, sender: "alice", senderName: "Alice",
            content: "新问题", timestamp: "2026-12-09T10:05:00Z", isFromMe: false, ingestSequence: 4
        )
        let outcome = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(
                sessionKey: sessionKey,
                messages: [oldAssistant, newerUser],
                hasMore: false,
                coveredRange: LocalCoverageInterval(uncheckedFrom: 1, to: 4)
            )
        }

        #expect(outcome.deduplicatedMessageCount == 1)
        let replayedIds = sink.committed.dropFirst().compactMap { event -> String? in
            if case let .newMessage(_, msg) = event { return msg.id }
            return nil
        }
        #expect(replayedIds.isEmpty)
    }
}
