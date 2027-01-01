import Foundation
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import Testing
import HappyClawFeatureSupport

/// Counts what the controller asks for; never touches the network.
@MainActor
private final class CountingExecutor: AppResumeExecuting {
    var isSignedIn = true
    var socketState: HCReconnectSocketState = .connected
    var liveBootstrapPending = false
    private(set) var resyncs: [Set<HCSyncDomain>] = []
    private(set) var socketResumes = 0
    private(set) var bootstraps = 0
    private(set) var suspends = 0
    private(set) var resumes = 0
    private(set) var cancelledResyncs = 0
    /// When set, `resync` parks until cancelled (to observe cancellation).
    var parkResync = false

    func completeBootstrap() async { bootstraps += 1 }
    func resumeSocket() async { socketResumes += 1 }
    func resync(domains: Set<HCSyncDomain>) async {
        resyncs.append(domains)
        guard parkResync else { return }
        do { try await Task.sleep(for: .seconds(3600)) } catch { cancelledResyncs += 1 }
    }
    func didSuspend() { suspends += 1 }
    func didResume() { resumes += 1 }
}

/// A mutable clock the controller reads through `now`.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_000)
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}

private final class InMemoryCredentials: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

@Suite("AppResumeController (#109)", .timeLimit(.minutes(1)))
@MainActor
struct AppResumeControllerTests {
    private let scene = UUID()
    private let transport = StubHTTPTransport()

    /// A controller on a counting executor. `sleep` defaults to "never fires" (cancellable).
    private func makeController(
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { _ in try await Task.sleep(for: .seconds(3600)) }
    ) -> (AppResumeController, CountingExecutor, TestClock) {
        let controller = AppResumeController()
        let executor = CountingExecutor()
        let clock = TestClock()
        controller.attach(executor: executor, now: { clock.now })
        controller.sleep = sleep
        return (controller, executor, clock)
    }

    private func makeStore() throws -> (AppStore, UserDefaults, String) {
        let (store, defaults, suite, _) = try makeStoreWithHost()
        return (store, defaults, suite)
    }

    private func makeStoreWithHost() throws -> (AppStore, UserDefaults, String, String) {
        let suite = "io.happyclaw.tests.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let store = AppStore(
            keychain: InMemoryCredentials(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
            autoRestore: false, enableWebSocket: false
        )
        // A host per store: requests left over from other tests' stores never count here.
        let host = "t\(UUID().uuidString.prefix(8).lowercased()).example.com"
        store.apiClient = store.makeAPIClient(baseURL: URL(string: "https://\(host)")!, sessionToken: "tok.sig")
        store.connectionState = .connected(demo: false)
        store.selectedWorkspaceJid = "web:w1"
        store.selectedSessionId = "s1"
        return (store, defaults, suite, host)
    }

    /// One app-level background trip, fed straight to the aggregator (no `AppStore` window needed).
    private func trip(_ controller: AppResumeController, scene: UUID, window: AppStore) {
        controller.update(scene: scene, phase: .active, window: window)
        controller.update(scene: scene, phase: .background, window: window)
        controller.update(scene: scene, phase: .active, window: window)
    }

    /// Yields until `condition` holds (bounded; the timer tasks run on the main actor).
    private func settle(_ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { await Task.yield() }
    }

    // MARK: - Acceptance counts (plan §4)

