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
    var gaps: [WSGapReason] = []
    var resyncTasks: [Task<Void, Never>] = []

    func eventRouterDidEmitStreamBatch(_ batch: LiveTurnStreamBatch) {}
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
}
