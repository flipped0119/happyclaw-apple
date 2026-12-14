import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures

@Suite("Queued-send run id adoption", .timeLimit(.minutes(1)))
@MainActor
struct ChatRunAdoptionTests {
    private func makeStore() -> AppStore {
        AppStore(keychain: AdoptionCredentials(), userDefaults: TestDefaults.suite(named: "hc-adopt-\(UUID())")!,
                 stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("hc-adopt-\(UUID())"),
                 autoRestore: false, enableWebSocket: false)
    }

    @Test("A run id from a queued send is a steer hint only and never starts a run")
    func adoptedIdDoesNotStartRun() {
        let store = makeStore()
        // run_finished(X) already arrived; the HTTP response for the queued send names X.
        store.adoptQueuedRunId(chatJid: "web:w#agent:s", runId: "run-x")
        #expect(store.activeRunIdBySessionKey["web:w#agent:s"] == nil)
        #expect(store.steerRunIdHint(for: "web:w#agent:s") == "run-x")
    }

    @Test("The run this client saw start wins over the hint; empty ids are ignored")
    func activeRunWins() {
        let store = makeStore()
        store.adoptQueuedRunId(chatJid: "k", runId: "")
        #expect(store.steerRunIdHint(for: "k") == nil)
        store.adoptQueuedRunId(chatJid: "k", runId: "hint")
        store.activeRunIdBySessionKey["k"] = "live"
        #expect(store.steerRunIdHint(for: "k") == "live")
    }

    @Test("A run start or finish clears stale hints")
    func runChangeClearsHint() {
        let store = makeStore()
        store.adoptQueuedRunId(chatJid: "k", runId: "old")
        store.activeRunIdBySessionKey["k"] = "live"
        store.activeRunIdBySessionKey["k"] = nil
        #expect(store.steerRunIdHint(for: "k") == nil)
    }

    @Test("Another session's run change keeps this session's hint")
    func otherSessionKeepsHint() {
        let store = makeStore()
        store.adoptQueuedRunId(chatJid: "a", runId: "hint-a")
        store.activeRunIdBySessionKey["b"] = "run-b"
        store.activeRunIdBySessionKey["b"] = nil
        #expect(store.steerRunIdHint(for: "a") == "hint-a")
    }
}

private final class AdoptionCredentials: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}
