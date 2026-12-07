import Foundation
import HappyClawCore
@testable import HappyClawFeatures
import Testing

@Suite("Sync coordinator (one resume, one pull per domain)")
@MainActor
struct SyncCoordinatorTests {
    private static let t0 = Date(timeIntervalSince1970: 2_000_000)
    private static let grace: Duration = .seconds(3)
    private static let outcomeTimeout: Duration = .seconds(10)
    private static let visibleKeys: Set<String> = ["web:alpha#agent:1", "web:beta#agent:2"]

    private static func pulled(_ count: Int) -> [HCSyncDomain: Int] {
        Dictionary(uniqueKeysWithValues: HCSyncDomain.allCases.map { ($0, count) })
    }

    /// Holds everything a test needs. The coordinator keeps its transport weakly, so the harness
    /// keeps the transport alive.
    private struct Harness {
        let transport: CountingSyncTransport
        let sleeper: ManualSleeper
        let clock: SyncTestClock
        let coordinator: SyncCoordinator

        /// Fires the pending timer of `duration` and waits for whatever step it started.
        @MainActor
        func fireTimer(_ duration: Duration) async {
            await sleeper.waitForPending(duration)
            let timer = coordinator.timerTask
            #expect(sleeper.fire(duration) == 1)
            await timer?.value
            await coordinator.waitForIdle()
        }

        /// Background, then foreground: the coordinator reconnects and waits for the socket.
        @MainActor
        func backgroundAndForeground() async {
            coordinator.sceneDidEnterBackground()
            #expect(coordinator.phase == .suspended)
            await coordinator.handle(.foreground)
        }
    }

    private func makeHarness(configure: (CountingSyncTransport) -> Void = { _ in }) -> Harness {
        let transport = CountingSyncTransport()
        transport.visibleSessionKeys = Self.visibleKeys
        configure(transport)
        let sleeper = ManualSleeper()
        let clock = SyncTestClock(Self.t0)
        let coordinator = SyncCoordinator(
            transport: transport,
            now: { clock.now },
            sleep: { try await sleeper.sleep(for: $0) },
            resumeAckGrace: Self.grace,
            socketOutcomeTimeout: Self.outcomeTimeout
        )
        return Harness(transport: transport, sleeper: sleeper, clock: clock, coordinator: coordinator)
    }

    // MARK: - Foreground recovery

    @Test("Background → foreground → lossless resume: no pull, one resumeID bump, one outbox drain")
    func losslessResume() async {
        let h = makeHarness()
        await h.backgroundAndForeground()
        #expect(h.transport.forceReconnectCount == 1)
        #expect(h.coordinator.phase == .resuming)

        h.coordinator.socketDidResume(gap: false)
        await h.coordinator.waitForIdle()

        #expect(h.transport.totalPulls == 0)
        #expect(h.coordinator.resumeID == 1)
        #expect(h.transport.drainCount == 1)
        #expect(h.coordinator.phase == .live)
        #expect(h.coordinator.lastResyncAt == nil)
        #expect(h.coordinator.timerTask == nil)
        #expect(h.sleeper.pendingDurations.isEmpty)
    }

    @Test("Background → foreground → resume with a gap: every domain pulled exactly once")
    func gapResume() async {
        let h = makeHarness()
        await h.backgroundAndForeground()
        h.coordinator.socketDidResume(gap: true)
        #expect(h.coordinator.phase == .syncing)
        await h.coordinator.waitForIdle()

        #expect(h.transport.pulls == Self.pulled(1))
        #expect(h.coordinator.resumeID == 1)
        #expect(h.transport.drainCount == 1)
        #expect(h.coordinator.phase == .live)
        #expect(h.coordinator.lastResyncAt == Self.t0)
    }

    @Test("Fresh connect immediately followed by a gap resume still pulls each domain once")
    func freshConnectThenGapResume() async {
        let h = makeHarness()
        await h.backgroundAndForeground()
        h.coordinator.socketDidConnect(resuming: false)
        h.coordinator.socketDidResume(gap: true)
        await h.coordinator.waitForIdle()

        #expect(h.transport.pulls == Self.pulled(1))
        #expect(h.coordinator.resumeID == 1)
        #expect(h.transport.drainCount == 1)

        // The same gap arriving just after the resync finished is debounced by the plan.
        h.clock.advance(by: 1)
        h.coordinator.socketDidResume(gap: true)
        await h.coordinator.waitForIdle()
        #expect(h.transport.pulls == Self.pulled(1))
        #expect(h.coordinator.resumeID == 1)
    }

