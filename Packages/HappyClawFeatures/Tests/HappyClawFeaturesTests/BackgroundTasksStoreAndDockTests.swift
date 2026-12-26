import Foundation
import Observation
import Testing
import HappyClawCore
import HappyClawKit
import HappyClawSession
@testable import HappyClawFeatures

private struct BgTasksTestCredentials: CredentialStoring {
    func load() -> ServerCredentials? { nil }
    func save(_ credentials: ServerCredentials) throws {}
    func clear() {}
}

@Suite("BackgroundTasksStore & Dock Snapshot Cache", .timeLimit(.minutes(1)))
@MainActor
struct BackgroundTasksStoreAndDockTests {
    private func makeTask(
        id: String,
        status: SessionBackgroundTaskStatus = .running,
        startedAt: Int64 = 1_000,
        updatedAt: Int64 = 2_000,
        endedAt: Int64? = nil
    ) -> SessionBackgroundTask {
        SessionBackgroundTask(
            id: id,
            taskType: "local_bash",
            title: "Task \(id)",
            command: "echo \(id)",
            status: status,
            startedAt: startedAt,
            updatedAt: updatedAt,
            endedAt: endedAt,
            hasOutputFile: true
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
                    id: "t-1",
                    taskType: "local_bash",
                    title: "build",
                    status: .running,
                    startedAt: 100,
                    updatedAt: 200,
                    hasOutputFile: true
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

        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
        }
        let calls = LockedBox<Int>(0)
        let staleTask = makeTask(id: "stale-http")
        let freshWsTask = makeTask(id: "fresh-ws")

        let fetcher: BackgroundTasksStore.TasksFetcher = { _, _ in
            calls.withLock { $0 += 1 }
            started.continuation.yield(())
            for await _ in release.stream { break }
            return BackgroundTasksListOutcome(tasks: [staleTask])
        }

        let first = Task { @MainActor in
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", fetcher: fetcher)
        }
        for await _ in started.stream { break }

        // Concurrent second call coalesces onto the same in-flight task
        let second = Task { @MainActor in
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", fetcher: fetcher)
        }

        // Meanwhile a fresher WS push lands while HTTP is still in flight
        store.applySocketUpdate(workspaceJid: "web:home", sessionId: "main", tasks: [freshWsTask])

        release.continuation.yield(())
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

    @Test("BackgroundWorkDockModel caches snapshots, ignores unchanged ticks, and handles session switches")
    func dockModelSnapshotCachingAndOffMainUpdates() async {
        let model = BackgroundWorkDockModel(offMainThreshold: 1)
        let keyA = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "main")
        let keyB = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "sess-b")

        let task1 = makeTask(id: "t-1", startedAt: 100, updatedAt: 200)
        let inputsA1 = BackgroundWorkDockInputs(
            sessionKey: keyA,
            sessionId: "main",
            includeDelegated: false,
            workItems: [],
            workItemsRevision: 0,
            sdkTasks: [task1],
            sdkTasksRevision: 1,
            personWroteAtMs: nil,
            workspaceError: nil
        )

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
        let inputsA3 = BackgroundWorkDockInputs(
            sessionKey: keyA,
            sessionId: "main",
            includeDelegated: false,
            workItems: [],
            workItemsRevision: 0,
            sdkTasks: [task1, makeTask(id: "t-2", startedAt: 200), makeTask(id: "t-3", startedAt: 300)],
            sdkTasksRevision: 2,
            personWroteAtMs: nil,
            workspaceError: nil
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
        let inputsB = BackgroundWorkDockInputs(
            sessionKey: keyB,
            sessionId: "sess-b",
            includeDelegated: false,
            workItems: [],
            workItemsRevision: 0,
            sdkTasks: [makeTask(id: "b-1", startedAt: 500)],
            sdkTasksRevision: 1,
            personWroteAtMs: nil,
            workspaceError: nil
        )
        model.sync(inputs: inputsB)
        #expect(model.snapshot.sessionKey == keyB)
        #expect(model.snapshot.items.map(\.key) == ["sdk:b-1"])
        #expect(model.expandState.bucket == .compact)
        #expect(model.expandState.manualOverride == nil)
        #expect(model.isExpanded == true)
    }

