#if DEBUG
import Foundation
import Testing
import HappyClawCore
import HappyClawDemo
import HappyClawKit
import HappyClawSession
#if canImport(UIKit)
import UIKit
#endif
@testable import HappyClawFeatures

private final class PrefetchTestCredentials: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if released {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        released = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for continuation in pending {
            continuation.resume()
        }
    }
}

@Suite("Touch-down session prefetch (BeforeTap) and cold-launch idle prewarm (FirstUse)")
@MainActor
struct SessionPressPrefetchAndPrewarmTests {
    // MARK: - Touch-Down Session Prefetch

    @Test("Press prefetch skips the currently active session (including sibling windows) without hydrating or fetching")
    func prefetchSkipsActiveSession() {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let coordinator = SessionPressPrefetchCoordinator(clock: { now })
        var hydrated = 0
        var fetched = 0

        let decision = coordinator.trigger(
            key: "web:ws#agent:s1",
            activeSessionKeys: ["web:ws#agent:s1", "web:ws#agent:other-window"],
            hasAuthoritativeMessages: false,
            hydrateCache: { hydrated += 1 },
            fetchRemote: { fetched += 1; return true },
            spawn: { op in Task { await op() } }
        )

        #expect(decision == .skipActiveSession)
        #expect(hydrated == 0)
        #expect(fetched == 0)
        now = now.addingTimeInterval(1)
    }

    @Test("Press prefetch deduplicates in-flight requests and enforces per-session cooldown")
    func prefetchDeduplicatesAndEnforcesCooldown() async {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let policy = SessionPressPrefetchPolicy(
            minimumThrottleInterval: 0.25,
            perSessionCooldown: 15.0,
            freshnessWindow: 15.0
        )
        let coordinator = SessionPressPrefetchCoordinator(policy: policy, clock: { now })
        let gate = AsyncGate()
        var remoteCalls = 0
        var spawnedTasks: [Task<Void, Never>] = []

        // First trigger starts remote prefetch.
        let first = coordinator.trigger(
            key: "web:ws#agent:s2",
            activeSessionKeys: ["web:ws#agent:s1"],
            hasAuthoritativeMessages: false,
            hydrateCache: {},
            fetchRemote: {
                remoteCalls += 1
                await gate.wait()
                return true
            },
            spawn: { op in
                let t = Task { await op() }
                spawnedTasks.append(t)
                return t
            }
        )
        #expect(first == .prefetch)
        #expect(coordinator.activeInFlightKeys.contains("web:ws#agent:s2"))

        // Second trigger while still in-flight is deduplicated.
        now = now.addingTimeInterval(1.0)
        let second = coordinator.trigger(
            key: "web:ws#agent:s2",
            activeSessionKeys: ["web:ws#agent:s1"],
            hasAuthoritativeMessages: false,
            hydrateCache: {},
            fetchRemote: { remoteCalls += 1; return true },
            spawn: { op in Task { await op() } }
        )
        #expect(second == .skipInFlight)

        // Complete first prefetch.
        gate.release()
        for task in spawnedTasks { await task.value }
        #expect(remoteCalls == 1)
        #expect(coordinator.activeInFlightKeys.isEmpty)

        // Within per-session cooldown (even without authoritative messages) -> skipped.
        now = now.addingTimeInterval(5.0)
        let withinCooldown = coordinator.trigger(
            key: "web:ws#agent:s2",
            activeSessionKeys: ["web:ws#agent:s1"],
            hasAuthoritativeMessages: false,
            hydrateCache: {},
            fetchRemote: { remoteCalls += 1; return true },
            spawn: { op in Task { await op() } }
        )
        #expect(withinCooldown == .skipPerSessionCooldown)

        // After cooldown expires -> prefetches again.
        now = now.addingTimeInterval(16.0)
        var retryTask: Task<Void, Never>?
        let afterCooldown = coordinator.trigger(
            key: "web:ws#agent:s2",
            activeSessionKeys: ["web:ws#agent:s1"],
            hasAuthoritativeMessages: false,
            hydrateCache: {},
            fetchRemote: { remoteCalls += 1; return true },
            spawn: { op in
                let t = Task { await op() }
                retryTask = t
                return t
            }
        )
        #expect(afterCooldown == .prefetch)
        await retryTask?.value
        #expect(remoteCalls == 2)
    }

