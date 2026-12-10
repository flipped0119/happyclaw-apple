import Foundation
import HappyClawSession
import Testing

private actor CancellationProbe {
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var hasStarted = false
    private(set) var didObserveCancellation = false

    func markStarted() {
        hasStarted = true
        startedContinuation?.resume()
        startedContinuation = nil
    }

    func waitUntilStarted() async {
        if hasStarted { return }
        await withCheckedContinuation { startedContinuation = $0 }
    }

    func markCancelled() {
        didObserveCancellation = true
    }
}

@Suite("AccountTaskScope & OffMainWork (#82)", .timeLimit(.minutes(1)))
@MainActor
struct AccountTaskScopeTests {
    @Test("cancelAllAndWait cancels all tracked tasks and brings activeTaskCount to zero")
    func cancelAllAndWaitDrainsActiveTasks() async {
        let scope = AccountTaskScope()
        let probeA = CancellationProbe()
        let probeB = CancellationProbe()

        scope.spawn {
            await probeA.markStarted()
            await withTaskCancellationHandler {
                let stream = AsyncStream<Void> { _ in }
                for await _ in stream {}
            } onCancel: {
                Task { await probeA.markCancelled() }
            }
        }

        scope.spawnKeyed("sync") {
            await probeB.markStarted()
            await withTaskCancellationHandler {
                let stream = AsyncStream<Void> { _ in }
                for await _ in stream {}
            } onCancel: {
                Task { await probeB.markCancelled() }
            }
        }

        await probeA.waitUntilStarted()
        await probeB.waitUntilStarted()
        #expect(scope.activeTaskCount == 2)
        #expect(!scope.isClosed)

        await scope.cancelAllAndWait()

        #expect(scope.isClosed)
        #expect(scope.activeTaskCount == 0)
        #expect(!scope.isActive)
        // Idempotent second call completes immediately with zero active tasks.
        await scope.cancelAllAndWait()
        #expect(scope.activeTaskCount == 0)
    }

    @Test("Spawning after close is rejected immediately and never executes")
    func spawnAfterCloseIsNoOp() async {
        let scope = AccountTaskScope()
        var ran = false
        var hookRan = false

        await scope.cancelAllAndWait()
        let task = scope.spawn { ran = true }
        let keyed = scope.spawnKeyed("after-close") { ran = true }
        await task.value
        await keyed.value

        #expect(!ran)
        #expect(scope.activeTaskCount == 0)

        // Cancellation hooks registered on an already-closed scope fire immediately.
        _ = scope.registerCancellationHook { hookRan = true }
        #expect(hookRan)
    }

    @Test("spawnKeyed cancels the previous task under the same key")
    func spawnKeyedReplacesPreviousTask() async {
        let scope = AccountTaskScope()
        let firstStarted = CancellationProbe()
        var firstWasCancelled = false
        var secondCompleted = false

        let first = scope.spawnKeyed("prefetch") {
            await firstStarted.markStarted()
            let stream = AsyncStream<Void> { _ in }
            for await _ in stream {}
            firstWasCancelled = Task.isCancelled
        }
        await firstStarted.waitUntilStarted()

        let second = scope.spawnKeyed("prefetch") {
            secondCompleted = true
        }
        await first.value
        await second.value

        #expect(firstWasCancelled)
        #expect(secondCompleted)
        #expect(scope.activeTaskCount == 0)
    }

    @Test("Calling cancelAllAndWait from inside a tracked task drains siblings without self-deadlocking")
    func cancelAllAndWaitFromInsideTrackedTaskDoesNotDeadlock() async {
        let scope = AccountTaskScope()
        let siblingStarted = CancellationProbe()
        var siblingCancelled = false

        scope.spawnKeyed("sibling") {
            await siblingStarted.markStarted()
            let stream = AsyncStream<Void> { _ in }
            for await _ in stream {}
            siblingCancelled = Task.isCancelled
        }
        await siblingStarted.waitUntilStarted()

        let closer = scope.spawn {
            await scope.cancelAllAndWait()
        }
        await closer.value

        #expect(scope.isClosed)
        #expect(siblingCancelled)
        #expect(scope.activeTaskCount == 0)
    }

