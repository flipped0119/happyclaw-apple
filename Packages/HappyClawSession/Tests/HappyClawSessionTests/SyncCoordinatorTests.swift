import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawSession

@MainActor
private final class DeterministicSyncExecutor: SyncExecuting {
    struct ResyncRecord: Equatable {
        let domains: Set<HCSyncDomain>
        let visibleSessionKeys: Set<String>
        let resumeID: UUID
    }

    var isSignedIn = true
    var socketState: HCReconnectSocketState = .connected
    var liveBootstrapPending = false
    var visibleSessionKeys: Set<String> = []

    private(set) var bootstrapCount = 0
    private(set) var socketResumeCount = 0
    private(set) var suspendCount = 0
    private(set) var resumeCount = 0
    private(set) var cancelledResyncCount = 0
    private(set) var resyncRecords: [ResyncRecord] = []

    var parkResync = false
    private var parkedContinuations: [CheckedContinuation<Void, Error>] = []

    func completeBootstrap() async {
        bootstrapCount += 1
    }

    func resumeSocket() async {
        socketResumeCount += 1
    }

    func resync(domains: Set<HCSyncDomain>, visibleSessionKeys: Set<String>, resumeID: UUID) async {
        resyncRecords.append(ResyncRecord(domains: domains, visibleSessionKeys: visibleSessionKeys, resumeID: resumeID))
        guard parkResync else { return }
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled {
                        cont.resume(throwing: CancellationError())
                    } else {
                        parkedContinuations.append(cont)
                    }
                }
            } onCancel: { [weak self] in
                Task { @MainActor in
                    self?.cancelParkedContinuations()
                }
            }
        } catch {
            cancelledResyncCount += 1
        }
    }

    func releaseParkedResyncs() {
        let pending = parkedContinuations
        parkedContinuations.removeAll()
        for cont in pending {
            cont.resume(returning: ())
        }
    }

    private func cancelParkedContinuations() {
        let pending = parkedContinuations
        parkedContinuations.removeAll()
        for cont in pending {
            cont.resume(throwing: CancellationError())
        }
    }

    func didSuspend() { suspendCount += 1 }
    func didResume() { resumeCount += 1 }
}

private final class SyncTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_700_000_000)

    var now: Date { lock.withLock { value } }

    func advance(_ seconds: TimeInterval) {
        lock.withLock { value = value.addingTimeInterval(seconds) }
    }
}

private final class SyncSleepGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [CheckedContinuation<Void, Error>] = []

    func wait() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.withLock {
                    if Task.isCancelled {
                        cont.resume(throwing: CancellationError())
                    } else {
                        continuations.append(cont)
                    }
                }
            }
        } onCancel: {
            self.cancelAll()
        }
    }

    func releaseAll() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            let copy = continuations
            continuations.removeAll()
            return copy
        }
        for c in pending { c.resume(returning: ()) }
    }

    func cancelAll() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            let copy = continuations
            continuations.removeAll()
            return copy
        }
        for c in pending { c.resume(throwing: CancellationError()) }
    }
}

@Suite("SyncCoordinator State Machine (#80)")
@MainActor
struct SyncCoordinatorTests {
    private func settle(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() {
            await Task.yield()
        }
    }

