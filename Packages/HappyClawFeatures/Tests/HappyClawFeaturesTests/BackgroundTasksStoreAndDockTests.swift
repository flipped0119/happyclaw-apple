import Foundation
import Observation
import Testing
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
@testable import HappyClawFeatures

struct BgTasksTestCredentials: CredentialStoring {
    func load() -> ServerCredentials? { nil }
    func save(_ credentials: ServerCredentials) throws {}
    func clear() {}
}

private struct RequestGate: Sendable {
    private let started = AsyncStream.makeStream(of: Void.self)
    private let released = AsyncStream.makeStream(of: Void.self)

    func block() async {
        started.continuation.finish()
        for await _ in released.stream {}
    }

    func waitForStart() async {
        for await _ in started.stream {}
    }

    func release() { released.continuation.finish() }
}

@Suite("BackgroundTasksStore & Dock Snapshot Cache", .timeLimit(.minutes(1)))
@MainActor
struct BackgroundTasksStoreAndDockTests {
    func makeTask(
        id: String,
        status: SessionBackgroundTaskStatus = .running,
        startedAt: Int64 = 1_000,
        updatedAt: Int64 = 2_000,
        endedAt: Int64? = nil
    ) -> SessionBackgroundTask {
        SessionBackgroundTask(
            id: id, taskType: "local_bash", title: "Task \(id)", command: "echo \(id)",
            status: status, startedAt: startedAt, updatedAt: updatedAt, endedAt: endedAt, hasOutputFile: true
        )
    }

    @Test("staleness gating skips fresh opens, refetches after TTL / disconnect / foreground / gap / failure")
    func stalenessGatingMatchesPersonaPolicy() async {
        let clock = LockedBox<Date>(Date(timeIntervalSince1970: 1_000))
        let store = BackgroundTasksStore(freshTTL: 30, now: { clock.value })
        let calls = LockedBox<Int>(0)
        let shouldFail = LockedBox<Bool>(false)

        let fetcher: BackgroundTasksStore.TasksFetcher = { _, _ in
            calls.withLock { $0 += 1 }
            if shouldFail.value {
                throw URLError(.timedOut)
            }
            return BackgroundTasksListOutcome(tasks: [
                SessionBackgroundTask(
                    id: "t-1", taskType: "local_bash", title: "build", status: .running,
                    startedAt: 100, updatedAt: 200, hasOutputFile: true
                ),
            ])
        }

        store.markSocketConnected(resuming: false)

        // 1. First open fetches
        await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", fetcher: fetcher)
        #expect(calls.value == 1)
        #expect(store.tasks(for: "web:home#agent:main").map(\.id) == ["t-1"])

        // 2. Second open within 30s on same connected socket skips REST
        clock.value = Date(timeIntervalSince1970: 1_015)
        await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", fetcher: fetcher)
        #expect(calls.value == 1)

        // 3. Past 30s TTL fetches again
        clock.value = Date(timeIntervalSince1970: 1_031)
        await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", fetcher: fetcher)
        #expect(calls.value == 2)

        // 4. Lossless WS disconnect + resume (resuming: true, no gap) preserves freshness -> 0 fetches
        store.markSocketDisconnected()
        #expect(store.shouldFetchOnOpen(sessionKey: "web:home#agent:main") == true)
        store.markSocketConnected(resuming: true)
        await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", fetcher: fetcher)
        #expect(calls.value == 2)

        // 5. Disconnect + reconnect invalidates epoch -> fetches once, then skips
        store.markSocketDisconnected()
        store.markSocketConnected(resuming: false)
        await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", fetcher: fetcher)
        #expect(calls.value == 3)
        await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", fetcher: fetcher)
        #expect(calls.value == 3)

        // 6. Foreground return invalidates epoch -> fetches once, then skips
        store.markForegroundReturn()
        await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", fetcher: fetcher)
        #expect(calls.value == 4)
        await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", fetcher: fetcher)
        #expect(calls.value == 4)

        // 7. Sequence gap (`markAllStale`) -> fetches once
        store.markAllStale()
        await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", fetcher: fetcher)
        #expect(calls.value == 5)

        // 8. Failed fetch retries on next open
        shouldFail.value = true
        store.markAllStale()
        await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", fetcher: fetcher)
        #expect(calls.value == 6)
        shouldFail.value = false
        await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", fetcher: fetcher)
        #expect(calls.value == 7)

        // 9. Live WS push on a new session marks it fresh so immediate open performs 0 REST calls
        store.applySocketUpdate(workspaceJid: "web:home", sessionId: "sess-ws", tasks: [makeTask(id: "ws-1")])
        await store.loadIfStale(workspaceJid: "web:home", sessionId: "sess-ws", fetcher: fetcher)
        #expect(calls.value == 7)
        #expect(store.tasks(for: "web:home#agent:sess-ws").map(\.id) == ["ws-1"])
    }

