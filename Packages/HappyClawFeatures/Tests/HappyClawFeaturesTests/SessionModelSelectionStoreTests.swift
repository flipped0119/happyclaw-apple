import Foundation
import HappyClawKit
import HappyClawSession
@testable import HappyClawFeatures
import Testing

private let sessionKey = SessionAddress.runtimeJid(workspaceJid: "w", sessionId: "s")
private let initialJSON = """
{
  "default":{"source":"agent","modelConfigId":"base","model":"original","effort":"medium"},
  "options":[
    {"id":"base","name":"Base","model":"original"},
    {"id":"custom","name":"Custom","model":"a","models":[
      {"id":"a","efforts":["low","medium","high"]},
      {"id":"b","efforts":["low","medium","high"]}
    ]}
  ]
}
"""

private func confirmed(_ model: String, effort: String = "medium", config: String = "custom") -> String {
    """
    {"selectedModelConfigId":"\(config)","selectedModel":"\(model)","selectedEffort":"\(effort)"}
    """
}

private func option(_ model: String, efforts: [String] = ["low", "medium", "high"],
                    defaultEffort: String? = "high") -> ModelOptionItem {
    ModelOptionItem(model: model, displayName: "Display \(model)", provider: "Relay",
                    modelConfigId: "custom", efforts: efforts, defaultEffort: defaultEffort)
}

// Finishing a stream also wakes a waiter that starts after the signal.
private struct RequestGate: Sendable {
    private let arrived = AsyncStream<Void>.makeStream()
    private let released = AsyncStream<Void>.makeStream()

    func pause() async {
        arrived.continuation.finish()
        for await _ in released.stream {}
    }

    func waitForRequest() async {
        for await _ in arrived.stream {}
    }

    func resume() { released.continuation.finish() }
}

private struct Reply: Sendable {
    let status: Int
    let body: String
    let gate: RequestGate?
    let cancelThrows: Bool

    init(_ body: String, status: Int = 200, gate: RequestGate? = nil, cancelThrows: Bool = false) {
        self.status = status
        self.body = body
        self.gate = gate
        self.cancelThrows = cancelThrows
    }

    static func failure(_ message: String = "denied", gate: RequestGate? = nil) -> Reply {
        Reply(#"{"error":"\#(message)"}"#, status: 400, gate: gate)
    }
}

@MainActor
private final class Fixture {
    let requests = LockedBox<[URLRequest]>([])
    let client: HappyClawAPIClient
    var toasts: [String] = []
    var chatErrors: [String] = []
    lazy var store = SessionModelSelectionStore(
        apiClient: client, selectedWorkspaceJid: "w", selectedSessionId: "s",
        onChatError: { [weak self] in self?.chatErrors.append($0) },
        onToast: { [weak self] in self?.toasts.append($0) }
    )

    init(_ replies: [Reply]) throws {
        let queue = LockedBox(replies)
        let log = requests
        let transport = StubHTTPTransport { request in
            log.withLock { $0.append(request) }
            let reply: Reply? = queue.withLock { $0.isEmpty ? nil : $0.removeFirst() }
            guard let reply else {
                Issue.record("Unexpected request \(request)")
                throw URLError(.badServerResponse)
            }
            await reply.gate?.pause()
            if reply.cancelThrows { try Task.checkCancellation() }
            return StubHTTPTransport.response(for: request, status: reply.status, body: reply.body)
        }
        let url = try #require(URL(string: "https://example.invalid"))
        client = HappyClawAPIClient(baseURL: url, sessionToken: "test", transport: transport, enableResponseCache: false)
    }