    @Test("Resuming connect without an ack: after the grace it is treated as fresh and pulls once")
    func resumeAckGraceExpires() async {
        let h = makeHarness()
        await h.backgroundAndForeground()
        h.coordinator.socketDidConnect(resuming: true)
        #expect(h.coordinator.phase == .resuming)
        #expect(h.transport.totalPulls == 0)

        await h.fireTimer(Self.grace)

        #expect(h.transport.pulls == Self.pulled(1))
        #expect(h.coordinator.resumeID == 1)
        #expect(h.transport.drainCount == 1)
        #expect(h.coordinator.phase == .live)
    }

    @Test("Resuming connect followed by a lossless ack within the grace pulls nothing")
    func resumeAckArrivesInTime() async {
        let h = makeHarness()
        await h.backgroundAndForeground()
        h.coordinator.socketDidConnect(resuming: true)
        await h.sleeper.waitForPending(Self.grace)
        h.coordinator.socketDidResume(gap: false)
        await h.coordinator.waitForIdle()

        #expect(h.transport.totalPulls == 0)
        #expect(h.coordinator.resumeID == 1)
        #expect(h.sleeper.pendingDurations.isEmpty)
    }

    @Test("No socket outcome after forceReconnect: the timeout pulls once and completes")
    func socketOutcomeTimeout() async {
        let h = makeHarness()
        await h.backgroundAndForeground()
        #expect(h.coordinator.phase == .resuming)

        await h.fireTimer(Self.outcomeTimeout)

        #expect(h.transport.pulls == Self.pulled(1))
        #expect(h.coordinator.resumeID == 1)
        #expect(h.transport.drainCount == 1)
        #expect(h.coordinator.phase == .live)
    }

    @Test("Lock screen: background → foreground → gap resume → unlock is exactly one recovery")
    func lockScreenSequence() async {
        let h = makeHarness()
        await h.backgroundAndForeground()
        h.coordinator.socketDidResume(gap: true)
        await h.coordinator.waitForIdle()
        await h.coordinator.handle(.unlock)

        #expect(h.transport.pulls == Self.pulled(1))
        #expect(h.transport.forceReconnectCount == 1)
        #expect(h.coordinator.resumeID == 1)
        #expect(h.transport.drainCount == 1)
    }

    // MARK: - Nothing to do

    @Test("inactive ↔ active bounce without a background trip does nothing")
    func inactiveBounce() async {
        let h = makeHarness()
        await h.coordinator.handle(.foreground)
        await h.coordinator.handle(.unlock)

        #expect(h.transport.totalPulls == 0)
        #expect(h.transport.forceReconnectCount == 0)
        #expect(h.transport.completeBootstrapCount == 0)
        #expect(h.transport.drainCount == 0)
        #expect(h.coordinator.resumeID == 0)
        #expect(h.coordinator.phase == .live)
    }

    @Test("Signed out: coming back from the background does nothing")
    func signedOut() async {
        let h = makeHarness { $0.isSignedIn = false }
        await h.backgroundAndForeground()

        #expect(h.transport.totalPulls == 0)
        #expect(h.transport.forceReconnectCount == 0)
        #expect(h.transport.completeBootstrapCount == 0)
        #expect(h.transport.drainCount == 0)
        #expect(h.coordinator.resumeID == 0)
        #expect(h.coordinator.phase == .live)
    }

    // MARK: - Bootstrap and no socket

    @Test("Pending live bootstrap: completeBootstrap once, no forceReconnect")
    func bootstrapPending() async {
        let h = makeHarness { $0.liveBootstrapPending = true }
        await h.backgroundAndForeground()

        #expect(h.transport.completeBootstrapCount == 1)
        #expect(h.transport.forceReconnectCount == 0)
        #expect(h.coordinator.phase == .resuming)

        // The bootstrap opens a fresh socket; its outcome plans the pull.
        h.coordinator.socketDidConnect(resuming: false)
        await h.coordinator.waitForIdle()
        #expect(h.transport.pulls == Self.pulled(1))
        #expect(h.coordinator.resumeID == 1)
        #expect(h.transport.drainCount == 1)
    }