    @Test("AccountSession routes WS background_tasks_updated via EventRouter and degrades 404/403 log tail cleanly")
    func accountSessionIntegrationAndOutputDegradation() async throws {
        let suite = "hc-bg-tasks-integration-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)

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
        defer { _ = account.close(reason: .signOut()) }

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

    @Test("overlapping force:true waits until the trailing forced fetch completes (gated barrier, two force callers)")
    func overlappingForceRefreshCompletesCleanly() async {
        let store = BackgroundTasksStore()
        store.markSocketConnected(resuming: false)

        let firstStarted = AsyncStream.makeStream(of: Void.self)
        let releaseFirst = AsyncStream.makeStream(of: Void.self)
        let secondStarted = AsyncStream.makeStream(of: Void.self)
        let releaseSecond = AsyncStream.makeStream(of: Void.self)
        defer {
            firstStarted.continuation.finish()
            releaseFirst.continuation.finish()
            secondStarted.continuation.finish()
            releaseSecond.continuation.finish()
        }
        let callCount = LockedBox<Int>(0)
        let forcedFinished = LockedBox<Bool>(false)
        let forced2Finished = LockedBox<Bool>(false)

        let fetcher: BackgroundTasksStore.TasksFetcher = { _, _ in
            let n = callCount.withLock { c -> Int in c += 1; return c }
            if n == 1 {
                firstStarted.continuation.yield(())
                for await _ in releaseFirst.stream { break }
                return BackgroundTasksListOutcome(tasks: [
                    SessionBackgroundTask(id: "t-1", taskType: "local_bash", title: "v1", status: .running, startedAt: 100, updatedAt: 200, hasOutputFile: false),
                ])
            }
            secondStarted.continuation.yield(())
            for await _ in releaseSecond.stream { break }
            return BackgroundTasksListOutcome(tasks: [
                SessionBackgroundTask(id: "t-2", taskType: "local_bash", title: "v2", status: .completed, startedAt: 100, updatedAt: 300, endedAt: 300, hasOutputFile: false),
            ])
        }

        let first = Task { @MainActor in
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", force: false, fetcher: fetcher)
        }
        for await _ in firstStarted.stream { break }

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

        releaseFirst.continuation.yield(())
        await first.value

        // Wait for the trailing forced fetch (task 2) to start while gated on releaseSecond
        for await _ in secondStarted.stream { break }
        await Task.yield()
        // Neither forced caller may return before task 2 finishes!
        #expect(forcedFinished.value == false)
        #expect(forced2Finished.value == false)

        releaseSecond.continuation.yield(())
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

        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
        }

        let failingFetcher: BackgroundTasksStore.TasksFetcher = { _, _ in
            started.continuation.yield(())
            for await _ in release.stream { break }
            throw URLError(.timedOut)
        }

        let inFlight = Task { @MainActor in
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", fetcher: failingFetcher)
        }
        for await _ in started.stream { break }

        // Fresher WS push lands before the timed-out HTTP GET finishes
        store.applySocketUpdate(workspaceJid: "web:home", sessionId: "main", tasks: [makeTask(id: "ws-fresh")])
        release.continuation.yield(())
        await inFlight.value

        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "main")
        #expect(store.tasks(for: key).map(\.id) == ["ws-fresh"])
        #expect(store.shouldFetchOnOpen(sessionKey: key) == false)
    }

    @Test("WorkItemsStore per-workspace revision bumps when loadWorkspace populates itemsByWorkspace even if allItemsRevision is unchanged")
    func workItemsPerWorkspaceRevisionTracksOverviewToWorkspaceLoad() async throws {
        let suite = "hc-bg-ws-rev-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)

        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { _ in
            (200, #"{"items":[{"id":"w-attn","title":"待审批委派","status":"open","stage":"approval","origin":"delegated","origin_agent_id":"main","workspace_jid":"web:home","updated_at":"2026-12-26T00:10:00Z","seq":1}]}"#)
        }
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
        account.store.workspaces = [
            WorkspaceGroup(jid: "web:home", name: "Home", folder: "home", workMode: "multi"),
            WorkspaceGroup(jid: "web:other", name: "Other", folder: "other", workMode: "multi"),
        ]
        defer { _ = account.close(reason: .signOut()) }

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

    @Test("mid-flight markAllStale / foreground return is not wiped by an older GET, and 403 stays quiet")
    func midFlightStalePreservedAnd403Quiet() async {
        let store = BackgroundTasksStore()
        store.markSocketConnected(resuming: false)

        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
        }
        let calls = LockedBox<Int>(0)

        let firstFetcher: BackgroundTasksStore.TasksFetcher = { _, _ in
            calls.withLock { $0 += 1 }
            started.continuation.yield(())
            for await _ in release.stream { break }
            return BackgroundTasksListOutcome(tasks: [])
        }

        let inFlight = Task { @MainActor in
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "main", fetcher: firstFetcher)
        }
        for await _ in started.stream { break }

        // A gap / foreground return occurs while the GET is still in flight
        store.markAllStale()
        store.markForegroundReturn()

        release.continuation.yield(())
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
        let suite = "hc-bg-gap-applock-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)

        let fetches = LockedBox<Int>(0)
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/background-tasks") == true {
                fetches.withLock { $0 += 1 }
                return (200, #"{"tasks":[]}"#)
            }
            return (200, #"{}"#)
        }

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
        defer { _ = account.close(reason: .signOut()) }

        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "main")
        account.backgroundTasksStore.markSocketConnected(resuming: false)
        account.backgroundTasksStore.applySocketUpdate(workspaceJid: "web:home", sessionId: "main", tasks: [])
        #expect(account.backgroundTasksStore.shouldFetchOnOpen(sessionKey: key) == false)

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

    @Test("BackgroundWorkDockModel cancelPendingWork rolls back fingerprint so reappearing recomputes")
    func dockModelCancelPendingWorkRollsBackFingerprint() async {
        let model = BackgroundWorkDockModel(offMainThreshold: 1)
        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "main")
        let initial = BackgroundWorkDockInputs(
            sessionKey: key, sessionId: "main", includeDelegated: false,
            workItems: [], workItemsRevision: 0,
            sdkTasks: [makeTask(id: "t-1")], sdkTasksRevision: 1,
            personWroteAtMs: nil, workspaceError: nil
        )
        model.sync(inputs: initial)
        #expect(model.snapshot.items.map(\.key) == ["sdk:t-1"])

        let updated = BackgroundWorkDockInputs(
            sessionKey: key, sessionId: "main", includeDelegated: false,
            workItems: [], workItemsRevision: 0,
            sdkTasks: [makeTask(id: "t-1"), makeTask(id: "t-2")], sdkTasksRevision: 2,
            personWroteAtMs: nil, workspaceError: nil
        )
        // Queue off-main work then immediately cancel before it lands
        model.sync(inputs: updated)
        model.cancelPendingWork()
        #expect(model.snapshot.items.map(\.key) == ["sdk:t-1"])

        // Reappearing with the exact same `updated` inputs must NOT short-circuit
        model.sync(inputs: updated)
        await model.waitUntilIdle()
        #expect(model.snapshot.items.map(\.key) == ["sdk:t-1", "sdk:t-2"])
    }

    @Test("AccountSession.closeAndWait cancels stalled background-tasks GET immediately and URLError.cancelled maps to .cancelled")
    func accountCloseCancelsStalledBackgroundTaskFetchAndMapsURLErrorCancelled() async throws {
        let suite = "hc-bg-cancel-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)

        let started = AsyncStream.makeStream(of: Void.self)
        let sawCancel = LockedBox<Bool>(false)
        defer { started.continuation.finish() }

        let transport = StubHTTPTransport()
        transport.handler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/output") {
                throw URLError(.cancelled)
            }
            if path.hasSuffix("/background-tasks") {
                // Verify Cache-Control: no-cache bypassed HappyClawAPIClient.inFlightGets
                #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-cache")
                started.continuation.yield(())
                try await withTaskCancellationHandler {
                    for await _ in AsyncStream<Void>.makeStream().stream { break }
                } onCancel: {
                    sawCancel.value = true
                }
                throw URLError(.cancelled)
            }
            let url = try #require(request.url)
            let http = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
            return (Data("{}".utf8), http)
        }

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

        // URLError(.cancelled) maps cleanly to .cancelled, never .failed
        let cancelledOutput = await account.fetchBackgroundTaskOutput(
            workspaceJid: "web:home",
            sessionId: "main",
            taskId: "t-1"
        )
        #expect(cancelledOutput == .cancelled)

        // Spawn a stalled background-tasks fetch inside account.taskScope (just like SceneSession.selectSession)
        account.taskScope.spawn { [weak account] in
            await account?.loadBackgroundTasksIfStale(workspaceJid: "web:home", sessionId: "main")
        }
        for await _ in started.stream { break }

        // closeAndWait must cancel the underlying transport request and complete promptly without hanging
        await account.closeAndWait(reason: .signOut())
        #expect(sawCancel.value == true)
        #expect(account.taskScope.activeTaskCount == 0)

        // Standalone store: URLError(.cancelled) must not taint lastReadFailed
        let standalone = BackgroundTasksStore()
        standalone.markSocketConnected(resuming: false)
        standalone.applySocketUpdate(workspaceJid: "web:home", sessionId: "main", tasks: [makeTask(id: "live-1")])
        await standalone.loadIfStale(workspaceJid: "web:home", sessionId: "main", force: true) { _, _ in
            throw URLError(.cancelled)
        }
        #expect(standalone.shouldFetchOnOpen(sessionKey: "web:home#agent:main") == false)
    }

    @Test("deleting or clearing a session removes/clears its cached background tasks and dismisses matching sheet")
    func sessionDeleteAndClearEvictBackgroundTasks() async throws {
        let suite = "hc-bg-evict-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)

        let transport = StubHTTPTransport()
        let resetStatus = LockedBox<Int>(500)
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/reset-session") == true {
                let code = resetStatus.value
                return (code, code == 200 ? #"{"success":true}"# : #"{"error":"reset failed"}"#)
            }
            return (200, #"{"success":true}"#)
        }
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
        account.store.workspaces = [
            WorkspaceGroup(jid: "web:home", name: "Home", folder: "home", isHome: true, isMyHome: true),
            WorkspaceGroup(jid: "web:temp", name: "Temp", folder: "temp"),
        ]
        defer { _ = account.close(reason: .signOut()) }

        let scene = env.makeSceneSession()
        let keyA = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "sess-a")
        let keyB = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "sess-b")
        let keyTemp = SessionAddress.runtimeJid(workspaceJid: "web:temp", sessionId: "main")
        account.backgroundTasksStore.applySocketUpdate(workspaceJid: "web:home", sessionId: "sess-a", tasks: [makeTask(id: "t-a")])
        account.backgroundTasksStore.applySocketUpdate(workspaceJid: "web:home", sessionId: "sess-b", tasks: [makeTask(id: "t-b")])
        account.backgroundTasksStore.applySocketUpdate(workspaceJid: "web:temp", sessionId: "main", tasks: [makeTask(id: "t-temp")])
        scene.backgroundTasksSheet = BackgroundTasksSheetRequest(workspaceJid: "web:home", sessionId: "sess-a")

        await env.handleDeletedSession(workspaceJid: "web:home", sessionId: "sess-a")
        #expect(account.backgroundTasksStore.tasks(for: keyA).isEmpty)
        #expect(scene.backgroundTasksSheet == nil)
        #expect(account.backgroundTasksStore.tasks(for: keyB).map(\.id) == ["t-b"])

        // Failed resetSession (HTTP 500) must preserve cached background tasks
        await scene.clearActiveHistory(sessionKey: keyB)
        #expect(account.backgroundTasksStore.tasks(for: keyB).map(\.id) == ["t-b"])

        // Successful resetSession (HTTP 200) clears cached background tasks
        resetStatus.value = 200
        await scene.clearActiveHistory(sessionKey: keyB)
        #expect(account.backgroundTasksStore.tasks(for: keyB).isEmpty)

        // Deleting a workspace evicts all its sessions and dismisses matching sheets
        scene.backgroundTasksSheet = BackgroundTasksSheetRequest(workspaceJid: "web:temp", sessionId: "main")
        await account.store.deleteWorkspace(jid: "web:temp")
        #expect(account.backgroundTasksStore.tasks(for: keyTemp).isEmpty)
        #expect(scene.backgroundTasksSheet == nil)
    }

    @Test("cancelling caller Task aborts orphaned fetch immediately while keeping shared fetch alive for remaining waiter")
    func callerCancellationOrphanedAndSharedWaiters() async {
        let store = BackgroundTasksStore()
        store.markSocketConnected(resuming: false)

        // Case 1: Single caller cancels -> returns immediately and cancels transport
        let started1 = AsyncStream.makeStream(of: Void.self)
        let sawCancel1 = LockedBox<Bool>(false)
        defer { started1.continuation.finish() }

        let singleCaller = Task { @MainActor in
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "orphan") { _, _ in
                started1.continuation.yield(())
                try await withTaskCancellationHandler {
                    for await _ in AsyncStream<Void>.makeStream().stream { break }
                } onCancel: {
                    sawCancel1.value = true
                }
                throw CancellationError()
            }
        }
        for await _ in started1.stream { break }
        singleCaller.cancel()
        await singleCaller.value
        #expect(sawCancel1.value == true)

        // Case 2: Two waiters share one fetch; cancelling waiter 1 returns waiter 1 without cancelling waiter 2
        let started2 = AsyncStream.makeStream(of: Void.self)
        let release2 = AsyncStream.makeStream(of: Void.self)
        let sawCancel2 = LockedBox<Bool>(false)
        defer {
            started2.continuation.finish()
            release2.continuation.finish()
        }

        let sharedFetcher: BackgroundTasksStore.TasksFetcher = { _, _ in
            started2.continuation.yield(())
            try await withTaskCancellationHandler {
                for await _ in release2.stream { break }
            } onCancel: {
                sawCancel2.value = true
            }
            return BackgroundTasksListOutcome(tasks: [
                SessionBackgroundTask(id: "shared-ok", taskType: "local_bash", title: "ok", status: .running, startedAt: 100, updatedAt: 200, hasOutputFile: false),
            ])
        }

        let waiter1 = Task { @MainActor in
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "shared", fetcher: sharedFetcher)
        }
        for await _ in started2.stream { break }
        let waiter2 = Task { @MainActor in
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "shared", fetcher: sharedFetcher)
        }
        await Task.yield()

        waiter1.cancel()
        await waiter1.value
        #expect(sawCancel2.value == false)

        release2.continuation.yield(())
        await waiter2.value
        #expect(store.tasks(for: "web:home#agent:shared").map(\.id) == ["shared-ok"])
    }

    @Test("removeSession during an in-flight fetch never poisons completedFetchSeq for future force:true fetches")
    func removeSessionDuringInFlightDoesNotPoisonFutureForceFetch() async {
        let store = BackgroundTasksStore()
        store.markSocketConnected(resuming: false)
        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "reused")

        let started = AsyncStream.makeStream(of: Void.self)
        defer { started.continuation.finish() }
        let calls = LockedBox<Int>(0)

        let first = Task { @MainActor in
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "reused") { _, _ in
                calls.withLock { $0 += 1 }
                started.continuation.yield(())
                for await _ in AsyncStream<Void>.makeStream().stream { break }
                return BackgroundTasksListOutcome(tasks: [])
            }
        }
        for await _ in started.stream { break }

        // Evict while first GET is in flight
        store.removeSession(sessionKey: key)
        await first.value
        // Allow cancelled task's defer to settle on MainActor
        await Task.yield()

        // Subsequent force:true on the recreated session key MUST execute a real fetch
        await store.loadIfStale(workspaceJid: "web:home", sessionId: "reused", force: true) { _, _ in
            calls.withLock { $0 += 1 }
            return BackgroundTasksListOutcome(tasks: [
                SessionBackgroundTask(id: "recreated-1", taskType: "local_bash", title: "fresh", status: .running, startedAt: 200, updatedAt: 300, hasOutputFile: false),
            ])
        }
        #expect(calls.value == 2)
        #expect(store.tasks(for: key).map(\.id) == ["recreated-1"])
    }
}
