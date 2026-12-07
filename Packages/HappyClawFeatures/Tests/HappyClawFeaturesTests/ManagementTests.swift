import Foundation
import Testing
import HappyClawKit
import HappyClawCore
@testable import HappyClawFeatures

private struct ManagementCredentials: CredentialStoring {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}
@MainActor
struct ManagementStoreTests {
    private func store() -> AppStore {
        let defaults = UserDefaults(suiteName: "management-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        return AppStore(keychain: ManagementCredentials(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(), autoRestore: false, enableWebSocket: false)
    }
    @Test func demoAgentLifecycleAndBuiltInRestrictions() async throws {
        let store = store().enteringDemoMode()
        var draft = AgentProfileDraft(); draft.name = "测试"; draft.identity_prompt = "身份"; draft.soul_prompt = "风格"; draft.tools_prompt = "工具"; draft.agents_prompt = "流程"
        #expect(await store.saveAgent(draft))
        let original = try #require(store.agentProfiles.first { $0.name == "测试" })
        #expect(original.soulPrompt == "风格" && original.agentsPrompt == "流程")
        draft.name = "更新"
        #expect(await store.saveAgent(draft, editing: original))
        #expect(store.agentProfiles.first { $0.id == original.id }?.name == "更新")
        await store.duplicateAgent(original)
        #expect(store.agentProfiles.contains { $0.name == "测试 副本" && $0.id != original.id })
        #expect(await store.deleteAgent(original))
        #expect(!store.agentProfiles.contains { $0.id == original.id })
        let builtIn = AgentProfile(id: "built", name: "内置", isBuiltIn: true)
        #expect(!(await store.deleteAgent(builtIn)))
        #expect(store.domainErrors["agentEdit"] != nil)
    }
    @Test func invalidDraftAndReadOnlyPermissionsAreVisible() async {
        let store = store()
        store.currentUser = UserPublic(id: "guest", username: "guest", role: "guest")
        #expect(!store.canManageCapabilities)
        #expect(!(await store.saveAgent(AgentProfileDraft())))
        #expect(store.domainErrors["agentEdit"] != nil)
        store.currentUser = UserPublic(id: "member", username: "member", role: "member")
        #expect(store.canManageCapabilities)
        let ws = WorkspaceGroup(jid: "w", name: "w", folder: "w")
        #expect(!store.canManageEnvironment(ws))
        var user = UserPublic(id: "ops", username: "ops", role: "member"); user.permissions = ["manage_group_env"]
        store.currentUser = user
        #expect(store.canManageEnvironment(ws))
        #expect(!store.canManageMCP(ManagedMCP(id: "m", source: "system")))
        #expect(store.canManageMCP(ManagedMCP(id: "m", source: "user")))
    }
    @Test func lateValueAndLateErrorNeverCrossLoginGeneration() async {
        let store = store()
        let started = AsyncStream<Void>.makeStream()
        let task = Task { await store.managementValue(key: "late") {
            started.continuation.yield(())
            try await Task.sleep(for: .milliseconds(40)); return "old account data"
        } }
        var iterator = started.stream.makeAsyncIterator(); _ = await iterator.next()
        _ = store.environment.replaceSession(ending: store.session, reason: .switch(revokeSession: false)); store.workflowBusyKeys = []
        #expect(await task.value == nil)
        #expect(store.domainErrors["late"] == nil)
        let errorStarted = AsyncStream<Void>.makeStream()
        let errorTask = Task { await store.managementValue(key: "lateError") { () async throws -> String in
            errorStarted.continuation.yield(())
            try await Task.sleep(for: .milliseconds(40)); throw ManagementLogic.ValidationError("旧账号错误")
        } }
        var errorIterator = errorStarted.stream.makeAsyncIterator(); _ = await errorIterator.next()
        _ = store.environment.replaceSession(ending: store.session, reason: .switch(revokeSession: false)); store.workflowBusyKeys = []
        #expect(await errorTask.value == nil)
        #expect(store.domainErrors["lateError"] == nil)
    }
    @Test func watchUsesOptionsAndNeverChangesPhoneComposer() async {
        let store = store().enteringDemoMode()
        let workspace = store.workspaces[0]
        let sid = store.sessionsByWorkspace[workspace.jid]![0].id
        let key = SessionAddress.runtimeJid(workspaceJid: workspace.jid, sessionId: sid)
        let question = StepQuestion(question: "选择一个", options: ["A", "B"])
        var reducer = StreamTurnReducer()
        reducer.apply(.init(eventType: "tool_use_start", toolName: "AskUserQuestion", questions: [question]))
        store.reducerBySessionKey[key] = reducer
        store.composerText = "iPhone 草稿"
        let content = store.watchContent
        #expect(content.identity == store.loginGeneration.uuidString)
        #expect(content.items.contains { $0.questions.first?.options == ["A", "B"] })
        let command = HCWatchCommand(identity: "old-login", itemID: "item", revision: "r", kind: .stop)
        #expect(await store.performWatchCommand(command) != nil)
        #expect(store.composerText == "iPhone 草稿")
        await store.signOut()
        let signedOut = store.currentOwner
        #expect(signedOut.watchContent.items.isEmpty && signedOut.watchContent.identity.isEmpty)
    }
}