    @Test("State transitions live -> suspended -> resuming -> syncing -> live with resumeID and S6 directory domains")
    func fullForegroundStateMachineLifecycle() async throws {
        let clock = SyncTestClock()
        let sleepGate = SyncSleepGate()
        let executor = DeterministicSyncExecutor()
        executor.parkResync = true

        let coordinator = SyncCoordinator(
            executor: executor,
            clock: { clock.now },
            sleep: { _ in try await sleepGate.wait() }
        )

        #expect(coordinator.phase == .live)
        #expect(coordinator.resumeID == nil)

        // 1. Suspend
        coordinator.handleAppPhaseTransition(.suspended, visibleSessionKeys: [])
        #expect(coordinator.phase == .suspended)
        #expect(coordinator.wasSuspended)
        #expect(coordinator.resumeID == nil)
        #expect(executor.suspendCount == 1)

        // 2. Resume -> resuming with new resumeID
        let visible: Set<String> = ["web:w1#agent:s1", "web:w2#agent:s2"]
        coordinator.handleAppPhaseTransition(.resumed, visibleSessionKeys: visible)
        let firstResumeID = try #require(coordinator.resumeID)
        #expect(coordinator.phase == .resuming)
        #expect(executor.resumeCount == 1)
        await settle { executor.socketResumeCount == 1 }
        #expect(executor.socketResumeCount == 1)

        // 3. Socket reconnects with cursor -> awaiting ack (still resuming)
        coordinator.handle(.socketConnected(resuming: true), visibleSessionKeys: visible)
        #expect(coordinator.awaitingResumeAck)
        #expect(coordinator.phase == .resuming)

        // 4. Ack reports gap -> transitions to .syncing with all domains including workspaces & sessions (S6)
        let resyncTask = try #require(coordinator.handle(.socketResumed(gap: true), visibleSessionKeys: visible))
        #expect(coordinator.phase == .syncing)
        #expect(coordinator.resyncCount == 1)
        await settle { executor.resyncRecords.count == 1 }
        let record = try #require(executor.resyncRecords.first)
        #expect(record.visibleSessionKeys == visible)
        #expect(record.resumeID == firstResumeID)
        #expect(record.domains.contains(.workspaces))
        #expect(record.domains.contains(.sessions))
        #expect(record.domains.contains(.messages))
        #expect(record.domains.contains(.inbox))

        // 5. Resync finishes -> returns to .live
        executor.releaseParkedResyncs()
        await resyncTask.value
        #expect(coordinator.phase == .live)
        #expect(!coordinator.isResyncInFlight)
        await coordinator.stop()
    }

    @Test("Resumed ack with gap:false returns directly to live with 0 resyncs; App Lock unlock is a no-op")
    func cleanAckReturnsToLiveAndUnlockDoesNothing() async throws {
        let clock = SyncTestClock()
        let sleepGate = SyncSleepGate()
        let executor = DeterministicSyncExecutor()
        let coordinator = SyncCoordinator(
            executor: executor,
            clock: { clock.now },
            sleep: { _ in try await sleepGate.wait() }
        )

        coordinator.handleAppPhaseTransition(.suspended, visibleSessionKeys: [])
        coordinator.handleAppPhaseTransition(.resumed, visibleSessionKeys: ["web:w1#agent:s1"])
        coordinator.handle(.socketConnected(resuming: true))
        #expect(coordinator.phase == .resuming)
        #expect(coordinator.awaitingResumeAck)

        coordinator.handle(.socketResumed(gap: false))
        #expect(!coordinator.awaitingResumeAck)
        #expect(coordinator.phase == .live)
        #expect(coordinator.resyncCount == 0)
        #expect(executor.resyncRecords.isEmpty)

        // Unlock trigger never triggers REST or changes phase.
        #expect(coordinator.handle(.unlock) == nil)
        #expect(coordinator.phase == .live)
        #expect(coordinator.resyncCount == 0)
        await coordinator.stop()
    }

    @Test("Rapid foreground/background jitter cancels in-flight sync and issues a fresh resumeID")
    func rapidJitterCancelsInFlightAndRotatesResumeID() async throws {
        let clock = SyncTestClock()
        let sleepGate = SyncSleepGate()
        let executor = DeterministicSyncExecutor()
        executor.parkResync = true

        let coordinator = SyncCoordinator(
            executor: executor,
            clock: { clock.now },
            sleep: { _ in try await sleepGate.wait() }
        )

        // Trip 1 starts syncing
        coordinator.handleAppPhaseTransition(.suspended, visibleSessionKeys: [])
        coordinator.handleAppPhaseTransition(.resumed, visibleSessionKeys: ["web:w1#agent:s1"])
        let id1 = try #require(coordinator.resumeID)
        let firstTask = try #require(coordinator.handle(.socketConnected(resuming: false), visibleSessionKeys: ["web:w1#agent:s1"]))
        #expect(coordinator.phase == .syncing)
        await settle { executor.resyncRecords.count == 1 }

        // User immediately backgrounds again -> cancels in-flight sync and clears resumeID.
        coordinator.handleAppPhaseTransition(.suspended, visibleSessionKeys: [])
        await firstTask.value
        #expect(coordinator.phase == .suspended)
        #expect(coordinator.resumeID == nil)
        #expect(executor.cancelledResyncCount == 1)

        // Trip 2 returns with a brand-new resumeID and completes cleanly.
        executor.parkResync = false
        coordinator.handleAppPhaseTransition(.resumed, visibleSessionKeys: ["web:w1#agent:s2"])
        let id2 = try #require(coordinator.resumeID)
        #expect(id2 != id1)
        let secondTask = try #require(coordinator.handle(.socketConnected(resuming: false), visibleSessionKeys: ["web:w1#agent:s2"]))
        await secondTask.value
        #expect(coordinator.phase == .live)
        #expect(executor.resyncRecords.count == 2)
        #expect(executor.resyncRecords[1].resumeID == id2)
        #expect(executor.resyncRecords[1].visibleSessionKeys == ["web:w1#agent:s2"])
        await coordinator.stop()
    }

