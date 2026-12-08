import Foundation
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import Testing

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

private final class ResumeMockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (HTTPURLResponse, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (response, data) = handler(request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class InMemoryCredentials: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

@Suite("AppResumeController (#109)", .serialized)
@MainActor
struct AppResumeControllerTests {
    private let scene = UUID()

    /// A controller on a counting executor. `sleep` defaults to "never fires" (cancellable).
    private func makeController(
        legacy: Bool = false,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { _ in try await Task.sleep(for: .seconds(3600)) }
    ) -> (AppResumeController, CountingExecutor, TestClock) {
        let controller = AppResumeController()
        let executor = CountingExecutor()
        let clock = TestClock()
        controller.attach(executor: executor, now: { clock.now }, legacy: legacy)
        controller.sleep = sleep
        return (controller, executor, clock)
    }

    private func makeStore() throws -> (AppStore, UserDefaults, String) {
        let (store, defaults, suite, _) = try makeStoreWithHost()
        return (store, defaults, suite)
    }

    private func makeStoreWithHost() throws -> (AppStore, UserDefaults, String, String) {
        let suite = "io.happyclaw.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ResumeMockURLProtocol.self]
        let session = URLSession(configuration: config)
        let store = AppStore(
            keychain: InMemoryCredentials(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), urlSession: session,
            autoRestore: false, enableWebSocket: false
        )
        // A host per store: requests left over from other tests' stores never count here.
        let host = "t\(UUID().uuidString.prefix(8).lowercased()).example.com"
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://\(host)")!, sessionToken: "tok.sig", session: session)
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

    @Test("Legacy switch: scene phases bypass the new plan")
    func legacyBypassesPlan() async throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (controller, executor, _) = makeController(legacy: true)
        #expect(controller.isLegacy)
        trip(controller, scene: scene, window: store)
        #expect(executor.suspends == 0 && executor.resumes == 0 && executor.socketResumes == 0)
    }

    // MARK: - End to end through AppStore (real executor, counted HTTP)

    @Test("Through AppStore: ack gap:false makes 0 REST calls, gap:true makes one pull")
    func storeCountsRequests() async throws {
        let (store, defaults, suite, host) = try makeStoreWithHost()
        let lock = NSLock()
        nonisolated(unsafe) var requests: [String] = []
        defer {
            ResumeMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }
        ResumeMockURLProtocol.handler = { req in
            if req.url?.host == host { lock.withLock { requests.append(req.url!.path) } }
            let body = req.url!.path.hasSuffix("/messages") ? #"{"messages":[],"hasMore":false}"# : "{}"
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(body.utf8))
        }
        store.resume.sleep = { _ in try await Task.sleep(for: .seconds(3600)) }

        store.handleSocketEvent(.connected(resuming: true))
        store.handleSocketEvent(.resumed(replayed: 3, gap: false))
        await store.resume.resyncTask?.value
        try await Task.sleep(for: .milliseconds(100))
        #expect(store.resume.resyncCount == 0)
        let afterNoGap = lock.withLock { requests }
        #expect(afterNoGap.isEmpty, "gap:false must not pull: \(afterNoGap)")

        store.handleSocketEvent(.connected(resuming: true))
        store.handleSocketEvent(.resumed(replayed: 0, gap: true))
        await store.resume.resyncTask?.value
        #expect(store.resume.resyncCount == 1)
        let messageFetches = lock.withLock { requests.filter { $0.hasSuffix("/messages") }.count }
        #expect(messageFetches == 1)
    }
}

/// Records sleep durations and returns immediately (the ack timer fires at once).
private final class SleepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [TimeInterval] = []
    var values: [TimeInterval] { lock.withLock { recorded } }
    func record(_ seconds: TimeInterval) { lock.withLock { recorded.append(seconds) } }
}
