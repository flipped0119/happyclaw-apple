import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession
import Testing

private final class MonotonicTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: ContinuousClock.Instant

    init(_ start: ContinuousClock.Instant = .now) {
        self.current = start
    }

    var now: ContinuousClock.Instant {
        lock.withLock { current }
    }

    func advance(by duration: Duration) {
        lock.withLock { current = current.advanced(by: duration) }
    }
}

private final class HousekeepingSleepGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [CheckedContinuation<Void, Error>] = []
    private var released = false

    func wait() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.withLock {
                    if Task.isCancelled {
                        cont.resume(throwing: CancellationError())
                    } else if released {
                        cont.resume(returning: ())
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
            released = true
            let copy = continuations
            continuations.removeAll()
            return copy
        }
        for cont in pending { cont.resume(returning: ()) }
    }

    func cancelAll() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            let copy = continuations
            continuations.removeAll()
            return copy
        }
        for cont in pending { cont.resume(throwing: CancellationError()) }
    }
}

@Suite("FLP-464 Session Integration (ForegroundRefreshGate & Outbox Two-State Recovery)")
@MainActor
struct FLP464SessionTests {
    @Test("SyncCoordinator integrates HCForegroundRefreshGate for cold-start deferral and brief-switch cooldown")
    func syncCoordinatorForegroundRefreshGate() async {
        let monotonic = MonotonicTestClock()
        let sleepGate = HousekeepingSleepGate()
        var housekeepingRuns = 0

        let coordinator = SyncCoordinator(
            executor: nil,
            monotonicClock: { monotonic.now },
            foregroundGate: HCForegroundRefreshGate(
                initialDelay: .milliseconds(800),
                cooldown: .seconds(45),
                shortBackgroundThreshold: .seconds(20)
            ),
            sleep: { _ in try await sleepGate.wait() }
        )
        coordinator.onForegroundHousekeeping = {
            housekeepingRuns += 1
        }

        // 1. Cold start defers; lastRunAt is NOT stamped until execution happens.
        let initialAction = coordinator.triggerForegroundHousekeeping(isInitial: true)
        #expect(initialAction == .deferBy(.milliseconds(800)))
        #expect(coordinator.foregroundGate.lastRunAt == nil)
        #expect(housekeepingRuns == 0)

        // Release cold-start deferral -> runs once and stamps lastRunAt.
        monotonic.advance(by: .seconds(1))
        sleepGate.releaseAll()
        await coordinator.activeHousekeepingTask?.value
        #expect(housekeepingRuns == 1)
        #expect(coordinator.foregroundGate.lastRunAt != nil)

        // 2. Brief background (5s away) within 45s cooldown -> skipped cleanly.
        monotonic.advance(by: .seconds(5))
        coordinator.handleAppPhaseTransition(.suspended, visibleSessionKeys: [])
        monotonic.advance(by: .seconds(5))
        coordinator.handleAppPhaseTransition(.resumed, visibleSessionKeys: [])
        await coordinator.activeHousekeepingTask?.value
        #expect(housekeepingRuns == 1)

        // 3. Long background (25s away >= 20s) -> runs immediately.
        monotonic.advance(by: .seconds(5))
        coordinator.handleAppPhaseTransition(.suspended, visibleSessionKeys: [])
        monotonic.advance(by: .seconds(25))
        coordinator.handleAppPhaseTransition(.resumed, visibleSessionKeys: [])
        await coordinator.activeHousekeepingTask?.value
        #expect(housekeepingRuns == 2)

        await coordinator.stop()
    }

    @Test("HCMessageOutboxStore applies two-state restart recovery for undispatched vs dispatched crashes")
    func outboxTwoStateRestartRecovery() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-outbox-flp464-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let preDispatch = PendingOutgoingMessage(
            id: "cid-pre-dispatch",
            sessionKey: "ws:1#agent:s1",
            content: "never left device",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-31T10:00:00Z",
            createdAt: now,
            isSending: true,
            canAutoRetry: true,
            hasDispatched: false
        )
        let postDispatch = PendingOutgoingMessage(
            id: "cid-post-dispatch",
            sessionKey: "ws:1#agent:s1",
            content: "left device before crash",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-31T10:00:01Z",
            createdAt: now.addingTimeInterval(1),
            isSending: true,
            canAutoRetry: true,
            hasDispatched: true
        )

        #expect(HCMessageOutboxStore.saveSync([preDispatch, postDispatch], in: dir))

        let report = try HCMessageOutboxStore.loadReport(in: dir, now: now.addingTimeInterval(30))
        #expect(report.items.count == 2)
        #expect(report.unconfirmedIds == ["cid-post-dispatch"])

        let restoredPre = try #require(report.items.first { $0.id == "cid-pre-dispatch" })
        #expect(restoredPre.canAutoRetry == true)
        #expect(restoredPre.isSending == false)

        let restoredPost = try #require(report.items.first { $0.id == "cid-post-dispatch" })
        #expect(restoredPost.canAutoRetry == false)
        #expect(restoredPost.isSending == false)
        #expect(restoredPost.hasDispatched == true)
        #expect(restoredPost.error?.contains("未收到服务端确认") == true)
    }
}
