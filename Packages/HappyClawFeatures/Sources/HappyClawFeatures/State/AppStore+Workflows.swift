import Foundation
import HappyClawCore
import HappyClawKit
#if os(iOS)
import UserNotifications
#elseif os(macOS)
import AppKit
#endif

@MainActor
extension AppStore {
    /// All workflow responses belong to the login that issued them.
    @discardableResult
    func workflowRequest<Value: Sendable>(key: String, fetch: () async throws -> Value,
                                          apply: (Value) -> Void) async -> Bool {
        let scope = taskScope
        guard !workflowBusyKeys.contains(key) else { return false }
        workflowBusyKeys.insert(key)
        domainErrors[key] = nil
        defer { if !scope.isClosed { workflowBusyKeys.remove(key) } }
        do {
            let value = try await fetch()
            guard scope.isActive else { return false }
            apply(value)
            return true
        } catch {
            guard scope.isActive else { return false }
            if let apiErr = error as? HappyClawAPIError, apiErr.knownCode == .conflict || apiErr.statusCode == 409 {
                domainErrors[key] = "内容已被其他会话修改。请重新加载最新版本后再编辑。"
            } else {
                domainErrors[key] = error.localizedDescription
            }
            return false
        }
    }

    public func loadAutomationRuns(id: String) async {
        guard let client = apiClient else { domainErrors["runs-" + id] = "尚未连接服务器"; return }
        let version = automationRunEventVersions[id, default: 0]
        await workflowRequest(key: "runs-" + id, fetch: { try await client.fetchAutomationRuns(id: id) }, apply: { fetched in
            guard automations.contains(where: { $0.id == id }) else { return }
            if automationRunEventVersions[id, default: 0] == version {
                automationRunsById[id] = fetched
            } else {
                // A live update that arrived during this fetch is newer than its REST snapshot.
                let current = automationRunsById[id] ?? []
                let known = Set(current.map(\.id))
                automationRunsById[id] = Array((current + fetched.filter { !known.contains($0.id) }).prefix(50))
            }
        })
    }
    public func cancelAutomationRun(id: String, run: AutomationRunRecord) async {
        guard let client = apiClient else { domainErrors["automationAction"] = "尚未连接服务器"; return }
        let scope = taskScope
        if await workflowRequest(key: "automationAction", fetch: { try await client.cancelAutomationRun(id: id, runId: run.id) }, apply: { _ in }), scope.isActive {
            await loadAutomationRuns(id: id)
        }
    }
    public func loadWorkItem(id: String) async {
        guard let client = apiClient else { domainErrors["workItem-" + id] = "尚未连接服务器"; return }
        await workflowRequest(key: "workItem-" + id, fetch: { try await client.fetchWorkItem(id: id) }, apply: { mergeWorkItem($0) })
    }
    public func actOnWorkItem(_ item: WorkItem, approve: Bool) async {
        guard let client = apiClient else { domainErrors["workItem-" + item.id] = "尚未连接服务器"; return }
        await workflowRequest(key: "workItem-" + item.id, fetch: { try await client.actOnWorkItem(id: item.id, approve: approve) }, apply: { mergeWorkItem($0) })
    }
    func mergeWorkItem(_ item: WorkItem) {
        workItems.removeAll { $0.id == item.id }; workItems.insert(item, at: 0)
        workItemDetailsById[item.id] = item
        if let wsJid = item.workspaceJid {
            var list = workspaceWorkItemsByJid[wsJid] ?? []
            list.removeAll { $0.id == item.id }
            list.append(item)
            workspaceWorkItemsByJid[wsJid] = list
        }
    }
    public func canDeleteMessage(_ message: ChatMessage) -> Bool {
        guard pendingOutgoing[message.id] == nil, let user = currentUser else { return false }
        return user.role == "admin" || (!message.isFromMe && message.sender == user.id)
    }
    public func deleteMessage(_ message: ChatMessage) async {
        guard canDeleteMessage(message) else { chatError = "你没有权限删除这条消息"; return }
        let key = message.chatJid
        let scope = taskScope
        guard let client = apiClient else { chatError = "尚未连接服务器"; return }
        let success = await workflowRequest(key: "deleteMessage", fetch: { try await client.deleteMessage(chatJid: key, messageId: message.id) }, apply: { _ in
            handleSocketEvent(.messageDeleted(chatJid: key, messageId: message.id))
        })
        guard scope.isActive else { return }
        if !success, let error = domainErrors["deleteMessage"] { chatError = error }
    }
    public func loadMemoryItem(_ item: WorkspaceMemoryItem, workspaceJid: String) async -> WorkspaceMemoryItem? {
        guard let client = apiClient else { domainErrors["memoryAction"] = "尚未连接服务器"; return nil }
        var value: WorkspaceMemoryItem?
        await workflowRequest(key: "memoryAction", fetch: { try await client.fetchMemoryItem(workspaceJid: workspaceJid, itemId: item.id) }, apply: { value = $0 })
        return value
    }
    public func loadMemoryVersions(_ item: WorkspaceMemoryItem, workspaceJid: String, cursor: String? = nil) async -> MemoryVersionPage? {
        guard let client = apiClient else { domainErrors["memoryVersions"] = "尚未连接服务器"; return nil }
        var page: MemoryVersionPage?
        await workflowRequest(key: "memoryVersions", fetch: { try await client.fetchMemoryVersions(workspaceJid: workspaceJid, itemId: item.id, cursor: cursor) }, apply: { page = $0 })
        return page
    }

