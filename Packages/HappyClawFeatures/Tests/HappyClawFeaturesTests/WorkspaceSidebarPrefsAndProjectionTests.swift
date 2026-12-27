import Foundation
import Testing
import HappyClawCore
import HappyClawKit
import HappyClawSession
@testable import HappyClawFeatures

@Suite("Workspace sidebar preferences and projection")
@MainActor
struct WorkspaceSidebarPrefsAndProjectionTests {
    private func defaults() throws -> UserDefaults {
        try #require(TestDefaults.suite(named: "io.happyclaw.sidebar.\(UUID().uuidString)"))
    }

    @Test("Namespaces round-trip independently and clearing memory leaves the saved snapshot intact")
    func persistenceAndRebinding() throws {
        let storage = try defaults()
        let prefs = WorkspaceSidebarPrefsStore(userDefaults: storage, namespace: "A", userId: " 42 ")
        prefs.toggleArchived("web:a")
        prefs.toggleAgentExpandedAll("agent")
        prefs.setCustomIcon("🎯", for: "web:a")
        prefs.rebindNamespace("B", userId: "42")
        #expect(prefs.archivedJids.isEmpty)
        #expect(prefs.expandedAllAgentIds.isEmpty)
        #expect(prefs.customIcons.isEmpty)
        prefs.setArchived(true, for: "web:b")
        prefs.rebindNamespace("A", userId: "42")
        #expect(prefs.archivedJids == ["web:a"])
        #expect(prefs.isAgentExpandedAll("agent"))
        #expect(prefs.customIcon(for: "web:a") == "🎯")
        prefs.clearInMemory()
        #expect(prefs.archivedJids.isEmpty)
        #expect(prefs.expandedAllAgentIds.isEmpty)
        #expect(prefs.customIcons.isEmpty)
        prefs.rebindNamespace("A", userId: " 42 ")
        #expect(prefs.archivedJids.isEmpty)
        let relaunched = WorkspaceSidebarPrefsStore(userDefaults: storage, namespace: "A", userId: "42")
        #expect(relaunched.archivedJids == ["web:a"])
        #expect(relaunched.expandedAllAgentIds == ["agent"])
        #expect(relaunched.customIcons == ["web:a": "🎯"])
    }

    @Test("Recreated account removes both the old user and legacy namespace blobs")
    func recreatedUser() throws {
        let storage = try defaults()
        let base = "happyclaw.sidebar_workspace_prefs.v1.same"
        let prefs = WorkspaceSidebarPrefsStore(userDefaults: storage, namespace: "same", userId: "  ")
        prefs.setArchived(true, for: "legacy")
        #expect(storage.data(forKey: base) != nil)
        prefs.rebindNamespace("same", userId: "old")
        #expect(prefs.archivedJids.isEmpty)
        prefs.setCustomIcon("🌱", for: "shared")
        #expect(storage.data(forKey: "\(base).uid.old") != nil)
        prefs.rebindNamespace("same", userId: "new")
        #expect(prefs.customIcons.isEmpty)
        prefs.rebindNamespace("same", userId: "old")
        #expect(prefs.customIcon(for: "shared") == "🌱")
        prefs.resetForAccountUserChange(previousUserId: "old", newUserId: "new")
        #expect(prefs.customIcons.isEmpty)
        #expect(storage.data(forKey: base) == nil)
        #expect(storage.data(forKey: "\(base).uid.old") == nil)
        prefs.toggleArchived("new-only")
        #expect(storage.data(forKey: "\(base).uid.new") != nil)
        prefs.rebindNamespace("same", userId: "old")
        #expect(prefs.archivedJids.isEmpty)
        #expect(prefs.customIcons.isEmpty)
    }

    @Test("Signed-out and ephemeral sessions neither read nor replace a saved snapshot")
    func nonPersistent() throws {
        let storage = try defaults()
        let live = WorkspaceSidebarPrefsStore(userDefaults: storage, namespace: "A", userId: "1")
        live.toggleArchived("saved")
        let ephemeral = WorkspaceSidebarPrefsStore(userDefaults: storage, namespace: "A", userId: "1", isPersistent: false)
        #expect(ephemeral.archivedJids.isEmpty)
        ephemeral.toggleArchived("demo")
        ephemeral.resetForAccountUserChange(previousUserId: "1", newUserId: "2")
        let signedOut = WorkspaceSidebarPrefsStore(userDefaults: storage, namespace: "signed-out")
        signedOut.toggleArchived("private")
        signedOut.rebindNamespace("A", userId: "1")
        #expect(signedOut.archivedJids == ["saved"])
        signedOut.rebindNamespace("signed-out")
        #expect(signedOut.archivedJids.isEmpty)
        #expect(storage.data(forKey: "happyclaw.sidebar_workspace_prefs.v1.signed-out") == nil)
    }