    @Test("Cross-scope cancelAllAndWait treats a task from another AccountTaskScope as an external caller")
    func crossScopeCancelAllAndWaitTreatsForeignScopeTaskAsExternalCaller() async {
        let scopeA = AccountTaskScope()
        let scopeB = AccountTaskScope()
        let bStarted = CancellationProbe()
        let bFinished = CancellationProbe()

        scopeB.spawnKeyed("b-worker") {
            await bStarted.markStarted()
            let stream = AsyncStream<Void> { _ in }
            for await _ in stream {}
            await bFinished.markStarted()
        }
        await bStarted.waitUntilStarted()

        var countAfterDrain = -1
        let aTask = scopeA.spawn {
            await scopeB.cancelAllAndWait()
            countAfterDrain = scopeB.activeTaskCount
        }
        await aTask.value

        #expect(scopeB.isClosed)
        #expect(!scopeA.isClosed)
        #expect(countAfterDrain == 0)
        await bFinished.waitUntilStarted()
    }

    @Test("Unmanaged Task outliving a tracked task drains the scope as an external caller")
    func unmanagedTaskOutlivingTrackedTaskDrainsScopeAsExternalCaller() async {
        let scope = AccountTaskScope()
        let workerStarted = CancellationProbe()
        let workerFinished = CancellationProbe()
        let spawnerFinished = CancellationProbe()

        scope.spawnKeyed("long-worker") {
            await workerStarted.markStarted()
            let stream = AsyncStream<Void> { _ in }
            for await _ in stream {}
            await workerFinished.markStarted()
        }
        await workerStarted.waitUntilStarted()

        var unmanagedDrainTask: Task<Int, Never>?
        let shortTracked = scope.spawn {
            unmanagedDrainTask = Task { @MainActor in
                await spawnerFinished.waitUntilStarted()
                await scope.cancelAllAndWait()
                return scope.activeTaskCount
            }
        }
        await shortTracked.value
        await spawnerFinished.markStarted()

        let remainingCount = await unmanagedDrainTask?.value
        #expect(scope.isClosed)
        #expect(remainingCount == 0)
        await workerFinished.waitUntilStarted()
    }

    @Test("OffMainWork runs off MainActor and propagates parent cancellation")
    func offMainWorkRunsOffMainAndPropagatesCancellation() async {
        let ranOffMain = await OffMainWork.run {
            !Thread.isMainThread
        }
        #expect(ranOffMain)

        let cancelledTask = Task { () throws -> Int in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await OffMainWork.run { () throws -> Int in 42 }
        }
        let outcome = await cancelledTask.result
        switch outcome {
        case .success:
            Issue.record("Expected CancellationError when parent task is already cancelled")
        case let .failure(error):
            #expect(error is CancellationError)
        }
    }

    @Test("OffMainWork preserves explicit TaskPriority while staying off MainActor and propagating cancellation")
    func offMainWorkPreservesExplicitPriorityAndPropagatesCancellation() async {
        let utilityCheck = await OffMainWork.run(priority: .utility) { () -> (offMain: Bool, basePriority: TaskPriority?) in
            let base = withUnsafeCurrentTask { $0?.basePriority }
            return (!Thread.isMainThread, base)
        }
        #expect(utilityCheck.offMain)
        #expect(utilityCheck.basePriority == .utility)

        let elevatedCheck = await Task(priority: .background) {
            await OffMainWork.run(priority: .userInitiated) { () -> (offMain: Bool, basePriority: TaskPriority?) in
                let base = withUnsafeCurrentTask { $0?.basePriority }
                return (!Thread.isMainThread, base)
            }
        }.value
        #expect(elevatedCheck.offMain)
        #expect(elevatedCheck.basePriority == .userInitiated)

        let cancelledUtility = Task { () throws -> Int in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await OffMainWork.run(priority: .utility) { () throws -> Int in 7 }
        }
        switch await cancelledUtility.result {
        case .success:
            Issue.record("Expected CancellationError for cancelled prioritized OffMainWork")
        case let .failure(error):
            #expect(error is CancellationError)
        }
    }

