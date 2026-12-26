import Foundation
import Synchronization
import Testing
@testable import HappyClawKit

private final class DeterministicDurationGate: Sendable {
    let recordedDurations: AsyncStream<Duration>
    private let durationContinuation: AsyncStream<Duration>.Continuation
    private let state = Mutex<(
        waiters: [UInt64: CheckedContinuation<Void, any Error>],
        pendingReleases: Int,
        nextId: UInt64,
        cancelledCount: Int,
        allDurations: [Duration]
    )>((waiters: [:], pendingReleases: 0, nextId: 0, cancelledCount: 0, allDurations: []))

    init() {
        (recordedDurations, durationContinuation) = AsyncStream.makeStream(of: Duration.self)
    }

    var allRecorded: [Duration] {
        state.withLock { $0.allDurations }
    }

    var cancelledCount: Int {
        state.withLock { $0.cancelledCount }
    }

    func wait(_ duration: Duration) async throws {
        let id = state.withLock { s -> UInt64 in
            s.nextId += 1
            s.allDurations.append(duration)
            return s.nextId
        }
        durationContinuation.yield(duration)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let action = state.withLock { s -> Int in
                    if Task.isCancelled {
                        s.cancelledCount += 1
                        return -1
                    }
                    if s.pendingReleases > 0 {
                        s.pendingReleases -= 1
                        return 1
                    }
                    s.waiters[id] = continuation
                    return 0
                }
                if action == 1 {
                    continuation.resume()
                } else if action == -1 {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let waiter = state.withLock { s -> CheckedContinuation<Void, any Error>? in
                if let existing = s.waiters.removeValue(forKey: id) {
                    s.cancelledCount += 1
                    return existing
                }
                return nil
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    func release() {
        let waiter = state.withLock { s -> CheckedContinuation<Void, any Error>? in
            guard let id = s.waiters.keys.min() else {
                s.pendingReleases += 1
                return nil
            }
            return s.waiters.removeValue(forKey: id)
        }
        waiter?.resume()
    }
}

private final class HandoverMockTransport: EventTransportConnection, @unchecked Sendable {
    struct Plan: Sendable {
        var openError: (any Error)? = nil
        var openGate: DeterministicDurationGate? = nil
        var messages: [EventTransportFrame] = []
        var receiveError: (any Error)? = nil
        var peerCloseCode: Int? = nil
    }

    private let lock = NSLock()
    private var plan: Plan
    private var closed = false
    private var waitContinuation: CheckedContinuation<EventTransportFrame, any Error>?

    init(plan: Plan) {
        self.plan = plan
    }

    var closeCode: Int? {
        lock.withLock { plan.peerCloseCode }
    }

    func open() async throws {
        if let gate = lock.withLock({ plan.openGate }) {
            try await gate.wait(.zero)
        }
        if let err = lock.withLock({ plan.openError }) {
            throw err
        }
    }

    func receive() async throws -> EventTransportFrame {
        let next: Result<EventTransportFrame, any Error>? = lock.withLock {
            if closed { return .failure(CancellationError()) }
            if !plan.messages.isEmpty { return .success(plan.messages.removeFirst()) }
            if let err = plan.receiveError { return .failure(err) }
            return nil
        }
        if let next { return try next.get() }
        return try await withCheckedThrowingContinuation { continuation in
            let immediate: Result<EventTransportFrame, any Error>? = lock.withLock {
                if closed { return .failure(CancellationError()) }
                waitContinuation = continuation
                return nil
            }
            if let immediate { continuation.resume(with: immediate) }
        }
    }

    func close() {
        let pending = lock.withLock { () -> CheckedContinuation<EventTransportFrame, any Error>? in
            closed = true
            let waiter = waitContinuation
            waitContinuation = nil
            return waiter
        }
        pending?.resume(throwing: CancellationError())
    }
}

private final class HandoverAttemptDeck: @unchecked Sendable {
    private let lock = NSLock()
    private var plans: [HandoverMockTransport.Plan]
    private(set) var connectCount = 0

    init(_ plans: [HandoverMockTransport.Plan]) {
        self.plans = plans
    }

    func nextTransport() -> any EventTransportConnection {
        let plan = lock.withLock { () -> HandoverMockTransport.Plan in
            connectCount += 1
            if plans.isEmpty {
                return HandoverMockTransport.Plan(openError: URLError(.cannotConnectToHost))
            }
            return plans.removeFirst()
        }
        return HandoverMockTransport(plan: plan)
    }
}

@Suite("WebSocket 1001 Handover, Heartbeat Normalization, Plan Steps & MCP Optional Policy")
struct ProdReliabilityAndPlanTests {
    // MARK: - 1. WebSocket 1001 Going Away & 1008/4001 Auth Failure

    @Test("1001 Going Away after open reconnects rapidly within 100-250ms, suppresses disconnect banner, and resets backoff")
    func goingAwayReconnectsSilentlyAndResetsBackoff() async {
        let deck = HandoverAttemptDeck([
            // Attempt 1: opens, then server sends 1001 Going Away (blue-green handover).
            .init(receiveError: URLError(.networkConnectionLost), peerCloseCode: 1001),
            // Attempt 2: reconnects immediately and drops with normal network error to verify backoff reset to 1s.
            .init(receiveError: URLError(.networkConnectionLost), peerCloseCode: nil),
            // Attempt 3: stays open until test disconnects.
            .init(),
        ])
        let fastGate = DeterministicDurationGate()
        let graceGate = DeterministicDurationGate()
        let recordedBackoffs = Mutex<[UInt64]>([])

        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transportFactory: { _ in deck.nextTransport() },
            sleepHandler: { seconds in
                recordedBackoffs.withLock { $0.append(seconds) }
            },
            fastReconnectSleepHandler: { duration in
                try await fastGate.wait(duration)
            },
            silentGraceSleepHandler: { duration in
                try await graceGate.wait(duration)
            }
        )

        let stream = await client.events()
        // Allow fast reconnect to proceed while grace timer stays pending (simulates <1.5s handover).
        fastGate.release()

        var eventKinds: [String] = []
        var connectedCount = 0
        for await event in stream {
            switch event {
            case .connected:
                connectedCount += 1
                eventKinds.append("connected")
                if connectedCount == 3 {
                    await client.disconnect()
                }
            case .disconnected(_, let code):
                eventKinds.append("disconnected:\(code.map(String.init) ?? "nil")")
            default:
                break
            }
        }

        // Attempt 1 -> 2 had NO disconnected event; only Attempt 2's normal drop emitted disconnected.
        #expect(eventKinds == ["connected", "connected", "disconnected:nil", "connected"])
        let fastDurations = fastGate.allRecorded
        #expect(fastDurations.count == 1)
        #expect(fastDurations[0] >= .milliseconds(100))
        #expect(fastDurations[0] <= .milliseconds(250))
        #expect(graceGate.allRecorded == [.milliseconds(1_500)])
        // Backoff was reset to 1s after the 1001 handover.
        #expect(recordedBackoffs.withLock { $0 } == [1])
    }

    @Test("1001 Going Away emits disconnected after 1.5s grace period when reconnect stalls")
    func goingAwayEmitsDisconnectedWhenGraceExpires() async {
        let openStallGate = DeterministicDurationGate()
        let fastGate = DeterministicDurationGate()
        let graceGate = DeterministicDurationGate()

        let deck = HandoverAttemptDeck([
            .init(receiveError: URLError(.networkConnectionLost), peerCloseCode: 1001),
            // Second attempt hangs in open() past the 1.5s grace period.
            .init(openGate: openStallGate),
        ])

        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transportFactory: { _ in deck.nextTransport() },
            sleepHandler: { _ in },
            fastReconnectSleepHandler: { duration in
                try await fastGate.wait(duration)
            },
            silentGraceSleepHandler: { duration in
                try await graceGate.wait(duration)
            }
        )

        let stream = await client.events()
        var graceIterator = graceGate.recordedDurations.makeAsyncIterator()
        var fastIterator = fastGate.recordedDurations.makeAsyncIterator()

        // Drive grace timer once the 1001 disconnect enters the silent window.
        let driver = Task {
            let graceDuration = await graceIterator.next()
            #expect(graceDuration == .milliseconds(1_500))
            let fastDuration = await fastIterator.next()
            #expect(fastDuration != nil)
            fastGate.release()
            // Wait until attempt 2 is stuck in open(), then fire the 1.5s grace timer.
            var openIter = openStallGate.recordedDurations.makeAsyncIterator()
            _ = await openIter.next()
            graceGate.release()
        }

        var disconnectedCodes: [Int?] = []
        var connectedCount = 0
        for await event in stream {
            switch event {
            case .connected:
                connectedCount += 1
            case let .disconnected(_, closeCode):
                disconnectedCodes.append(closeCode)
                await client.disconnect()
                openStallGate.release()
            default:
                break
            }
        }
        await driver.value

        #expect(connectedCount == 1)
        #expect(disconnectedCodes == [1001])
    }

    @Test("1001 Going Away before any successful open emits disconnected immediately and uses normal backoff")
    func goingAwayBeforeFirstOpenDoesNotUseSilentGrace() async {
        let deck = HandoverAttemptDeck([
            .init(openError: URLError(.networkConnectionLost), peerCloseCode: 1001),
            .init(),
        ])
        let fastCalled = Mutex(false)
        let graceCalled = Mutex(false)
        let backoffs = Mutex<[UInt64]>([])

        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transportFactory: { _ in deck.nextTransport() },
            sleepHandler: { sec in backoffs.withLock { $0.append(sec) } },
            fastReconnectSleepHandler: { _ in fastCalled.withLock { $0 = true } },
            silentGraceSleepHandler: { _ in graceCalled.withLock { $0 = true } }
        )

        let stream = await client.events()
        var events: [String] = []
        for await event in stream {
            switch event {
            case .connected:
                events.append("connected")
                await client.disconnect()
            case let .disconnected(_, code):
                events.append("disconnected:\(code.map(String.init) ?? "nil")")
            default:
                break
            }
        }

        #expect(events == ["disconnected:1001", "connected"])
        #expect(fastCalled.withLock { $0 } == false)
        #expect(graceCalled.withLock { $0 } == false)
        #expect(backoffs.withLock { $0 } == [1])
    }

