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

    private func makeScene() throws -> (AppStore, SceneSession, UserDefaults, String) {
        let suite = "streaming-observation-\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let env = AppEnvironment(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let scene = env.makeSceneSession()
        scene.selectedWorkspaceJid = "web:home"
        scene.selectedSessionId = "s1"
        return (env.activeStore, scene, defaults, suite)
    }

    @Test("Active thinking_delta does not invalidate turn state, delta, status bar, or todos")
    func activeThinkingDeltaDoesNotInvalidateUnrelatedSlices() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-1"))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_start", runId: "run-1")))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_delta", text: "第一段思考", runId: "run-1")))
        store.flushAllPendingStreamDeltas()

        func emitThinking(_ text: String) {
            store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_delta", text: text, runId: "run-1")))
            store.flushAllPendingStreamDeltas()
        }

        #expect(!invalidates({ _ = scene.activeLiveTurnState }, by: { emitThinking("\n第二段思考") }))
        #expect(!invalidates({ _ = scene.activeLiveTurnDelta }, by: { emitThinking("\n第三段思考") }))
        #expect(!invalidates({ _ = scene.activeLiveRunStatus }, by: { emitThinking("\n第四段思考") }))
        #expect(!invalidates({ _ = scene.activeTodos }, by: { emitThinking("\n第五段思考") }))
        // Expanded thinking consumers still observe live thinking text updates on the active session.
        #expect(invalidates({ _ = scene.activeReducer }, by: { emitThinking("\n第六段思考") }))
        #expect(scene.activeReducer.combinedThinkingText.contains("第六段思考"))
    }

    @Test("Background session thinking_delta does not invalidate any active session slice")
    func backgroundThinkingDeltaIsIsolatedFromActiveSession() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        let bgKey = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s2")
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-1"))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_start", runId: "run-1")))
        store.flushAllPendingStreamDeltas()

        func emitBackgroundThinking() {
            store.handleSocketEvent(.runStarted(chatJid: bgKey, runId: "run-bg"))
            store.handleSocketEvent(.streamEvent(chatJid: bgKey, payload: StreamEventPayload(eventType: "thinking_start", runId: "run-bg")))
            store.handleSocketEvent(.streamEvent(chatJid: bgKey, payload: StreamEventPayload(eventType: "thinking_delta", text: "后台思考", runId: "run-bg")))
            store.flushAllPendingStreamDeltas()
        }

        #expect(!invalidates({ _ = scene.activeReducer }, by: emitBackgroundThinking))
        #expect(!invalidates({ _ = scene.activeLiveTurnState }, by: emitBackgroundThinking))
        #expect(!invalidates({ _ = scene.activeLiveTurnDelta }, by: emitBackgroundThinking))
        #expect(!invalidates({ _ = scene.activeLiveRunStatus }, by: emitBackgroundThinking))
        #expect(!invalidates({ _ = scene.activeTodos }, by: emitBackgroundThinking))
        #expect(store.reducerBySessionKey[bgKey]?.combinedThinkingText.contains("后台思考") == true)
    }

    @Test("Real transitions still invalidate their matching LiveTurnCell slice")
    func liveTurnCellTransitionsStillInvalidate() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-1"))
        #expect(invalidates({ _ = scene.activeLiveRunStatus }, by: {
            store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "tool_use_start", toolUseId: "t1", toolName: "Read", runId: "run-1")))
        }))
        #expect(scene.activeLiveRunStatus.phaseLabel == "调用 Read")

        #expect(invalidates({ _ = scene.activeTodos }, by: {
            store.handleSocketEvent(.streamEvent(
                chatJid: key,
                payload: StreamEventPayload(eventType: "todo_update", todos: [TodoItem(id: "todo-1", content: "验证", status: "in_progress")], runId: "run-1")
            ))
        }))
        #expect(scene.activeTodos.count == 1)

        #expect(invalidates({ _ = scene.activeLiveTurnState }, by: {
            store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-1"))
        }))
        #expect(!scene.activeLiveTurnState.isStreaming)

        // Text deltas and tool starts still invalidate scrollDelta.
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-2"))
        #expect(invalidates({ _ = scene.activeLiveTurnDelta }, by: {
            store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "你好", runId: "run-2")))
            store.flushAllPendingStreamDeltas()
        }))

        // Interrupt updates status slice.
        #expect(invalidates({ _ = scene.activeLiveRunStatus }, by: {
            store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "status", statusText: "interrupted", runId: "run-2")))
        }))
        #expect(scene.activeLiveRunStatus.isInterrupted)

        // Clearing reducerBySessionKey[key] resets and notifies the existing LiveTurnCell.
        #expect(invalidates({ _ = scene.activeReducer }, by: {
            store.reducerBySessionKey[key] = nil
        }))
        #expect(!scene.activeLiveTurnState.isStreaming)
        #expect(!scene.activeLiveRunStatus.isInterrupted)

        // Switching to a fresh session (lazily creating its LiveTurnCell before runStarted)
        // isolates updates from the previous session and propagates new run transitions.
        let s2Key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s2")
        scene.selectedSessionId = "s2"
        #expect(!scene.activeLiveTurnState.isStreaming)
        #expect(!invalidates({ _ = scene.activeLiveTurnState }, by: {
            store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-s1-bg"))
        }))
        #expect(invalidates({ _ = scene.activeLiveTurnState }, by: {
            store.handleSocketEvent(.runStarted(chatJid: s2Key, runId: "run-s2"))
        }))
        #expect(scene.activeLiveTurnState.isStreaming)
    }
}

/// Set from `withObservationTracking`'s `@Sendable` change handler.
final class ObservationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func set() { lock.withLock { fired = true } }
    var value: Bool { lock.withLock { fired } }
}