    @Test("Press prefetch skips fresh authoritative local hits, refreshes stale/placeholder sessions, and rolls back on failure")
    func prefetchFreshLocalHitVsStaleAndTransientFailure() async {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let coordinator = SessionPressPrefetchCoordinator(
            policy: SessionPressPrefetchPolicy(minimumThrottleInterval: 0.2, perSessionCooldown: 15, freshnessWindow: 15),
            clock: { now }
        )
        let key = "web:ws#agent:s3"
        coordinator.markFresh(key: key)

        // Authoritative & within freshness window -> skip.
        now = now.addingTimeInterval(3.0)
        var hydrated = 0
        let freshDecision = coordinator.trigger(
            key: key,
            activeSessionKeys: ["web:ws#agent:s1"],
            hasAuthoritativeMessages: true,
            hydrateCache: { hydrated += 1 },
            fetchRemote: { true },
            spawn: { op in Task { await op() } }
        )
        #expect(freshDecision == .skipFreshLocalHit)
        #expect(hydrated == 0)

        // Placeholder-only (hasAuthoritativeMessages == false) -> prefetches; simulate transient network failure (`false`).
        var failedTask: Task<Void, Never>?
        let placeholderDecision = coordinator.trigger(
            key: key,
            activeSessionKeys: ["web:ws#agent:s1"],
            hasAuthoritativeMessages: false,
            hydrateCache: { hydrated += 1 },
            fetchRemote: { false },
            spawn: { op in
                let t = Task { await op() }
                failedTask = t
                return t
            }
        )
        #expect(placeholderDecision == .prefetch)
        #expect(hydrated == 1)
        await failedTask?.value

        // Because the previous prefetch failed, retrying after the global throttle (0.3s) is NOT blocked by 15s cooldown.
        now = now.addingTimeInterval(0.3)
        var retryTask: Task<Void, Never>?
        let retryDecision = coordinator.trigger(
            key: key,
            activeSessionKeys: ["web:ws#agent:s1"],
            hasAuthoritativeMessages: false,
            hydrateCache: { hydrated += 1 },
            fetchRemote: { true },
            spawn: { op in
                let t = Task { await op() }
                retryTask = t
                return t
            }
        )
        #expect(retryDecision == .prefetch)
        await retryTask?.value

        // After freshness & cooldown window expires -> stale authoritative session refreshes on press.
        now = now.addingTimeInterval(20.0)
        var staleTask: Task<Void, Never>?
        let staleDecision = coordinator.trigger(
            key: key,
            activeSessionKeys: ["web:ws#agent:s1"],
            hasAuthoritativeMessages: true,
            hydrateCache: { hydrated += 1 },
            fetchRemote: { true },
            spawn: { op in
                let t = Task { await op() }
                staleTask = t
                return t
            }
        )
        #expect(staleDecision == .prefetch)
        await staleTask?.value
    }