    @Test("Multi-window SceneRegistry folds phases and passes visible session union to SyncCoordinator")
    func sceneRegistryMultiWindowUnionDrivesSyncCoordinator() async throws {
        let clock = SyncTestClock()
        let registry = SceneRegistry(now: { clock.now })
        let executor = DeterministicSyncExecutor()
        executor.socketState = .unavailable
        let coordinator = SyncCoordinator(
            executor: executor,
            clock: { clock.now },
            sleep: { _ in }
        )
        registry.onPhaseTransition = { transition in
            coordinator.handleAppPhaseTransition(transition, visibleSessionKeys: registry.visibleSessionKeys)
        }

        let sceneA = SceneID()
        let sceneB = SceneID()
        registry.updateVisibleSession(scene: sceneA, sessionKey: "web:w1#agent:s1")
        registry.updateVisibleSession(scene: sceneB, sessionKey: "web:w2#agent:s2")
        registry.updatePhase(scene: sceneA, phase: .active)
        registry.updatePhase(scene: sceneB, phase: .active)

        // One window backgrounding does not suspend.
        registry.updatePhase(scene: sceneA, phase: .background)
        #expect(coordinator.phase == .live)
        #expect(executor.resyncRecords.isEmpty)

        // Both windows background -> suspended.
        registry.updatePhase(scene: sceneB, phase: .background)
        #expect(coordinator.phase == .suspended)

        // Scene A returns active -> resync runs once for visible session(s).
        clock.advance(5)
        registry.updatePhase(scene: sceneA, phase: .active)
        await coordinator.activeResyncTask?.value
        #expect(coordinator.phase == .live)
        #expect(coordinator.resyncCount == 1)
        #expect(executor.resyncRecords.count == 1)
        #expect(executor.resyncRecords[0].visibleSessionKeys == ["web:w1#agent:s1"])
        await coordinator.stop()
    }

    @Test("Foreground with a connected socket probes liveness without reconnecting and runs one silent catch-up resync")
    func foregroundWithConnectedSocketProbesWithoutReconnecting() async {
        @MainActor
        final class ProbeTrackingExecutor: SyncExecuting {
            var isSignedIn = true
            var socketState: HCReconnectSocketState = .connected
            var liveBootstrapPending = false
            var visibleSessionKeys: Set<String> = ["web:w1#agent:s1"]
            private(set) var probeCount = 0
            private(set) var resumeCount = 0
            private(set) var resyncCount = 0
            func completeBootstrap() async {}
            func probeSocket() async -> Bool { probeCount += 1; return true }
            func resumeSocket() async { resumeCount += 1 }
            func resync(domains: Set<HCSyncDomain>, visibleSessionKeys: Set<String>, resumeID: UUID) async { resyncCount += 1 }
            func didSuspend() {}
            func didResume() {}
        }

        let executor = ProbeTrackingExecutor()
        let coordinator = SyncCoordinator(executor: executor, sleep: { _ in })

        coordinator.handleAppPhaseTransition(.suspended, visibleSessionKeys: [])
        #expect(coordinator.phase == .suspended)

        coordinator.handleAppPhaseTransition(.resumed, visibleSessionKeys: ["web:w1#agent:s1"])
        await settle { executor.probeCount == 1 && executor.resyncCount == 1 && coordinator.phase == .live }

        #expect(executor.probeCount == 1)
        #expect(executor.resumeCount == 0)
        #expect(executor.resyncCount == 1)
        #expect(coordinator.phase == .live)
        #expect(coordinator.resyncCount == 1)
        await coordinator.stop()
    }
}
