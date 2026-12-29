import Foundation
import HappyClawKit
import os
import Testing
@testable import HappyClawFeatureSupport

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct AppLockGracePeriodTests {
    private final class Timer: Sendable {
        let instant = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let waits = AsyncStream<Wait>.makeStream()

        struct Wait: Sendable {
            let duration: Duration
            let wake: CheckedContinuation<Void, Never>
        }

        func advance(_ seconds: Int) {
            instant.withLock { $0 = $0.advanced(by: .seconds(seconds)) }
        }

        func next() async throws -> Wait {
            var iterator = waits.stream.makeAsyncIterator()
            let next = await iterator.next()
            return try #require(next)
        }

        func wait(_ duration: Duration) async {
            // Deliberately ignore cancellation to exercise late completion.
            await withCheckedContinuation { continuation in
                _ = waits.continuation.yield(Wait(duration: duration, wake: continuation))
            }
        }
    }

    private func makeLock(_ timer: Timer, delay: AppLockCoordinator.LockDelay = .oneMinute)
        async throws -> (AppLockCoordinator, UserDefaultsBackedAppLockStore) {
        let defaults = try #require(TestDefaults.suite(named: "grace-\(UUID())"))
        let storage = UserDefaultsBackedAppLockStore(defaults: defaults)
        let lock = AppLockCoordinator(
            userDefaults: defaults, lockStateStore: storage, authenticator: { _ in .succeeded },
            now: { timer.instant.withLock { $0 } }, graceWait: { await timer.wait($0) }
        )
        try #require(await lock.setEnabled(true))
        try #require(await lock.setLockDelay(delay))
        return (lock, storage)
    }

    @Test(arguments: [true, false])
    func lastWindowLeavesBeforeQueuedPromptRuns(disconnect: Bool) async throws {
        let defaults = try #require(TestDefaults.suite(named: "queued-prompt-\(UUID())"))
        let storage = UserDefaultsBackedAppLockStore(defaults: defaults)
        try storage.save(HCAppLockState(enabled: true, delaySeconds: 60))
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let lock = AppLockCoordinator(userDefaults: defaults, lockStateStore: storage, authenticator: { _ in
            calls.withLock { $0 += 1 }
            return .succeeded
        })
        let scene = UUID()
        lock.sceneDidChangePhase(scene, to: .active)
        lock.requestAutoUnlock()
        let queued = try #require(lock.autoUnlockTask)
        if disconnect { lock.sceneDidDisconnect(scene) }
        else { lock.sceneDidChangePhase(scene, to: .background) }
        await queued.value
        #expect(queued.isCancelled)
        #expect(calls.withLock { $0 } == 0)
        #expect(lock.isLocked)
        #expect(lock.autoPromptPending)
        #expect(lock.refreshForExternalEntry())
        lock.requestAutoUnlock()
        #expect(lock.autoUnlockTask == nil)

        lock.sceneDidChangePhase(scene, to: .active)
        lock.requestAutoUnlock()
        let inactive = try #require(lock.autoUnlockTask)
        lock.sceneDidChangePhase(scene, to: .inactive)
        await inactive.value
        #expect(calls.withLock { $0 } == 0)
        #expect(lock.autoPromptPending)
        lock.sceneDidChangePhase(scene, to: .active)
        lock.requestAutoUnlock()
        let retry = try #require(lock.autoUnlockTask)
        await retry.value
        #expect(calls.withLock { $0 } == 1)
        #expect(!lock.isLocked)
    }

    enum Departure: CaseIterable, Sendable { case disconnect, background, backgroundThenInactive }

    @Test(arguments: Departure.allCases, [0, 20, 61])
    func lastWindowLeavesDuringAuthentication(departure: Departure, elapsed: Int) async throws {
        let timer = Timer()
        let defaults = try #require(TestDefaults.suite(named: "late-auth-\(UUID())"))
        let storage = UserDefaultsBackedAppLockStore(defaults: defaults)
        let delay = elapsed == 0 ? 0 : 60
        try storage.save(HCAppLockState(enabled: true, delaySeconds: delay))
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let lock = AppLockCoordinator(
            userDefaults: defaults, lockStateStore: storage,
            authenticator: { _ in
                started.continuation.finish()
                for await _ in release.stream { break }
                return .succeeded
            },
            now: { timer.instant.withLock { $0 } }, graceWait: { await timer.wait($0) }
        )
        let scene = UUID()
        lock.sceneDidChangePhase(scene, to: .active)
        var unlocks = 0
        lock.addUnlockObserver { unlocks += 1 }
        let attempt = Task { await lock.autoUnlockIfPending() }
        for await _ in started.stream { break }
        #expect(lock.isUnlocking)
        switch departure {
        case .disconnect: lock.sceneDidDisconnect(scene)
        case .background: lock.sceneDidChangePhase(scene, to: .background)
        case .backgroundThenInactive:
            lock.sceneDidChangePhase(scene, to: .background)
            lock.sceneDidChangePhase(scene, to: .inactive)
        }
        timer.advance(elapsed)
        release.continuation.finish()
        await attempt.value

        if elapsed >= delay {
            #expect(lock.isLocked)
            #expect(lock.autoPromptPending)
            #expect(lock.lastAuthenticatedContext == nil)
            #expect(unlocks == 0)
            #expect(storage.load() == HCAppLockState(enabled: true, delaySeconds: delay))
            #expect(lock.graceTask == nil)
        } else {
            #expect(unlocks == 1)
            #expect(!lock.refreshForExternalEntry())
            let task = try #require(lock.graceTask)
            let wait = try await timer.next()
            #expect(wait.duration == .seconds(40))
            timer.advance(40)
            wait.wake.resume()
            await task.value
            #expect(lock.isLocked)
            #expect(storage.load() == HCAppLockState(enabled: true, delaySeconds: 60))
        }
    }

    @Test func missingPolicyOnTimerWakePublishesOneLockTransition() async throws {
        let timer = Timer()
        let (lock, storage) = try await makeLock(timer)
        let scene = UUID()
        lock.sceneDidChangePhase(scene, to: .active)
        lock.sceneDidChangePhase(scene, to: .background)
        let task = try #require(lock.graceTask)
        let wait = try await timer.next()
        var transitions: [AppLockStateTransition.Kind] = []
        var snapshots: [Bool] = []
        lock.addSecurityBridgeObserver(onPersistSecurity: { _, transition in
            transitions.append(transition.kind)
            return []
        }, onStateDidChange: { snapshots.append($0.isLocked) })
        storage.clear()
        timer.advance(60)
        wait.wake.resume()
        await task.value
        #expect(lock.isLocked)
        #expect(lock.graceTask == nil)
        #expect(storage.load() == HCAppLockState(enabled: true, delaySeconds: 60))
        #expect(transitions == [.lock])
        #expect(snapshots == [true])
    }

    @Test func newlyEnabledPolicyPublishesLockOnlyOnTransition() throws {
        let defaults = try #require(TestDefaults.suite(named: "enable-reconcile-\(UUID())"))
        let storage = UserDefaultsBackedAppLockStore(defaults: defaults)
        let lock = AppLockCoordinator(userDefaults: defaults, lockStateStore: storage)
        var transitions: [AppLockStateTransition.Kind] = []
        var snapshots: [Bool] = []
        lock.addSecurityBridgeObserver(onPersistSecurity: { _, transition in
            transitions.append(transition.kind)
            return []
        }, onStateDidChange: { snapshots.append($0.isLocked) })
        try storage.save(HCAppLockState(enabled: true))
        lock.reconcilePersistedState()
        lock.reconcilePersistedState()
        #expect(transitions == [.lock])
        #expect(snapshots == [true])
    }

    @Test(arguments: [true, false])
    func timerReconcilesShorterStoredDelayBeforeWriting(waitFails: Bool) async throws {
        let timer = Timer()
        let defaults = try #require(TestDefaults.suite(named: "timer-policy-\(UUID())"))
        let storage = UserDefaultsBackedAppLockStore(defaults: defaults)
        let lock = AppLockCoordinator(
            userDefaults: defaults, lockStateStore: storage, authenticator: { _ in .succeeded },
            now: { timer.instant.withLock { $0 } }, graceWait: { duration in
                await timer.wait(duration)
                if waitFails { throw URLError(.timedOut) }
            }
        )
        try #require(await lock.setEnabled(true))
        try #require(await lock.setLockDelay(.fiveMinutes))
        let scene = UUID()
        lock.sceneDidChangePhase(scene, to: .active)
        lock.sceneDidChangePhase(scene, to: .background)
        let task = try #require(lock.graceTask)
        let wait = try await timer.next()
        #expect(wait.duration == .seconds(300))
        try storage.save(HCAppLockState(enabled: true, delaySeconds: 60, lastActiveAt: Date()))
        timer.advance(300)
        wait.wake.resume()
        await task.value
        #expect(lock.isLocked)
        #expect(lock.lockDelay == .oneMinute)
        #expect(storage.load() == HCAppLockState(enabled: true, delaySeconds: 60))
    }

    @Test(arguments: [true, false])
    func expiresWithoutForeground(disconnect: Bool) async throws {
        let timer = Timer()
        let (lock, storage) = try await makeLock(timer, delay: disconnect ? .oneMinute : .fiveMinutes)
        let scene = UUID()
        lock.sceneDidChangePhase(scene, to: .active)
        if disconnect { lock.sceneDidDisconnect(scene) }
        else { lock.sceneDidChangePhase(scene, to: .background) }
        #expect(!lock.isLocked)
        #expect(storage.load()?.lastActiveAt != nil)
        var transitions: [AppLockStateTransition.Kind] = []
        var snapshots: [Bool] = []
        lock.addSecurityBridgeObserver(onPersistSecurity: { _, transition in
            transitions.append(transition.kind)
            return []
        }, onStateDidChange: { snapshots.append($0.isLocked) })

        let task = try #require(lock.graceTask)
        let wait = try await timer.next()
        let seconds = disconnect ? 60 : 300
        #expect(wait.duration == .seconds(seconds))
        timer.advance(seconds)
        wait.wake.resume()
        await task.value
        #expect(lock.isLocked)
        #expect(transitions == [.lock])
        #expect(snapshots == [true])
        #expect(storage.load() == HCAppLockState(enabled: true, delaySeconds: seconds))
        #expect(lock.graceTask == nil)
        #expect(lock.backgroundedAt == nil)
    }

    @Test func returningAndLeavingAgainRejectsStaleWakeAndRearmsEarlyWake() async throws {
        let timer = Timer()
        let (lock, _) = try await makeLock(timer)
        let scene = UUID()
        lock.sceneDidChangePhase(scene, to: .active)
        lock.sceneDidChangePhase(scene, to: .background)
        let old = try #require(lock.graceTask)
        let stale = try await timer.next()
        timer.advance(50)
        lock.sceneDidChangePhase(scene, to: .active)
        #expect(old.isCancelled)
        #expect(lock.graceTask == nil)
        lock.sceneDidChangePhase(scene, to: .background)
        let current = try #require(lock.graceTask)
        let early = try await timer.next()
        timer.advance(15)
        stale.wake.resume()
        await old.value
        #expect(!lock.isLocked)
        #expect(lock.graceTask == current)
        early.wake.resume()
        await current.value
        let finalTask = try #require(lock.graceTask)
        let finalWait = try await timer.next()
        #expect(finalWait.duration == .seconds(45))
        timer.advance(45)
        finalWait.wake.resume()
        await finalTask.value
        #expect(lock.isLocked)
    }

    @Test func lengtheningKeepsOriginalDepartureAndForegroundCancels() async throws {
        let timer = Timer()
        let (lock, _) = try await makeLock(timer)
        let scene = UUID()
        lock.sceneDidChangePhase(scene, to: .active)
        lock.sceneDidChangePhase(scene, to: .background)
        let first = try #require(lock.graceTask)
        let original = try await timer.next()
        timer.advance(30)
        try #require(await lock.setLockDelay(.fiveMinutes))
        let replacement = try #require(lock.graceTask)
        let extended = try await timer.next()
        #expect(extended.duration == .seconds(270))
        timer.advance(30)
        original.wake.resume()
        await first.value
        #expect(!lock.isLocked)
        lock.sceneDidChangePhase(scene, to: .active)
        timer.advance(300)
        extended.wake.resume()
        await replacement.value
        #expect(replacement.isCancelled)
        #expect(!lock.refreshForExternalEntry())
    }

    @Test func pendingTimerDoesNotRetainCoordinator() async throws {
        let timer = Timer()
        var owner: AppLockCoordinator? = try await makeLock(timer).0
        weak var weakLock = owner
        let scene = UUID()
        owner?.sceneDidChangePhase(scene, to: .active)
        owner?.sceneDidDisconnect(scene)
        let task = try #require(owner?.graceTask)
        let wait = try await timer.next()
        owner = nil
        #expect(weakLock == nil)
        #expect(task.isCancelled)
        wait.wake.resume()
        await task.value
    }

    @Test(arguments: [true, false], [20, 65])
    func shortenedDelayUsesOriginalDeparture(reconcile: Bool, elapsed: Int) async throws {
        let timer = Timer()
        let (lock, storage) = try await makeLock(timer, delay: .fiveMinutes)
        let scene = UUID()
        lock.sceneDidChangePhase(scene, to: .active)
        lock.sceneDidDisconnect(scene)
        let old = try #require(lock.graceTask)
        let original = try await timer.next()
        timer.advance(elapsed)
        if reconcile {
            try storage.save(HCAppLockState(enabled: true, delaySeconds: 60, lastActiveAt: Date()))
            lock.reconcilePersistedState()
        } else {
            try #require(await lock.setLockDelay(.oneMinute))
        }
        #expect(old.isCancelled)
        original.wake.resume()
        await old.value
        if elapsed < 60 {
            #expect(!lock.isLocked)
            let task = try #require(lock.graceTask)
            let wait = try await timer.next()
            #expect(wait.duration == .seconds(60 - elapsed))
            timer.advance(60 - elapsed)
            wait.wake.resume()
            await task.value
        }
        #expect(lock.isLocked)
        #expect(storage.load() == HCAppLockState(enabled: true, delaySeconds: 60))
    }

    @Test(arguments: [true, false])
    func disableOrManualLockAndUnlockClearsDeadline(disable: Bool) async throws {
        let timer = Timer()
        let (lock, _) = try await makeLock(timer)
        let scene = UUID()
        lock.sceneDidChangePhase(scene, to: .active)
        lock.sceneDidDisconnect(scene)
        let task = try #require(lock.graceTask)
        let wait = try await timer.next()
        if disable {
            try #require(await lock.setEnabled(false))
        } else {
            lock.lockIfEnabled()
            await lock.unlock()
        }
        #expect(task.isCancelled)
        #expect(lock.graceGeneration == nil)
        timer.advance(90)
        wait.wake.resume()
        await task.value
        #expect(!lock.isLocked)
        #expect(!lock.refreshForExternalEntry())
    }
}