    @Test("Failed bootstrap ends the attempt without completing a recovery; the next foreground retries")
    func bootstrapFails() async {
        let h = makeHarness {
            $0.liveBootstrapPending = true
            $0.bootstrapSucceeds = false
        }
        await h.backgroundAndForeground()

        #expect(h.transport.completeBootstrapCount == 1)
        #expect(h.coordinator.phase == .live)
        #expect(h.coordinator.resumeID == 0)
        #expect(h.transport.drainCount == 0)
        #expect(h.sleeper.pendingDurations.isEmpty)

        await h.coordinator.handle(.foreground)
        #expect(h.transport.completeBootstrapCount == 2)
    }

    @Test("Socket unavailable (demo): foreground pulls each domain once without reconnecting")
    func socketUnavailable() async {
        let h = makeHarness { $0.socketState = .unavailable }
        await h.backgroundAndForeground()

        #expect(h.transport.pulls == Self.pulled(1))
        #expect(h.transport.forceReconnectCount == 0)
        #expect(h.coordinator.resumeID == 1)
        #expect(h.transport.drainCount == 1)
        #expect(h.coordinator.phase == .live)
    }

    // MARK: - Cancellation

    @Test("Going to the background mid-sync cancels it; the next foreground completes one recovery")
    func backgroundDuringSync() async {
        let h = makeHarness()
        let gate = PullGate()
        h.transport.pullGate = gate

        await h.backgroundAndForeground()
        h.coordinator.socketDidResume(gap: true)
        #expect(h.coordinator.phase == .syncing)
        await gate.waitForArrivals(HCSyncDomain.allCases.count)

        let stale = h.coordinator.workTask
        h.coordinator.sceneDidEnterBackground()
        #expect(h.coordinator.phase == .suspended)
        #expect(h.coordinator.workTask == nil)
        await gate.release()
        await stale?.value

        #expect(h.coordinator.phase == .suspended)
        #expect(h.coordinator.resumeID == 0)
        #expect(h.transport.drainCount == 0)
        #expect(h.coordinator.lastResyncAt == nil)

        await h.coordinator.handle(.foreground)
        h.coordinator.socketDidResume(gap: true)
        await h.coordinator.waitForIdle()

        #expect(h.transport.forceReconnectCount == 2)
        #expect(h.transport.pulls == Self.pulled(2))
        #expect(h.coordinator.resumeID == 1)
        #expect(h.transport.drainCount == 1)
        #expect(h.coordinator.phase == .live)
    }

    @Test("Going to the background while waiting for the socket cancels the outcome timer")
    func backgroundWhileResuming() async {
        let h = makeHarness()
        await h.backgroundAndForeground()
        await h.sleeper.waitForPending(Self.outcomeTimeout)

        h.coordinator.sceneDidEnterBackground()
        #expect(h.sleeper.pendingDurations.isEmpty)
        #expect(h.coordinator.timerTask == nil)

        // A late socket event while suspended is not acted on.
        h.coordinator.socketDidResume(gap: true)
        await h.coordinator.waitForIdle()
        #expect(h.transport.totalPulls == 0)
        #expect(h.coordinator.phase == .suspended)
        #expect(h.coordinator.resumeID == 0)
    }

    @Test("cancel() mid-sync leaves the coordinator idle without bumping resumeID")
    func cancelMidSync() async {
        let h = makeHarness()
        let gate = PullGate()
        h.transport.pullGate = gate

        await h.backgroundAndForeground()
        h.coordinator.socketDidResume(gap: true)
        await gate.waitForArrivals(HCSyncDomain.allCases.count)

        let stale = h.coordinator.workTask
        h.coordinator.cancel()
        await gate.release()
        await stale?.value

        #expect(h.coordinator.phase == .live)
        #expect(h.coordinator.resumeID == 0)
        #expect(h.transport.drainCount == 0)
        #expect(h.coordinator.lastResyncAt == nil)
    }

