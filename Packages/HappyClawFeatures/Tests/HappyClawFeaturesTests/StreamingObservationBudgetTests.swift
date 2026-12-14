import Foundation
import Observation
import Testing
import HappyClawKit
@testable import HappyClawFeatures

/// Regression for the TestFlight build 229 freezes: values read by always-mounted views and the
/// window menu (`isSessionRunning`, the inbox badge) must not change, or even be invalidated, on
/// every streamed batch. Each invalidation re-ran the chat page, the composer, the root badge
/// observer and rebuilt the main menu, 20 times a second.
@MainActor
@Suite("Streaming observation budget")
struct StreamingObservationBudgetTests {
    private let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s1")

    private func makeStore() throws -> (AppStore, UserDefaults, String) {
        let suite = "streaming-observation-\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        return (AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false), defaults, suite)
    }

    private func delta(_ text: String, runId: String = "run-1") -> HappyClawSocketEvent {
        .streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: text, runId: runId))
    }

    /// Routes a token the way the socket does and flushes the router's ≤ 50 ms batch.
    private func stream(_ store: AppStore, _ text: String) {
        store.handleSocketEvent(delta(text))
        store.flushAllPendingStreamDeltas()
    }

    /// True when reading `read` registered a dependency that `mutate` invalidated.
    private func invalidates(_ read: () -> Void, by mutate: () -> Void) -> Bool {
        let fired = ObservationFlag()
        withObservationTracking(read) { fired.set() }
        mutate()
        return fired.value
    }

    @Test("A streamed token does not invalidate isSessionRunning or the inbox badge")
    func tokensDoNotInvalidateCoarseReaders() throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-1"))
        stream(store, "第一段")
        #expect(store.isSessionRunning(workspaceJid: "web:home", sessionId: "s1"))
        let before = store.reducerBySessionKey[key]?.partialTextCount ?? 0

        #expect(!invalidates({ _ = store.isSessionRunning(workspaceJid: "web:home", sessionId: "s1") },
                             by: { stream(store, "，第二段") }))
        #expect(!invalidates({ _ = store.pendingInboxCount }, by: { stream(store, "，第三段") }))
        // The tokens did land in the reducer.
        #expect((store.reducerBySessionKey[key]?.partialTextCount ?? 0) > before)
    }

    @Test("Run transitions still reach isSessionRunning")
    func transitionsStillInvalidate() throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-1"))
        stream(store, "进行中")
        #expect(invalidates({ _ = store.isSessionRunning(workspaceJid: "web:home", sessionId: "s1") },
                            by: { store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-1")) }))
        #expect(!store.isSessionRunning(workspaceJid: "web:home", sessionId: "s1"))
    }

    @Test("An interrupted reducer reads as not running even while the runner says running")
    func interruptedWinsOverRunnerState() throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-1"))
        stream(store, "进行中")
        store.runnerStates[key] = "running"
        store.reducerBySessionKey[key]?.freezeForInterrupt()
        #expect(!store.isSessionRunning(workspaceJid: "web:home", sessionId: "s1"))
        store.reducerBySessionKey[key] = nil
        #expect(store.isSessionRunning(workspaceJid: "web:home", sessionId: "s1"))
    }
}

/// Set from `withObservationTracking`'s `@Sendable` change handler.
final class ObservationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func set() { lock.withLock { fired = true } }
    var value: Bool { lock.withLock { fired } }
}