    public var inboxItems: [PendingInboxItem] {
        var settledQuestions: [String: String] = [:]
        for (key, messages) in messagesBySessionKey {
            var stepsByTurn: [String: [StreamingStep]] = [:]
            for message in messages {
                if let turn = message.turnId { stepsByTurn[turn] = turnTracesByKey[turnTraceCacheKey(chatJid: key, turnId: turn)]?.resolvedSteps }
            }
            settledQuestions[key] = PendingInbox.unansweredQuestion(messages: messages, stepsByTurn: stepsByTurn)
        }
        return PendingInbox.build(workspaces: workspaces, sessions: sessionsByWorkspace, reducers: reducerBySessionKey,
            runnerStates: runnerStates, workItems: workItems, automations: automations, runs: automationRunsById, settledQuestions: settledQuestions)
    }
    public var pendingInboxCount: Int { inboxItems.filter { $0.kind != .running }.count }
    public var activeTodos: [TodoItem] {
        if !activeReducer.todos.isEmpty { return activeReducer.todos }
        for message in activeMessages.reversed() {
            if !message.isFromMe { break }
            for step in (message.steps ?? []).reversed() where step.toolName == "TodoWrite" {
                if let todos = TodoItem.fromToolInput(step.toolInput) { return todos }
            }
        }
        return []
    }
    public func openInboxSession(_ key: String) async {
        let (jid, sid) = SessionAddress.split(key)
        guard let sid else { showToast("该记录尚未关联会话"); return }
        chatInboxPresented = false
        await selectSession(workspaceJid: jid, sessionId: sid, switchToChat: true)
    }
    public func refreshInbox(
        skipWorkspacesRefresh: Bool = false,
        skipMessageSessionKeys: Set<String> = []
    ) async {
        let scope = taskScope
        guard apiClient != nil, !isRefreshingInbox else { return }
        isRefreshingInbox = true
        defer { if !scope.isClosed { isRefreshingInbox = false } }
        if !skipWorkspacesRefresh {
            await refreshWorkspaces()
            guard scope.isActive else { return }
        }
        await loadAutomationsAndWorkItemsIfNeeded(force: true)
        guard scope.isActive else { return }
        for automation in automations {
            await loadAutomationRuns(id: automation.id)
            guard scope.isActive else { return }
        }
        await refreshInboxQuestions(skipSessionKeys: skipMessageSessionKeys)
        guard scope.isActive else { return }
        updateLocalBadge(count: pendingInboxCount)
    }
    func updateLocalBadge(count: Int) {
        let count = pendingBadgeEnabled ? count : 0
        #if os(iOS)
        let scope = taskScope
        let generation = scope.id
        guard badgeRequestedCount != count || badgeRequestedGeneration != generation else { return }
        badgeRequestedCount = count
        badgeRequestedGeneration = generation
        let previous = badgeUpdateTask
        badgeUpdateTask = taskScope.spawnKeyed("badge-update") { [weak self] in
            await previous?.value
            guard let self, scope.isActive else { return }
            do { try await self.badgeAuthorization.setCount(count) }
            catch {
                guard scope.isActive else { return }
                self.badgeRequestedCount = nil
                self.domainErrors["badge"] = "更新本地角标失败：\(error.localizedDescription)"
            }
        }
        #elseif os(macOS)
        NSApp?.dockTile.badgeLabel = count > 0 ? String(count) : nil
        #endif
    }
}

extension AppStore {
    public func loadSessionCreationModels(workspaceJid: String) async {
        guard let client = apiClient else { domainErrors["sessionModels"] = "尚未连接服务器"; return }
        await workflowRequest(key: "sessionModels", fetch: { try await client.fetchModelOptions(workspaceJid: workspaceJid) }, apply: { modelOptionsByWorkspace[workspaceJid] = $0 })
    }
}