    @Test("Resumed connect with ack gap:false pulls nothing")
    func resumedNoGap() async throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (controller, executor, _) = makeController()
        trip(controller, scene: scene, window: store)
        await settle { executor.socketResumes == 1 }
        #expect(executor.socketResumes == 1)
        controller.handle(.socketConnected(resuming: true))
        #expect(controller.awaitingResumeAck)
        controller.handle(.socketResumed(gap: false))
        #expect(!controller.awaitingResumeAck)
        #expect(executor.resyncs.isEmpty)
        #expect(controller.resyncCount == 0)
    }

    @Test("Resumed connect with ack gap:true pulls once")
    func resumedGap() async throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (controller, executor, _) = makeController()
        trip(controller, scene: scene, window: store)
        controller.handle(.socketConnected(resuming: true))
        await controller.handle(.socketResumed(gap: true))?.value
        #expect(executor.resyncs == [HCSyncDomain.all])
        // A late duplicate ack adds nothing.
        controller.handle(.socketResumed(gap: true))
        #expect(controller.resyncCount == 1)
    }

    @Test("Fresh connect pulls once; a stray ack afterwards adds nothing")
    func freshConnect() async throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (controller, executor, _) = makeController()
        trip(controller, scene: scene, window: store)
        await controller.handle(.socketConnected(resuming: false))?.value
        controller.handle(.socketResumed(gap: false))
        #expect(executor.resyncs.count == 1)
    }

    @Test("No ack within the grace period (older server) pulls once")
    func ackTimeout() async throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fired = SleepRecorder()
        let (controller, executor, _) = makeController(sleep: { seconds in fired.record(seconds) })
        trip(controller, scene: scene, window: store)
        controller.handle(.socketConnected(resuming: true))
        await settle { executor.resyncs.count == 1 }
        await controller.resyncTask?.value
        #expect(fired.values == [HCReconnectPlan.resumeAckGrace])
        #expect(executor.resyncs.count == 1)
        #expect(!controller.awaitingResumeAck)
        // The ack arriving after the timer already pulled adds nothing.
        controller.handle(.socketResumed(gap: true))
        #expect(executor.resyncs.count == 1)
    }

    @Test("Unlocking after a trip adds nothing; inactive bounces never sync")
    func unlockAndInactive() async throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (controller, executor, _) = makeController()
        controller.update(scene: scene, phase: .active, window: store)
        controller.update(scene: scene, phase: .inactive, window: store)
        controller.update(scene: scene, phase: .active, window: store)
        #expect(executor.socketResumes == 0 && executor.suspends == 0 && executor.resumes == 0)

        trip(controller, scene: scene, window: store)
        controller.handle(.socketConnected(resuming: true))
        controller.handle(.socketResumed(gap: false))
        #expect(controller.handle(.unlock) == nil)
        // App Lock's real unlock signal reaches the controller and still adds nothing.
        NotificationCenter.default.post(name: AppLockCoordinator.didUnlockNotification, object: nil)
        await settle { executor.socketResumes == 1 }
        #expect(executor.resyncs.isEmpty)
        #expect(executor.socketResumes == 1)
    }

    @Test("Two windows: one going to the background is not a suspension; the app trip is handled once")
    func twoWindows() async throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (controller, executor, _) = makeController()
        let other = UUID()
        controller.update(scene: scene, phase: .active, window: store)
        controller.update(scene: other, phase: .active, window: store)
        controller.update(scene: other, phase: .background, window: store)
        #expect(executor.suspends == 0)
        controller.update(scene: scene, phase: .background, window: store)
        #expect(executor.suspends == 1)
        controller.update(scene: scene, phase: .active, window: store)
        controller.update(scene: other, phase: .active, window: store)
        #expect(executor.resumes == 1)
        await settle { executor.socketResumes == 1 }
        #expect(executor.socketResumes == 1)
        await controller.handle(.socketConnected(resuming: false))?.value
        #expect(executor.resyncs.count == 1)
    }

    @Test("Removing the last scene suspends")
    func lastSceneRemoved() async throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (controller, executor, _) = makeController()
        controller.update(scene: scene, phase: .active, window: store)
        controller.remove(scene: scene)
        #expect(executor.suspends == 1)
    }

    @Test("Network restored during a backoff reconnects instead of pulling")
    func networkRestoredDuringBackoff() async throws {
        let (controller, executor, _) = makeController()
        executor.socketState = .backoff
        await controller.handle(.networkRestored)?.value
        #expect(executor.socketResumes == 1)
        #expect(executor.resyncs.isEmpty)
        executor.socketState = .connected
        #expect(controller.handle(.networkRestored) == nil)
    }

    @Test("Without a socket, speculative pulls are debounced by the injected clock")
    func speculativeDebounce() async throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (controller, executor, clock) = makeController()
        executor.socketState = .unavailable
        trip(controller, scene: scene, window: store)
        await controller.resyncTask?.value
        controller.handle(.networkRestored)
        trip(controller, scene: scene, window: store)
        #expect(controller.resyncCount == 1)
        clock.advance(HCReconnectPlan.resyncDebounce + 1)
        trip(controller, scene: scene, window: store)
        #expect(controller.resyncCount == 2)
        await controller.resyncTask?.value
        #expect(executor.resyncs.count == 2)
    }

    @Test("Suspension cancels the in-flight pull and the pending ack wait")
    func suspensionCancels() async throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (controller, executor, _) = makeController()
        executor.parkResync = true
        trip(controller, scene: scene, window: store)
        controller.handle(.socketConnected(resuming: false))
        let pull = try #require(controller.resyncTask)
        await settle { executor.resyncs.count == 1 }
        controller.update(scene: scene, phase: .background, window: store)
        await pull.value
        #expect(executor.cancelledResyncs == 1)
        #expect(controller.resyncTask == nil)

        controller.update(scene: scene, phase: .active, window: store)
        controller.handle(.socketConnected(resuming: true))
        #expect(controller.awaitingResumeAck)
        controller.update(scene: scene, phase: .background, window: store)
        #expect(!controller.awaitingResumeAck)
    }

    @Test("A newer pull cancels the older one")
    func newerPullCancelsOlder() async throws {
        let (controller, executor, _) = makeController()
        executor.parkResync = true
        controller.handle(.socketConnected(resuming: false))
        let first = try #require(controller.resyncTask)
        await settle { executor.resyncs.count == 1 }
        controller.handle(.socketConnected(resuming: false))
        await first.value
        #expect(executor.cancelledResyncs == 1)
        controller.resyncTask?.cancel()
    }

    @Test("reset() drops the ack wait, the pull and the debounce clock")
    func resetDropsState() async throws {
        let (controller, executor, _) = makeController()
        executor.parkResync = true
        controller.handle(.socketConnected(resuming: false))
        let pull = try #require(controller.resyncTask)
        controller.handle(.socketConnected(resuming: true))
        controller.reset()
        await pull.value
        #expect(!controller.awaitingResumeAck)
        #expect(controller.lastResyncAt == nil)
        #expect(controller.resyncTask == nil)
        #expect(!controller.wasSuspended)
    }

    @Test("Signed out: nothing is planned")
    func signedOut() async throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (controller, executor, _) = makeController()
        executor.isSignedIn = false
        trip(controller, scene: scene, window: store)
        controller.handle(.socketConnected(resuming: false))
        #expect(executor.socketResumes == 0)
        #expect(executor.resyncs.isEmpty)
    }

    @Test("Cold start still owing the live bootstrap finishes it on foreground")
    func bootstrapPending() async throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (controller, executor, _) = makeController()
        executor.liveBootstrapPending = true
        trip(controller, scene: scene, window: store)
        await settle { executor.bootstraps == 1 }
        #expect(executor.bootstraps == 1)
        #expect(executor.socketResumes == 0)
    }

    // MARK: - End to end through AppStore (real executor, counted HTTP)

    @Test("Through AppStore: ack gap:false makes 0 REST calls, gap:true makes one pull")
    func storeCountsRequests() async throws {
        let (store, defaults, suite, host) = try makeStoreWithHost()
        let requests = LockedBox<[String]>([])
        defer {
            defaults.removePersistentDomain(forName: suite)
        }
        transport.handler = { req in
            if req.url?.host == host { requests.withLock { $0.append(req.url!.path) } }
            let body = req.url!.path.hasSuffix("/messages") ? #"{"messages":[],"hasMore":false}"# : "{}"
            return StubHTTPTransport.response(for: req, status: 200, body: body)
        }
        store.resume.sleep = { _ in try await Task.sleep(for: .seconds(3600)) }

        await store.handleSocketEventCommitted(.connected(resuming: true))
        await store.handleSocketEventCommitted(.resumed(replayed: 3, gap: false))
        await store.resume.resyncTask?.value
        await Task.yield()
        #expect(store.resume.resyncTask == nil)
        #expect(store.resume.resyncCount == 0)
        let afterNoGap = requests.value
        #expect(afterNoGap.isEmpty, "gap:false must not pull: \(afterNoGap)")

        await store.handleSocketEventCommitted(.connected(resuming: true))
        await store.handleSocketEventCommitted(.resumed(replayed: 0, gap: true))
        await store.resume.resyncTask?.value
        #expect(store.resume.resyncCount == 1)
        let messageFetches = requests.value.filter { $0.hasSuffix("/messages") }.count
        #expect(messageFetches == 1)
    }

    @Test("Consecutive foreground trips pull at most once per trip and stay quiet past resyncDebounce (#109)")
    func consecutiveTripsPullAtMostOnceAndStayQuietPastDebounce() async throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (controller, executor, clock) = makeController { _ in
            await Task.yield()
            try Task.checkCancellation()
            // Keep grace timer parked until cancelled unless a test explicitly wants timeout.
            while !Task.isCancelled { await Task.yield() }
            throw CancellationError()
        }

        // Trip 1: resume handshake reports gap:true -> exactly 1 pull; advancing past 2.5s debounce + unlock adds 0.
        trip(controller, scene: scene, window: store)
        await settle { executor.socketResumes == 1 }
        controller.handle(.socketConnected(resuming: true))
        await controller.handle(.socketResumed(gap: true))?.value
        #expect(controller.resyncCount == 1)
        #expect(executor.resyncs.count == 1)

        clock.advance(HCReconnectPlan.resyncDebounce + 1)
        _ = controller.handle(.unlock)
        _ = controller.handle(.networkRestored)
        controller.update(scene: scene, phase: .inactive, window: store)
        controller.update(scene: scene, phase: .active, window: store)
        controller.handle(.socketResumed(gap: true))
        #expect(controller.resyncCount == 1)
        #expect(executor.resyncs.count == 1)

        // Trip 2 (with App Lock unlock): resume handshake reports gap:false -> 0 pulls even past resyncDebounce.
        trip(controller, scene: scene, window: store)
        await settle { executor.socketResumes == 2 }
        controller.handle(.socketConnected(resuming: true))
        controller.handle(.socketResumed(gap: false))
        NotificationCenter.default.post(name: AppLockCoordinator.didUnlockNotification, object: nil)
        clock.advance(HCReconnectPlan.resyncDebounce + 1)
        await settle { !controller.awaitingResumeAck }
        #expect(controller.resyncCount == 1)
        #expect(executor.resyncs.count == 1)

        // Trip 3: fresh socket connection (resuming:false) -> +1 pull (total 2), zero follow-up pulls past debounce.
        trip(controller, scene: scene, window: store)
        await settle { executor.socketResumes == 3 }
        await controller.handle(.socketConnected(resuming: false))?.value
        clock.advance(HCReconnectPlan.resyncDebounce + 1)
        _ = controller.handle(.unlock)
        _ = controller.handle(.networkRestored)
        #expect(controller.resyncCount == 2)
        #expect(executor.resyncs.count == 2)
    }

    @Test("Through AppStore: consecutive resume cycles fetch /messages at most once per gap and never follow up after debounce (#109)")
    func storeConsecutiveResumeCyclesBoundMessageFetches() async throws {
        let (store, defaults, suite, host) = try makeStoreWithHost()
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = TestClock()
        let requests = LockedBox<[String]>([])
        transport.handler = { req in
            if req.url?.host == host { requests.withLock { $0.append(req.url!.path) } }
            let body = req.url!.path.hasSuffix("/messages")
                ? #"{"messages":[{"id":"m1","chatJid":"web:w1#agent:s1","sender":"bot","senderName":"Assistant","content":"ok","timestamp":"2026-12-09T00:00:00Z","isFromMe":true,"isBotMessage":true}],"hasMore":false}"#
                : "{}"
            return StubHTTPTransport.response(for: req, status: 200, body: body)
        }
        store.resume.now = { clock.now }
        store.resume.sleep = { _ in
            while !Task.isCancelled { await Task.yield() }
            throw CancellationError()
        }

        func messageFetchCount() -> Int {
            requests.value.filter { $0.hasSuffix("/messages") }.count
        }

        // Cycle 1: gap:true -> 1 /messages pull; advancing past resyncDebounce + unlock adds 0.
        await store.handleSocketEventCommitted(.connected(resuming: true))
        await store.handleSocketEventCommitted(.resumed(replayed: 0, gap: true))
        await store.resume.resyncTask?.value
        #expect(store.resume.resyncCount == 1)
        #expect(messageFetchCount() == 1)

        clock.advance(HCReconnectPlan.resyncDebounce + 1)
        NotificationCenter.default.post(name: AppLockCoordinator.didUnlockNotification, object: nil)
        store.resume.update(scene: scene, phase: .active, window: store)
        store.resume.update(scene: scene, phase: .inactive, window: store)
        store.resume.update(scene: scene, phase: .active, window: store)
        await store.resume.resyncTask?.value
        #expect(store.resume.resyncCount == 1)
        #expect(messageFetchCount() == 1)

        // Cycle 2: gap:false -> 0 pulls even after resyncDebounce has elapsed.
        await store.handleSocketEventCommitted(.connected(resuming: true))
        await store.handleSocketEventCommitted(.resumed(replayed: 4, gap: false))
        clock.advance(HCReconnectPlan.resyncDebounce + 1)
        await store.resume.resyncTask?.value
        #expect(store.resume.resyncCount == 1)
        #expect(messageFetchCount() == 1)

        // Cycle 3: fresh connect (resuming:false) -> +1 pull (total 2), active messages preserved.
        await store.handleSocketEventCommitted(.connected(resuming: false))
        await store.resume.resyncTask?.value
        clock.advance(HCReconnectPlan.resyncDebounce + 1)
        #expect(store.resume.resyncCount == 2)
        #expect(messageFetchCount() == 2)
        #expect(store.messagesBySessionKey["web:w1#agent:s1"]?.map(\.id) == ["m1"])
    }

    @Test("前台恢复/重连为可见多任务工作区按 workspaceJid 去重刷新工作项并忽略单任务工作区")
    func resyncRefreshesVisibleMultiTaskWorkspacesDeduplicated() async throws {
        let (store, defaults, suite, host) = try makeStoreWithHost()
        defer { defaults.removePersistentDomain(forName: suite) }
        store.currentUser = UserPublic(id: "u1", username: "alice", role: "member")
        store.workspaces = [
            WorkspaceGroup(jid: "web:m1", name: "多任务一", folder: "m1", workMode: "multi"),
            WorkspaceGroup(jid: "web:m2", name: "多任务二", folder: "m2", workMode: "multi"),
            WorkspaceGroup(jid: "web:s1", name: "单任务", folder: "s1", workMode: "single"),
        ]
        // Seed stale working item that finished while offline
        store.sharedData.workItemsStore.merge(
            WorkItem(
                id: "wi-stale", title: "后台分析", status: "open", updatedAt: "2026-12-09T09:00:00Z",
                workspaceJid: "web:m1", agentId: "worker-1", stage: "working", origin: "delegated", originAgentId: "a"
            )
        )

        let workItemRequests = LockedBox<[String]>([])
        transport.handler = { req in
            let path = req.url?.path ?? ""
            if req.url?.host == host, path.hasSuffix("/work-items"), path.hasPrefix("/api/workspaces/") {
                workItemRequests.withLock { $0.append(path) }
                if path.contains("web:m1") {
                    return StubHTTPTransport.response(
                        for: req, status: 200,
                        body: #"{"items":[{"id":"wi-stale","title":"后台分析","status":"ended","stage":"ended","workspace_jid":"web:m1","agent_id":"worker-1","origin":"delegated","origin_agent_id":"a","updated_at":"2026-12-09T10:00:00Z","ended_at":"2026-12-09T10:00:00Z"}]}"#
                    )
                }
                if path.contains("web:m2") {
                    return StubHTTPTransport.response(
                        for: req, status: 200,
                        body: #"{"items":[{"id":"wi-m2","title":"并发扫描","status":"open","stage":"working","workspace_jid":"web:m2","agent_id":"worker-2","origin":"delegated","origin_agent_id":"c","updated_at":"2026-12-09T10:05:00Z"}]}"#
                    )
                }
            }
            if path == "/api/groups" {
                return StubHTTPTransport.response(
                    for: req, status: 200,
                    body: #"{"groups":{"web:m1":{"name":"多任务一","folder":"m1","work_mode":"multi"},"web:m2":{"name":"多任务二","folder":"m2","work_mode":"multi"},"web:s1":{"name":"单任务","folder":"s1","work_mode":"single"}}}"#
                )
            }
            return StubHTTPTransport.response(for: req, status: 200, body: #"{"items":[],"automations":[],"messages":[]}"#)
        }

        let executor = AppStoreSyncExecutor(store: store)
        await executor.resync(
            domains: HCSyncDomain.all,
            visibleSessionKeys: ["web:m1#agent:a", "web:m1#agent:b", "web:m2#agent:c", "web:s1#agent:d"],
            resumeID: UUID()
        )

        #expect(workItemRequests.value.filter { $0.contains("web:m1") }.count == 1)
        #expect(workItemRequests.value.filter { $0.contains("web:m2") }.count == 1)
        #expect(workItemRequests.value.filter { $0.contains("web:s1") }.isEmpty)
        #expect(store.sharedData.workItemsStore.itemsByWorkspace["web:m1"]?.first?.status == "ended")
        #expect(store.sharedData.workItemsStore.itemsByWorkspace["web:m2"]?.map(\.id) == ["wi-m2"])
    }

    @Test("前台恢复刷新工作区工作项尊重调用方取消且不回写陈旧状态")
    func resyncWorkspaceWorkItemsRespectsCancellation() async throws {
        let (store, defaults, suite, host) = try makeStoreWithHost()
        defer { defaults.removePersistentDomain(forName: suite) }
        store.currentUser = UserPublic(id: "u1", username: "alice", role: "member")
        store.workspaces = [
            WorkspaceGroup(jid: "web:m1", name: "多任务一", folder: "m1", workMode: "multi"),
        ]
        let started = AsyncStream.makeStream(of: Void.self)
        let cancelledObserved = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            cancelledObserved.continuation.finish()
        }

        transport.handler = { req in
            let path = req.url?.path ?? ""
            if req.url?.host == host, path == "/api/workspaces/web:m1/work-items" {
                started.continuation.yield(())
                let park = AsyncStream.makeStream(of: Void.self)
                await withTaskCancellationHandler {
                    for await _ in park.stream { break }
                } onCancel: {
                    park.continuation.finish()
                }
                cancelledObserved.continuation.yield(())
                throw CancellationError()
            }
            return StubHTTPTransport.response(for: req, status: 200, body: #"{"items":[],"automations":[],"messages":[]}"#)
        }

        let executor = AppStoreSyncExecutor(store: store)
        let resyncTask = Task {
            await executor.resync(
                domains: [.messages],
                visibleSessionKeys: ["web:m1#agent:s1"],
                resumeID: UUID()
            )
        }
        var starts = started.stream.makeAsyncIterator()
        try #require(await starts.next() != nil)

        resyncTask.cancel()
        await resyncTask.value

        var cancels = cancelledObserved.stream.makeAsyncIterator()
        try #require(await cancels.next() != nil)
        #expect(store.sharedData.workItemsStore.itemsByWorkspace["web:m1"] == nil)
        #expect(store.sharedData.workItemsStore.workspaceErrors["web:m1"] == nil)
    }
}

/// Records sleep durations and returns immediately (the ack timer fires at once).
private final class SleepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [TimeInterval] = []
    var values: [TimeInterval] { lock.withLock { recorded } }
    func record(_ seconds: TimeInterval) { lock.withLock { recorded.append(seconds) } }
}