    @Test("Corrupt JSON recovers on the next save and icons accept only one pictographic grapheme")
    func recoveryAndIcons() throws {
        let storage = try defaults()
        storage.set(Data("broken".utf8), forKey: "happyclaw.sidebar_workspace_prefs.v1.A")
        let prefs = WorkspaceSidebarPrefsStore(userDefaults: storage, namespace: "A")
        #expect(prefs.customIcons.isEmpty)
        for invalid in ["", "A", "1", "✦", "🌱🌱", "🎯text"] {
            prefs.setCustomIcon(invalid, for: "w")
            #expect(prefs.customIcon(for: "w") == nil)
        }
        prefs.setCustomIcon("  👩🏽‍💻 ", for: "w")
        let restored = WorkspaceSidebarPrefsStore(userDefaults: storage, namespace: "A")
        #expect(restored.customIcon(for: "w") == "👩🏽‍💻")
        restored.setCustomIcon(nil, for: "w")
        let cleared = WorkspaceSidebarPrefsStore(userDefaults: storage, namespace: "A")
        #expect(cleared.customIcons.isEmpty)
    }

    private func withAccount(_ check: @MainActor (AppEnvironment, AccountSession) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let environment = AppEnvironment(
            keychain: InMemoryCredentialStore(), userDefaults: try defaults(), cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: StubHTTPTransport(), stateCacheDirectory: root.appendingPathComponent("cache"),
            localStoreRootDirectory: root.appendingPathComponent("store"), outboxDirectory: root.appendingPathComponent("outbox"),
            autoRestore: false, enableWebSocket: false, registerAsActive: false, wireSystemServices: false
        )
        let server = "https://sidebar.example"
        let account = environment.replaceSession(serverURL: server, username: "alex").next
        account.store.activateIdentity(serverURL: server, username: "alex")
        account.store.reconcileAuthenticatedAccountUser(UserPublic(id: "old", username: "alex"))
        do {
            try await check(environment, account)
        } catch {
            await account.close(reason: .cancelled).value
            throw error
        }
        await account.close(reason: .cancelled).value
    }

    @Test("Reconciliation resets same-username preferences and task state before the next mount")
    func authenticatedRecreation() async throws {
        try await withAccount { _, account in
            let store = account.store
            let prefs = account.workspaceSidebarPrefs
            prefs.setArchived(true, for: "web:a")
            prefs.setCustomIcon("🚀", for: "web:a")
            prefs.toggleAgentExpandedAll("agent")
            let base = "happyclaw.sidebar_workspace_prefs.v1.\(store.identityNamespace)"
            #expect(store.userDefaults.data(forKey: "\(base).uid.old") != nil)
            let task = SessionBackgroundTask(id: "t", taskType: "local_bash", title: "build",
                                             status: .running, startedAt: 10, updatedAt: 20)
            account.backgroundTasksStore.applySocketUpdate(workspaceJid: "web:a", sessionId: "s", tasks: [task])
            #expect(account.backgroundTasksStore.tasks(for: "web:a#agent:s").count == 1)
            store.reconcileAuthenticatedAccountUser(UserPublic(id: "new", username: "alex"))
            #expect(prefs.archivedJids.isEmpty)
            #expect(prefs.customIcons.isEmpty)
            #expect(prefs.expandedAllAgentIds.isEmpty)
            #expect(store.userDefaults.data(forKey: "\(base).uid.old") == nil)
            #expect(account.backgroundTasksStore.tasks(for: "web:a#agent:s").isEmpty)
            prefs.toggleArchived("web:b")
            account.markLive()
            #expect(prefs.archivedJids == ["web:b"])
            #expect(store.userDefaults.data(forKey: "\(base).uid.new") != nil)
        }
    }

    private func project(_ account: AccountSession, query: String = "") -> WorkspaceSidebarProjection {
        WorkspaceSidebarProjection(store: account.store, account: account, mode: .all, query: query, manualOpen: false)
    }