    @Test("Global throttle and concurrency limit bound bursts without cancelling in-flight loads; reset cancels all and ignores late completions")
    func throttleConcurrencyAndResetSafety() async {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let coordinator = SessionPressPrefetchCoordinator(
            policy: SessionPressPrefetchPolicy(
                minimumThrottleInterval: 0.25,
                perSessionCooldown: 15,
                freshnessWindow: 15,
                maxConcurrentPrefetches: 2
            ),
            clock: { now }
        )
        let gateA = AsyncGate()
        let gateB = AsyncGate()
        var aCancelled = false
        var bCancelled = false
        var taskA: Task<Void, Never>?
        var taskB: Task<Void, Never>?

        let decA = coordinator.trigger(
            key: "web:ws#agent:A",
            activeSessionKeys: ["web:ws#agent:active"],
            hasAuthoritativeMessages: false,
            hydrateCache: {},
            fetchRemote: {
                await withTaskCancellationHandler {
                    await gateA.wait()
                } onCancel: {
                    gateA.release()
                }
                aCancelled = Task.isCancelled
                return !aCancelled
            },
            spawn: { op in
                let t = Task { await op() }
                taskA = t
                return t
            }
        )
        #expect(decA == .prefetch)

        // 0.10s later (< 0.25s throttle) pressing row B -> throttled, local cache still hydrates.
        now = now.addingTimeInterval(0.10)
        var hydratedB = 0
        let decBThrottled = coordinator.trigger(
            key: "web:ws#agent:B",
            activeSessionKeys: ["web:ws#agent:active"],
            hasAuthoritativeMessages: false,
            hydrateCache: { hydratedB += 1 },
            fetchRemote: { true },
            spawn: { op in Task { await op() } }
        )
        #expect(decBThrottled == .skipGlobalThrottle)
        #expect(hydratedB == 1)

        // 0.30s after A -> row B starts concurrently WITHOUT cancelling A (avoiding tap-A race!).
        now = now.addingTimeInterval(0.20)
        let decB = coordinator.trigger(
            key: "web:ws#agent:B",
            activeSessionKeys: ["web:ws#agent:active"],
            hasAuthoritativeMessages: false,
            hydrateCache: {},
            fetchRemote: {
                await withTaskCancellationHandler {
                    await gateB.wait()
                } onCancel: {
                    gateB.release()
                }
                bCancelled = Task.isCancelled
                return !bCancelled
            },
            spawn: { op in
                let t = Task { await op() }
                taskB = t
                return t
            }
        )
        #expect(decB == .prefetch)
        #expect(coordinator.activeInFlightKeys == ["web:ws#agent:A", "web:ws#agent:B"])

        // Row C hits maxConcurrentPrefetches (2) while A and B are in flight.
        now = now.addingTimeInterval(0.50)
        var hydratedC = 0
        let decC = coordinator.trigger(
            key: "web:ws#agent:C",
            activeSessionKeys: ["web:ws#agent:active"],
            hasAuthoritativeMessages: false,
            hydrateCache: { hydratedC += 1 },
            fetchRemote: { true },
            spawn: { op in Task { await op() } }
        )
        #expect(decC == .skipConcurrencyLimit)
        #expect(hydratedC == 1)

        // `reset()` cancels BOTH A and B cleanly and advances resetEpoch so late completions don't stamp freshness.
        coordinator.reset()
        #expect(coordinator.activeInFlightKeys.isEmpty)
        await taskA?.value
        await taskB?.value
        #expect(aCancelled == true)
        #expect(bCancelled == true)

        // After reset, pressing A succeeds immediately with no stale cooldown or freshness entry.
        var afterResetTask: Task<Void, Never>?
        let decAfterReset = coordinator.trigger(
            key: "web:ws#agent:A",
            activeSessionKeys: ["web:ws#agent:active"],
            hasAuthoritativeMessages: true,
            hydrateCache: {},
            fetchRemote: { true },
            spawn: { op in
                let t = Task { await op() }
                afterResetTask = t
                return t
            }
        )
        #expect(decAfterReset == .prefetch)
        await afterResetTask?.value
    }