    @Test("AccountCloseReason maps cleanly to LocalStore lifecycle and cleanup semantics")
    func closeReasonSemantics() {
        #expect(AccountCloseReason.signOut().localStoreEndReason == .signOut(forceDiscardOutbox: false))
        #expect(AccountCloseReason.signOut(forceDiscardOutbox: true).localStoreEndReason == .signOut(forceDiscardOutbox: true))
        #expect(AccountCloseReason.signOut().clearsCredentials)
        #expect(AccountCloseReason.signOut().clearsOutbox)
        #expect(AccountCloseReason.signOut().clearsReadAnchors)
        #expect(AccountCloseReason.signOut().revokesServerSession)

        #expect(AccountCloseReason.enterDemo.localStoreEndReason == .switchAccount)
        #expect(AccountCloseReason.enterDemo.clearsCredentials)
        #expect(!AccountCloseReason.enterDemo.clearsOutbox)
        #expect(!AccountCloseReason.enterDemo.clearsReadAnchors)
        #expect(AccountCloseReason.enterDemo.revokesServerSession)

        #expect(AccountCloseReason.switchAccount.localStoreEndReason == .switchAccount)
        #expect(!AccountCloseReason.switchAccount.clearsCredentials)
        #expect(!AccountCloseReason.switchAccount.clearsOutbox)
        #expect(!AccountCloseReason.switchAccount.clearsReadAnchors)
        #expect(AccountCloseReason.switchAccount.revokesServerSession)

        #expect(AccountCloseReason.expired.localStoreEndReason == .expired)
        #expect(AccountCloseReason.expired.clearsCredentials)
        #expect(!AccountCloseReason.expired.clearsOutbox)
        #expect(!AccountCloseReason.expired.clearsReadAnchors)
        #expect(!AccountCloseReason.expired.revokesServerSession)

        #expect(AccountCloseReason.cancelled.localStoreEndReason == nil)
        #expect(!AccountCloseReason.cancelled.clearsCredentials)
        #expect(!AccountCloseReason.cancelled.clearsOutbox)
        #expect(!AccountCloseReason.cancelled.revokesServerSession)
    }

    @Test("spawnKeyed onFinish runs on synchronous pre-start cancellation, normal completion, and closed scopes")
    func spawnKeyedOnFinishRunsOnSynchronousPreStartCancelNormalCompletionAndClosedScope() async {
        let scope = AccountTaskScope()
        var finishCount = 0
        var bodyRan = false

        let preCancelled = scope.spawnKeyed(
            "hydrate-cache:s1",
            onFinish: { finishCount += 1 }
        ) {
            bodyRan = true
        }
        preCancelled.cancel()
        await preCancelled.value
        #expect(!bodyRan)
        #expect(finishCount == 1)
        #expect(scope.activeTaskCount == 0)

        let normal = scope.spawnKeyed(
            "hydrate-cache:s1",
            onFinish: { finishCount += 1 }
        ) {
            bodyRan = true
        }
        await normal.value
        #expect(bodyRan)
        #expect(finishCount == 2)
        #expect(scope.activeTaskCount == 0)

        await scope.cancelAllAndWait()
        var closedFinished = false
        var closedBodyRan = false
        let rejected = scope.spawnKeyed(
            "hydrate-cache:s1",
            onFinish: { closedFinished = true }
        ) {
            closedBodyRan = true
        }
        #expect(closedFinished)
        await rejected.value
        #expect(!closedBodyRan)
    }
}
