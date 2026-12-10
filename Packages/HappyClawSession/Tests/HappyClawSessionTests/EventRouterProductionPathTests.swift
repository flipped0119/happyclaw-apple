import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawSession

@MainActor
private final class OrderedSink: EventRouterProjectionSink {
    var committed: [HappyClawSocketEvent] = []
    var gaps: [WSGapReason] = []

    func eventRouterDidEmitStreamBatch(_ batch: LiveTurnStreamBatch) {}
    func eventRouterDidCommitSocketEvent(_ event: HappyClawSocketEvent) {
        committed.append(event)
    }
    func eventRouterDidCommitTerminalEvent(for sessionKey: String, event: HappyClawSocketEvent) {}
    func eventRouterDidDetectGap(_ reason: WSGapReason) { gaps.append(reason) }
}

/// Serves scripted text frames, then blocks until closed (like an idle live socket).
private final class ScriptedConnection: EventTransportConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [String]
    private var closed = false
    private var waiter: CheckedContinuation<EventTransportFrame, any Error>?

    init(_ frames: [String]) { pending = frames }

    func open() async throws {}

    func receive() async throws -> EventTransportFrame {
        try await withCheckedThrowingContinuation { continuation in
            let result: Result<EventTransportFrame, any Error>? = lock.withLock {
                if closed { return .failure(URLError(.cancelled)) }
                if !pending.isEmpty { return .success(.text(pending.removeFirst())) }
                waiter = continuation
                return nil
            }
            if let result { continuation.resume(with: result) }
        }
    }

    func close() {
        let pendingWaiter = lock.withLock { () -> CheckedContinuation<EventTransportFrame, any Error>? in
            closed = true
            defer { waiter = nil }
            return waiter
        }
        pendingWaiter?.resume(throwing: URLError(.cancelled))
    }
}

@Suite("EventRouter production WebSocket path (#111)")
@MainActor
struct EventRouterProductionPathTests {
    private let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s1")

    private func message(_ id: String, seq: Int) -> ChatMessage {
        ChatMessage(
            id: id, chatJid: key, sender: "alice", senderName: "Alice", content: id,
            timestamp: "2026-12-09T10:00:0\(seq % 10)Z", isFromMe: false, ingestSequence: seq
        )
    }

    private func newMessageFrame(_ id: String, seq: Int) -> String {
        #"{"type":"new_message","seq":\#(seq),"chatJid":"\#(key)","message":{"id":"\#(id)","chat_jid":"\#(key)","sender":"alice","content":"\#(id)","timestamp":"2026-12-09T10:00:00Z","is_from_me":false,"ingest_sequence":\#(seq)}}"#
    }