    // MARK: - Live catch-up

    @Test("Socket gap while in the foreground pulls once but does not bump resumeID")
    func liveGap() async {
        let h = makeHarness()
        h.coordinator.socketDidResume(gap: true)
        await h.coordinator.waitForIdle()

        #expect(h.transport.pulls == Self.pulled(1))
        #expect(h.coordinator.resumeID == 0)
        #expect(h.transport.drainCount == 1)
        #expect(h.coordinator.phase == .live)
    }

    @Test("Network restored with the socket down reconnects; a lossless resume pulls nothing and keeps resumeID")
    func networkRestored() async {
        let h = makeHarness { $0.socketState = .disconnected }
        await h.coordinator.handle(.networkRestored)
        #expect(h.transport.forceReconnectCount == 1)
        #expect(h.coordinator.phase == .resuming)

        h.coordinator.socketDidResume(gap: false)
        await h.coordinator.waitForIdle()
        #expect(h.transport.totalPulls == 0)
        #expect(h.coordinator.resumeID == 0)
        #expect(h.transport.drainCount == 1)
        #expect(h.coordinator.phase == .live)
    }

    @Test("Triggers arriving during a running resync are absorbed")
    func triggersDuringResyncAbsorbed() async {
        // Socket down, so an unabsorbed networkRestored would reconnect.
        let h = makeHarness { $0.socketState = .disconnected }
        let gate = PullGate()
        h.transport.pullGate = gate

        h.coordinator.socketDidConnect(resuming: false)
        #expect(h.coordinator.phase == .syncing)
        await gate.waitForArrivals(HCSyncDomain.allCases.count)

        // `handle` waits for the running resync, so run it beside the test. The latch fires on
        // the main actor right before `handle` evaluates synchronously, so by the time the test
        // resumes the trigger has been seen while still `syncing`.
        let coordinator = h.coordinator
        let started = Latch()
        let pending = Task { @MainActor in
            started.signal()
            await coordinator.handle(.networkRestored)
        }
        await started.wait()
        h.coordinator.socketDidResume(gap: true)
        h.coordinator.socketDidConnect(resuming: true)
        #expect(h.coordinator.phase == .syncing)

        await gate.release()
        await pending.value
        await h.coordinator.waitForIdle()

        #expect(h.transport.pulls == Self.pulled(1))
        #expect(h.transport.forceReconnectCount == 0)
        #expect(h.transport.drainCount == 1)
        #expect(h.coordinator.phase == .live)
        #expect(h.sleeper.pendingDurations.isEmpty)
    }

    // MARK: - Pull arguments

    @Test("Session-scoped pulls use every visible session key; the inbox gets none")
    func pullUsesVisibleSessionKeys() async {
        let h = makeHarness()
        await h.backgroundAndForeground()
        h.coordinator.socketDidResume(gap: true)
        await h.coordinator.waitForIdle()

        #expect(h.transport.pulledKeys[.inbox] == [[]])
        #expect(h.transport.pulledKeys[.messages] == [Self.visibleKeys])
        #expect(h.transport.pulledKeys[.followUps] == [Self.visibleKeys])
        #expect(h.transport.pulledKeys[.contextUsage] == [Self.visibleKeys])
    }
}

// MARK: - Test doubles

@MainActor
private final class CountingSyncTransport: SyncTransport {
    var isSignedIn = true
    var socketState: HCReconnectSocketState = .connected
    var liveBootstrapPending = false
    var visibleSessionKeys: Set<String> = []
    /// When false, `completeBootstrap()` leaves `liveBootstrapPending` set (the bootstrap failed).
    var bootstrapSucceeds = true
    /// When set, every pull waits on it after being counted.
    var pullGate: PullGate?

    private(set) var pulls: [HCSyncDomain: Int] = [:]
    private(set) var pulledKeys: [HCSyncDomain: [Set<String>]] = [:]
    private(set) var forceReconnectCount = 0
    private(set) var completeBootstrapCount = 0
    private(set) var drainCount = 0

    var totalPulls: Int { pulls.values.reduce(0, +) }