    func checkWrite(_ index: Int, config: String?, model: String?, effort: String?) throws {
        let log = requests.value
        try #require(log.indices.contains(index))
        let request = log[index]
        #expect(request.httpMethod == "PUT")
        #expect(request.url?.path == "/api/groups/w/model-selection")
        let data = try #require(request.httpBody)
        let object = try JSONSerialization.jsonObject(with: data)
        let fields = try #require(object as? [String: Any])
        #expect(fields["agentId"] as? String == "s")
        for (key, expected) in [("modelConfigId", config), ("model", model), ("effort", effort)] {
            if let expected {
                #expect(fields[key] as? String == expected)
            } else {
                #expect(fields[key] is NSNull)
            }
        }
    }
}

@Suite("Session model selection", .timeLimit(.minutes(1)))
@MainActor
struct SessionModelSelectionStoreTests {
    @Test func loadCacheForceAndSummary() async throws {
        let f = try Fixture([Reply(initialJSON), Reply(confirmed("b"))])
        let store = f.store
        await store.loadActiveModelSelection()
        let state = try #require(store.modelSelectionBySessionKey[sessionKey])
        #expect(state.connections.count == 2)
        #expect(store.modelOptionsByWorkspace["w"] == state.options)
        #expect(store.modelSummaryBySessionKey[sessionKey] == SessionModelSummary(
            modelConfigId: "base", connectionName: "Base", model: "original", effort: "medium"
        ))
        await store.loadActiveModelSelection()
        #expect(f.requests.value.count == 1)
        #expect(f.requests.value.first?.url?.query == "agentId=s")
        await store.loadActiveModelSelection(force: true)
        #expect(f.requests.value.count == 2)
        #expect(store.modelSummaryBySessionKey[sessionKey]?.model == "b")
        #expect(store.modelOptionsByWorkspace["w"] == state.options)
        #expect(store.modelSelectionError == nil)
        #expect(!store.isLoadingModelSelection)
    }

    @Test func workspaceFallbackAndErrors() async throws {
        let f = try Fixture([.failure(), Reply(initialJSON), Reply(initialJSON)])
        let store = SessionModelSelectionStore()
        await store.loadActiveModelSelection()
        #expect(store.modelSelectionError == "尚未连接到服务器")
        store.apiClient = f.client
        await store.loadActiveModelSelection()
        #expect(store.modelSelectionError == "请先选择工作区")
        let fallback = SessionModelSelectionStore(apiClient: f.client, selectedSessionId: "s", fallbackWorkspaceJid: "w")
        await fallback.loadActiveModelSelection()
        #expect(fallback.modelSelectionError == nil)
        #expect(fallback.modelOptionsByWorkspace["w"]?.first?.model == "original")
        #expect(fallback.modelSelectionBySessionKey.isEmpty)
        await fallback.loadActiveModelSelection(workspaceJid: "other")
        #expect(fallback.modelOptionsByWorkspace["other"]?.isEmpty == false)
        #expect(f.requests.value.map { $0.url?.lastPathComponent } == ["model-selection", "model-options", "model-options"])
    }

    @Test(arguments: [true, false])
    func unavailableFallbackReportsSessionError(empty: Bool) async throws {
        let f = try Fixture([.failure("session failed"), empty ? Reply("{}") : .failure("options failed")])
        await f.store.loadActiveModelSelection()
        #expect(f.store.modelSelectionError == "session failed")
        #expect(!f.store.isLoadingModelSelection)
        #expect(f.store.modelOptionsByWorkspace.isEmpty)
    }

    @Test func cancelledLoadReleasesOnlyItsOwnLease() async throws {
        let first = RequestGate()
        let second = RequestGate()
        let scope = AccountTaskScope()
        let f = try Fixture([Reply(initialJSON, gate: first), Reply(initialJSON, gate: second)])
        let store = SessionModelSelectionStore(apiClient: f.client, taskScope: scope)
        let a = Task { await store.loadActiveModelSelection(workspaceJid: "one") }
        await first.waitForRequest()
        let b = Task { await store.loadActiveModelSelection(workspaceJid: "two") }
        await second.waitForRequest()
        a.cancel()
        first.resume()
        await a.value
        #expect(store.isLoadingModelSelection)
        #expect(store.modelOptionsByWorkspace["one"] == nil)
        second.resume()
        await b.value
        #expect(!store.isLoadingModelSelection)
        #expect(store.modelOptionsByWorkspace["two"]?.isEmpty == false)
        #expect(store.taskScope === scope)
    }

    @Test func staleFetchAfterNewerConfirmation() async throws {
        let gate = RequestGate()
        let f = try Fixture([Reply(initialJSON, gate: gate), Reply(confirmed("b"))])
        let store = f.store
        let fetch = Task { await store.loadActiveModelSelection() }
        await gate.waitForRequest()
        #expect(store.isLoadingModelSelection)
        let success = await store.selectModel(option("b"))
        #expect(success)
        #expect(!store.isUpdatingModelSelection)
        #expect(store.isLoadingModelSelection)
        gate.resume()
        await fetch.value
        #expect(store.modelSummaryBySessionKey[sessionKey]?.model == "b")
        #expect(store.modelOptionsByWorkspace.isEmpty)
        #expect(!store.isLoadingModelSelection)
    }

    @Test func activeRollbackBlocksFetchAndDuplicateWrite() async throws {
        let gate = RequestGate()
        let f = try Fixture([Reply(initialJSON), Reply(confirmed("a", effort: "high"), gate: gate), Reply(initialJSON)])
        let store = f.store
        await store.loadActiveModelSelection()
        let write = Task { await store.selectModel(option("a")) }
        await gate.waitForRequest()
        #expect(store.isUpdatingModelSelection)
        #expect(store.modelSelectionBySessionKey[sessionKey]?.selectedModel == "a")
        #expect(store.modelSummaryBySessionKey[sessionKey]?.effort == "medium")
        let duplicate = await store.selectModel(option("a"))
        #expect(!duplicate)
        #expect(f.requests.value.count == 2)
        await store.loadActiveModelSelection(force: true)
        #expect(store.modelSelectionBySessionKey[sessionKey]?.selectedModel == "a")
        #expect(store.isUpdatingModelSelection)
        gate.resume()
        let success = await write.value
        #expect(success)
        try f.checkWrite(1, config: "custom", model: "a", effort: "medium")
        #expect(store.modelSummaryBySessionKey[sessionKey]?.effort == "high")
        #expect(f.toasts == ["已切换至 Display a"])
        #expect(!store.isUpdatingModelSelection)
    }

    @Test func unusableAndDisconnected() async throws {
        let f = try Fixture([Reply(initialJSON)])
        let store = f.store
        await store.loadActiveModelSelection()
        let selection = store.modelSelectionBySessionKey
        let summary = store.modelSummaryBySessionKey
        for reauth in [true, false] {
            let rejected = ModelOptionItem(model: "x", displayName: "X", usable: false, needsReauth: reauth)
            let result = await store.selectModel(rejected)
            #expect(!result)
            let expected = reauth ? "该 Codex 连接需要重新授权" : "当前连接暂不可用"
            #expect(store.modelUpdateError == expected)
        }
        store.apiClient = nil
        let model = await store.selectModel(option("a"))
        #expect(!model)
        #expect(store.modelUpdateError == "尚未连接服务器")
        #expect(store.modelSelectionBySessionKey == selection)
        #expect(store.modelSummaryBySessionKey == summary)
        let effort = await store.selectEffort("high")
        #expect(!effort)
        #expect(store.modelUpdateError == "尚未连接服务器")
        #expect(store.modelSelectionBySessionKey == selection)
        #expect(store.modelSummaryBySessionKey == summary)
        let reset = await store.resetModelToDefault()
        #expect(!reset)
        #expect(store.modelUpdateError == "尚未连接服务器")
        #expect(!store.isUpdatingModelSelection)
        #expect(f.chatErrors.isEmpty)
        #expect(f.toasts.isEmpty)
    }

    @Test func effortPriorityAndRelayLabel() async throws {
        let gate = RequestGate()
        let f = try Fixture([Reply(initialJSON), Reply(confirmed("a", effort: "high")),
                             Reply(confirmed("b", effort: "low")), Reply(confirmed(""), gate: gate)])
        let store = f.store
        await store.loadActiveModelSelection()
        await store.selectModel(option("a", efforts: ["low", "high"]))
        try f.checkWrite(1, config: "custom", model: "a", effort: "high")
        await store.selectModel(option("b", efforts: ["low", "medium"], defaultEffort: "invalid"))
        try f.checkWrite(2, config: "custom", model: "b", effort: "low")
        let relay = Task { await store.selectModel(option("", efforts: [])) }
        await gate.waitForRequest()
        #expect(store.modelSummaryBySessionKey[sessionKey]?.model == "Relay")
        gate.resume()
        let result = await relay.value
        #expect(result)
        #expect(f.toasts.last == "已切换至 Relay")
        try f.checkWrite(3, config: "custom", model: "", effort: nil)
    }

    @Test(arguments: [true, false])
    func olderWriteCannotReplaceNewConfirmation(olderFails: Bool) async throws {
        let gate = RequestGate()
        let first: Reply = olderFails ? .failure(gate: gate) : Reply(confirmed("a"), gate: gate)
        let f = try Fixture([Reply(initialJSON), first, Reply(confirmed("b"))])
        let store = f.store
        await store.loadActiveModelSelection()
        let a = Task { await store.selectModel(option("a")) }
        await gate.waitForRequest()
        let b = await store.selectModel(option("b"))
        #expect(b)
        #expect(store.isUpdatingModelSelection)
        gate.resume()
        let stale = await a.value
        #expect(!stale)
        #expect(!store.isUpdatingModelSelection)
        #expect(store.modelSelectionBySessionKey[sessionKey]?.selectedModel == "b")
        #expect(store.modelSummaryBySessionKey[sessionKey]?.model == "b")
        #expect(store.modelUpdateError == nil)
        #expect(f.chatErrors.isEmpty)
        #expect(f.toasts == ["已切换至 Display b"])
    }

    @Test(arguments: [true, false])
    func overlappingFailuresShareConfirmedBaseline(olderFirst: Bool) async throws {
        let first = RequestGate()
        let second = RequestGate()
        let f = try Fixture([Reply(initialJSON), .failure("old", gate: first), .failure("new", gate: second)])
        let store = f.store
        await store.loadActiveModelSelection()
        let original = store.modelSelectionBySessionKey
        let summary = store.modelSummaryBySessionKey
        let a = Task { await store.selectModel(option("a")) }
        await first.waitForRequest()
        let b = Task { await store.selectModel(option("b")) }
        await second.waitForRequest()
        #expect(store.modelSummaryBySessionKey[sessionKey]?.model == "b")
        if olderFirst {
            first.resume()
            _ = await a.value
            #expect(store.modelSummaryBySessionKey[sessionKey]?.model == "b")
            #expect(store.isUpdatingModelSelection)
            second.resume()
        } else {
            second.resume()
            _ = await b.value
            #expect(store.modelSelectionBySessionKey == original)
            #expect(store.isUpdatingModelSelection)
            first.resume()
        }
        let aResult = await a.value
        let bResult = await b.value
        #expect(!aResult && !bResult)
        #expect(!store.isUpdatingModelSelection)
        #expect(store.modelSelectionBySessionKey == original)
        #expect(store.modelSummaryBySessionKey == summary)
        #expect(store.modelUpdateError == "new")
        #expect(f.chatErrors == ["new"])
        #expect(f.toasts == ["模型设置失败：new"])
    }

    @Test func directEffortUsesDefaultThenCustomAndRollsBack() async throws {
        let gate = RequestGate()
        let f = try Fixture([Reply(initialJSON), Reply(confirmed("original", effort: "high", config: "base"), gate: gate),
                             Reply(confirmed("a")), .failure()])
        let store = f.store
        await store.loadActiveModelSelection()
        let noop = await store.selectEffort("medium")
        #expect(noop)
        #expect(f.requests.value.count == 1)
        #expect(!store.isUpdatingModelSelection)
        let update = Task { await store.selectEffort("high") }
        await gate.waitForRequest()
        #expect(store.isUpdatingModelSelection)
        #expect(store.modelSelectionBySessionKey[sessionKey]?.selectedEffort == "high")
        #expect(store.modelSummaryBySessionKey[sessionKey]?.effort == "high")
        gate.resume()
        let success = await update.value
        #expect(success)
        try f.checkWrite(1, config: "base", model: "original", effort: "high")
        #expect(f.toasts == ["推理强度已切换为 high"])
        await store.selectModel(option("a"))
        let selection = store.modelSelectionBySessionKey
        let summary = store.modelSummaryBySessionKey
        let failure = await store.selectEffort("low")
        #expect(!failure)
        try f.checkWrite(3, config: "custom", model: "a", effort: "low")
        #expect(store.modelSelectionBySessionKey == selection)
        #expect(store.modelSummaryBySessionKey == summary)
        #expect(store.modelUpdateError == "denied")
        #expect(f.chatErrors == ["denied"])
        #expect(f.toasts.last == "切换推理强度失败：denied")
        #expect(!store.isUpdatingModelSelection)
    }

    @Test(arguments: [true, false])
    func siblingAndDirectTargets(passEffort: Bool) async throws {
        let expected = passEffort ? "high" : "medium"
        let f = try Fixture([Reply(initialJSON), Reply(confirmed("b", effort: expected)),
                             Reply(confirmed("b", effort: "low"))])
        let store = f.store
        await store.loadActiveModelSelection()
        let initial = try #require(store.modelSelectionBySessionKey[sessionKey])
        await store.applyEffortTarget(
            .init(effort: "high", modelConfigId: "custom", targetModel: "b", passEffort: passEffort, isCurrent: false),
            in: initial
        )
        try f.checkWrite(1, config: "custom", model: "b", effort: expected)
        let updated = try #require(store.modelSelectionBySessionKey[sessionKey])
        await store.applyEffortTarget(
            .init(effort: "low", modelConfigId: "custom", targetModel: nil, isCurrent: false),
            in: updated
        )
        try f.checkWrite(2, config: "custom", model: "b", effort: "low")
        #expect(f.toasts == ["已切换至 b", "推理强度已切换为 low"])
    }

    @Test func resetRollsBackWithoutChatErrorThenConfirmsDefault() async throws {
        let gate = RequestGate()
        let f = try Fixture([Reply(confirmed("a")), Reply(confirmed("b"), gate: gate), .failure(), Reply(initialJSON)])
        let store = f.store
        await store.loadActiveModelSelection()
        let selection = store.modelSelectionBySessionKey
        let summary = store.modelSummaryBySessionKey
        let pending = Task { await store.selectModel(option("b")) }
        await gate.waitForRequest()
        let failed = await store.resetModelToDefault()
        #expect(!failed)
        #expect(store.modelSelectionBySessionKey == selection)
        #expect(store.modelSummaryBySessionKey == summary)
        #expect(store.modelUpdateError == "denied")
        #expect(f.chatErrors.isEmpty)
        #expect(f.toasts == ["模型设置失败：denied"])
        gate.resume()
        _ = await pending.value
        let reset = await store.resetModelToDefault()
        #expect(reset)
        try f.checkWrite(3, config: nil, model: nil, effort: nil)
        #expect(store.modelSummaryBySessionKey[sessionKey]?.model == "original")
        #expect(store.modelSelectionBySessionKey[sessionKey]?.isCustomSelection == false)
        #expect(store.modelUpdateError == nil)
        #expect(f.toasts.last == "已恢复默认模型")
    }

    @Test(arguments: [true, false])
    func favorites(persist: Bool) throws {
        let defaults = try #require(TestDefaults.suite(named: "model-selection-\(UUID().uuidString)"))
        let key = "test.favorites"
        var feedback: [String] = []
        let store = SessionModelSelectionStore(
            userDefaults: defaults, favoriteModelsDefaultsKey: key, persistsFavorites: persist,
            onHapticLight: { feedback.append("light") }, onHapticMedium: { feedback.append("medium") }
        )
        #expect(SessionModelSelectionStore.favoriteModelKey(configId: nil, model: "a") == "default::a")
        #expect(SessionModelSelectionStore.favoriteModelKey(configId: "custom", model: "b") == "custom::b")
        store.toggleFavoriteModel(option("a"))
        #expect(store.isFavoriteModel(option("a")))
        store.toggleFavoriteModel(option("b"))
        #expect(store.favoriteModelKeys == ["custom::b", "custom::a"])
        store.toggleFavoriteModel(option("a"))
        #expect(!store.isFavoriteModel(option("a")))
        #expect(store.favoriteModelKeys == ["custom::b"])
        #expect(feedback == ["medium", "medium", "light"])
        if persist {
            #expect(defaults.stringArray(forKey: key) == ["custom::b"])
            let restored = SessionModelSelectionStore(
                userDefaults: defaults, favoriteModelsDefaultsKey: key, persistsFavorites: true
            )
            #expect(restored.isFavoriteModel(option("b")))
        } else {
            #expect(defaults.object(forKey: key) == nil)
        }
    }

    @Test func appStoreForwardsToSharedStateAndBusyLeases() async throws {
        let gate = RequestGate()
        let f = try Fixture([Reply(initialJSON), Reply(confirmed("a"), gate: gate),
                             Reply(confirmed("b")), Reply(confirmed("b", effort: "high")), .failure(), Reply(initialJSON)])
        let defaults = try #require(TestDefaults.suite(named: "model-bridge-\(UUID().uuidString)"))
        let app = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: defaults,
            autoRestore: false, enableWebSocket: false, enableMessageDiskCache: false, persistsSessionState: false
        )
        app.apiClient = f.client
        app.selectedWorkspaceJid = "w"
        app.selectedSessionId = "s"
        #expect(AppStore.favoriteModelKey(configId: "custom", model: "a") == "custom::a")
        app.toggleFavoriteModel(option("a"))
        #expect(app.isFavoriteModel(option("a")))
        #expect(app.favoriteModelKeys == ["custom::a"])
        app.toggleFavoriteModel(option("a"))
        #expect(app.favoriteModelKeys.isEmpty)
        await app.loadActiveModelSelection()
        #expect(app.modelSummaryBySessionKey[sessionKey]?.model == "original")
        #expect(!app.isLoadingModelSelection)
        let pending = Task { await app.selectModel(option("a")) }
        await gate.waitForRequest()
        #expect(app.sharedData.modelSelectionRollbackBySessionKey[sessionKey]?.summary?.model == "original")
        let selected = await app.selectModel(option("b"))
        #expect(selected)
        #expect(app.isUpdatingModelSelection)
        #expect(app.modelSelectionRequestGenBySessionKey[sessionKey] == 2)
        #expect(app.sharedData.modelSelectionRollbackBySessionKey[sessionKey] == nil)
        gate.resume()
        _ = await pending.value
        #expect(!app.isUpdatingModelSelection)
        #expect(app.modelSelectionBySessionKey[sessionKey]?.selectedModel == "b")
        let effort = await app.selectEffort("high")
        #expect(effort)
        #expect(app.modelSummaryBySessionKey[sessionKey]?.effort == "high")
        app.chatError = "existing"
        let failed = await app.resetModelToDefault()
        #expect(!failed)
        #expect(app.chatError == "existing")
        #expect(app.modelUpdateError == "denied")
        let reset = await app.resetModelToDefault()
        #expect(reset)
        #expect(app.modelSummaryBySessionKey[sessionKey]?.model == "original")
        #expect(app.platformToast == "已恢复默认模型")
        #expect(app.modelUpdateError == nil)
        await app.taskScope.cancelAllAndWait()
    }

    @Test func cancelledOptimisticModelAndEffortMutationsRollBack() async throws {
        let modelGate = RequestGate()
        let effortGate = RequestGate()
        let f = try Fixture([
            Reply(initialJSON),
            Reply(confirmed("a"), gate: modelGate, cancelThrows: true),
            Reply(confirmed("original", effort: "high"), gate: effortGate, cancelThrows: true)
        ])
        let store = f.store
        await store.loadActiveModelSelection()
        #expect(store.modelSummaryBySessionKey[sessionKey]?.model == "original")
        #expect(store.modelSummaryBySessionKey[sessionKey]?.effort == "medium")

        let modelTask = Task { await store.selectModel(option("a")) }
        await modelGate.waitForRequest()
        #expect(store.modelSelectionBySessionKey[sessionKey]?.selectedModel == "a")
        modelTask.cancel()
        modelGate.resume()
        let modelResult = await modelTask.value
        #expect(!modelResult)
        #expect(store.modelSelectionBySessionKey[sessionKey]?.effectiveModel == "original")
        #expect(store.modelSummaryBySessionKey[sessionKey]?.model == "original")
        #expect(!store.isUpdatingModelSelection)
        #expect(f.toasts.isEmpty)
        #expect(f.chatErrors.isEmpty)

        let effortTask = Task { await store.selectEffort("high") }
        await effortGate.waitForRequest()
        #expect(store.modelSelectionBySessionKey[sessionKey]?.selectedEffort == "high")
        effortTask.cancel()
        effortGate.resume()
        let effortResult = await effortTask.value
        #expect(!effortResult)
        #expect(store.modelSelectionBySessionKey[sessionKey]?.effectiveEffort == "medium")
        #expect(store.modelSummaryBySessionKey[sessionKey]?.effort == "medium")
        #expect(!store.isUpdatingModelSelection)
        #expect(f.toasts.isEmpty)
        #expect(f.chatErrors.isEmpty)
    }
}