    @Test("Archived waiting work outranks unread and running work and targets the waiting session")
    func attentionPriority() async throws {
        try await withAccount { _, account in
            let store = account.store
            store.workspaces = ["run", "unread", "wait"].map { WorkspaceGroup(jid: "web:\($0)", name: $0, folder: $0) }
            account.workspaceSidebarPrefs.toggleArchived("web:wait")
            let shared = store.sharedData
            shared.runnerStates = ["web:run#agent:r": "running", "web:unread#agent:r": "running"]
            shared.systemUnreadCompletedAt = ["web:unread#agent:u": Date(), "web:wait#agent:u": Date()]
            shared.waitingQuestionSessionKeys.insert("web:wait#agent:w")
            let projection = project(account)
            #expect(projection.attention.items.compactMap(\.primarySignal) == [.waiting, .unread, .running])
            #expect(projection.attention.items.compactMap(\.targetSessionId) == ["w", "u", "r"])
            #expect(projection.attention.items.first?.isArchived == true)
            #expect(projection.archived.map(\.jid) == ["web:wait"])
            #expect(projection.groups.flatMap(\.workspaces).map(\.jid) == ["web:run", "web:unread"])
        }
    }

    @Test("Before the first run snapshot only unsuppressed running rows count")
    func runningFallback() async throws {
        try await withAccount { _, account in
            let store = account.store
            store.workspaces = [WorkspaceGroup(jid: "web:a", name: "A", folder: "a",
                                               addedAt: "2026-01-01T00:00:00Z", lastMessageTime: "invalid")]
            store.sessionsByWorkspace["web:a"] = ["a", "b", "c"].map {
                SessionInfo(id: $0, name: $0, status: "running", createdAt: "")
            }
            store.sharedData.hasSyncedActiveRunSnapshot = false
            store.sharedData.runnerStates["web:a#agent:a"] = "idle"
            store.sharedData.interruptedSessionKeys.insert("web:a#agent:b")
            let item = try #require(project(account).attention.items.first)
            #expect(item.targetSessionId == "c")
            #expect(item.lastActivityMs == 1_767_225_600_000)
            store.sharedData.hasSyncedActiveRunSnapshot = true
            #expect(project(account).attention.isEmpty)
        }
    }

    @Test("Agent names from the directory and the payload both retain all child rows", arguments: ["atlas", "legacy"])
    func agentNameSearch(query: String) async throws {
        try await withAccount { _, account in
            account.agentDirectory.seed([AgentProfile(id: "agent", name: "Atlas")])
            let workspace = WorkspaceGroup(jid: "web:a", name: "Repo", folder: "src",
                                           agentProfileId: "agent", agentProfileName: "Legacy")
            account.store.workspaces = [workspace]
            let sessions = [SessionInfo(id: "s", name: "Planning", createdAt: "")]
            account.store.sessionsByWorkspace = [workspace.jid: sessions]
            let projection = project(account, query: query)
            let group = try #require(projection.groups.first)
            let rows = HCWorkspaceDirectoryLayout.rows(
                workspaces: group.workspaces, sessionsByWorkspace: account.store.sessionsByWorkspace,
                trimmedQuery: query, isLoadingSessions: false, isWorkspaceExpanded: { _ in false },
                visibleSessionLimit: { _ in 0 }, initialSessionsPerWorkspace: 5,
                isWorkspaceMatchedByQuery: { projection.matchesWorkspaceHeader($0, query: query) }
            )
            let visible = rows.compactMap { row -> SessionInfo? in
                if case let .session(_, session) = row.kind { return session }
                return nil
            }
            #expect(visible == sessions)
        }
    }

    @Test("Deletion removes only the deleted session's attention signals")
    func deletedSession() async throws {
        try await withAccount { environment, account in
            account.store.workspaces = [WorkspaceGroup(jid: "web:a", name: "A", folder: "a")]
            let shared = account.store.sharedData
            let key = "web:a#agent:old"
            shared.waitingQuestionSessionKeys.insert(key)
            shared.usageLimitWaits[key] = UsageLimitWait(chatJid: "web:a", agentId: "old", resumeAt: nil)
            shared.systemRunFailures[key] = true
            shared.systemUnreadCompletedAt[key] = Date()
            shared.systemUnreadCompletedAt["web:a#agent:keep"] = Date()
            #expect(project(account).attention.items.first?.primarySignal == .waiting)
            await environment.handleDeletedSession(workspaceJid: "web:a", sessionId: "old")
            #expect(!shared.waitingQuestionSessionKeys.contains(key))
            #expect(shared.usageLimitWaits[key] == nil)
            #expect(shared.systemRunFailures[key] == nil)
            #expect(shared.systemUnreadCompletedAt[key] == nil)
            let remaining = try #require(project(account).attention.items.first)
            #expect(remaining.primarySignal == .unread)
            #expect(remaining.targetSessionId == "keep")
        }
    }
}