    /// Drives the real `HappyClawWebSocketClient.frames()` parser into `EventRouter.consume`,
    /// exactly like `AppStore.startWebSocket`, and stops after `count` frames.
    private func pump(_ raw: [String], into router: EventRouter, count: Int) async {
        let connection = ScriptedConnection(raw)
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example")!,
            sessionToken: "t",
            eventTransport: ClosureEventTransport { _ in connection },
            sleepHandler: { _ in throw CancellationError() }  // no reconnect; never sleeps
        )
        var seen = 0
        for await frame in await client.frames() {
            await router.consume(socketFrame: frame)
            seen += 1
            if seen >= count { break }
        }
        await client.disconnect()
    }

    @Test("Live frames from the WebSocket client persist meta.ws_cursor; a jump enters gap buffering once")
    func liveFramesPersistCursorAndGapBuffers() async throws {
        let store = try LocalStore.openInMemory(account: try AccountIdentityKey(serverURL: "https://claw.example", userId: "alice"))
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        let sink = OrderedSink()
        router.projectionSink = sink

        // connected(resuming:false), seq 7 (fresh baseline), seq 8 (contiguous), seq 11 (gap).
        await pump([
            newMessageFrame("m7", seq: 7),
            newMessageFrame("m8", seq: 8),
            newMessageFrame("m11", seq: 11),
        ], into: router, count: 4)

        #expect(router.cursor == 8)
        #expect(try await store.reader.fetchSyncState().cursor == 8)
        #expect(try await store.reader.fetchMessages(sessionKey: key).map(\.id).sorted() == ["m7", "m8"])
        #expect(sink.gaps.count == 1)
        #expect(router.isBufferingForResync)
        #expect(router.bufferedFrameCount == 1)

        // SyncCoordinator then drives the budgeted backfill; buffered seq 11 replays and the
        // cursor commits in the same transaction.
        let backfilled = [message("m9", seq: 9), message("m10", seq: 10)]
        let outcome = try await router.performResyncBackfill(sessions: [key]) { sessionKey, _ in
            ResyncBackfillPage(
                sessionKey: sessionKey, messages: backfilled, hasMore: false,
                coveredRange: EventRouter.inferCoverageInterval(from: backfilled)
            )
        }
        #expect(outcome.replayedBufferedFrames == 1)
        #expect(!router.isBufferingForResync)
        #expect(router.cursor == 11)
        #expect(try await store.reader.fetchSyncState().cursor == 11)
        #expect(try await store.reader.fetchMessages(sessionKey: key).map(\.id).sorted() == ["m10", "m11", "m7", "m8", "m9"])
    }

    @Test("ws_resume_ack from the WebSocket client commits cursor + streamId and projects .resumed once")
    func resumeAckCommitsCursorAndStream() async throws {
        let store = try LocalStore.openInMemory(account: try AccountIdentityKey(serverURL: "https://claw.example", userId: "alice"))
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        let sink = OrderedSink()
        router.projectionSink = sink

        await pump([
            #"{"type":"ws_resume_ack","afterSeq":0,"latestSeq":0,"replayed":0,"gap":false,"streamId":"stream-a"}"#,
            newMessageFrame("m1", seq: 1),
        ], into: router, count: 3)

        let state = try await store.reader.fetchSyncState()
        #expect(state.cursor == 1)
        #expect(state.streamId == "stream-a")
        let resumed = sink.committed.filter { if case .resumed = $0 { return true } else { return false } }
        #expect(resumed.count == 1)
        #expect(sink.gaps.isEmpty)
    }

    @Test("Concurrent route(frame:) calls are serialized: N+1 and N+2 both classify contiguous")
    func concurrentRoutesStayContiguous() async throws {
        let store = try LocalStore.openInMemory(account: try AccountIdentityKey(serverURL: "https://claw.example", userId: "alice"))
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        let sink = OrderedSink()
        router.projectionSink = sink

        // Both calls start before either commit finishes; without the gate the second one
        // would see cursor 0 and report a gap for seq 2.
        // Arrival order is fixed (seq 1 holds the gate before seq 2 is submitted), but seq 2
        // is submitted while seq 1's SQLite commit is still suspended.
        let first = Task { @MainActor in
            try await router.route(frame: SequencedSocketFrame(seq: 1, event: .newMessage(chatJid: key, message: message("a", seq: 1))))
        }
        while !router.routeGateHeld { await Task.yield() }
        let second = Task { @MainActor in
            try await router.route(frame: SequencedSocketFrame(seq: 2, event: .newMessage(chatJid: key, message: message("b", seq: 2))))
        }
        let results = [try await first.value, try await second.value]

        #expect(results == [.contiguous(nextSeq: 1), .contiguous(nextSeq: 2)])
        #expect(sink.gaps.isEmpty)
        #expect(router.cursor == 2)
        #expect(try await store.reader.fetchSyncState().cursor == 2)
    }

    @Test("Non-blocking live events project only after their SQLite transaction committed")
    func liveProjectionWaitsForCommit() async throws {
        let store = try LocalStore.openInMemory(account: try AccountIdentityKey(serverURL: "https://claw.example", userId: "alice"))
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        let sink = OrderedSink()
        router.projectionSink = sink

        router.routeLiveEventNonBlocking(.newMessage(chatJid: key, message: message("live", seq: 1)))
        // Before the queued transaction runs, nothing has been projected.
        #expect(sink.committed.isEmpty)

        await router.drainPendingWrites()
        #expect(sink.committed.count == 1)
        #expect(try await store.reader.fetchMessages(sessionKey: key).map(\.id) == ["live"])
    }

    @Test("A failed backfill commit never leaves the router buffering live frames")
    func backfillFailureEndsBuffering() async throws {
        let store = try LocalStore.openInMemory(account: try AccountIdentityKey(serverURL: "https://claw.example", userId: "alice"))
        let router = EventRouter(localStore: store)
        router.beginResyncBuffering(targetCursor: 3)
        try store.close() // every later commit fails

        _ = try? await router.performResyncBackfill(sessions: []) { sessionKey, _ in
            ResyncBackfillPage(sessionKey: sessionKey, messages: [], hasMore: false)
        }
        #expect(!router.isBufferingForResync)
        #expect(router.bufferedFrameCount == 0)
    }
}