    func completeBootstrap() async {
        completeBootstrapCount += 1
        if bootstrapSucceeds { liveBootstrapPending = false }
    }

    func forceReconnect() async {
        forceReconnectCount += 1
    }

    func pull(_ domain: HCSyncDomain, sessionKeys: Set<String>) async {
        pulls[domain, default: 0] += 1
        pulledKeys[domain, default: []].append(sessionKeys)
        if let pullGate { await pullGate.arriveAndWait() }
    }

    func drainOutbox() {
        drainCount += 1
    }
}

/// A clock the test moves by hand.
private final class SyncTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) { current = start }

    var now: Date { lock.withLock { current } }

    func advance(by seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

/// A `sleep` that only returns when the test fires it, and throws promptly when its task is
/// cancelled. No real time passes in these tests.
private final class ManualSleeper: @unchecked Sendable {
    private struct Sleeper {
        let duration: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var nextID = 0
    private var sleepers: [Int: Sleeper] = [:]
    private var cancelledIDs: Set<Int> = []
    private var pendingWaiters: [(duration: Duration, continuation: CheckedContinuation<Void, Never>)] = []

    var pendingDurations: [Duration] {
        lock.withLock { sleepers.values.map(\.duration) }
    }

    func sleep(for duration: Duration) async throws {
        let id = lock.withLock { () -> Int in
            nextID += 1
            return nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let (cancelled, ready) = lock.withLock { () -> (Bool, [CheckedContinuation<Void, Never>]) in
                    if cancelledIDs.remove(id) != nil { return (true, []) }
                    sleepers[id] = Sleeper(duration: duration, continuation: continuation)
                    let ready = pendingWaiters.filter { $0.duration == duration }.map { $0.continuation }
                    pendingWaiters.removeAll { $0.duration == duration }
                    return (false, ready)
                }
                if cancelled {
                    continuation.resume(throwing: CancellationError())
                }
                for waiter in ready {
                    waiter.resume()
                }
            }
        } onCancel: {
            let continuation = self.lock.withLock { () -> CheckedContinuation<Void, any Error>? in
                if let sleeper = self.sleepers.removeValue(forKey: id) {
                    return sleeper.continuation
                }
                self.cancelledIDs.insert(id)
                return nil
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    /// Returns once a sleep of `duration` is pending.
    func waitForPending(_ duration: Duration) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyPending = lock.withLock { () -> Bool in
                if sleepers.values.contains(where: { $0.duration == duration }) { return true }
                pendingWaiters.append((duration, continuation))
                return false
            }
            if alreadyPending { continuation.resume() }
        }
    }

    /// Resumes every pending sleep of `duration`; returns how many there were.
    @discardableResult
    func fire(_ duration: Duration) -> Int {
        let fired = lock.withLock { () -> [CheckedContinuation<Void, any Error>] in
            let ids = sleepers.filter { $0.value.duration == duration }.map { $0.key }
            return ids.compactMap { sleepers.removeValue(forKey: $0)?.continuation }
        }
        for continuation in fired {
            continuation.resume()
        }
        return fired.count
    }
}

/// A one-shot signal whose `signal()` never suspends the caller.
private final class Latch: @unchecked Sendable {
    private let lock = NSLock()
    private var signalled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            signalled = true
            let pending = waiters
            waiters.removeAll()
            return pending
        }
        for continuation in pending {
            continuation.resume()
        }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = lock.withLock { () -> Bool in
                if signalled { return true }
                waiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }
}

/// Holds pulls open until the test releases them.
private actor PullGate {
    private var released = false
    private var arrivedCount = 0
    private var arrivalWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func arriveAndWait() async {
        arrivedCount += 1
        let ready = arrivalWaiters.filter { arrivedCount >= $0.target }
        arrivalWaiters.removeAll { arrivedCount >= $0.target }
        for entry in ready {
            entry.continuation.resume()
        }
        guard !released else { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitForArrivals(_ target: Int) async {
        guard arrivedCount < target else { return }
        await withCheckedContinuation { continuation in
            arrivalWaiters.append((target, continuation))
        }
    }

    func release() {
        released = true
        let pending = releaseWaiters
        releaseWaiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}