    @Test("SceneSession.prefetchSessionOnPress hydrates messages via AccountSession and skips when closed or visible in sibling window")
    func sceneSessionPressPrefetchIntegration() async throws {
        let defaults = try #require(TestDefaults.suite(named: "io.happyclaw.prefetch.int.\(UUID().uuidString)"))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let env = AppEnvironment(
            keychain: PrefetchTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let account = env.enterDemoSession()
        let scene1 = env.makeSceneSession(isMainWindow: true)
        let scene2 = env.makeSceneSession(isMainWindow: false)
        scene1.rebind(to: account)
        scene2.rebind(to: account)

        // Ensure demo workspaces and sessions are available.
        await account.store.refreshWorkspaces()
        let wsJid = try #require(account.store.workspaces.first?.jid)
        let sessions = account.store.sessionsByWorkspace[wsJid] ?? []
        let targetSessionId = sessions.last?.id ?? "s-target"

        scene1.selectedWorkspaceJid = wsJid
        scene1.selectedSessionId = "s-active"
        scene2.selectedWorkspaceJid = wsJid
        scene2.selectedSessionId = "s-sibling"

        // Active session in own window or sibling window is skipped.
        #expect(scene1.prefetchSessionOnPress(workspaceJid: wsJid, sessionId: "s-active") == .skipActiveSession)
        #expect(scene1.prefetchSessionOnPress(workspaceJid: wsJid, sessionId: "s-sibling") == .skipActiveSession)

        // Non-active demo session triggers real prefetch via AccountSession.taskScope, and an
        // immediate second press deduplicates while in flight or under cooldown.
        if targetSessionId != "s-active" && targetSessionId != "s-sibling" {
            let first = scene1.prefetchSessionOnPress(workspaceJid: wsJid, sessionId: targetSessionId)
            #expect(first == .prefetch)
            let second = scene1.prefetchSessionOnPress(workspaceJid: wsJid, sessionId: targetSessionId)
            #expect(second == .skipInFlight || second == .skipPerSessionCooldown || second == .skipFreshLocalHit)
        }

        // Closing account drains taskScope cleanly and subsequent calls return `.skipUnavailable`.
        await account.close(reason: .signOut()).value
        #expect(account.taskScope.activeTaskCount == 0)
        #expect(scene1.prefetchSessionOnPress(workspaceJid: wsJid, sessionId: "s-other") == .skipUnavailable)
        scene1.disconnect()
        scene2.disconnect()
    }

    @Test("cancelAll rolls back per-session cooldown immediately even if cancelled task never begins executing")
    func cancelAllRollsBackCooldownBeforeStart() {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let coordinator = SessionPressPrefetchCoordinator(
            policy: SessionPressPrefetchPolicy(minimumThrottleInterval: 0.25, perSessionCooldown: 15, freshnessWindow: 15),
            clock: { now }
        )

        // Spawn a task that never executes its closure before `cancelAll()`.
        let dec1 = coordinator.trigger(
            key: "web:ws#agent:pending",
            activeSessionKeys: [],
            hasAuthoritativeMessages: false,
            hydrateCache: {},
            fetchRemote: { true },
            spawn: { _ in Task {} }
        )
        #expect(dec1 == .prefetch)

        coordinator.cancelAll()
        #expect(coordinator.activeInFlightKeys.isEmpty)

        // Advance past global throttle (0.3s) but still well inside 15s cooldown -> must NOT be blocked by cooldown.
        now = now.addingTimeInterval(0.3)
        let dec2 = coordinator.trigger(
            key: "web:ws#agent:pending",
            activeSessionKeys: [],
            hasAuthoritativeMessages: false,
            hydrateCache: {},
            fetchRemote: { true },
            spawn: { _ in Task {} }
        )
        #expect(dec2 == .prefetch)
        coordinator.cancelAll()
    }