    @Test("coalesces concurrent in-flight fetches and prevents stale HTTP from overwriting newer WS update")
    func inFlightDeduplicationAndWsWinsRace() async {
        let store = BackgroundTasksStore()
        store.markSocketConnected(resuming: false)

        let gate = RequestGate()
        let calls = LockedBox<Int>(0)
        let staleTask = makeTask(id: "stale-http")
        let freshWsTask = makeTask(id: "fresh-ws")

        let fetcher: BackgroundTasksStore.TasksFetcher = { _, _ in
            calls.withLock { $0 += 1 }
            await gate.block()
            return BackgroundTasksListOutcome(tasks: [staleTask])
        }

        let first = Task { @MainActor in
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", fetcher: fetcher)
        }
        await gate.waitForStart()

        // Concurrent second call coalesces onto the same in-flight task
        let second = Task { @MainActor in
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", fetcher: fetcher)
        }

        // Meanwhile a fresher WS push lands while HTTP is still in flight
        store.applySocketUpdate(workspaceJid: "web:home", sessionId: "main", tasks: [freshWsTask])

        gate.release()
        await first.value
        await second.value

        #expect(calls.value == 1)
        #expect(store.tasks(for: "web:home#agent:main").map(\.id) == ["fresh-ws"])
    }

    @Test("remembers missing-route 404 to suppress repeat probes across sessions until WS proves support")
    func silent404Downgrade() async {
        let store = BackgroundTasksStore()
        store.markSocketConnected(resuming: false)
        let calls = LockedBox<Int>(0)

        let unsupportedFetcher: BackgroundTasksStore.TasksFetcher = { _, _ in
            calls.withLock { $0 += 1 }
            return BackgroundTasksListOutcome(tasks: [], endpointUnsupported: true)
        }

        await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", fetcher: unsupportedFetcher)
        #expect(calls.value == 1)
        #expect(store.isEndpointUnsupported == true)

        // Opening another session makes 0 REST calls once unsupported is cached
        await store.loadIfStale(workspaceJid: "web:home", sessionId: "other", fetcher: unsupportedFetcher)
        #expect(calls.value == 1)

        // A later forced HTTP success clears isEndpointUnsupported
        let supportedFetcher: BackgroundTasksStore.TasksFetcher = { _, _ in
            calls.withLock { $0 += 1 }
            return BackgroundTasksListOutcome(tasks: [
                SessionBackgroundTask(id: "rest-1", taskType: "local_bash", title: "ok", status: .running, startedAt: 100, updatedAt: 200, hasOutputFile: false),
            ], endpointUnsupported: false)
        }
        await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", force: true, fetcher: supportedFetcher)
        #expect(store.isEndpointUnsupported == false)
        #expect(store.tasks(for: "web:home#agent:main").map(\.id) == ["rest-1"])

        // Mark unsupported again, then verify a live WS update also clears it
        await store.loadIfStale(workspaceJid: "web:home", sessionId: "other", force: true, fetcher: unsupportedFetcher)
        #expect(store.isEndpointUnsupported == true)
        store.applySocketUpdate(workspaceJid: "web:home", sessionId: "main", tasks: [makeTask(id: "live-1")])
        #expect(store.isEndpointUnsupported == false)
    }

    @Test("per-session observation isolation: updating session B never invalidates session A observers")
    func crossSessionObservationIsolation() {
        let store = BackgroundTasksStore()
        let keyA = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "sess-a")
        let cellA = store.cell(for: keyA)

        let invalidatedA = LockedBox<Int>(0)
        withObservationTracking {
            _ = cellA.tasks
            _ = cellA.revision
        } onChange: {
            invalidatedA.withLock { $0 += 1 }
        }

