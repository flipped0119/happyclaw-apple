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

extension WorkspaceSidebarPrefsAndProjectionTests {
    private func installIconClient(_ account: AccountSession, transport: StubHTTPTransport) throws {
        let url = try #require(URL(string: "https://icons.example"))
        account.store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "test", transport: transport)
        account.store.workspaces = [WorkspaceGroup(jid: "w", name: "W", folder: "f", iconEmoji: "🌱")]
        account.workspaceSidebarPrefs.setCustomIcon("💻", for: "w")
    }

    @Test(arguments: [200, 403])
    func optimisticClear(status: Int) async throws {
        try await withAccount { _, account in
            let transport = StubHTTPTransport { request in
                await MainActor.run {
                    let ws = account.store.workspaces.first!
                    #expect(ws.iconEmoji == nil)
                    #expect(ws.iconEmojiKnown == true)
                    // Optimistic clear resolves without legacy fallback while keeping durable prefs intact until confirmed.
                    #expect(HCWorkspaceIconResolver.resolve(ws, customIcon: account.workspaceSidebarPrefs.customIcon(for: "w"), showsAgentAvatar: false) == .automatic(.folder))
                    #expect(account.workspaceSidebarPrefs.customIcon(for: "w") == "💻")
                }
                return StubHTTPTransport.response(for: request, status: status, body: #"{"icon_emoji":null}"#)
            }
            try installIconClient(account, transport: transport)
            let result = await account.updateWorkspaceIcon(jid: "w", iconEmoji: "  ")
            if status == 200 {
                let value = try result.get()
                #expect(value == nil)
                #expect(account.store.workspaces.first?.iconEmoji == nil)
                #expect(account.workspaceSidebarPrefs.customIcons.isEmpty)
            } else {
                #expect(throws: HappyClawAPIError.self) { try result.get() }
                #expect(account.store.workspaces.first?.iconEmoji == "🌱")
                #expect(account.workspaceSidebarPrefs.customIcon(for: "w") == "💻")
                #expect(account.store.platformToast?.contains("失败") == true)
            }
        }
    }

    @Test(arguments: [200, 500])
    func newerIconWins(staleStatus: Int) async throws {
        try await withAccount { _, account in
            let started = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()
            let patchBodies = LockedBox<[String]>([])
            let transport = StubHTTPTransport { request in
                let raw = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
                let count = patchBodies.withLock { list -> Int in
                    list.append(raw)
                    return list.count
                }
                if count == 1 {
                    started.continuation.finish()
                    for await _ in release.stream {}
                    return StubHTTPTransport.response(for: request, status: staleStatus, body: #"{"icon_emoji":"🐛"}"#)
                }
                return StubHTTPTransport.response(for: request, body: #"{"iconEmoji":" 👩🏽‍💻 "}"#)
            }
            try installIconClient(account, transport: transport)
            let first = Task { await account.updateWorkspaceIcon(jid: "w", iconEmoji: " 🐛 ") }
            for await _ in started.stream {}
            #expect(account.store.workspaces.first?.iconEmoji == "🐛")
            #expect(account.workspaceSidebarPrefs.customIcon(for: "w") == "💻")
            // Intermediate edit ("🎯") is superseded before first finishes -> coalesced, never sent.
            let superseded = Task { await account.updateWorkspaceIcon(jid: "w", iconEmoji: "🎯") }
            await Task.yield()
            let second = Task { await account.updateWorkspaceIcon(jid: "w", iconEmoji: "🚀") }
            await Task.yield()
            // Serialized queue holds second PATCH until first finishes, while showing optimistic 🚀 immediately.
            #expect(account.store.workspaces.first?.iconEmoji == "🚀")
            #expect(patchBodies.value.count == 1)
            release.continuation.finish()
            _ = await first.value
            _ = await superseded.value
            let result = await second.value
            let echo = try result.get()
            #expect(echo == "👩🏽‍💻")
            #expect(patchBodies.value.count == 2)
            #expect(account.store.workspaces.first?.iconEmoji == echo)
            #expect(account.workspaceSidebarPrefs.customIcons.isEmpty)
            #expect(account.store.platformToast == nil)
        }
    }

    @Test(arguments: [200, 403])
    func overlappingIconRollback(firstStatus: Int) async throws {
        try await withAccount { _, account in
            let started = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()
            let callCount = LockedBox(0)
            let transport = StubHTTPTransport { request in
                let index = callCount.withLock { n -> Int in n += 1; return n }
                if index == 1 {
                    started.continuation.finish()
                    for await _ in release.stream {}
                    return StubHTTPTransport.response(for: request, status: firstStatus, body: #"{"icon_emoji":"🐛"}"#)
                }
                await MainActor.run {
                    #expect(account.store.workspaces.first?.iconEmoji == "🚀")
                    #expect(account.workspaceSidebarPrefs.customIcon(for: "w") == (firstStatus == 200 ? nil : "💻"))
                }
                return StubHTTPTransport.response(for: request, status: 403, body: "{}")
            }
            try installIconClient(account, transport: transport)
            let first = Task { await account.updateWorkspaceIcon(jid: "w", iconEmoji: "🐛") }
            for await _ in started.stream {}
            let second = Task { await account.updateWorkspaceIcon(jid: "w", iconEmoji: "🚀") }
            await Task.yield()
            release.continuation.finish()
            _ = await first.value
            let result = await second.value
            #expect(throws: HappyClawAPIError.self) { try result.get() }
            #expect(account.store.workspaces.first?.iconEmoji == (firstStatus == 200 ? "🐛" : "🌱"))
            #expect(account.workspaceSidebarPrefs.customIcon(for: "w") == (firstStatus == 200 ? nil : "💻"))
        }
    }

    @Test func userIdChangeResetsIconEditState() async throws {
        try await withAccount { _, account in
            let started = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()
            let transport = StubHTTPTransport { request in
                started.continuation.finish()
                for await _ in release.stream {}
                return StubHTTPTransport.response(for: request, status: 200, body: #"{"icon_emoji":"🐛"}"#)
            }
            try installIconClient(account, transport: transport)
            let oldTask = Task { await account.updateWorkspaceIcon(jid: "w", iconEmoji: "🐛") }
            for await _ in started.stream {}
            // User ID recreated mid-flight -> iconEdits must reset for the new user.
            account.store.reconcileAuthenticatedAccountUser(UserPublic(id: "new-user", username: "alex"))
            #expect(account.iconEdits.isEmpty)
            account.store.workspaces = [WorkspaceGroup(jid: "w", name: "W", folder: "f", iconEmoji: "🎯")]
            transport.handler = { StubHTTPTransport.response(for: $0, status: 403, body: "{}") }
            let newResult = await account.updateWorkspaceIcon(jid: "w", iconEmoji: "🚀")
            #expect(throws: HappyClawAPIError.self) { try newResult.get() }
            // Rollback must restore new user's baseline ("🎯"), never previous user's icon ("🌱"/"🐛").
            #expect(account.store.workspaces.first?.iconEmoji == "🎯")
            release.continuation.finish()
            _ = await oldTask.value
            #expect(account.store.workspaces.first?.iconEmoji == "🎯")
        }
    }

    @Test func sessionCloseDuringIconEditPreservesDurableLegacyPref() async throws {
        try await withAccount { _, account in
            let started = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()
            let transport = StubHTTPTransport { request in
                if request.httpMethod == "PATCH" {
                    started.continuation.finish()
                    for await _ in release.stream {}
                    return StubHTTPTransport.response(for: request, status: 500, body: "{}")
                }
                return StubHTTPTransport.response(for: request, status: 200, body: "{}")
            }
            try installIconClient(account, transport: transport)
            let defaults = account.store.userDefaults
            let ns = account.store.identityNamespace
            let task = Task { await account.updateWorkspaceIcon(jid: "w", iconEmoji: nil) }
            for await _ in started.stream {}
            await account.close(reason: .switchAccount).value
            release.continuation.finish()
            _ = await task.value
            let reloaded = WorkspaceSidebarPrefsStore(userDefaults: defaults, namespace: ns, userId: "old")
            #expect(reloaded.customIcon(for: "w") == "💻")
        }
    }

    @Test func cancelledIconEditRestoresLegacy() async throws {
        try await withAccount { _, account in
            try installIconClient(account, transport: StubHTTPTransport { _ in throw CancellationError() })
            await account.updateWorkspaceIcon(jid: "w", iconEmoji: "🌐")
            #expect(account.store.workspaces.first?.iconEmoji == "🌱")
            #expect(account.workspaceSidebarPrefs.customIcon(for: "w") == "💻")
            #expect(account.store.platformToast == nil)
        }
    }

    @Test(arguments: [true, false])
    func activeSessionRows(expanded: Bool) async throws {
        try await withAccount { _, account in
            let ws = WorkspaceGroup(jid: "web:w", name: "W", folder: "")
            let store = account.store
            store.workspaces = [ws]
            let active = ["run", "stop", "error", "question", "answer", "unread", "failure", "usage"]
            store.sessionsByWorkspace[ws.jid] = (["idle"] + active).map {
                SessionInfo(id: $0, name: $0, status: $0 == "error" ? "error" : "idle", createdAt: "")
            }
            let shared = store.sharedData
            shared.runnerStates["web:w#agent:run"] = "running"
            shared.stoppingSessionKeys.insert("web:w#agent:stop")
            shared.waitingQuestionSessionKeys.insert("web:w#agent:question")
            shared.workItemsStore.merge(WorkItem(
                id: "answer-item", title: "等待回答", status: "open", workspaceName: ws.name,
                updatedAt: "2026-12-05T10:10:00Z", workspaceJid: ws.jid, agentId: "answer", stage: "answer",
                attention: "请选择发布通道"
            ))
            shared.systemUnreadCompletedAt["web:w#agent:unread"] = Date()
            shared.systemRunFailures["web:w#agent:failure"] = true
            shared.usageLimitWaits["web:w#agent:usage"] = UsageLimitWait(chatJid: ws.jid, agentId: "usage", resumeAt: nil)
            let projection = WorkspaceSidebarProjection(store: store, account: account, mode: .active, query: "", manualOpen: false)
            let rows = HCWorkspaceDirectoryLayout.rows(
                workspaces: [ws], sessionsByWorkspace: store.sessionsByWorkspace, trimmedQuery: "",
                isLoadingSessions: false, isWorkspaceExpanded: { _ in expanded }, visibleSessionLimit: { _ in 10 },
                initialSessionsPerWorkspace: 10, unloadedSessionCount: { _ in 99 }, foldsIdleWhenCollapsed: true,
                activeSessionsOnly: projection.activeSessionsOnly, isActive: projection.isActive,
                isRunning: projection.isRunningOrStopping
            )
            #expect(rows.count == active.count + 1)
            let ids = rows.compactMap { row -> String? in
                if case .session(_, let session) = row.kind { return session.id }
                return nil
            }
            #expect(ids == active)

            // Combined search + active mode must NOT match a workspace solely through an idle session's name.
            store.sessionsByWorkspace[ws.jid] = [
                SessionInfo(id: "run", name: "ActiveWork", status: "idle", createdAt: ""),
                SessionInfo(id: "idle-secret", name: "IdleOnlyKeyword", status: "idle", createdAt: "")
            ]
            let combined = WorkspaceSidebarProjection(store: store, account: account, mode: .active, query: "IdleOnlyKeyword", manualOpen: false)
            #expect(combined.groups.isEmpty)
        }
    }

    @Test func unloadedActiveSessionEmitsLoadMoreInActiveFilter() async throws {
        try await withAccount { _, account in
            let ws = WorkspaceGroup(jid: "web:w", name: "W", folder: "")
            let store = account.store
            store.workspaces = [ws]
            // Page 1 only has an idle session; a running session lives on an unloaded later page.
            store.sessionsByWorkspace[ws.jid] = [SessionInfo(id: "idle-1", name: "Idle", status: "idle", createdAt: "")]
            store.sharedData.runnerStates["web:w#agent:page2-runner"] = "running"
            let projection = WorkspaceSidebarProjection(store: store, account: account, mode: .active, query: "", manualOpen: false)
            #expect(projection.unloadedActiveSessionCount(in: ws.jid) == 1)
            let rows = HCWorkspaceDirectoryLayout.rows(
                workspaces: [ws], sessionsByWorkspace: store.sessionsByWorkspace, trimmedQuery: "",
                isLoadingSessions: false, isWorkspaceExpanded: { _ in true }, visibleSessionLimit: { _ in 10 },
                initialSessionsPerWorkspace: 10, unloadedSessionCount: { _ in 25 },
                unloadedActiveSessionCount: { projection.unloadedActiveSessionCount(in: $0) },
                foldsIdleWhenCollapsed: true, activeSessionsOnly: projection.activeSessionsOnly,
                isActive: projection.isActive, isRunning: projection.isRunningOrStopping
            )
            // Must surface a showMore row for the 1 unloaded active session (not the 25 idle ones).
            let showMoreRows = rows.filter {
                if case .showMore = $0.kind { return true }
                return false
            }
            #expect(showMoreRows.count == 1)
            #expect(showMoreRows.first?.fetchServerPageImmediately == true)
            if case let .showMore(_, remaining)? = showMoreRows.first?.kind {
                #expect(remaining == 1)
            }

            // First Show More tap with 50 idle sessions loaded must page the server immediately (not just bump limit).
            let requestedPages = LockedBox<[String]>([])
            let pageTransport = StubHTTPTransport { request in
                if let path = request.url?.path, path.contains("/agents") {
                    requestedPages.withLock { $0.append(request.url?.query ?? "") }
                    return StubHTTPTransport.response(for: request, body: #"{"agents":[{"id":"page2-runner","name":"Runner","status":"running","created_at":"2026-12-06T00:00:00Z"}],"has_more":false,"total":51}"#)
                }
                return StubHTTPTransport.response(for: request, body: "{}")
            }
            store.apiClient = HappyClawAPIClient(baseURL: try #require(URL(string: "https://paging.example")), sessionToken: "t", transport: pageTransport)
            store.sessionsByWorkspace[ws.jid] = (0..<50).map {
                SessionInfo(id: "idle-\($0)", name: "Idle \($0)", status: "idle", createdAt: "")
            }
            store.sessionPageStateByWorkspace[ws.jid] = SessionPageState(total: 51, hasMore: true)
            let loadTask = HCWorkspaceDirectoryLayout.performShowMore(in: ws.jid, fetchServerPageImmediately: true, store: store)
            await loadTask?.value
            #expect(requestedPages.value.count == 1)
            #expect(store.sessionsByWorkspace[ws.jid]?.contains { $0.id == "page2-runner" } == true)
        }
    }

    @Test func workspaceRefreshDoesNotOverwriteNewerConfirmedIconAndScopeCloseCancelsStalledPatch() async throws {
        try await withAccount { _, account in
            let patchStarted = AsyncStream<Void>.makeStream()
            let patchRelease = AsyncStream<Void>.makeStream()
            let transport = StubHTTPTransport { request in
                if request.httpMethod == "PATCH" {
                    patchStarted.continuation.finish()
                    return try await withTaskCancellationHandler {
                        for await _ in patchRelease.stream {}
                        return StubHTTPTransport.response(for: request, body: #"{"icon_emoji":"🚀"}"#)
                    } onCancel: {
                        patchRelease.continuation.finish()
                    }
                }
                return StubHTTPTransport.response(for: request, body: "{}")
            }
            try installIconClient(account, transport: transport)
            // Refresh started AFTER optimistic PATCH began (while PATCH is still in flight) must also preserve 🚀 once PATCH confirms.
            let editTask = Task { await account.updateWorkspaceIcon(jid: "w", iconEmoji: "🚀") }
            for await _ in patchStarted.stream {}
            let inFlightRefreshRevs = account.captureWorkspaceIconRevisions()
            patchRelease.continuation.finish()
            let confirmed = await editTask.value
            #expect((try? confirmed.get()) == "🚀")
            let staleFetched = [WorkspaceGroup(jid: "w", name: "W", folder: "f", iconEmoji: "🌱")]
            let reconciled = account.reconcileRefreshedWorkspaces(staleFetched, sinceIconRevisions: inFlightRefreshRevs)
            #expect(reconciled.first?.iconEmoji == "🚀")

            // Caller cancelling a queued icon edit cancels the queued PATCH and restores confirmed icon.
            let firstStarted = AsyncStream<Void>.makeStream()
            let firstRelease = AsyncStream<Void>.makeStream()
            let patchCount = LockedBox(0)
            transport.handler = { request in
                if request.httpMethod == "PATCH" {
                    let n = patchCount.withLock { c -> Int in c += 1; return c }
                    if n == 1 {
                        firstStarted.continuation.finish()
                        for await _ in firstRelease.stream {}
                        return StubHTTPTransport.response(for: request, body: #"{"icon_emoji":"🐛"}"#)
                    }
                    return StubHTTPTransport.response(for: request, body: #"{"icon_emoji":"🧪"}"#)
                }
                return StubHTTPTransport.response(for: request, body: "{}")
            }
            let firstEdit = Task { await account.updateWorkspaceIcon(jid: "w", iconEmoji: "🐛") }
            for await _ in firstStarted.stream {}
            let queuedEdit = Task { await account.updateWorkspaceIcon(jid: "w", iconEmoji: "🧪") }
            await Task.yield()
            queuedEdit.cancel()
            firstRelease.continuation.finish()
            _ = await firstEdit.value
            _ = await queuedEdit.value
            #expect(patchCount.value == 1)
            #expect(account.iconEdits["w"]?.inFlightTask == nil)
            #expect(account.store.workspaces.first?.iconEmoji == "🐛")

            // Stalled PATCH launched via taskScope.spawn cancels immediately when account closes.
            let stalledStarted = AsyncStream<Void>.makeStream()
            let stalledRelease = AsyncStream<Void>.makeStream()
            transport.handler = { request in
                if request.httpMethod == "PATCH" {
                    stalledStarted.continuation.finish()
                    return try await withTaskCancellationHandler {
                        for await _ in stalledRelease.stream {}
                        throw CancellationError()
                    } onCancel: {
                        stalledRelease.continuation.finish()
                    }
                }
                return StubHTTPTransport.response(for: request, body: "{}")
            }
            _ = account.taskScope.spawn {
                _ = await account.updateWorkspaceIcon(jid: "w", iconEmoji: "🧪")
            }
            for await _ in stalledStarted.stream {}
            await account.close(reason: .switchAccount).value
            #expect(account.isClosed)
        }
    }

    @Test(arguments: [true, false])
    func editIconCapability(readOnly: Bool) {
        let ws = WorkspaceGroup(jid: "w", name: "W", folder: "", isHome: true, readOnly: readOnly)
        let actions = HCWorkspaceDirectorySwipeScope.workspace(workspace: ws, canDeleteAndPin: false)
            .resolvedActions(capabilities: HCDirectoryActionCapabilities(hasSetWorkspaceIcon: true))
        #expect(actions.contextMenu.contains { $0.id == .setWorkspaceIcon } == !readOnly)
    }

    @Test func activeModePreservesWorkItemGrouping() async throws {
        try await withAccount { _, account in
            let ws = WorkspaceGroup(jid: "web:w", name: "W", folder: "")
            let store = account.store
            store.workspaces = [ws]
            store.sessionsByWorkspace[ws.jid] = [
                SessionInfo(id: "idle-chat", name: "Idle", createdAt: ""),
                SessionInfo(id: "idle-worker", name: "Idle Worker", createdAt: "", sourceKind: "work_item"),
                SessionInfo(id: "run-worker", name: "Run Worker", createdAt: "", sourceKind: "work_item")
            ]
            store.sharedData.runnerStates["web:w#agent:run-worker"] = "running"
            let projection = WorkspaceSidebarProjection(store: store, account: account, mode: .active, query: "", manualOpen: false)
            let rows = HCWorkspaceDirectoryLayout.rows(
                workspaces: [ws], sessionsByWorkspace: store.sessionsByWorkspace, trimmedQuery: "",
                isLoadingSessions: false, isWorkspaceExpanded: { _ in true }, visibleSessionLimit: { _ in 10 },
                initialSessionsPerWorkspace: 10, unloadedSessionCount: { _ in 5 }, foldsIdleWhenCollapsed: true,
                activeSessionsOnly: projection.activeSessionsOnly, isActive: projection.isActive,
                isRunning: projection.isRunningOrStopping,
                groupWorkItems: true, forceExpandWorkItems: true
            )
            let workerIds = rows.compactMap { row -> String? in
                if case .workItemSession(_, let session) = row.kind { return session.id }
                return nil
            }
            #expect(workerIds == ["run-worker"])
            #expect(rows.contains { if case .workItemGroupHeader = $0.kind { return true }; return false })
            #expect(!rows.contains { if case .showMore = $0.kind { return true }; return false })
        }
    }
}
