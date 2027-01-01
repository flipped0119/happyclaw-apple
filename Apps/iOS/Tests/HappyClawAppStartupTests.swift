#if canImport(UIKit)
import Foundation
import Testing
@testable import HappyClaw

private final class AtomicStartupCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    private var _ranOnMainThread: [Bool] = []

    var count: Int { lock.withLock { _count } }
    var ranOnMainThread: [Bool] { lock.withLock { _ranOnMainThread } }

    func record(isMainThread: Bool) {
        lock.withLock {
            _count += 1
            _ranOnMainThread.append(isMainThread)
        }
    }
}

@MainActor
private final class ManualFrameGate {
    private var waitEnteredContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var didEnterWait = false
    private var isReleased = false

    func waitForFirstFrame() async {
        didEnterWait = true
        waitEnteredContinuation?.resume()
        waitEnteredContinuation = nil
        if isReleased { return }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitUntilEntered() async {
        if didEnterWait { return }
        await withCheckedContinuation { continuation in
            waitEnteredContinuation = continuation
        }
    }

    func release() {
        isReleased = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

@Suite("HappyClawApp deferred cold-start shortcuts refresh")
@MainActor
struct HappyClawAppStartupTests {
    @Test("Deferred shortcuts refresh stays blocked until the first-frame handoff completes and runs once off main")
    func deferredShortcutsRefreshRunsOnceOffMain() async {
        let startup = HappyClawAppDeferredStartup()
        let counter = AtomicStartupCounter()
        let gate = ManualFrameGate()

        let first = Task { @MainActor in
            await startup.runAppShortcutsRefreshIfNeeded(
                waitForFirstFrame: { await gate.waitForFirstFrame() },
                refresh: { counter.record(isMainThread: Thread.isMainThread) }
            )
        }

        await gate.waitUntilEntered()
        // Refresh must remain blocked until the first-frame handoff finishes.
        #expect(counter.count == 0)

        gate.release()
        await first.value

        // Subsequent calls do not repeat the completed refresh.
        await startup.runAppShortcutsRefreshIfNeeded(
            waitForFirstFrame: {},
            refresh: { counter.record(isMainThread: Thread.isMainThread) }
        )

        #expect(counter.count == 1)
        #expect(counter.ranOnMainThread == [false])
    }

    @Test("Overlapping scene callers share one app-scoped refresh even when the first scene cancels mid-handoff")
    func deferredShortcutsRefreshSurvivesOverlappingSceneCancellation() async {
        let startup = HappyClawAppDeferredStartup()
        let counter = AtomicStartupCounter()
        let gate = ManualFrameGate()

        let scene1 = Task { @MainActor in
            await startup.runAppShortcutsRefreshIfNeeded(
                waitForFirstFrame: { await gate.waitForFirstFrame() },
                refresh: { counter.record(isMainThread: Thread.isMainThread) }
            )
        }
        await gate.waitUntilEntered()

        let scene2 = Task { @MainActor in
            await startup.runAppShortcutsRefreshIfNeeded(
                waitForFirstFrame: { await gate.waitForFirstFrame() },
                refresh: { counter.record(isMainThread: Thread.isMainThread) }
            )
        }
        await Task.yield()

        // Scene 1 closes/cancels before first-frame commit completes; Scene 2 survives.
        scene1.cancel()
        await scene1.value
        #expect(counter.count == 0)

        // First-frame handoff completes: the app-scoped refresh still runs once for surviving Scene 2.
        gate.release()
        await scene2.value
        #expect(counter.count == 1)
        #expect(counter.ranOnMainThread == [false])

        // Later Scene 3 sees the recorded completion and does not repeat indexing.
        await startup.runAppShortcutsRefreshIfNeeded(
            waitForFirstFrame: {},
            refresh: { counter.record(isMainThread: Thread.isMainThread) }
        )
        #expect(counter.count == 1)
    }

    @Test("Pre-cancelled caller does not start refresh and allows a subsequent live caller to succeed")
    func deferredShortcutsRefreshCancellationAllowsRetry() async {
        let startup = HappyClawAppDeferredStartup()
        let counter = AtomicStartupCounter()

        let cancelledTask = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await startup.runAppShortcutsRefreshIfNeeded(
                waitForFirstFrame: {},
                refresh: { counter.record(isMainThread: Thread.isMainThread) }
            )
        }
        await cancelledTask.value
        #expect(counter.count == 0)

        await startup.runAppShortcutsRefreshIfNeeded(
            waitForFirstFrame: {},
            refresh: { counter.record(isMainThread: Thread.isMainThread) }
        )
        #expect(counter.count == 1)
    }

    @Test("Production waitForFirstFrameCommit defers past the current turn, completes on a real frame tick, and supports cancellation")
    func productionFirstFrameCommitHandoffDefersAndCancelsCleanly() async {
        var didComplete = false
        let waiter = Task { @MainActor in
            await HappyClawAppDeferredStartup.waitForFirstFrameCommit()
            didComplete = true
        }
        // Must not complete synchronously before the RunLoop + display frame tick advances.
        #expect(!didComplete)
        await waiter.value
        #expect(didComplete)

        // Cancelling mid-wait must unwind promptly without leaking or double-resuming.
        let cancelledWaiter = Task { @MainActor in
            await HappyClawAppDeferredStartup.waitForFirstFrameCommit()
        }
        cancelledWaiter.cancel()
        await cancelledWaiter.value
    }
}
#endif