        // Update unrelated session B multiple times
        store.applySocketUpdate(workspaceJid: "web:home", sessionId: "sess-b", tasks: [makeTask(id: "b-1")])
        store.applySocketUpdate(workspaceJid: "web:other", sessionId: "main", tasks: [makeTask(id: "b-2")])
        #expect(invalidatedA.value == 0)

        // Duplicate empty update on A does not invalidate
        store.applySocketUpdate(workspaceJid: "web:home", sessionId: "sess-a", tasks: [])
        #expect(invalidatedA.value == 0)

        // Real change on A invalidates exactly once
        store.applySocketUpdate(workspaceJid: "web:home", sessionId: "sess-a", tasks: [makeTask(id: "a-1")])
        #expect(invalidatedA.value == 1)
    }

    @Test("Only active shell tasks poll. Trace requests follow entry, completion and manual refresh.")
    func outputPlan() {
        func plan(
            _ kind: String, _ phase: HCScenePhase, running: Bool = true,
            file: Bool = false, live: Bool = false, token: UInt64 = 0
        ) -> BackgroundTaskOutputPlan {
            let task = SessionBackgroundTask(
                id: "task", taskType: kind, title: "", status: running ? .running : .completed,
                startedAt: 1, updatedAt: 2, hasOutputFile: file, hasLiveOutput: live
            )
            return BackgroundTaskOutputPlan(task: task, scenePhase: phase, refreshToken: token)
        }
        let trace = plan("local_agent", .active)
        #expect(trace.mode == .once)
        #expect(trace == plan("local_agent", .active, live: true))
        let file = plan("local_bash", .active, file: true)
        let both = plan("local_bash", .active, file: true, live: true)
        #expect(file != both)
        #expect(both != plan("local_bash", .active, live: true))
        #expect(trace == plan("local_agent", .background, file: true, live: true))
        #expect(trace != plan("local_agent", .active, running: false))
        #expect(trace != plan("local_agent", .active, token: 1))
        #expect(plan("monitor_ci", .active, live: true).mode == .poll)
        #expect(plan("monitor", .inactive, live: true).mode == .idle)
        #expect(plan("local_bash", .active, file: true).mode == .poll)
        #expect(plan("local_bash", .active, running: false, file: true).mode == .once)
        #expect(plan("local_bash", .active).mode == .idle)
    }

    @Test("An empty REST snapshot preserves only newer streams until the next socket snapshot")
    func streamArrivingDuringRefresh() async {
        let store = BackgroundTasksStore()
        let cell = store.cell(for: "web:home#agent:main")
        let gate = RequestGate()
        func append(_ text: String, to id: String) {
            cell.applySubagentStreamEvent(.init(eventType: "text_delta", text: text, parentToolUseId: id), nowMs: 1)
        }
        append("old", to: "old")
        append("a", to: "updated")
        let read = Task {
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "main") { _, _ in
                await gate.block()
                return BackgroundTasksListOutcome(tasks: [])
            }
        }
        await gate.waitForStart()
        append("new", to: "new")
        append("b", to: "updated")
        gate.release()
        await read.value
        #expect(cell.liveSubagentState(for: "old") == nil)
        #expect(cell.liveSubagentState(for: "updated")?.textTail == "ab")
        #expect(cell.liveSubagentState(for: "new")?.textTail == "new")
        store.applySocketUpdate(workspaceJid: "web:home", sessionId: "main", tasks: [])
        #expect(cell.liveSubagentStates.isEmpty)
    }

    @Test("Provisional streams ignore empty notifications and evict the oldest unknown task first")
    func provisionalSubagentLimit() {
        let cell = SessionBackgroundTasksCell(sessionKey: "session")
        cell.applySubagentStreamEvent(.init(eventType: "task_notification", taskId: "empty", taskResult: " \n"), nowMs: 1)
        #expect(cell.liveSubagentStates.isEmpty)
        #expect(cell.subagentStreamRevision == 0)
        func add(_ id: String, _ time: Int64) {
            cell.applySubagentStreamEvent(.init(eventType: "text_delta", text: "x", parentToolUseId: id), nowMs: time)
        }
        cell.replace([.init(id: "known", taskType: "local_agent", title: "", status: .running, startedAt: 1, updatedAt: 2)])
        add("known", 0)
        add("z", 1)
        add("b", 2)
        add("a", 2)
        for i in 1...30 { add("task-\(i)", 3) }
        #expect(cell.liveSubagentStates.count == 32)
        #expect(cell.liveSubagentState(for: "known") != nil)
        #expect(cell.liveSubagentState(for: "z") == nil)
        #expect(cell.liveSubagentState(for: "a") == nil)
        #expect(cell.liveSubagentState(for: "b") != nil)
    }

    @Test("Nested activity is observable only within its session and reconciles with task snapshots")
    func liveSubagentIsolation() throws {
        let store = BackgroundTasksStore(now: { Date(timeIntervalSince1970: 42) })
        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "a")
        let otherKey = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "b")
        let cell = store.cell(for: key)
        let other = store.cell(for: otherKey)
        func agent(_ status: SessionBackgroundTaskStatus) -> SessionBackgroundTask {
            .init(id: "agent", taskType: "local_agent", title: "Explore", status: status, startedAt: 1, updatedAt: 2)
        }
        store.applySocketUpdate(workspaceJid: "web:home", sessionId: "a", tasks: [agent(.running)])
        let listRevision = cell.revision
        let invalidations = LockedBox(0)
        withObservationTracking {
            _ = other.liveSubagentState(for: "agent")
            _ = other.subagentStreamRevision
            _ = cell.revision
        } onChange: {
            invalidations.withLock { $0 += 1 }
        }
        for event in [
            StreamEventPayload(eventType: "tool_use_start", toolUseId: "1", toolName: "Read", parentToolUseId: "agent"),
            .init(eventType: "tool_progress", toolUseId: "1", parentToolUseId: "agent", elapsedSeconds: 2),
            .init(eventType: "text_delta", text: "body", parentToolUseId: "agent"),
            .init(eventType: "thinking_delta", text: "thought", parentToolUseId: "agent"),
        ] {
            store.applySubagentStreamEvent(sessionKey: key, payload: event)
        }
        let live = try #require(cell.liveSubagentState(for: "agent"))
        #expect(live.updatedAtMs == 42_000)
        #expect(live.activeTools.first?.elapsedSeconds == 2)
        #expect(live.thinkingTail == "thought")
        #expect(live.textTail == "body")
        #expect(cell.revision == listRevision)
        #expect(cell.subagentStreamRevision == 4)
        #expect(other.liveSubagentStates.isEmpty)
        #expect(invalidations.value == 0)

        store.applySocketUpdate(workspaceJid: "web:home", sessionId: "a", tasks: [agent(.completed)])
        let ended = try #require(cell.liveSubagentState(for: "agent"))
        #expect(ended.activeTools.isEmpty)
        #expect(!ended.recentTools.isEmpty)
        let snapshot = HCSubagentActivityProjection.project(
            task: agent(.completed), liveState: ended, serverTrace: .init(finalResult: "retained")
        )
        #expect(snapshot.primaryOutputText == "retained")
        store.applySocketUpdate(workspaceJid: "web:home", sessionId: "a", tasks: [])
        #expect(cell.liveSubagentStates.isEmpty)
        store.applySubagentStreamEvent(sessionKey: key, payload: .init(eventType: "text_delta", text: "early", parentToolUseId: "agent"))
        #expect(cell.liveSubagentState(for: "agent")?.textTail == "early")
        store.clearSession(sessionKey: key)
        #expect(cell.liveSubagentStates.isEmpty)
    }

    private func dockInputs(
        _ tasks: [SessionBackgroundTask], revision: UInt64, sessionId: String = "main"
    ) -> BackgroundWorkDockInputs {
        BackgroundWorkDockInputs(
            sessionKey: SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: sessionId),
            sessionId: sessionId, includeDelegated: false, workItems: [], workItemsRevision: 0,
            sdkTasks: tasks, sdkTasksRevision: revision, personWroteAtMs: nil, workspaceError: nil
        )
    }

    @Test("BackgroundWorkDockModel caches snapshots, ignores unchanged ticks, and handles session switches")
    func dockModelSnapshotCachingAndOffMainUpdates() async {
        let model = BackgroundWorkDockModel(offMainThreshold: 1)
        let keyB = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "sess-b")

        let task1 = makeTask(id: "t-1", startedAt: 100, updatedAt: 200)
        let inputsA1 = dockInputs([task1], revision: 1)

        // First sync computes immediately on main so Frame 1 never flickers
        model.sync(inputs: inputsA1)
        #expect(model.computeCount == 1)
        #expect(model.revision == 1)
        #expect(model.snapshot.items.map(\.key) == ["sdk:t-1"])
        #expect(model.isExpanded == true)

        // 50 repeated syncs with unchanged fingerprint (simulating 1Hz ticks / parent redraws) -> 0 recomputes!
        for _ in 0..<50 {
            model.sync(inputs: inputsA1)
        }
        #expect(model.computeCount == 1)
        #expect(model.revision == 1)

        // Growing to 3 tasks triggers off-main update and auto-collapses (.many bucket)
        let inputsA3 = dockInputs(
            [task1, makeTask(id: "t-2", startedAt: 200), makeTask(id: "t-3", startedAt: 300)], revision: 2
        )
        model.sync(inputs: inputsA3)
        await model.waitUntilIdle()
        #expect(model.computeCount == 2)
        #expect(model.revision == 2)
        #expect(model.snapshot.items.count == 3)
        #expect(model.isExpanded == false)

        // Manual expand inside .many bucket
        model.toggleExpanded()
        #expect(model.isExpanded == true)

        // Switching to session B computes immediately and resets bucket disclosure state
        let inputsB = dockInputs([makeTask(id: "b-1", startedAt: 500)], revision: 1, sessionId: "sess-b")
        model.sync(inputs: inputsB)
        #expect(model.snapshot.sessionKey == keyB)
        #expect(model.snapshot.items.map(\.key) == ["sdk:b-1"])
        #expect(model.expandState.bucket == .compact)
        #expect(model.expandState.manualOverride == nil)
        #expect(model.isExpanded == true)
    }

    private func withAccount(
        transport: StubHTTPTransport,
        _ test: @MainActor (AppEnvironment, AccountSession) async throws -> Void
    ) async throws {
        let suite = "hc-bg-tasks-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)

        let env = AppEnvironment(
            keychain: BgTasksTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: directory,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let url = try #require(URL(string: "https://hc.example"))
        let (_, account) = env.replaceSession(serverURL: url.absoluteString, username: "admin")
        account.store.apiClient = account.store.makeAPIClient(baseURL: url, sessionToken: "tok", enableResponseCache: false)
        do {
            try await test(env, account)
        } catch {
            await account.closeAndWait(reason: .signOut())
            throw error
        }
        await account.closeAndWait(reason: .signOut())
    }

    @Test("Committed subagent events from an earlier run are ignored")
    func staleRunIsIgnored() async throws {
        try await withAccount(transport: StubHTTPTransport()) { _, account in
            let key = "web:home#agent:main"
            account.store.activeRunIdBySessionKey[key] = "new"
            account.store.startedRunIdsBySessionKey[key] = ["old", "new"]
            for run in ["old", "new"] {
                account.handleBackgroundTasksSocketEvent(.streamEvent(chatJid: key, payload: .init(
                    eventType: "tool_use_start", toolUseId: run, parentToolUseId: "agent", runId: run
                )))
            }
            let live = account.backgroundTasksStore.cell(for: key).liveSubagentState(for: "agent")
            #expect(live?.activeTools.map(\.id) == ["new"])
        }
    }

    @Test("An output response from a previous user epoch is cancelled")
    func outputEpochChanged() async throws {
        let gate = RequestGate()
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/output") == true { await gate.block() }
            return (200, #"{"text":"previous user","totalBytes":13}"#)
        }
        try await withAccount(transport: transport) { _, account in
            let read = Task {
                await account.fetchBackgroundTaskOutput(workspaceJid: "web:home", sessionId: "main", taskId: "task")
            }
            await gate.waitForStart()
            account.store.sharedData.messageCacheUserEpoch &+= 1
            gate.release()
            let result = await read.value
            #expect(result == .cancelled)
        }
    }

    @Test("AccountSession routes WS background_tasks_updated via EventRouter and degrades 404/403 log tail cleanly")
    func accountSessionIntegrationAndOutputDegradation() async throws {
        let outputStatus = LockedBox<Int>(200)
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/output") {
                let code = outputStatus.value
                if code == 200 {
                    return (200, #"{"text":"hello log\n","truncated":false,"totalBytes":10}"#)
                }
                return (code, #"{"error":"Background task output not available"}"#)
            }
            if path.hasSuffix("/background-tasks") {
                return (404, #"{"error":"Not Found"}"#)
            }
            return (200, #"{}"#)
        }

        try await withAccount(transport: transport) { _, account in
            // EventRouter routes background_tasks_updated into AccountSession.backgroundTasksStore
            let liveTask = makeTask(id: "ws-routed-1")
            try await account.activeEventRouter.route(
                frame: SequencedSocketFrame(
                    event: .backgroundTasksUpdated(chatJid: "web:home", agentId: "main", tasks: [liveTask])
                )
            )
            let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "main")
            #expect(account.backgroundTasksStore.tasks(for: key).map(\.id) == ["ws-routed-1"])

            // fetchBackgroundTaskOutput: 200 -> .available, 404 -> .unavailableInEnvironment, 403 -> .unavailableInEnvironment
            let ok = await account.fetchBackgroundTaskOutput(workspaceJid: "web:home", sessionId: "main", taskId: "ws-routed-1")
            #expect(ok == .available(BackgroundTaskOutputTail(text: "hello log\n", truncated: false, totalBytes: 10)))

            outputStatus.value = 404
            let notFound = await account.fetchBackgroundTaskOutput(workspaceJid: "web:home", sessionId: "main", taskId: "ws-routed-1")
            #expect(notFound == .unavailableInEnvironment)

            outputStatus.value = 403
            let forbidden = await account.fetchBackgroundTaskOutput(workspaceJid: "web:home", sessionId: "main", taskId: "ws-routed-1")
            #expect(forbidden == .unavailableInEnvironment)

            // Closing account session resets store cleanly
            await account.closeAndWait(reason: .signOut())
            #expect(account.backgroundTasksStore.tasks(for: key).isEmpty)
        }
    }

    @Test("overlapping force:true waits until the trailing forced fetch completes (gated barrier, two force callers)")
    func overlappingForceRefreshCompletesCleanly() async {
        let store = BackgroundTasksStore()
        store.markSocketConnected(resuming: false)

        let firstGate = RequestGate()
        let secondGate = RequestGate()
        let callCount = LockedBox<Int>(0)
        let forcedFinished = LockedBox<Bool>(false)
        let forced2Finished = LockedBox<Bool>(false)

        let fetcher: BackgroundTasksStore.TasksFetcher = { _, _ in
            let n = callCount.withLock { c -> Int in c += 1; return c }
            if n == 1 {
                await firstGate.block()
                return BackgroundTasksListOutcome(tasks: [
                    SessionBackgroundTask(id: "t-1", taskType: "local_bash", title: "v1", status: .running, startedAt: 100, updatedAt: 200, hasOutputFile: false),
                ])
            }
            await secondGate.block()
            return BackgroundTasksListOutcome(tasks: [
                SessionBackgroundTask(id: "t-2", taskType: "local_bash", title: "v2", status: .completed, startedAt: 100, updatedAt: 300, endedAt: 300, hasOutputFile: false),
            ])
        }

        let first = Task { @MainActor in
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", force: false, fetcher: fetcher)
        }
        await firstGate.waitForStart()

        let forced = Task { @MainActor in
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", force: true, fetcher: fetcher)
            forcedFinished.value = true
        }
        let forced2 = Task { @MainActor in
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", force: true, fetcher: fetcher)
            forced2Finished.value = true
        }
        // Let both forced callers suspend on task 1
        await Task.yield()
        await Task.yield()

        firstGate.release()
        await first.value

        // Wait for the trailing forced fetch (task 2) to start while its response is blocked
        await secondGate.waitForStart()
        await Task.yield()
        // Neither forced caller may return before task 2 finishes!
        #expect(forcedFinished.value == false)
        #expect(forced2Finished.value == false)

        secondGate.release()
        await forced.value
        await forced2.value

        #expect(forcedFinished.value == true)
        #expect(forced2Finished.value == true)
        #expect(callCount.value == 2)
        #expect(store.tasks(for: "web:home#agent:main").map(\.id) == ["t-2"])
    }

    @Test("late HTTP error after fresher WS push does not taint WS freshness")
    func lateHttpFailureDoesNotTaintNewerWsSnapshot() async {
        let store = BackgroundTasksStore()
        store.markSocketConnected(resuming: false)

        let gate = RequestGate()

        let failingFetcher: BackgroundTasksStore.TasksFetcher = { _, _ in
            await gate.block()
            throw URLError(.timedOut)
        }

        let inFlight = Task { @MainActor in
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", fetcher: failingFetcher)
        }
        await gate.waitForStart()

        // Fresher WS push lands before the timed-out HTTP GET finishes
        store.applySocketUpdate(workspaceJid: "web:home", sessionId: "main", tasks: [makeTask(id: "ws-fresh")])
        gate.release()
        await inFlight.value

        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "main")
        #expect(store.tasks(for: key).map(\.id) == ["ws-fresh"])
        #expect(store.shouldFetchOnOpen(sessionKey: key) == false)
    }

    @Test("WorkItemsStore per-workspace revision bumps when loadWorkspace populates itemsByWorkspace even if allItemsRevision is unchanged")
    func workItemsPerWorkspaceRevisionTracksOverviewToWorkspaceLoad() async throws {
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { _ in
            (200, #"{"items":[{"id":"w-attn","title":"待审批委派","status":"open","stage":"approval","origin":"delegated","origin_agent_id":"main","workspace_jid":"web:home","updated_at":"2026-12-26T00:10:00Z","seq":1}]}"#)
        }
        try await withAccount(transport: transport) { _, account in
            account.store.workspaces = [
                WorkspaceGroup(jid: "web:home", name: "Home", folder: "home", workMode: "multi"),
                WorkspaceGroup(jid: "web:other", name: "Other", folder: "other", workMode: "multi"),
            ]

            let itemA = WorkItem(
                id: "w-attn",
                title: "待审批委派",
                status: "open",
                updatedAt: "2026-12-26T00:10:00Z",
                workspaceJid: "web:home",
                stage: "approval",
                origin: "delegated",
                originAgentId: "main",
                seq: 1
            )
            let homeCell = account.workItemsStore.workspaceRevisionCell(for: "web:home")
            let otherCell = account.workItemsStore.workspaceRevisionCell(for: "web:other")

            // Step 1: applyOverview puts itemA in needsMeItems (allItemsRevision = 1), itemsByWorkspace["web:home"] still nil
            account.workItemsStore.applyOverview([itemA])
            let allRevAfterOverview = account.workItemsStore.allItemsRevision
            #expect(homeCell.revision == 0)

            // Step 2: loadWorkspace populates itemsByWorkspace["web:home"] = [itemA]; allItemsRevision stays equal,
            // but homeCell.revision MUST bump so BackgroundWorkDockObserver immediately surfaces itemA!
            await account.loadWorkspaceWorkItems(workspaceJid: "web:home", force: true)
            #expect(account.workItemsStore.allItemsRevision == allRevAfterOverview)
            #expect(homeCell.revision == 1)
            #expect(otherCell.revision == 0)

            // Step 3: updating web:other must NOT bump web:home's revision cell
            account.workItemsStore.merge(WorkItem(
                id: "w-other",
                title: "其他工作区",
                status: "open",
                updatedAt: "2026-12-26T00:11:00Z",
                workspaceJid: "web:other",
                stage: "working",
                origin: "delegated",
                originAgentId: "main",
                seq: 1
            ))
            #expect(homeCell.revision == 1)
            #expect(otherCell.revision == 1)
        }
    }

    @Test("mid-flight markAllStale / foreground return is not wiped by an older GET, and 403 stays quiet")
    func midFlightStalePreservedAnd403Quiet() async {
        let store = BackgroundTasksStore()
        store.markSocketConnected(resuming: false)

        let gate = RequestGate()
        let calls = LockedBox<Int>(0)

        let firstFetcher: BackgroundTasksStore.TasksFetcher = { _, _ in
            calls.withLock { $0 += 1 }
            await gate.block()
            return BackgroundTasksListOutcome(tasks: [])
        }

        let inFlight = Task { @MainActor in
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", fetcher: firstFetcher)
        }
        await gate.waitForStart()

        // A gap / foreground return occurs while the GET is still in flight
        store.markAllStale()
        store.markForegroundReturn()

        gate.release()
        await inFlight.value

        // Session MUST still be stale so the next open fetches fresh data
        #expect(store.shouldFetchOnOpen(sessionKey: "web:home#agent:main") == true)

        // 403 marks scope loaded without spamming repeat calls
        let forbiddenCalls = LockedBox<Int>(0)
        let forbiddenFetcher: BackgroundTasksStore.TasksFetcher = { _, _ in
            forbiddenCalls.withLock { $0 += 1 }
            throw HappyClawAPIError.serverError(status: 403, message: "Forbidden", code: nil)
        }
        await store.loadIfStale(workspaceJid: "web:home", sessionId: "guest-sess", fetcher: forbiddenFetcher)
        await store.loadIfStale(workspaceJid: "web:home", sessionId: "guest-sess", fetcher: forbiddenFetcher)
        #expect(forbiddenCalls.value == 1)
    }

    @Test("EventRouter gap invalidates backgroundTasksStore and AppLock dismisses backgroundTasksSheet")
    func eventRouterGapInvalidationAndAppLockDismissal() async throws {
        let fetches = LockedBox<Int>(0)
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/background-tasks") == true {
                fetches.withLock { $0 += 1 }
                return (200, #"{"tasks":[]}"#)
            }
            return (200, #"{}"#)
        }

        try await withAccount(transport: transport) { env, account in
            let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "main")
            account.backgroundTasksStore.markSocketConnected(resuming: false)
            account.backgroundTasksStore.applySocketUpdate(workspaceJid: "web:home", sessionId: "main", tasks: [])
            #expect(account.backgroundTasksStore.shouldFetchOnOpen(sessionKey: key) == false)

            // Tool lifecycle frames bypass the batched delta path in EventRouter.
            account.store.eventRouterDidCommitSocketEvent(.streamEvent(chatJid: key, payload: .init(
                eventType: "tool_use_start", toolUseId: "read", toolName: "Read", parentToolUseId: "agent"
            )))
            account.store.eventRouterDidEmitStreamBatch(.init(sessionKey: key, events: [
                .init(eventType: "text_delta", text: "partial", parentToolUseId: "agent"),
                .init(eventType: "tool_progress", toolUseId: "read", parentToolUseId: "agent", elapsedSeconds: 3),
            ]))
            let cell = account.backgroundTasksStore.cell(for: key)
            #expect(cell.liveSubagentState(for: "agent")?.textTail == "partial")
            #expect(cell.liveSubagentState(for: "agent")?.activeTools.first?.elapsedSeconds == 3)
            account.store.eventRouterDidCommitSocketEvent(.streamEvent(chatJid: key, payload: .init(
                eventType: "task_notification", taskId: "agent", taskResult: "done"
            )))
            #expect(cell.liveSubagentState(for: "agent")?.activeTools.isEmpty == true)
            #expect(cell.liveSubagentState(for: "agent")?.finalResult == "done")

            // Production EventRouter gap path marks backgroundTasksStore stale
            account.store.eventRouterDidDetectGap(.sequenceJump)
            #expect(account.backgroundTasksStore.shouldFetchOnOpen(sessionKey: key) == true)
            await account.refreshVisibleBackgroundTasks(keys: [key])
            #expect(fetches.value == 1)

            // App Lock dismisses backgroundTasksSheet so host logs cannot leak above lock screen
            let scene = env.makeSceneSession()
            scene.backgroundTasksSheet = BackgroundTasksSheetRequest(workspaceJid: "web:home", sessionId: "main", focusTaskId: "t-1")
            #expect(scene.backgroundTasksSheet != nil)
            scene.dismissTransientOverlaysForAppLock()
            #expect(scene.backgroundTasksSheet == nil)
        }
    }

    @Test("BackgroundWorkDockModel cancelPendingWork rolls back fingerprint so reappearing recomputes")
    func dockModelCancelPendingWorkRollsBackFingerprint() async {
        let model = BackgroundWorkDockModel(offMainThreshold: 1)
        let initial = dockInputs([makeTask(id: "t-1")], revision: 1)
        model.sync(inputs: initial)
        #expect(model.snapshot.items.map(\.key) == ["sdk:t-1"])

        let updated = dockInputs([makeTask(id: "t-1"), makeTask(id: "t-2")], revision: 2)
        // Queue off-main work then immediately cancel before it lands
        model.sync(inputs: updated)
        model.cancelPendingWork()
        #expect(model.snapshot.items.map(\.key) == ["sdk:t-1"])

        // Reappearing with the exact same `updated` inputs must NOT short-circuit
        model.sync(inputs: updated)
        await model.waitUntilIdle()
        #expect(model.snapshot.items.map(\.key) == ["sdk:t-1", "sdk:t-2"])
    }
}