extension AppStore {
    public func markAutomationFailuresRead(id: String) async {
        let unread = (automationRunsById[id] ?? []).filter { $0.isFailure && $0.readAt == nil }.map(\.id)
        guard !unread.isEmpty else { return }
        func apply() {
            automationRunEventVersions[id, default: 0] &+= 1
            automationRunsById[id] = (automationRunsById[id] ?? []).map { run in
                var value = run
                if unread.contains(run.id) { value.readAt = ISO8601DateFormatter().string(from: Date()) }
                return value
            }
            updateLocalBadge(count: pendingInboxCount)
        }
        guard let client = apiClient else { domainErrors["automationAction"] = "尚未连接服务器"; return }
        await workflowRequest(key: "automationAction", fetch: { try await client.markAutomationRunsRead(id: id, runIds: unread) }, apply: { _ in apply() })
    }
}

private struct InboxSessionRead: Sendable {
    let workspaceJid: String
    let sessionId: String
    let key: String
    let reconcileGen: Int
    let liveGen: UInt64
    let page: (messages: [ChatMessage], hasMore: Bool)?
    let traces: [TurnTraceData]
    let error: String?
}

extension AppStore {
    /// Fetch each session's recent turn, with four sessions in flight at most.
    /// Persisted AskUserQuestion steps remain pending after the runner has settled.
    func refreshInboxQuestions(skipSessionKeys: Set<String> = []) async {
        let scope = taskScope
        guard let client = apiClient else { return }
        let addresses = workspaces.flatMap { workspace in
            (sessionsByWorkspace[workspace.jid] ?? []).compactMap { session -> (String, String)? in
                let key = SessionAddress.runtimeJid(workspaceJid: workspace.jid, sessionId: session.id)
                if skipSessionKeys.contains(key) { return nil }
                return (workspace.jid, session.id)
            }
        }
        var errors: [String] = []
        await withTaskGroup(of: InboxSessionRead.self) { group in
            var index = 0
            @MainActor func enqueue(_ address: (String, String)) {
                let (jid, sid) = address
                let key = SessionAddress.runtimeJid(workspaceJid: jid, sessionId: sid)
                let reconcileGen = authoritativeMessageReconcileGenBySessionKey[key] ?? 0
                let liveGen = currentLiveMessageGen(for: key)
                group.addTask {
                    do {
                        let page = try await client.fetchMessagesPage(workspaceJid: jid, sessionId: sid, limit: 50)
                        var traces: [TurnTraceData] = []
                        var seen: Set<String> = []
                        var traceError: String?
                        for message in page.messages.reversed() where !message.isHiddenFollowUpInTimeline {
                            if !message.isFromMe { break }
                            if message.hasTrace == true, let turn = message.turnId, seen.insert(turn).inserted {
                                do { traces.append(try await client.fetchTurnTrace(chatJid: key, turnId: turn)) }
                                catch { traceError = error.localizedDescription }
                            }
                        }
                        return InboxSessionRead(
                            workspaceJid: jid,
                            sessionId: sid,
                            key: key,
                            reconcileGen: reconcileGen,
                            liveGen: liveGen,
                            page: page,
                            traces: traces,
                            error: traceError
                        )
                    } catch {
                        return InboxSessionRead(
                            workspaceJid: jid,
                            sessionId: sid,
                            key: key,
                            reconcileGen: reconcileGen,
                            liveGen: liveGen,
                            page: nil,
                            traces: [],
                            error: error.localizedDescription
                        )
                    }
                }
            }
            while index < min(4, addresses.count) { enqueue(addresses[index]); index += 1 }
            for await result in group {
                guard scope.isActive else { group.cancelAll(); return }
                let sessionStillExists = sessionsByWorkspace[result.workspaceJid]?.contains(where: { $0.id == result.sessionId }) == true
                let currentReconcileGen = authoritativeMessageReconcileGenBySessionKey[result.key] ?? 0
                if let page = result.page,
                   sessionStillExists,
                   currentReconcileGen == result.reconcileGen {
                    _ = reconcileLatestMessagesPage(
                        fresh: page.messages,
                        hasMore: page.hasMore,
                        for: result.key,
                        startedAtLiveGen: result.liveGen
                    )
                    for trace in result.traces {
                        turnTracesByKey[turnTraceCacheKey(chatJid: result.key, turnId: trace.turnId)] = trace
                    }
                }
                if let error = result.error { errors.append(error) }
                if index < addresses.count { enqueue(addresses[index]); index += 1 }
            }
        }
        guard scope.isActive else { return }
        domainErrors["inboxQuestions"] = errors.isEmpty ? nil : "部分会话提问同步失败（\(errors.count)）：\(errors.first ?? "")"
    }
    func loadInboxTrace(chatJid: String, turnId: String) async {
        guard let client = apiClient else { return }
        let key = turnTraceCacheKey(chatJid: chatJid, turnId: turnId)
        await workflowRequest(key: "inboxTrace-" + key, fetch: { try await client.fetchTurnTrace(chatJid: chatJid, turnId: turnId) }, apply: { turnTracesByKey[key] = $0 })
    }
}
