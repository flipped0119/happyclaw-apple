import Foundation
import HappyClawCore
@testable import HappyClawFeatureSupport
import HappyClawKit
import os
import SwiftUI
import Testing

private final class EnableGate: Sendable {
    let entered = AsyncStream<Void>.makeStream()
    let release = AsyncStream<AppLockCoordinator.AuthOutcome>.makeStream()
}

private final class FakeGraceClock: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
    private let wallLock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
    let waitRequested = AsyncStream<(Duration, CheckedContinuation<Void, Never>)>.makeStream()

    var now: ContinuousClock.Instant { lock.withLock { $0 } }
    var wallNow: Date { wallLock.withLock { $0 } }

    func advance(_ seconds: Int) {
        lock.withLock { $0 = $0.advanced(by: .seconds(seconds)) }
        wallLock.withLock { $0 = $0.addingTimeInterval(TimeInterval(seconds)) }
    }
}

@Suite("AppLock enable background race & APNs accountHash regressions (FLP-489)")
@MainActor
struct AppLockEnableBackgroundTests {
    @Test("D4-07: backgrounding while enabling immediate AppLock locks immediately and prevents bypass")
    func enablingImmediateLockWhileBackgroundedLocksImmediatelyAndPreventsBypass() async throws {
        let suite = "applock-enable-bg-imm-\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = UserDefaultsBackedAppLockStore(defaults: defaults)
        let gate = EnableGate()

        let lock = AppLockCoordinator(
            userDefaults: defaults,
            lockStateStore: storage,
            authenticator: { _ in
                gate.entered.continuation.yield(())
                for await outcome in gate.release.stream { return outcome }
                return .failed
            }
        )

        let scene = UUID()
        lock.sceneDidChangePhase(scene, to: .active)

        let enableTask = Task { await lock.updateEnabled(true) }
        var enteredIter = gate.entered.stream.makeAsyncIterator()
        _ = await enteredIter.next()

        // User backgrounds the app while Face ID / passcode prompt is in flight.
        lock.sceneDidChangePhase(scene, to: .background)
        #expect(!lock.isEnabled)
        #expect(!lock.isLocked)

        // Biometric evaluation finishes while app is in background.
        gate.release.continuation.yield(.succeeded)
        let result = await enableTask.value

        #expect(result == .persisted)
        #expect(lock.isEnabled)
        #expect(lock.isLocked)
        #expect(lock.autoPromptPending)
        #expect(lock.lastAuthenticatedContext == nil)
        #expect(storage.load()?.enabled == true)
        #expect(storage.load()?.lastActiveAt == nil)

        // Returning to foreground must remain locked (no bypass!).
        lock.sceneDidChangePhase(scene, to: .active)
        #expect(lock.isLocked)
    }

    @Test("D4-07: backgrounding while enabling delayed AppLock anchors grace period to departure")
    func enablingDelayedLockWhileBackgroundedAnchorsGracePeriodToDeparture() async throws {
        let suite = "applock-enable-bg-delay-\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = UserDefaultsBackedAppLockStore(defaults: defaults)
        let gate = EnableGate()
        let clock = FakeGraceClock()

        let lock = AppLockCoordinator(
            userDefaults: defaults,
            lockStateStore: storage,
            authenticator: { _ in
                gate.entered.continuation.yield(())
                for await outcome in gate.release.stream { return outcome }
                return .failed
            },
            now: { clock.now },
            graceWait: { duration in
                await withCheckedContinuation { cont in
                    clock.waitRequested.continuation.yield((duration, cont))
                }
            },
            wallNow: { clock.wallNow }
        )

        #expect(await lock.setLockDelay(.oneMinute))
        let scene = UUID()
        lock.sceneDidChangePhase(scene, to: .active)

        let enableTask = Task { await lock.updateEnabled(true) }
        var enteredIter = gate.entered.stream.makeAsyncIterator()
        _ = await enteredIter.next()

        let departureWall = clock.wallNow
        lock.sceneDidChangePhase(scene, to: .background)
        clock.advance(10)

        // Auth finishes 10s after entering background (within 60s delay): grace anchored to departure.
        gate.release.continuation.yield(.succeeded)
        let result = await enableTask.value

        #expect(result == .persisted)
        #expect(lock.isEnabled)
        #expect(!lock.isLocked)
        #expect(lock.backgroundedAt != nil)
        #expect(storage.load()?.lastActiveAt == departureWall)

        // Advance another 55s (total 65s since departure > 60s): returning to foreground MUST lock.
        clock.advance(55)
        lock.sceneDidChangePhase(scene, to: .active)
        #expect(lock.isLocked)
    }

    @Test("D4-08: parseDeepLinkTarget extracts lowercased accountHash from camelCase and snake_case")
    func parseDeepLinkTargetPreservesLowercasedAccountHash() {
        let camel = APNsPushCenter.parseDeepLinkTarget(from: [
            "workspaceJid": "web:w1",
            "sessionId": "s1",
            "accountHash": "AbCdEf0123",
        ])
        #expect(camel == PushDeepLinkTarget(workspaceJid: "web:w1", sessionId: "s1", workItemId: nil, accountHash: "abcdef0123"))

        let snake = APNsPushCenter.parseDeepLinkTarget(from: [
            "chat_jid": "web:w2",
            "agent_id": "s2",
            "account_hash": "99FFAA",
        ])
        #expect(snake == PushDeepLinkTarget(workspaceJid: "web:w2", sessionId: "s2", workItemId: nil, accountHash: "99ffaa"))

        let legacy = APNsPushCenter.parseDeepLinkTarget(from: [
            "workspaceJid": "web:w3",
            "sessionId": "s3",
        ])
        #expect(legacy == PushDeepLinkTarget(workspaceJid: "web:w3", sessionId: "s3", workItemId: nil, accountHash: nil))
    }
}