    @Test("1008 and 4001 auth close codes stop reconnect loop immediately and surface closeCode", arguments: [1008, 4001])
    func authCloseCodesStopReconnectLoop(authCode: Int) async {
        let deck = HandoverAttemptDeck([
            .init(receiveError: URLError(.userAuthenticationRequired), peerCloseCode: authCode),
            .init(),
        ])
        let sleepCalled = Mutex(false)
        let fastCalled = Mutex(false)

        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transportFactory: { _ in deck.nextTransport() },
            sleepHandler: { _ in sleepCalled.withLock { $0 = true } },
            fastReconnectSleepHandler: { _ in fastCalled.withLock { $0 = true } },
            silentGraceSleepHandler: { _ in }
        )

        let stream = await client.events()
        var disconnectedCodes: [Int?] = []
        var connectedCount = 0
        for await event in stream {
            switch event {
            case .connected:
                connectedCount += 1
            case let .disconnected(_, code):
                disconnectedCodes.append(code)
            default:
                break
            }
        }

        #expect(connectedCount == 1)
        #expect(disconnectedCodes == [authCode])
        #expect(deck.connectCount == 1)
        #expect(sleepCalled.withLock { $0 } == false)
        #expect(fastCalled.withLock { $0 } == false)
    }

    @Test("Normal disconnect keeps exponential backoff without triggering rollout fast path")
    func normalDisconnectKeepsExponentialBackoff() async {
        let deck = HandoverAttemptDeck([
            .init(openError: URLError(.cannotConnectToHost), peerCloseCode: nil),
            .init(openError: URLError(.cannotConnectToHost), peerCloseCode: 1006),
            .init(openError: URLError(.cannotConnectToHost), peerCloseCode: nil),
            .init(),
        ])
        let backoffs = Mutex<[UInt64]>([])
        let fastCalled = Mutex(false)

        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transportFactory: { _ in deck.nextTransport() },
            sleepHandler: { sec in backoffs.withLock { $0.append(sec) } },
            fastReconnectSleepHandler: { _ in fastCalled.withLock { $0 = true } },
            silentGraceSleepHandler: { _ in }
        )

        let stream = await client.events()
        var disconnectedCount = 0
        for await event in stream {
            switch event {
            case .disconnected:
                disconnectedCount += 1
            case .connected:
                await client.disconnect()
            default:
                break
            }
        }

        #expect(disconnectedCount == 3)
        #expect(backoffs.withLock { $0 } == [1, 2, 4])
        #expect(fastCalled.withLock { $0 } == false)
    }

    @Test("Repeated short-lived 1001 closes cap fast reconnects and fall back to exponential backoff")
    func repeatedGoingAwayCapsFastReconnectsAndFallsBackToBackoff() async {
        // 5 consecutive short-lived 1001 drops -> first 3 use fast reconnect, 4th & 5th emit disconnected + backoff [1, 2].
        let deck = HandoverAttemptDeck([
            .init(receiveError: URLError(.networkConnectionLost), peerCloseCode: 1001),
            .init(receiveError: URLError(.networkConnectionLost), peerCloseCode: 1001),
            .init(receiveError: URLError(.networkConnectionLost), peerCloseCode: 1001),
            .init(receiveError: URLError(.networkConnectionLost), peerCloseCode: 1001),
            .init(receiveError: URLError(.networkConnectionLost), peerCloseCode: 1001),
            .init(),
        ])
        let fastCount = Mutex(0)
        let backoffs = Mutex<[UInt64]>([])
        let graceGate = DeterministicDurationGate()

        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transportFactory: { _ in deck.nextTransport() },
            sleepHandler: { sec in backoffs.withLock { $0.append(sec) } },
            fastReconnectSleepHandler: { _ in fastCount.withLock { $0 += 1 } },
            silentGraceSleepHandler: { duration in try await graceGate.wait(duration) }
        )

        let stream = await client.events()
        var disconnectedCodes: [Int?] = []
        var connectedCount = 0
        for await event in stream {
            switch event {
            case .connected:
                connectedCount += 1
                if connectedCount == 6 {
                    await client.disconnect()
                }
            case let .disconnected(_, code):
                disconnectedCodes.append(code)
            default:
                break
            }
        }

        #expect(fastCount.withLock { $0 } == HappyClawWebSocketClient.maxConsecutiveRolloutFastReconnects)
        #expect(disconnectedCodes == [1001, 1001])
        #expect(backoffs.withLock { $0 } == [1, 2])
    }

    @Test("resume() wakes fast 1001 reconnect sleep immediately")
    func resumeWakesFastReconnectSleep() async {
        let deck = HandoverAttemptDeck([
            .init(receiveError: URLError(.networkConnectionLost), peerCloseCode: 1001),
            .init(),
        ])
        let fastGate = DeterministicDurationGate()
        let graceGate = DeterministicDurationGate()

        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transportFactory: { _ in deck.nextTransport() },
            sleepHandler: { _ in },
            fastReconnectSleepHandler: { duration in try await fastGate.wait(duration) },
            silentGraceSleepHandler: { duration in try await graceGate.wait(duration) }
        )

        let stream = await client.events()
        var fastIter = fastGate.recordedDurations.makeAsyncIterator()
        let driver = Task {
            _ = await fastIter.next()
            await client.resume()
        }

        var connectedCount = 0
        for await event in stream {
            if case .connected = event {
                connectedCount += 1
                if connectedCount == 2 {
                    await client.disconnect()
                }
            }
        }
        await driver.value

        #expect(connectedCount == 2)
        #expect(fastGate.cancelledCount == 1)
    }

    @Test("URLSessionWebSocketTransport preserves peer closeCode across later client close and suppresses client-initiated close")
    func urlSessionTransportCloseCodeSemantics() {
        let config = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let req = URLRequest(url: URL(string: "wss://claw.example.com/ws")!)

        // Case 1: Server closes with 1008, then keepalive ping failure calls `close()`.
        // Captured peer closeCode must NOT be erased.
        let peerClosedTransport = URLSessionWebSocketTransport(request: req, customSession: session)
        let dummyTask1 = session.webSocketTask(with: req)
        defer { dummyTask1.cancel() }
        #expect(peerClosedTransport.closeCode == nil)
        peerClosedTransport.urlSession(session, webSocketTask: dummyTask1, didCloseWith: .policyViolation, reason: nil)
        #expect(peerClosedTransport.closeCode == 1008)
        peerClosedTransport.close()
        #expect(peerClosedTransport.closeCode == 1008)

        // Case 2: Client closes first, then delegate delivers .goingAway — must return nil.
        let clientClosedTransport = URLSessionWebSocketTransport(request: req, customSession: session)
        let dummyTask2 = session.webSocketTask(with: req)
        defer { dummyTask2.cancel() }
        clientClosedTransport.close()
        clientClosedTransport.urlSession(session, webSocketTask: dummyTask2, didCloseWith: .goingAway, reason: nil)
        #expect(clientClosedTransport.closeCode == nil)
    }

    // MARK: - 2. Heartbeat Tool Progress Normalization & Plan Phase Labels

    @Test("normalizeToolProgressId strips synthetic -heartbeat-<N> suffixes safely")
    func normalizeToolProgressIdCases() {
        #expect(StreamTurnReducer.normalizeToolProgressId("toolu_abc-heartbeat-1") == "toolu_abc")
        #expect(StreamTurnReducer.normalizeToolProgressId("toolu_abc-heartbeat-42") == "toolu_abc")
        #expect(StreamTurnReducer.normalizeToolProgressId("toolu_a-heartbeat-1-heartbeat-2") == "toolu_a-heartbeat-1")
        #expect(StreamTurnReducer.normalizeToolProgressId("toolu_abc") == "toolu_abc")
        #expect(StreamTurnReducer.normalizeToolProgressId("-heartbeat-1") == "-heartbeat-1")
        #expect(StreamTurnReducer.normalizeToolProgressId("toolu_abc-heartbeat-") == "toolu_abc-heartbeat-")
        #expect(StreamTurnReducer.normalizeToolProgressId("toolu_abc-heartbeat-xyz") == "toolu_abc-heartbeat-xyz")
        #expect(StreamTurnReducer.normalizeToolProgressId("toolu_abc-heartbeat-1a") == "toolu_abc-heartbeat-1a")
    }

    @Test("tool_progress with -heartbeat-<N> updates original tool step without creating phantom steps")
    func heartbeatToolProgressUpdatesOriginalStep() {
        var reducer = StreamTurnReducer()
        reducer.apply(StreamEventPayload(
            eventType: "tool_use_start",
            toolUseId: "toolu_run_1",
            toolName: "Bash",
            toolInputSummary: "npm test"
        ))
        reducer.apply(StreamEventPayload(
            eventType: "tool_progress",
            toolUseId: "toolu_run_1-heartbeat-1",
            toolName: "Bash",
            toolInputSummary: "npm test (30s)"
        ))
        reducer.apply(StreamEventPayload(
            eventType: "tool_progress",
            toolUseId: "toolu_run_1-heartbeat-2",
            toolName: "Bash",
            toolInputSummary: "npm test (60s)"
        ))
        // Unmatched heartbeat for unknown tool must not create a phantom row.
        reducer.apply(StreamEventPayload(
            eventType: "tool_progress",
            toolUseId: "toolu_ghost-heartbeat-1",
            toolName: "Bash",
            toolInputSummary: "ghost"
        ))

        #expect(reducer.steps.count == 1)
        #expect(reducer.steps[0].toolUseId == "toolu_run_1")
        #expect(reducer.steps[0].summary == "npm test (60s)")
        #expect(reducer.steps[0].status == .running)

        // Snapshot rehydration with a heartbeat-suffixed activeTool also reconciles onto the original step.
        reducer.applySnapshot(StreamSnapshotPayload(
            activeTools: [
                StreamSnapshotActiveTool(
                    toolUseId: "toolu_run_1-heartbeat-3",
                    toolName: "Bash",
                    toolInputSummary: "npm test (90s)"
                )
            ]
        ))
        #expect(reducer.steps.count == 1)
        #expect(reducer.steps[0].toolUseId == "toolu_run_1")
        #expect(reducer.steps[0].summary == "npm test (90s)")
    }

    @Test("phaseLabel maps plan tools to localized Chinese phase text")
    func phaseLabelForPlanTools() {
        for tool in ["TodoWrite", "TaskCreate", "TaskUpdate"] {
            var reducer = StreamTurnReducer()
            reducer.apply(StreamEventPayload(eventType: "tool_use_start", toolUseId: "t-\(tool)", toolName: tool))
            #expect(reducer.phaseLabel == "正在更新计划")
        }
        for tool in ["TaskList", "TaskGet"] {
            var reducer = StreamTurnReducer()
            reducer.apply(StreamEventPayload(eventType: "tool_use_start", toolUseId: "t-\(tool)", toolName: tool))
            #expect(reducer.phaseLabel == "正在查看计划")
        }
    }

    // MARK: - 3. TodoItem.fromSteps Projection for TaskCreate / TaskUpdate / TodoWrite

    @Test("TodoItem.fromSteps reconstructs plan from TaskCreate/TaskUpdate steps, skips failed mutations, and handles deletions")
    func todoProjectionFromTaskSteps() {
        let steps: [StreamingStep] = [
            StreamingStep(
                id: "s1",
                kind: .tool,
                at: 1,
                status: .done,
                toolUseId: "s1",
                toolInput: #"{"subject":"实现 1001 重连"}"#,
                toolName: "TaskCreate",
                resultPreview: "Task #1 created successfully: 实现 1001 重连"
            ),
            StreamingStep(
                id: "s2",
                kind: .tool,
                at: 2,
                status: .done,
                toolUseId: "s2",
                toolInput: #"{"subject":"补齐单测"}"#,
                toolName: "TaskCreate",
                resultPreview: "Task #2 created successfully: 补齐单测"
            ),
            // Failed TaskCreate must be ignored.
            StreamingStep(
                id: "s-err",
                kind: .tool,
                at: 3,
                status: .error,
                toolUseId: "s-err",
                toolInput: #"{"subject":"失败任务"}"#,
                toolName: "TaskCreate"
            ),
            StreamingStep(
                id: "s3",
                kind: .tool,
                at: 4,
                status: .done,
                toolUseId: "s3",
                toolInput: #"{"taskId":"1","status":"completed"}"#,
                toolName: "TaskUpdate"
            ),
            // Failed TaskUpdate must not overwrite task #2.
            StreamingStep(
                id: "s4-err",
                kind: .tool,
                at: 5,
                status: .error,
                toolUseId: "s4-err",
                toolInput: #"{"taskId":"2","status":"completed"}"#,
                toolName: "TaskUpdate"
            ),
            StreamingStep(
                id: "s5",
                kind: .tool,
                at: 6,
                status: .done,
                toolUseId: "s5",
                toolInput: #"{"taskId":2,"status":"in_progress","subject":"补齐完整单测"}"#,
                toolName: "TaskUpdate"
            ),
            StreamingStep(
                id: "s6",
                kind: .tool,
                at: 7,
                status: .done,
                toolUseId: "s6",
                toolInput: #"{"subject":"临时任务"}"#,
                toolName: "TaskCreate",
                resultPreview: #"{"id":"3"}"#
            ),
            StreamingStep(
                id: "s7",
                kind: .tool,
                at: 8,
                status: .done,
                toolUseId: "s7",
                toolInput: #"{"taskId":"3","status":"deleted"}"#,
                toolName: "TaskUpdate"
            ),
        ]

        let projected = TodoItem.fromSteps(steps)
        #expect(projected == [
            TodoItem(id: "1", content: "实现 1001 重连", status: "completed"),
            TodoItem(id: "2", content: "补齐完整单测", status: "in_progress"),
        ])
    }

    @Test("TodoItem.fromSteps returns nil for steps without plan tools and supports TodoWrite override")
    func todoProjectionHandlesNonPlanStepsAndTodoWrite() {
        let nonPlanSteps = [
            StreamingStep(id: "r1", kind: .tool, at: 1, status: .done, toolName: "Read")
        ]
        #expect(TodoItem.fromSteps(nonPlanSteps) == nil)

        let todoWriteSteps = [
            StreamingStep(
                id: "t1",
                kind: .tool,
                at: 1,
                status: .done,
                toolInput: #"{"todos":[{"id":"a","content":"第一步","status":"completed"}]}"#,
                toolName: "TodoWrite"
            ),
            // Failed TodoWrite must not overwrite the prior valid plan.
            StreamingStep(
                id: "t2-err",
                kind: .tool,
                at: 2,
                status: .error,
                toolInput: #"{"todos":[]}"#,
                toolName: "TodoWrite"
            ),
            // Boolean taskId must be rejected cleanly.
            StreamingStep(
                id: "t3-bool",
                kind: .tool,
                at: 3,
                status: .done,
                toolInput: #"{"taskId":true,"status":"completed"}"#,
                toolName: "TaskUpdate"
            ),
        ]
        #expect(TodoItem.fromSteps(todoWriteSteps) == [
            TodoItem(id: "a", content: "第一步", status: "completed")
        ])

        // Multi-message turn: message 1 runs TaskCreate, message 2 runs TaskUpdate.
        let messages = [
            ChatMessage(id: "u1", chatJid: "web:w", sender: "u", senderName: "我", content: "开始", timestamp: "2026-12-26T00:00:00Z", isFromMe: false),
            ChatMessage(
                id: "a1",
                chatJid: "web:w",
                sender: "assistant",
                senderName: "HappyClaw",
                content: "创建计划",
                timestamp: "2026-12-26T00:00:01Z",
                isFromMe: true,
                steps: [
                    StreamingStep(
                        id: "tc-1",
                        kind: .tool,
                        at: 1,
                        status: .done,
                        toolInput: #"{"subject":"编译检查"}"#,
                        toolName: "TaskCreate",
                        resultPreview: "Task #1 created successfully"
                    )
                ]
            ),
            ChatMessage(
                id: "a2",
                chatJid: "web:w",
                sender: "assistant",
                senderName: "HappyClaw",
                content: "已完成",
                timestamp: "2026-12-26T00:00:02Z",
                isFromMe: true,
                steps: [
                    StreamingStep(
                        id: "tu-1",
                        kind: .tool,
                        at: 2,
                        status: .done,
                        toolInput: #"{"taskId":"1","status":"completed"}"#,
                        toolName: "TaskUpdate"
                    )
                ]
            ),
        ]
        #expect(TodoItem.fromTrailingAssistantMessages(messages) == [
            TodoItem(id: "1", content: "编译检查", status: "completed")
        ])
    }

    // MARK: - 4. AgentProfile Optional MCP Policy Parsing

    @Test("AgentProfile.mcpPolicy decodes optional_ids, deduplicates ids, and stays compatible with older servers")
    func agentProfileMCPPolicyDecoding() throws {
        let modernJSON = """
        {
          "id": "agent-1",
          "name": "发布助手",
          "runtime_policy": {
            "mcp": {
              "mode": "custom",
              "ids": ["github", "slack", "github", "  "],
              "optional_ids": ["slack", "missing"]
            }
          }
        }
        """
        let modern = try JSONDecoder().decode(AgentProfile.self, from: Data(modernJSON.utf8))
        let policy = try #require(modern.mcpPolicy)
        #expect(policy.mode == .custom)
        #expect(policy.hasOptionalServers == true)
        #expect(policy.servers == [
            AgentProfileMCPServerEntry(id: "github", isOptional: false),
            AgentProfileMCPServerEntry(id: "slack", isOptional: true),
        ])

        // Older server omits `optional_ids`.
        let legacyJSON = """
        {
          "id": "agent-legacy",
          "name": "旧版智能体",
          "runtime_policy": {
            "mcp": {
              "mode": "custom",
              "ids": ["filesystem"]
            }
          }
        }
        """
        let legacy = try JSONDecoder().decode(AgentProfile.self, from: Data(legacyJSON.utf8))
        let legacyPolicy = try #require(legacy.mcpPolicy)
        #expect(legacyPolicy.mode == .custom)
        #expect(legacyPolicy.hasOptionalServers == false)
        #expect(legacyPolicy.servers == [
            AgentProfileMCPServerEntry(id: "filesystem", isOptional: false)
        ])

        // Disabled/inherit modes with stale ids must not render server list; null optional_ids falls back to optionalIds.
        let disabledJSON = """
        {
          "id": "agent-disabled",
          "name": "禁用 MCP",
          "runtime_policy": {
            "mcp": {
              "mode": "disabled",
              "ids": ["github"],
              "optional_ids": null,
              "optionalIds": ["github"]
            }
          }
        }
        """
        let disabled = try JSONDecoder().decode(AgentProfile.self, from: Data(disabledJSON.utf8))
        let disabledPolicy = try #require(disabled.mcpPolicy)
        #expect(disabledPolicy.mode == .disabled)
        #expect(disabledPolicy.showsServerList == false)
        #expect(disabledPolicy.optionalIds == ["github"])

        // Absent runtime_policy returns nil cleanly.
        let minimal = AgentProfile(id: "agent-min", name: "最小配置")
        #expect(minimal.mcpPolicy == nil)
    }
}