    @Test("Failed remote refresh of stale authoritative session does not stamp freshness or suppress retry")
    func failedRefreshOfStaleAuthoritativeSessionAllowsRetry() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            func increment() { lock.lock(); count += 1; lock.unlock() }
            var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        }
        let defaults = try #require(TestDefaults.suite(named: "io.happyclaw.prefetch.fail.\(UUID().uuidString)"))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let transport = StubHTTPTransport()
        let requests = Counter()
        transport.handler = { req in
            requests.increment()
            let url = req.url ?? URL(string: "https://fail.example")!
            let response = HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!
            return (Data("{\"error\":\"server down\"}".utf8), response)
        }
        let env = AppEnvironment(
            keychain: PrefetchTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let store = AppStore(
            keychain: PrefetchTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        store.activateIdentity(serverURL: "https://fail.example", username: "alice")
        store.apiClient = store.makeAPIClient(baseURL: URL(string: "https://fail.example")!, sessionToken: "tok")
        store.connectionState = .connected(demo: false)
        let key = SessionAddress.runtimeJid(workspaceJid: "web:ws", sessionId: "stale-s")
        store.messagesBySessionKey[key] = [
            ChatMessage(id: "m1", chatJid: key, sender: "u", senderName: "u", content: "old", timestamp: "2026-12-01T00:00:00Z", isFromMe: false)
        ]

        let account = AccountSession(
            state: .live,
            serverURL: "https://fail.example",
            username: "alice",
            transports: env.transports,
            store: store
        )
        let scene = env.makeSceneSession(isMainWindow: true)
        scene.rebind(to: account)

        let first = scene.prefetchSessionOnPress(workspaceJid: "web:ws", sessionId: "stale-s")
        #expect(first == .prefetch)
        await account.sessionPressPrefetcher.awaitInFlightTasks()

        #expect(requests.value >= 1)
        #expect(store.authoritativeMessageReconcileGenBySessionKey[key] == nil)
        #expect(account.sessionPressPrefetcher.hasFreshRecord(for: key) == false)
        #expect(account.sessionPressPrefetcher.hasCooldownRecord(for: key) == false)

        scene.disconnect()
        await account.close(reason: .signOut()).value
    }

    @Test("Selecting a session while 1-RTT /hydrate press-prefetch is in flight avoids duplicate /model-selection request")
    func selectJoiningInFlightHydratePrefetchSkipsDuplicateModelSelection() async throws {
        final class RecordedPaths: @unchecked Sendable {
            private let lock = NSLock()
            private var list: [String] = []
            func append(_ path: String) { lock.lock(); list.append(path); lock.unlock() }
            var all: [String] { lock.lock(); defer { lock.unlock() }; return list }
        }
        let defaults = try #require(TestDefaults.suite(named: "io.happyclaw.prefetch.join.\(UUID().uuidString)"))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let hydrateStarted = AsyncGate()
        let hydrateRelease = AsyncGate()
        let paths = RecordedPaths()
        let transport = StubHTTPTransport()
        transport.handler = { req in
            let url = req.url ?? URL(string: "https://hydrate.example")!
            let path = url.path
            paths.append(path)
            if path.hasSuffix("/hydrate") {
                hydrateStarted.release()
                await hydrateRelease.wait()
                let json = """
                {
                  "messages": [{"id":"m1","chat_jid":"web:ws#agent:s-hyd","sender":"u","sender_name":"u","content":"hi","timestamp":"2026-12-26T00:00:00Z","is_from_me":false}],
                  "hasMore": false,
                  "followUps": [],
                  "modelSelection": {"defaultModel":"claude","effectiveModel":"claude","source":"default","isOverride":false,"availableModels":[]}
                }
                """
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (Data(json.utf8), response)
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (Data("{}".utf8), response)
        }
        let env = AppEnvironment(
            keychain: PrefetchTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let store = AppStore(
            keychain: PrefetchTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        store.activateIdentity(serverURL: "https://hydrate.example", username: "alice")
        store.apiClient = store.makeAPIClient(baseURL: URL(string: "https://hydrate.example")!, sessionToken: "tok")
        store.connectionState = .connected(demo: false)

        let account = AccountSession(
            state: .live,
            serverURL: "https://hydrate.example",
            username: "alice",
            transports: env.transports,
            store: store
        )
        let scene = env.makeSceneSession(isMainWindow: true)
        scene.rebind(to: account)

        // 1. Touch-down starts `/hydrate` prefetch.
        #expect(scene.prefetchSessionOnPress(workspaceJid: "web:ws", sessionId: "s-hyd") == .prefetch)
        await hydrateStarted.wait()

        // 2. Finger lifts and taps while `/hydrate` is still in flight.
        let selectTask = Task {
            await scene.selectSession(workspaceJid: "web:ws", sessionId: "s-hyd", switchToChat: false)
        }
        await Task.yield()
        hydrateRelease.release()
        await selectTask.value

        let recorded = paths.all
        #expect(recorded.filter { $0.hasSuffix("/hydrate") }.count == 1)
        #expect(recorded.filter { $0.contains("model-selection") }.isEmpty)
        let key = SessionAddress.runtimeJid(workspaceJid: "web:ws", sessionId: "s-hyd")
        #expect(store.messagesBySessionKey[key]?.count == 1)
        #expect(store.modelSelectionBySessionKey[key] != nil)

        scene.disconnect()
        await account.close(reason: .signOut()).value
    }

    @Test("Joining a 404 non-/hydrate prefetch fetches /model-selection only when the session stays visible")
    func selectJoiningLegacyFallbackPrefetchGuardsModelSelectionByVisibility() async throws {
        final class RecordedRequests: @unchecked Sendable {
            private let lock = NSLock()
            private var list: [String] = []
            func append(_ item: String) { lock.lock(); list.append(item); lock.unlock() }
            var all: [String] { lock.lock(); defer { lock.unlock() }; return list }
        }
        let defaults = try #require(TestDefaults.suite(named: "io.happyclaw.prefetch.legacy.\(UUID().uuidString)"))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let gateAStarted = AsyncGate()
        let gateARelease = AsyncGate()
        let gateBStarted = AsyncGate()
        let gateBRelease = AsyncGate()
        let requests = RecordedRequests()
        let transport = StubHTTPTransport()
        transport.handler = { req in
            let url = req.url ?? URL(string: "https://legacy.example")!
            let full = url.path + (url.query.map { "?\($0)" } ?? "")
            requests.append(full)
            if url.path.hasSuffix("/hydrate") {
                let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (Data("{}".utf8), response)
            }
            if url.path.hasSuffix("/messages") {
                if full.contains("s-a") {
                    gateAStarted.release()
                    await gateARelease.wait()
                } else if full.contains("s-b") {
                    gateBStarted.release()
                    await gateBRelease.wait()
                }
                let sid = full.contains("s-a") ? "s-a" : (full.contains("s-b") ? "s-b" : "s-c")
                let json = """
                {"messages":[{"id":"m-\(sid)","chat_jid":"web:ws#agent:\(sid)","sender":"u","sender_name":"u","content":"hi","timestamp":"2026-12-26T00:00:00Z","is_from_me":false}],"hasMore":false}
                """
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (Data(json.utf8), response)
            }
            if url.path.contains("model-selection") {
                let json = """
                {"defaultModel":"claude","effectiveModel":"claude","source":"default","isOverride":false,"availableModels":[]}
                """
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (Data(json.utf8), response)
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (Data("{}".utf8), response)
        }
        let env = AppEnvironment(
            keychain: PrefetchTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let store = AppStore(
            keychain: PrefetchTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        store.activateIdentity(serverURL: "https://legacy.example", username: "alice")
        store.apiClient = store.makeAPIClient(baseURL: URL(string: "https://legacy.example")!, sessionToken: "tok")
        store.connectionState = .connected(demo: false)

        let account = AccountSession(
            state: .live,
            serverURL: "https://legacy.example",
            username: "alice",
            transports: env.transports,
            store: store
        )
        let scene = env.makeSceneSession(isMainWindow: true)
        scene.rebind(to: account)

        // Case 1: Session A stays visible -> `/model-selection` is fetched after 404 fallback finishes.
        #expect(scene.prefetchSessionOnPress(workspaceJid: "web:ws", sessionId: "s-a") == .prefetch)
        await gateAStarted.wait()
        let selectATask = Task {
            await scene.selectSession(workspaceJid: "web:ws", sessionId: "s-a", switchToChat: false)
        }
        await Task.yield()
        gateARelease.release()
        await selectATask.value

        let keyA = SessionAddress.runtimeJid(workspaceJid: "web:ws", sessionId: "s-a")
        #expect(store.modelSelectionBySessionKey[keyA] != nil)
        #expect(requests.all.contains { $0.contains("model-selection") && $0.contains("s-a") })

        // Case 2: Session B is abandoned before its prefetch finishes -> `/model-selection` for B is skipped.
        account.sessionPressPrefetcher.reset()
        #expect(scene.prefetchSessionOnPress(workspaceJid: "web:ws", sessionId: "s-b") == .prefetch)
        await gateBStarted.wait()
        let selectBTask = Task {
            await scene.selectSession(workspaceJid: "web:ws", sessionId: "s-b", switchToChat: false)
        }
        await Task.yield()
        await scene.selectSession(workspaceJid: "web:ws", sessionId: "s-c", switchToChat: false)
        gateBRelease.release()
        await selectBTask.value

        let keyB = SessionAddress.runtimeJid(workspaceJid: "web:ws", sessionId: "s-b")
        #expect(store.modelSelectionBySessionKey[keyB] == nil)
        #expect(!requests.all.contains { $0.contains("model-selection") && $0.contains("s-b") })

        scene.disconnect()
        await account.close(reason: .signOut()).value
    }

    // MARK: - Cold-Launch First-Chat Idle Prewarm

    @Test("First-use prewarm warms symbols then offscreen TextKit exactly once (idempotent)")
    func prewarmIsStrictlyIdempotent() async {
        var symbolRuns = 0
        var textViewRuns = 0
        let controller = ChatFirstUsePrewarmController(
            initialDelay: .zero,
            waitForActive: { true },
            sleep: { _ in true },
            runAtRest: { step in
                step()
                return true
            },
            warmSymbols: { symbolRuns += 1 },
            warmTextView: { textViewRuns += 1 },
            hasComposerAlreadyMounted: { false }
        )

        await controller.runIfNeeded()
        await controller.runIfNeeded()
        await controller.runIfNeeded()

        #expect(controller.hasCompleted == true)
        #expect(controller.executedSteps == [.symbols, .textView])
        #expect(symbolRuns == 1)
        #expect(textViewRuns == 1)
    }

    @Test("First-use prewarm skips offscreen TextKit warm-up when composer already mounted")
    func prewarmSkipsTextViewWhenComposerAlreadyMounted() async {
        var symbolRuns = 0
        var textViewRuns = 0
        let controller = ChatFirstUsePrewarmController(
            initialDelay: .zero,
            waitForActive: { true },
            sleep: { _ in true },
            runAtRest: { step in
                step()
                return true
            },
            warmSymbols: { symbolRuns += 1 },
            warmTextView: { textViewRuns += 1 },
            hasComposerAlreadyMounted: { true }
        )

        await controller.runIfNeeded()
        #expect(controller.hasCompleted == true)
        #expect(controller.executedSteps == [.symbols])
        #expect(symbolRuns == 1)
        #expect(textViewRuns == 0)
    }

    @Test("First-use prewarm handles real Swift Task cancellation cleanly and completes on retry")
    func prewarmHandlesTaskCancellationAndCompletesOnceLater() async {
        let sleepGate = AsyncGate()
        var blockSleep = true
        var symbolRuns = 0
        var textViewRuns = 0
        let controller = ChatFirstUsePrewarmController(
            initialDelay: .milliseconds(700),
            waitForActive: { true },
            sleep: { _ in
                guard blockSleep else { return true }
                await withTaskCancellationHandler {
                    await sleepGate.wait()
                } onCancel: {
                    sleepGate.release()
                }
                return !Task.isCancelled
            },
            runAtRest: { step in
                step()
                return true
            },
            warmSymbols: { symbolRuns += 1 },
            warmTextView: { textViewRuns += 1 },
            hasComposerAlreadyMounted: { false }
        )

        let task = Task { await controller.runIfNeeded() }
        await Task.yield()
        task.cancel()
        await task.value

        #expect(controller.hasCompleted == false)
        #expect(controller.isRunning == false)
        #expect(symbolRuns == 0)
        #expect(textViewRuns == 0)

        // Next mount completes cleanly once.
        blockSleep = false
        await controller.runIfNeeded()
        #expect(controller.hasCompleted == true)
        #expect(symbolRuns == 1)
        #expect(textViewRuns == 1)
    }

    @Test("First-use prewarm finishes cleanly without retrying forever when runAtRest never finds an idle slot")
    func prewarmMarksCompleteWhenRunAtRestExhausts() async {
        var symbolRuns = 0
        var textViewRuns = 0
        let controller = ChatFirstUsePrewarmController(
            initialDelay: .zero,
            waitForActive: { true },
            sleep: { _ in true },
            runAtRest: { _ in false },
            warmSymbols: { symbolRuns += 1 },
            warmTextView: { textViewRuns += 1 },
            hasComposerAlreadyMounted: { false }
        )

        await controller.runIfNeeded()
        #expect(controller.hasCompleted == true)
        #expect(controller.executedSteps == [.symbols])
        #expect(symbolRuns == 1)
        #expect(textViewRuns == 0)
    }

    @Test("First-use symbol list is non-empty and unique")
    func prewarmSymbolNamesAreValid() {
        let names = ChatFirstUsePrewarmController.symbolNames
        #expect(!names.isEmpty)
        #expect(names.allSatisfy { !$0.isEmpty })
        #expect(Set(names).count == names.count)
    }

    #if canImport(UIKit)
    @Test("HCSessionRowRestRecognizer stays passive, fires within slop, and rejects flicks/cancel/multi-touch")
    func restRecognizerBehaviorOnUIKit() {
        final class StubTouch: UITouch {
            var stubLocation: CGPoint
            init(location: CGPoint) {
                self.stubLocation = location
                super.init()
            }
            override func location(in view: UIView?) -> CGPoint { stubLocation }
        }

        let hostView = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 64))
        let recognizer = HCSessionRowRestRecognizer()
        hostView.addGestureRecognizer(recognizer)
        let other = UITapGestureRecognizer()
        #expect(recognizer.cancelsTouchesInView == false)
        #expect(recognizer.delaysTouchesBegan == false)
        #expect(recognizer.delaysTouchesEnded == false)
        #expect(recognizer.canPrevent(other) == false)
        #expect(recognizer.canBePrevented(by: other) == false)

        var fired = 0
        recognizer.onPressReady = { fired += 1 }
        let event = UIEvent()

        // Single touch began -> ended within slop fires once and never transitions to `.recognized`.
        let tapTouch = StubTouch(location: CGPoint(x: 10, y: 10))
        recognizer.touchesBegan([tapTouch], with: event)
        tapTouch.stubLocation = CGPoint(x: 13, y: 12)
        recognizer.touchesEnded([tapTouch], with: event)
        #expect(fired == 1)
        #expect(recognizer.state != .recognized && recognizer.state != .began && recognizer.state != .changed)

        // Rapid flick whose displacement exceeds slop on touchesEnded without touchesMoved does not fire.
        recognizer.reset()
        let flickTouch = StubTouch(location: CGPoint(x: 10, y: 10))
        recognizer.touchesBegan([flickTouch], with: event)
        flickTouch.stubLocation = CGPoint(x: 10, y: 24)
        recognizer.touchesEnded([flickTouch], with: event)
        #expect(fired == 1)
        #expect(recognizer.state != .recognized)

        // Dragging past slop in touchesMoved cancels before touchesEnded.
        recognizer.reset()
        let dragTouch = StubTouch(location: CGPoint(x: 10, y: 10))
        recognizer.touchesBegan([dragTouch], with: event)
        dragTouch.stubLocation = CGPoint(x: 20, y: 10)
        recognizer.touchesMoved([dragTouch], with: event)
        recognizer.touchesEnded([dragTouch], with: event)
        #expect(fired == 1)
        #expect(recognizer.state != .recognized)

        // Cancelled touch does not fire.
        recognizer.reset()
        let cancelTouch = StubTouch(location: CGPoint(x: 10, y: 10))
        recognizer.touchesBegan([cancelTouch], with: event)
        recognizer.touchesCancelled([cancelTouch], with: event)
        #expect(fired == 1)
        #expect(recognizer.state != .recognized)

        // Multi-touch immediately fails without firing.
        recognizer.reset()
        recognizer.touchesBegan([StubTouch(location: .zero), StubTouch(location: CGPoint(x: 20, y: 0))], with: event)
        #expect(fired == 1)
        #expect(recognizer.state != .recognized)
    }
    #endif
}
#endif
