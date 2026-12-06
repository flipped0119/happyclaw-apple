import Foundation
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

/// Named result struct for bounded-concurrency workspace session warm-up.
/// Avoids returning a `(String, Result<...>)` tuple across `do`/`catch` inside `TaskGroup.addTask`,
/// which triggers the Swift 6.3–6.4 `-O` LLVM DSE coroutine miscompile (`swiftlang/swift#93208`).
private struct WorkspaceSessionsFetchResult: Sendable {
    let workspaceJid: String
    let sessions: [SessionInfo]?
    let errorMessage: String?
}

@MainActor
extension AppStore {
    // MARK: - Workspaces & Chat

    @inline(never)
    nonisolated private static func fetchWorkspaceSessionsResult(
        client: HappyClawAPIClient,
        workspaceJid: String
    ) async -> WorkspaceSessionsFetchResult {
        let sessions: [SessionInfo]?
        let errorMessage: String?
        do {
            sessions = try await client.fetchSessions(workspaceJid: workspaceJid)
            errorMessage = nil
        } catch {
            sessions = nil
            errorMessage = error.localizedDescription
        }
        return WorkspaceSessionsFetchResult(
            workspaceJid: workspaceJid,
            sessions: sessions,
            errorMessage: errorMessage
        )
    }

    public func refreshWorkspaces() async {
        guard !isDemoMode, let client = apiClient else { return }
        await refreshCoalescer.run(key: "workspaces", ttl: 5, force: true) {
            self.isLoadingSessions = true
            defer { self.isLoadingSessions = false }

            do {
                let (list, bundledSessions) = try await client.fetchWorkspacesWithSessions(includeSessions: true)
                self.workspaces = list
                HCStateCache.saveIfChanged("workspaces", value: list, in: self.stateCacheDirectory)

                let savedWs = self.userDefaults.string(forKey: Self.lastWorkspaceDefaultsKey)
                let priorityJid = self.selectedWorkspaceJid
                    ?? (savedWs.flatMap { id in list.contains(where: { $0.jid == id }) ? id : nil })
                    ?? list.first?.jid
                if let priorityJid, self.expandedWorkspaces.isEmpty {
                    self.expandedWorkspaces.insert(priorityJid)
                    self.userDefaults.set(Array(self.expandedWorkspaces), forKey: Self.expandedWorkspacesDefaultsKey)
                }

                // Fast path: server returned `sessions_by_group` in the same round trip (1 RTT total).
                var firstError: String?
                if let bundledSessions {
                    var pinsMutated = false
                    for (jid, sessions) in bundledSessions {
                        self.sessionsByWorkspace[jid] = sessions
                        if self.reconcileServerSessionPins(workspaceJid: jid, sessions: sessions, pushCloud: false) {
                            pinsMutated = true
                        }
                    }
                    if pinsMutated {
                        self.pushCloudSnapshotIfEnabled()
                    }
                    HCStateCache.saveIfChanged("sessions_by_workspace", value: self.sessionsByWorkspace, in: self.stateCacheDirectory)
                } else if let priorityJid {
                    // Fallback for older servers: fetch priority workspace first so chat paints immediately.
                    do {
                        let prioritySessions = try await client.fetchSessions(workspaceJid: priorityJid)
                        self.sessionsByWorkspace[priorityJid] = prioritySessions
                        self.reconcileServerSessionPins(workspaceJid: priorityJid, sessions: prioritySessions)
                        HCStateCache.saveIfChanged("sessions_by_workspace", value: self.sessionsByWorkspace, in: self.stateCacheDirectory)
                    } catch {
                        firstError = error.localizedDescription
                    }
                }

                // Select & hydrate the active conversation immediately without waiting for other workspaces.
                // Important: even when `selectedWorkspaceJid` was restored from SWR disk cache, we MUST
                // refresh the active session so its messages, model selection, and follow-ups stay live.
                if self.selectedWorkspaceJid == nil {
                    let savedSession = self.userDefaults.string(forKey: Self.lastSessionDefaultsKey)
                    if let savedWs,
                       list.contains(where: { $0.jid == savedWs }),
                       let savedSession,
                       self.sessionsByWorkspace[savedWs]?.contains(where: { $0.id == savedSession }) == true {
                        await self.selectSession(workspaceJid: savedWs, sessionId: savedSession)
                    } else if let targetWs = priorityJid ?? list.first?.jid {
                        self.selectedWorkspaceJid = targetWs
                        if let firstSession = self.sessionsByWorkspace[targetWs]?.first {
                            await self.selectSession(workspaceJid: targetWs, sessionId: firstSession.id)
                        }
                    }
                } else if let activeWs = self.selectedWorkspaceJid {
                    let resolvedWs = list.contains(where: { $0.jid == activeWs }) ? activeWs : (list.first?.jid ?? activeWs)
                    self.selectedWorkspaceJid = resolvedWs
                    if let activeSid = self.selectedSessionId,
                       self.sessionsByWorkspace[resolvedWs]?.contains(where: { $0.id == activeSid }) == true {
                        await self.selectSession(workspaceJid: resolvedWs, sessionId: activeSid)
                    } else if let firstSession = self.sessionsByWorkspace[resolvedWs]?.first {
                        await self.selectSession(workspaceJid: resolvedWs, sessionId: firstSession.id)
                    } else {
                        self.selectedSessionId = nil
                        await self.loadActiveModelSelection(force: false)
                    }
                }

                // Step B (only when server did not bundle sessions): warm up remaining workspaces with bounded concurrency.
                let remainingJids = bundledSessions == nil ? list.map(\.jid).filter { $0 != priorityJid } : []
                if !remainingJids.isEmpty {
                    let maxConcurrent = 3
                    var nextIndex = 0
                    await withTaskGroup(of: WorkspaceSessionsFetchResult.self) { group in
                        while nextIndex < min(maxConcurrent, remainingJids.count) {
                            let jid = remainingJids[nextIndex]
                            nextIndex += 1
                            group.addTask {
                                await Self.fetchWorkspaceSessionsResult(client: client, workspaceJid: jid)
                            }
                        }
                        for await result in group {
                            if let sessions = result.sessions {
                                self.sessionsByWorkspace[result.workspaceJid] = sessions
                                self.reconcileServerSessionPins(workspaceJid: result.workspaceJid, sessions: sessions, pushCloud: false)
                            } else if let errorMessage = result.errorMessage, firstError == nil {
                                firstError = errorMessage
                            }
                            if nextIndex < remainingJids.count {
                                let nextJid = remainingJids[nextIndex]
                                nextIndex += 1
                                group.addTask {
                                    await Self.fetchWorkspaceSessionsResult(client: client, workspaceJid: nextJid)
                                }
                            }
                        }
                    }
                    HCStateCache.saveIfChanged("sessions_by_workspace", value: self.sessionsByWorkspace, in: self.stateCacheDirectory)
                }

                if self.sessionsByWorkspace.values.allSatisfy(\.isEmpty), let firstError {
                    self.chatError = "加载会话列表失败：\(firstError)"
                }

                if let apnsHex = APNsPushCenter.shared.deviceTokenHex {
                    await self.syncAPNsTokenToServer(apnsHex)
                }
                return true
            } catch {
                self.chatError = error.localizedDescription
                return false
            }
        }
    }

    public func createWorkspace(
        name: String,
        folder: String = "",
        executionMode: String = "host",
        customCwd: String? = nil,
        workMode: String = "single"
    ) async {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedFolder = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCwd = customCwd?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveCwd = (executionMode == "host" && trimmedCwd?.isEmpty == false) ? trimmedCwd : nil
        let effectiveWorkMode = (workMode == "multi") ? "multi" : "single"
        guard !trimmedName.isEmpty else { return }

        if isDemoMode {
            let effectiveFolder = trimmedFolder.isEmpty
                ? trimmedName.lowercased().replacingOccurrences(of: " ", with: "-")
                : trimmedFolder
            let ws = WorkspaceGroup(
                jid: "web:\(UUID().uuidString.prefix(8).lowercased())",
                name: trimmedName,
                folder: effectiveFolder,
                interactionMode: "assistant",
                workMode: effectiveWorkMode,
                kind: "workspace",
                isHome: false,
                isMyHome: false,
                executionMode: executionMode,
                agentProfileName: "HappyClaw",
                agentProfileAvatarEmoji: "✦",
                lastMessageTime: ISO8601DateFormatter().string(from: Date()),
                customCwd: effectiveCwd
            )
            workspaces.append(ws)
            expandedWorkspaces.insert(ws.jid)
            await createSession(in: ws.jid)
            showToast("已创建工作区「\(trimmedName)」")
            return
        }

        guard let client = apiClient else { return }
        do {
            let created = try await client.createWorkspace(
                name: trimmedName,
                folder: trimmedFolder.isEmpty ? nil : trimmedFolder,
                executionMode: executionMode,
                customCwd: effectiveCwd,
                workMode: effectiveWorkMode
            )
            await refreshWorkspaces()
            expandedWorkspaces.insert(created.jid)
            showToast("已创建工作区「\(created.name)」")
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func updateWorkspaceWorkMode(jid: String, workMode: String) async {
        let normalized = (workMode == "multi") ? "multi" : "single"
        if isDemoMode {
            workspaces = workspaces.map { ws in
                guard ws.jid == jid else { return ws }
                return WorkspaceGroup(
                    jid: ws.jid,
                    name: ws.name,
                    folder: ws.folder,
                    addedAt: ws.addedAt,
                    interactionMode: ws.interactionMode,
                    workMode: normalized,
                    kind: ws.kind,
                    isHome: ws.isHome,
                    isMyHome: ws.isMyHome,
                    executionMode: ws.executionMode,
                    agentProfileName: ws.agentProfileName,
                    agentProfileAvatarEmoji: ws.agentProfileAvatarEmoji,
                    pinnedAt: ws.pinnedAt,
                    lastMessageTime: ws.lastMessageTime,
                    readOnly: ws.readOnly,
                    customCwd: ws.customCwd
                )
            }
            showToast(normalized == "multi" ? "已切换为多任务模式" : "已切换为单任务模式")
            return
        }
        guard let client = apiClient else { return }
        do {
            try await client.updateWorkspace(jid: jid, name: nil, workMode: normalized)
            await refreshWorkspaces()
            showToast(normalized == "multi" ? "已切换为多任务模式" : "已切换为单任务模式")
        } catch {
            chatError = error.localizedDescription
        }
    }

    /// Inserts a canonical HappyClaw `@"relative/path"` file mention into the active composer draft.
    public func insertFilePathMention(_ relativePath: String) {
        let cleaned = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let token = "@\"\(cleaned)\" "
        if composerText.isEmpty || composerText.hasSuffix(" ") || composerText.hasSuffix("\n") {
            composerText.append(token)
        } else {
            composerText.append(" \(token)")
        }
    }

    public func renameWorkspace(jid: String, name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if isDemoMode {
            if let idx = workspaces.firstIndex(where: { $0.jid == jid }) {
                let old = workspaces[idx]
                workspaces[idx] = WorkspaceGroup(
                    jid: old.jid,
                    name: trimmed,
                    folder: old.folder,
                    addedAt: old.addedAt,
                    interactionMode: old.interactionMode,
                    workMode: old.workMode,
                    kind: old.kind,
                    isHome: old.isHome,
                    isMyHome: old.isMyHome,
                    executionMode: old.executionMode,
                    agentProfileName: old.agentProfileName,
                    agentProfileAvatarEmoji: old.agentProfileAvatarEmoji,
                    pinnedAt: old.pinnedAt,
                    lastMessageTime: old.lastMessageTime,
                    readOnly: old.readOnly
                )
            }
            showToast("已重命名工作区")
            return
        }
        guard let client = apiClient else { return }
        do {
            try await client.renameWorkspace(jid: jid, name: trimmed)
            await refreshWorkspaces()
            showToast("已重命名工作区")
        } catch {
            chatError = error.localizedDescription
            showToast("重命名失败：\(error.localizedDescription)")
        }
    }

    public func togglePinWorkspace(_ workspace: WorkspaceGroup) async {
        guard workspace.isHome != true && workspace.isMyHome != true else {
            showToast("主工作区默认固定在顶部")
            return
        }
        HCHaptics.medium()
        let targetPinned = !workspace.isPinned
        let previous = workspaces
        let optimisticTimestamp = targetPinned ? ISO8601DateFormatter().string(from: Date()) : nil
        workspaces = Self.sortWorkspaces(
            workspaces.map { $0.jid == workspace.jid ? $0.withPinnedAt(optimisticTimestamp) : $0 }
        )
        if !isDemoMode {
            HCStateCache.saveIfChanged("workspaces", value: workspaces, in: stateCacheDirectory)
        }
        if isDemoMode {
            showToast(targetPinned ? "已置顶工作区「\(workspace.name)」" : "已取消置顶「\(workspace.name)」")
            return
        }
        guard let client = apiClient else { return }
        do {
            let serverPinnedAt = try await client.setWorkspacePinned(workspaceJid: workspace.jid, pinned: targetPinned)
            workspaces = Self.sortWorkspaces(
                workspaces.map { $0.jid == workspace.jid ? $0.withPinnedAt(serverPinnedAt) : $0 }
            )
            HCStateCache.saveIfChanged("workspaces", value: workspaces, in: stateCacheDirectory)
            showToast(targetPinned ? "已置顶工作区「\(workspace.name)」" : "已取消置顶「\(workspace.name)」")
        } catch {
            workspaces = previous
            HCStateCache.saveIfChanged("workspaces", value: workspaces, in: stateCacheDirectory)
            chatError = error.localizedDescription
            showToast("置顶失败：\(error.localizedDescription)")
        }
    }

    public func togglePinSession(workspaceJid: String, session: SessionInfo) async {
        HCHaptics.medium()
        let targetPinned = !session.isPinned
        let previous = sessionsByWorkspace[workspaceJid] ?? []
        let pinKey = "\(workspaceJid)#agent:\(session.id)"
        let optimisticUpdatedAt = max(
            Date().timeIntervalSince1970,
            (pinnedSessionsByKey[pinKey]?.updatedAt ?? 0) + 0.001
        )
        let optimisticTimestamp = targetPinned ? ISO8601DateFormatter().string(from: Date()) : nil
        let updated = previous.map { $0.id == session.id ? $0.withPinnedAt(optimisticTimestamp) : $0 }
        sessionsByWorkspace[workspaceJid] = SessionOrdering.sort(updated)
        pinnedSessionsByKey[pinKey] = SyncedSessionPin(
            pinned: targetPinned,
            pinnedAt: optimisticTimestamp,
            updatedAt: optimisticUpdatedAt
        )
        saveLocalPinnedSessions()
        if !isDemoMode {
            HCStateCache.saveIfChanged("sessions_by_workspace", value: sessionsByWorkspace, in: stateCacheDirectory)
        }
        if isDemoMode {
            pushCloudSnapshotIfEnabled()
            showToast(targetPinned ? "已置顶会话「\(session.name)」" : "已取消置顶「\(session.name)」")
            return
        }
        guard let client = apiClient else { return }
        do {
            let serverPinnedAt = try await client.setSessionPinned(
                workspaceJid: workspaceJid,
                sessionId: session.id,
                pinned: targetPinned
            )
            let synced = (sessionsByWorkspace[workspaceJid] ?? []).map {
                $0.id == session.id ? $0.withPinnedAt(serverPinnedAt) : $0
            }
            sessionsByWorkspace[workspaceJid] = SessionOrdering.sort(synced)
            let confirmedTs = max(Date().timeIntervalSince1970, optimisticUpdatedAt + 0.001)
            pinnedSessionsByKey[pinKey] = SyncedSessionPin(
                pinned: targetPinned,
                pinnedAt: serverPinnedAt,
                updatedAt: confirmedTs
            )
            saveLocalPinnedSessions()
            pushCloudSnapshotIfEnabled()
            HCStateCache.saveIfChanged("sessions_by_workspace", value: sessionsByWorkspace, in: stateCacheDirectory)
            showToast(targetPinned ? "已置顶会话「\(session.name)」" : "已取消置顶「\(session.name)」")
        } catch {
            sessionsByWorkspace[workspaceJid] = previous
            // Stamp a strictly newer rollback record (never an older timestamp) and push to KVS
            // so LWW merge cannot resurrect the failed optimistic pin.
            let rollbackTs = max(Date().timeIntervalSince1970, optimisticUpdatedAt + 0.001)
            pinnedSessionsByKey[pinKey] = SyncedSessionPin(
                pinned: session.isPinned,
                pinnedAt: session.pinnedAt,
                updatedAt: rollbackTs
            )
            saveLocalPinnedSessions()
            pushCloudSnapshotIfEnabled()
            HCStateCache.saveIfChanged("sessions_by_workspace", value: sessionsByWorkspace, in: stateCacheDirectory)
            chatError = error.localizedDescription
            showToast("置顶失败：\(error.localizedDescription)")
        }
    }

    public static func sortWorkspaces(_ items: [WorkspaceGroup]) -> [WorkspaceGroup] {
        items.sorted { lhs, rhs in
            if (lhs.isMyHome == true) != (rhs.isMyHome == true) {
                return lhs.isMyHome == true
            }
            if lhs.isPinned != rhs.isPinned {
                return lhs.isPinned
            }
            if lhs.isPinned && rhs.isPinned {
                let lp = lhs.pinnedAt ?? ""
                let rp = rhs.pinnedAt ?? ""
                if lp != rp { return lp > rp }
            }
            return (lhs.lastMessageTime ?? "") > (rhs.lastMessageTime ?? "")
        }
    }

    public func deleteWorkspace(jid: String) async {
        if let target = workspaces.first(where: { $0.jid == jid }),
           target.isMyHome == true || target.isHome == true {
            chatError = "主工作区不可删除"
            return
        }
        if isDemoMode {
            workspaces.removeAll { $0.jid == jid }
            sessionsByWorkspace.removeValue(forKey: jid)
            if selectedWorkspaceJid == jid {
                selectedWorkspaceJid = workspaces.first?.jid
                selectedSessionId = selectedWorkspaceJid.flatMap { sessionsByWorkspace[$0]?.first?.id }
            }
            showToast("已删除工作区")
            return
        }
        guard let client = apiClient else { return }
        do {
            try await client.deleteWorkspace(jid: jid)
            if selectedWorkspaceJid == jid {
                selectedWorkspaceJid = nil
                selectedSessionId = nil
            }
            await refreshWorkspaces()
            showToast("已删除工作区")
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func renameSession(workspaceJid: String, sessionId: String, name: String) async {
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        guard !trimmed.isEmpty else { return }
        if isDemoMode {
            if var list = sessionsByWorkspace[workspaceJid],
               let idx = list.firstIndex(where: { $0.id == sessionId }) {
                let old = list[idx]
                list[idx] = SessionInfo(
                    id: old.id,
                    name: trimmed,
                    kind: old.kind,
                    status: old.status,
                    createdAt: old.createdAt,
                    lastActiveAt: old.lastActiveAt,
                    pinnedAt: old.pinnedAt,
                    lastMessagePreview: old.lastMessagePreview,
                    sourceKind: old.sourceKind
                )
                sessionsByWorkspace[workspaceJid] = list
            }
            showToast("已重命名会话")
            return
        }
        guard let client = apiClient else { return }
        do {
            try await client.renameSession(workspaceJid: workspaceJid, sessionId: sessionId, name: trimmed)
            await refreshSessions(workspaceJid: workspaceJid)
            showToast("已重命名会话")
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func refreshSessions(workspaceJid: String) async {
        guard !isDemoMode, let client = apiClient else { return }
        do {
            let sessions = try await client.fetchSessions(workspaceJid: workspaceJid)
            sessionsByWorkspace[workspaceJid] = sessions
            reconcileServerSessionPins(workspaceJid: workspaceJid, sessions: sessions)
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func selectSession(workspaceJid: String, sessionId: String, switchToChat: Bool = false) async {
        let workspaceChanged = selectedWorkspaceJid != workspaceJid
        selectedWorkspaceJid = workspaceJid
        selectedSessionId = sessionId
        expandedWorkspaces.insert(workspaceJid)
        userDefaults.set(Array(expandedWorkspaces), forKey: Self.expandedWorkspacesDefaultsKey)
        if !isDemoMode {
            userDefaults.set(workspaceJid, forKey: Self.lastWorkspaceDefaultsKey)
            userDefaults.set(sessionId, forKey: Self.lastSessionDefaultsKey)
        }
        chatError = nil
        composerFollowUpMode = .queue
        if switchToChat {
            openChatDetail()
        }

        // Restore per-session saved composer draft (local UserDefaults + iCloud KVS merged)
        let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        hydrateCachedMessagesIfNeeded(for: key)
        isSwitchingSessionDraft = true
        composerText = draftsBySessionKey[key]?.text ?? ""
        isSwitchingSessionDraft = false
        requestScrollToBottom()

        guard !isDemoMode, let client = apiClient else { return }

        // Fast path: 1-RTT session hydration endpoint (`GET /api/groups/:jid/sessions/:id/hydrate`)
        // collapses messages + modelSelection + followUps + contextUsage into a single round trip.
        async let filesTask = try? client.fetchFiles(workspaceJid: workspaceJid, sessionId: sessionId)
        async let memoryTask: [WorkspaceMemoryItem]? = workspaceChanged
            ? (try? await client.fetchMemoryItems(workspaceJid: workspaceJid))
            : nil

        var hydratedViaSingleRTT = false
        if await !client.isSessionHydrationUnsupported() {
            do {
                let hydrated = try await client.fetchSessionHydration(
                    workspaceJid: workspaceJid,
                    sessionId: sessionId
                )
                hydratedViaSingleRTT = true
                let existing = messagesBySessionKey[key] ?? []
                let nextList = reconcileServerMessages(fresh: hydrated.messages, existing: existing, for: key)
                if nextList != existing {
                    messagesBySessionKey[key] = nextList
                }
                persistCachedMessages(for: key)
                hasMoreMessagesBySessionKey[key] = hydrated.hasMore
                if followUpsBySessionKey[key] != hydrated.followUps {
                    followUpsBySessionKey[key] = hydrated.followUps
                }
                syncFollowUpContentIntoMessages(chatJid: key, items: hydrated.followUps)
                if let usage = hydrated.contextUsage {
                    contextUsageBySessionKey[key] = usage
                }
                if let selection = hydrated.modelSelection {
                    applyModelSelectionState(selection, workspaceJid: workspaceJid, sessionKey: key)
                    modelSelectionError = nil
                }
                if existing.isEmpty && !nextList.isEmpty {
                    requestScrollToBottom()
                }
            } catch HappyClawAPIError.serverError(status: 404, _, _) {
                // Older server without `/hydrate`: remembered by APIClient, fall back cleanly below.
            } catch {
                // Non-404 transient failure: still attempt fallback endpoints before surfacing chatError.
            }
        }

        if !hydratedViaSingleRTT {
            let selectionFetchTask = Task { [weak self] in
                guard let self else { return }
                await self.loadActiveModelSelection(force: true)
            }
            async let pageTask = client.fetchMessagesPage(workspaceJid: workspaceJid, sessionId: sessionId)
            async let followUpsTask = try? client.fetchFollowUps(chatJid: key)
            async let ctxTask = try? client.fetchContextUsage(workspaceJid: workspaceJid, sessionId: sessionId)

            do {
                let page = try await pageTask
                let existing = messagesBySessionKey[key] ?? []
                let nextList = reconcileServerMessages(fresh: page.messages, existing: existing, for: key)
                if nextList != existing {
                    messagesBySessionKey[key] = nextList
                }
                persistCachedMessages(for: key)
                hasMoreMessagesBySessionKey[key] = page.hasMore
                if existing.isEmpty && !nextList.isEmpty {
                    requestScrollToBottom()
                }
            } catch {
                chatError = error.localizedDescription
            }
            if let followUps = await followUpsTask {
                followUpsBySessionKey[key] = followUps
                syncFollowUpContentIntoMessages(chatJid: key, items: followUps)
            }
            if let usage = await ctxTask {
                contextUsageBySessionKey[key] = usage
            }
            await selectionFetchTask.value
        }

        if let files = await filesTask {
            filesByWorkspace[workspaceJid] = files
        }
        if workspaceChanged, let memories = await memoryTask {
            memoryItems = memories
        }
    }

    /// Explicitly load or retry model connections & selection for the active session/workspace.
    /// Surfaces real errors instead of silently showing "暂无可用模型连接".
    public func loadActiveModelSelection(force: Bool = false) async {
        guard !isDemoMode else { return }
        guard let client = apiClient else {
            modelSelectionError = "尚未连接到服务器"
            return
        }
        guard let wsJid = selectedWorkspaceJid ?? workspaces.first?.jid else {
            modelSelectionError = "请先选择工作区"
            return
        }
        let sid = selectedSessionId
        let key = sid.map { SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: $0) }
        if !force,
           let key,
           let existing = modelSelectionBySessionKey[key],
           !existing.connections.isEmpty {
            return
        }
        isLoadingModelSelection = true
        modelSelectionError = nil
        defer { isLoadingModelSelection = false }
        do {
            if let sid, let key {
                let selection = try await client.fetchModelSelection(workspaceJid: wsJid, sessionId: sid)
                applyModelSelectionState(selection, workspaceJid: wsJid, sessionKey: key)
            } else {
                let options = try await client.fetchModelOptions(workspaceJid: wsJid)
                modelOptionsByWorkspace[wsJid] = options
            }
        } catch {
            // Fall back to workspace-level model-options if session-level query failed (e.g. session not ready yet).
            if let fallbackOptions = try? await client.fetchModelOptions(workspaceJid: wsJid),
               !fallbackOptions.isEmpty {
                modelOptionsByWorkspace[wsJid] = fallbackOptions
                modelSelectionError = nil
            } else {
                modelSelectionError = error.localizedDescription
            }
        }
    }

    func messageCacheKey(for sessionKey: String) -> String? {
        let host = serverURLString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !host.isEmpty else { return nil }
        let userId = currentUser?.id ?? currentUser?.username ?? ""
        let scoped = "\(host)|\(userId)|\(sessionKey)"
        let digest = scoped.unicodeScalars.reduce(UInt64(14695981039346656037)) { hash, scalar in
            (hash ^ UInt64(scalar.value)) &* 1099511628211
        }
        return String(format: "messages_%016llx", digest)
    }

    /// Reconciles an authoritative server message page against current in-memory state.
    /// - Prunes ONLY stale IDs that came from an unconfirmed disk-cache SWR placeholder and are
    ///   absent from the server page (so cleared histories and deleted messages never resurrect).
    /// - Preserves any in-flight WebSocket messages or optimistic `pending-*` bubbles that arrived
    ///   while the REST hydration request was in flight, then merges cleanly via `mergeMessageLists`.
    func reconcileServerMessages(
        fresh: [ChatMessage],
        existing: [ChatMessage],
        for sessionKey: String
    ) -> [ChatMessage] {
        let placeholderIds = cachePlaceholderIdsBySessionKey.removeValue(forKey: sessionKey) ?? []
        serverConfirmedSessions.insert(sessionKey)

        let freshIds = Set(fresh.map(\.id))
        let prunedExisting = existing.filter { msg in
            // Drop stale disk-cache placeholder messages that no longer exist on the server.
            if placeholderIds.contains(msg.id) && !freshIds.contains(msg.id) {
                return false
            }
            return true
        }
        if fresh.isEmpty {
            return prunedExisting
        }
        return mergeMessageLists(fresh: fresh, existing: prunedExisting)
    }

    @discardableResult
    func hydrateCachedMessagesIfNeeded(for sessionKey: String) -> Task<Void, Never>? {
        guard !isDemoMode,
              enableMessageDiskCache,
              !serverConfirmedSessions.contains(sessionKey),
              let cacheKey = messageCacheKey(for: sessionKey) else { return nil }
        guard (messagesBySessionKey[sessionKey] ?? []).isEmpty else { return nil }
        let cacheDir = stateCacheDirectory
        return Task.detached(priority: .userInitiated) { [weak self] in
            guard let cached = HCStateCache.load(cacheKey, as: [ChatMessage].self, in: cacheDir),
                  !cached.isEmpty else { return }
            let cachedIds = Set(cached.map(\.id))
            await MainActor.run {
                guard let self,
                      !self.serverConfirmedSessions.contains(sessionKey),
                      (self.messagesBySessionKey[sessionKey] ?? []).isEmpty else { return }
                self.cachePlaceholderIdsBySessionKey[sessionKey] = cachedIds
                self.messagesBySessionKey[sessionKey] = cached
            }
        }
    }

    func persistCachedMessages(for sessionKey: String) {
        guard !isDemoMode, enableMessageDiskCache, let cacheKey = messageCacheKey(for: sessionKey) else { return }
        let list = messagesBySessionKey[sessionKey] ?? []
        // Persist latest 50 settled messages (skipping transient `pending-` optimistic bubbles)
        // scoped by server URL + user + session key. Remove the cache file when empty so cleared
        // or deleted sessions never resurrect stale messages on cold start.
        let snapshot = Array(list.filter { !$0.id.hasPrefix("pending-") }.suffix(50))
        if snapshot.isEmpty {
            HCStateCache.remove(cacheKey, in: stateCacheDirectory)
            return
        }
        HCStateCache.saveIfChanged(cacheKey, value: snapshot, in: stateCacheDirectory)
    }

    public func loadOlderMessages() async {
        guard !isDemoMode,
              !isLoadingOlderMessages,
              let client = apiClient,
              let wsJid = selectedWorkspaceJid,
              let sid = selectedSessionId,
              let key = activeSessionKey,
              hasMoreMessagesBySessionKey[key] == true,
              let oldest = messagesBySessionKey[key]?.first
        else { return }

        isLoadingOlderMessages = true
        defer { isLoadingOlderMessages = false }

        do {
            let page = try await client.fetchMessagesPage(
                workspaceJid: wsJid,
                sessionId: sid,
                limit: 50,
                before: oldest.timestamp
            )
            let existing = messagesBySessionKey[key] ?? []
            let existingIds = Set(existing.map(\.id))
            let older = page.messages.filter { !existingIds.contains($0.id) }
            messagesBySessionKey[key] = older + existing
            hasMoreMessagesBySessionKey[key] = page.hasMore && !older.isEmpty
        } catch {
            chatError = error.localizedDescription
        }
    }

    @discardableResult
    public func createSession(in workspaceJid: String, name: String? = nil) async -> SessionInfo? {
        guard !isCreatingSession else { return nil }
        isCreatingSession = true
        chatError = nil
        defer { isCreatingSession = false }

        if isDemoMode {
            let id = "demo-\(UUID().uuidString.prefix(6).lowercased())"
            let now = ISO8601DateFormatter().string(from: Date())
            let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let newSession = SessionInfo(
                id: id,
                name: (trimmedName?.isEmpty == false) ? trimmedName! : "新会话",
                status: "idle",
                createdAt: now,
                lastActiveAt: now,
                lastMessagePreview: nil
            )
            var list = sessionsByWorkspace[workspaceJid] ?? []
            list.insert(newSession, at: 0)
            sessionsByWorkspace[workspaceJid] = SessionOrdering.sort(list)
            let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: id)
            messagesBySessionKey[key] = []
            hasMoreMessagesBySessionKey[key] = false
            reducerBySessionKey[key] = StreamTurnReducer()
            modelSelectionBySessionKey[key] = HappyClawFixtures.demoModelSelectionState
            selectedWorkspaceJid = workspaceJid
            selectedSessionId = id
            isSwitchingSessionDraft = true
            composerText = ""
            isSwitchingSessionDraft = false
            composerAttachments = []
            expandedWorkspaces.insert(workspaceJid)
            selectedTab = .chat
            requestScrollToBottom()
            showToast("已新建会话")
            return newSession
        }

        guard let client = apiClient else { return nil }
        do {
            let session = try await client.createSession(workspaceJid: workspaceJid, name: name)
            var list = sessionsByWorkspace[workspaceJid] ?? []
            list.removeAll { $0.id == session.id }
            list.insert(session, at: 0)
            sessionsByWorkspace[workspaceJid] = SessionOrdering.sort(list)

            let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: session.id)
            messagesBySessionKey[key] = []
            hasMoreMessagesBySessionKey[key] = false
            reducerBySessionKey[key] = StreamTurnReducer()
            selectedWorkspaceJid = workspaceJid
            selectedSessionId = session.id
            isSwitchingSessionDraft = true
            composerText = ""
            isSwitchingSessionDraft = false
            composerAttachments = []
            expandedWorkspaces.insert(workspaceJid)
            selectedTab = .chat
            requestScrollToBottom()

            // Hydrate session metadata & model selection in parallel without flashing stale messages.
            async let sessionsTask: Void = refreshSessions(workspaceJid: workspaceJid)
            async let selectionTask = try? client.fetchModelSelection(workspaceJid: workspaceJid, sessionId: session.id)
            async let filesTask = try? client.fetchFiles(workspaceJid: workspaceJid, sessionId: session.id)
            _ = await sessionsTask
            if let selection = await selectionTask {
                applyModelSelectionState(selection, workspaceJid: workspaceJid, sessionKey: key)
            }
            if let files = await filesTask {
                filesByWorkspace[workspaceJid] = files
            }
            showToast("已新建会话")
            return session
        } catch {
            chatError = error.localizedDescription
            return nil
        }
    }

    public func deleteSession(workspaceJid: String, sessionId: String) async {
        if isDemoMode {
            sessionsByWorkspace[workspaceJid]?.removeAll { $0.id == sessionId }
            if selectedSessionId == sessionId {
                selectedSessionId = sessionsByWorkspace[workspaceJid]?.first?.id
            }
            showToast("已删除会话")
            return
        }
        guard let client = apiClient else { return }
        do {
            try await client.deleteSession(workspaceJid: workspaceJid, sessionId: sessionId)
            let deletedKey = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
            messagesBySessionKey.removeValue(forKey: deletedKey)
            cachePlaceholderIdsBySessionKey.removeValue(forKey: deletedKey)
            serverConfirmedSessions.insert(deletedKey)
            persistCachedMessages(for: deletedKey)
            await refreshSessions(workspaceJid: workspaceJid)
            if selectedWorkspaceJid == workspaceJid && selectedSessionId == sessionId {
                if let next = sessionsByWorkspace[workspaceJid]?.first {
                    await selectSession(workspaceJid: workspaceJid, sessionId: next.id)
                } else {
                    selectedSessionId = nil
                }
            }
            showToast("已删除会话")
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func selectModel(_ option: ModelOptionItem, effort: String? = nil) async {
        guard option.usable else {
            chatError = option.needsReauth ? "该 Codex 连接需要重新授权" : "当前连接暂不可用"
            return
        }
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId, let key = activeSessionKey else { return }
        let chosenEffort = effort ?? option.defaultEffort
        let effectiveName = option.isRelayPassthrough ? (option.provider ?? "中转站默认") : option.displayName
        let previousSelection = modelSelectionBySessionKey[key]
        let previousSummary = modelSummaryBySessionKey[key]

        // Monotonic per-session generation token prevents out-of-order responses or stale failures
        // from rolling back or overwriting a newer user selection during rapid switching (A -> B -> C).
        let reqGen = (modelSelectionRequestGenBySessionKey[key] ?? 0) + 1
        modelSelectionRequestGenBySessionKey[key] = reqGen

        // Immediate optimistic update (0ms UI latency, eliminates frame drops while waiting for HTTP round-trip).
        modelSummaryBySessionKey[key] = SessionModelSummary(
            modelConfigId: option.modelConfigId,
            connectionName: option.provider,
            model: option.model.isEmpty ? effectiveName : option.model,
            effort: chosenEffort,
            isCustomSelection: true
        )
        if let base = previousSelection ?? (isDemoMode ? HappyClawFixtures.demoModelSelectionState : nil) {
            modelSelectionBySessionKey[key] = SessionModelSelectionState(
                selectedModelConfigId: option.modelConfigId,
                selectedModel: option.model,
                selectedEffort: chosenEffort,
                defaultSource: base.defaultSource,
                defaultModelConfigId: base.defaultModelConfigId,
                defaultModel: base.defaultModel,
                defaultEffort: base.defaultEffort,
                defaultConnectionMissing: base.defaultConnectionMissing,
                connections: base.connections,
                options: base.options
            )
        }
        if isDemoMode {
            showToast("已切换至 \(effectiveName)")
            return
        }
        guard let client = apiClient else { return }
        do {
            let updated = try await client.updateModelSelection(
                workspaceJid: wsJid,
                sessionId: sid,
                modelConfigId: option.modelConfigId,
                model: option.model,
                effort: chosenEffort
            )
            guard modelSelectionRequestGenBySessionKey[key] == reqGen else { return }
            applyModelSelectionState(updated, workspaceJid: wsJid, sessionKey: key)
            showToast("已切换至 \(effectiveName)")
        } catch {
            guard modelSelectionRequestGenBySessionKey[key] == reqGen else { return }
            if let previousSelection {
                modelSelectionBySessionKey[key] = previousSelection
            }
            if let previousSummary {
                modelSummaryBySessionKey[key] = previousSummary
            }
            chatError = error.localizedDescription
        }
    }

    public func applyEffortTarget(
        _ target: SessionModelSelectionState.EffortSwitchTarget,
        in selection: SessionModelSelectionState
    ) async {
        if let siblingModel = target.targetModel,
           let option = selection.options.first(where: {
               $0.model == siblingModel && $0.modelConfigId == target.modelConfigId
           }) {
            await selectModel(option, effort: target.passEffort ? target.effort : nil)
        } else {
            await selectEffort(target.effort)
        }
    }

    public func selectEffort(_ effort: String) async {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId, let key = activeSessionKey else { return }
        let current = activeModelSelection
        if current?.effectiveEffort == effort { return }

        let targetConfigId = current?.isCustomSelection == true
            ? current?.selectedModelConfigId
            : current?.defaultModelConfigId
        let targetModel = current?.isCustomSelection == true
            ? current?.selectedModel
            : current?.defaultModel

        let previousSelection = modelSelectionBySessionKey[key]
        let previousSummary = modelSummaryBySessionKey[key]

        let reqGen = (modelSelectionRequestGenBySessionKey[key] ?? 0) + 1
        modelSelectionRequestGenBySessionKey[key] = reqGen

        // Immediate optimistic update so switching reasoning effort responds on the very next frame (120fps)
        // without blocking on server round-trip or triggering unnecessary layout passes.
        if let base = current ?? (isDemoMode ? HappyClawFixtures.demoModelSelectionState : nil) {
            modelSelectionBySessionKey[key] = SessionModelSelectionState(
                selectedModelConfigId: targetConfigId,
                selectedModel: targetModel,
                selectedEffort: effort,
                defaultSource: base.defaultSource,
                defaultModelConfigId: base.defaultModelConfigId,
                defaultModel: base.defaultModel,
                defaultEffort: base.defaultEffort,
                defaultConnectionMissing: base.defaultConnectionMissing,
                connections: base.connections,
                options: base.options
            )
        }
        if let existing = previousSummary {
            modelSummaryBySessionKey[key] = SessionModelSummary(
                modelConfigId: existing.modelConfigId,
                connectionName: existing.connectionName,
                model: existing.model,
                effort: effort,
                isCustomSelection: targetConfigId != nil
            )
        }

        if isDemoMode {
            showToast("推理强度已切换为 \(effort)")
            return
        }

        guard let client = apiClient else { return }
        do {
            let updated = try await client.updateModelSelection(
                workspaceJid: wsJid,
                sessionId: sid,
                modelConfigId: targetConfigId,
                model: targetModel,
                effort: effort
            )
            guard modelSelectionRequestGenBySessionKey[key] == reqGen else { return }
            applyModelSelectionState(updated, workspaceJid: wsJid, sessionKey: key)
        } catch {
            guard modelSelectionRequestGenBySessionKey[key] == reqGen else { return }
            if let previousSelection {
                modelSelectionBySessionKey[key] = previousSelection
            }
            if let previousSummary {
                modelSummaryBySessionKey[key] = previousSummary
            }
            chatError = error.localizedDescription
            showToast("切换推理强度失败：\(error.localizedDescription)")
        }
    }

    public func resetModelToDefault() async {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId, let key = activeSessionKey else { return }
        if isDemoMode {
            let base = modelSelectionBySessionKey[key] ?? HappyClawFixtures.demoModelSelectionState
            let reset = SessionModelSelectionState(
                selectedModelConfigId: nil,
                selectedModel: nil,
                selectedEffort: nil,
                defaultSource: base.defaultSource,
                defaultModelConfigId: base.defaultModelConfigId,
                defaultModel: base.defaultModel,
                defaultEffort: base.defaultEffort,
                defaultConnectionMissing: base.defaultConnectionMissing,
                connections: base.connections,
                options: base.options
            )
            applyModelSelectionState(reset, workspaceJid: wsJid, sessionKey: key)
            showToast("已恢复默认模型")
            return
        }
        guard let client = apiClient else { return }
        do {
            let updated = try await client.updateModelSelection(
                workspaceJid: wsJid,
                sessionId: sid,
                modelConfigId: nil,
                model: nil,
                effort: nil
            )
            applyModelSelectionState(updated, workspaceJid: wsJid, sessionKey: key)
            showToast("已恢复默认模型")
        } catch {
            chatError = error.localizedDescription
        }
    }

    func applyModelSelectionState(
        _ state: SessionModelSelectionState,
        workspaceJid: String,
        sessionKey: String
    ) {
        modelSelectionBySessionKey[sessionKey] = state
        if !state.options.isEmpty {
            modelOptionsByWorkspace[workspaceJid] = state.options
        }
        let effConfigId = state.effectiveModelConfigId
        let matchedOption = state.activeOption
        let modelDisplay: String = {
            if let matchedOption, !matchedOption.isRelayPassthrough {
                return matchedOption.model
            }
            if let effModel = state.effectiveModel, !effModel.isEmpty {
                return effModel
            }
            if !state.isCustomSelection && state.defaultSource == .none && state.options.isEmpty {
                return "默认模型"
            }
            return state.triggerLabel
        }()
        modelSummaryBySessionKey[sessionKey] = SessionModelSummary(
            modelConfigId: effConfigId ?? matchedOption?.modelConfigId,
            connectionName: state.activeConnection?.name ?? matchedOption?.provider ?? state.defaultSource.displayLabel,
            model: modelDisplay,
            effort: state.effectiveEffort,
            isCustomSelection: state.isCustomSelection
        )
    }

    public func addComposerAttachment(_ attachment: OutgoingImageAttachment) {
        guard composerAttachments.count < 10 else {
            showToast("单条消息最多附加 10 张图片")
            return
        }
        composerAttachments.append(attachment)
    }

    public func removeComposerAttachment(id: String) {
        composerAttachments.removeAll { $0.id == id }
    }

    public func clearComposerAttachments() {
        composerAttachments = []
    }

    /// Fetch the full-resolution original binary image for a message attachment that was
    /// delivered as a 480px thumbnail in `GET /messages` (`hasOriginal == true`).
    public func loadOriginalAttachment(chatJid: String, messageId: String, index: Int) async -> Data? {
        guard !isDemoMode, let client = apiClient else { return nil }
        return try? await client.fetchOriginalAttachment(
            chatJid: chatJid,
            messageId: messageId,
            index: index
        )
    }

    public func uploadFileToActiveWorkspace(
        fileName: String,
        data: Data,
        mimeType: String = "application/octet-stream",
        insertReference: Bool = false
    ) async {
        guard let wsJid = selectedWorkspaceJid ?? workspaces.first?.jid else {
            showToast("上传失败：请先选择工作区")
            return
        }
        if isDemoMode {
            var current = filesByWorkspace[wsJid] ?? []
            current.removeAll { $0.name == fileName }
            current.append(WorkspaceFileEntry(name: fileName, path: fileName, type: "file", size: data.count))
            filesByWorkspace[wsJid] = current
            if insertReference {
                insertFileReferenceToComposer(fileName)
            } else {
                showToast("已上传 \(fileName) 到工作区")
            }
            return
        }
        guard let client = apiClient else {
            showToast("上传失败：尚未连接到服务器")
            return
        }
        isUploadingFile = true
        chatError = nil
        defer { isUploadingFile = false }
        do {
            let uploaded = try await client.uploadWorkspaceFile(
                workspaceJid: wsJid,
                fileName: fileName,
                data: data,
                mimeType: mimeType
            )
            if let sid = selectedSessionId,
               let files = try? await client.fetchFiles(workspaceJid: wsJid, sessionId: sid) {
                filesByWorkspace[wsJid] = files
            }
            let uploadedPath = uploaded.first?.path ?? uploaded.first?.name ?? fileName
            let uploadedName = uploaded.first?.name ?? fileName
            if insertReference {
                insertFileReferenceToComposer(uploadedPath)
            } else {
                showToast("已上传 \(uploadedName) 到工作区")
            }
        } catch {
            chatError = error.localizedDescription
            showToast("上传失败：\(error.localizedDescription)")
        }
    }

    public func clearActiveHistory() async {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId, let key = activeSessionKey else { return }
        if isDemoMode {
            messagesBySessionKey[key] = []
            reducerBySessionKey[key]?.reset()
            showToast("已重置当前会话上下文")
            return
        }
        guard let client = apiClient else { return }
        do {
            try await client.resetSession(workspaceJid: wsJid, sessionId: sid)
            messagesBySessionKey[key] = []
            cachePlaceholderIdsBySessionKey.removeValue(forKey: key)
            serverConfirmedSessions.insert(key)
            persistCachedMessages(for: key)
            reducerBySessionKey[key]?.reset()
            showToast("已重置当前会话上下文")
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func sendCurrentDraft(overrideText: String? = nil, mode: FollowUpMode? = nil) async {
        let rawText = (overrideText ?? composerText).trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingAttachments = overrideText == nil ? composerAttachments : []
        guard !rawText.isEmpty || !pendingAttachments.isEmpty else { return }
        guard !isSending else { return }

        let quoteKey = activeSessionKey
        let quotedReply = overrideText == nil ? quoteKey.flatMap { replyingToMessageBySessionKey[$0] } : nil
        let text: String = {
            guard let quotedReply else { return rawText }
            let excerpt = quotedReply.content
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let clipped = excerpt.count > 160 ? String(excerpt.prefix(160)) + "…" : excerpt
            let author = quotedReply.isFromMe ? "助手" : "我"
            return rawText.isEmpty
                ? "> **\(author)**：\(clipped)"
                : "> **\(author)**：\(clipped)\n\n\(rawText)"
        }()
        if quotedReply != nil, let quoteKey {
            replyingToMessageBySessionKey.removeValue(forKey: quoteKey)
        }

        // Resolve target workspace (fall back to the first workspace if none is explicitly selected).
        let resolvedWorkspaceJid: String
        if let currentWs = selectedWorkspaceJid {
            resolvedWorkspaceJid = currentWs
        } else if let firstWs = workspaces.first?.jid {
            selectedWorkspaceJid = firstWs
            resolvedWorkspaceJid = firstWs
        } else {
            let msg = "尚未加载到可用工作区，请下拉刷新后重试"
            chatError = msg
            showToast("发送失败：\(msg)")
            return
        }

        // Resolve target session: reuse selected session, pick existing first session,
        // or transparently create a fresh session so tapping Send never fails silently.
        let resolvedSessionId: String
        if let currentSid = selectedSessionId {
            resolvedSessionId = currentSid
        } else if let existingSid = sessionsByWorkspace[resolvedWorkspaceJid]?.first?.id {
            selectedSessionId = existingSid
            resolvedSessionId = existingSid
        } else {
            let preservedText = overrideText == nil ? composerText : nil
            let preservedAttachments = overrideText == nil ? composerAttachments : []
            guard let created = await createSession(in: resolvedWorkspaceJid) else {
                let reason = chatError ?? "无法自动创建新会话，请稍后重试"
                showToast("发送失败：\(reason)")
                return
            }
            if let preservedText {
                isSwitchingSessionDraft = true
                composerText = preservedText
                composerAttachments = preservedAttachments
                isSwitchingSessionDraft = false
            }
            resolvedSessionId = created.id
        }

        let wsJid = resolvedWorkspaceJid
        let sid = resolvedSessionId
        let effectiveFollowUpMode: FollowUpMode = mode ?? (activeReducer.isStreaming ? composerFollowUpMode : .queue)
        if overrideText == nil {
            composerText = ""
            composerAttachments = []
        }
        // Never stay sticky on `.steer` after one send — default always resets to `.queue`.
        composerFollowUpMode = .queue
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        draftsBySessionKey.removeValue(forKey: key)
        saveLocalDrafts()
        if !isDemoMode {
            pushCloudSnapshotIfEnabled()
        }

        if isDemoMode {
            requestScrollToBottom()
            await simulateDemoReply(sessionKey: key, prompt: text, attachments: pendingAttachments)
            return
        }

        guard let client = apiClient else {
            if overrideText == nil {
                if composerText.isEmpty && activeSessionKey == quoteKey { composerText = rawText }
                if let quoteKey, let quotedReply, replyingToMessageBySessionKey[quoteKey] == nil {
                    replyingToMessageBySessionKey[quoteKey] = quotedReply
                }
                if composerAttachments.isEmpty && !pendingAttachments.isEmpty {
                    composerAttachments = pendingAttachments
                }
            }
            let msg = "尚未连接到 HappyClaw 服务器"
            chatError = msg
            showToast("发送失败：\(msg)")
            return
        }
        isSending = true
        chatError = nil
        defer { isSending = false }

        // Insert immediate 0ms optimistic user bubble BEFORE awaiting HTTP round-trip so
        // tapping Send never leaves the chat screen blank while waiting for the server.
        let pendingId = "pending-\(UUID().uuidString)"
        let pendingTimestamp = ISO8601DateFormatter().string(from: Date())
        let optimisticAttachments = pendingAttachments.isEmpty
            ? nil
            : pendingAttachments.map { $0.asMessageAttachment() }
        let pendingBubble = ChatMessage(
            id: pendingId,
            chatJid: key,
            sender: currentUser?.id ?? "me",
            senderName: currentUser?.displayName ?? currentUser?.username ?? "我",
            content: text,
            timestamp: pendingTimestamp,
            isFromMe: false,
            deliveryStatus: "sending",
            deliveryMode: (mode ?? composerFollowUpMode).rawValue,
            attachments: optimisticAttachments
        )
        appendMessageIfNeeded(pendingBubble, to: key)
        requestScrollToBottom()

        do {
            let response = try await client.sendMessage(
                workspaceJid: wsJid,
                sessionId: sid,
                content: text,
                attachments: pendingAttachments,
                followUpBehavior: effectiveFollowUpMode
            )
            if response.cleared == true {
                messagesBySessionKey[key] = []
                followUpsBySessionKey[key] = []
                cachePlaceholderIdsBySessionKey.removeValue(forKey: key)
                serverConfirmedSessions.insert(key)
                persistCachedMessages(for: key)
                reducerBySessionKey[key]?.reset()
                showToast("已清空当前会话上下文")
                return
            }
            let messageId = response.messageId ?? UUID().uuidString
            let timestamp = response.timestamp ?? pendingTimestamp
            let isQueued = response.disposition == "queued"
            let confirmed = ChatMessage(
                id: messageId,
                chatJid: key,
                sender: currentUser?.id ?? "me",
                senderName: currentUser?.displayName ?? currentUser?.username ?? "我",
                content: text,
                timestamp: timestamp,
                isFromMe: false,
                deliveryStatus: isQueued ? "queued" : nil,
                deliveryMode: (mode ?? composerFollowUpMode).rawValue,
                attachments: optimisticAttachments
            )
            // Replace pending bubble in-place (or drop it if WebSocket already delivered `messageId`).
            var currentList = messagesBySessionKey[key] ?? []
            let alreadyDeliveredByWS = currentList.contains(where: { $0.id == messageId })
            if alreadyDeliveredByWS {
                currentList.removeAll { $0.id == pendingId }
                messagesBySessionKey[key] = currentList
            } else if let pendingIdx = currentList.firstIndex(where: { $0.id == pendingId }) {
                currentList[pendingIdx] = confirmed
                messagesBySessionKey[key] = currentList
            } else {
                appendMessageIfNeeded(confirmed, to: key)
            }
            persistCachedMessages(for: key)
            requestScrollToBottom()
            if response.disposition == "started" {
                if let runId = response.runId, !runId.isEmpty {
                    activeRunIdBySessionKey[key] = runId
                }
                var reducer = reducerBySessionKey[key] ?? StreamTurnReducer()
                reducer.reset()
                reducer.start()
                reducerBySessionKey[key] = reducer
            } else if isQueued {
                var queue = followUpsBySessionKey[key] ?? []
                if !queue.contains(where: { $0.id == messageId }) {
                    queue.append(
                        QueuedFollowUp(
                            id: messageId,
                            chatJid: key,
                            sender: currentUser?.id ?? "me",
                            senderName: currentUser?.displayName ?? currentUser?.username ?? "我",
                            content: text,
                            timestamp: timestamp,
                            deliveryStatus: "queued",
                            deliveryMode: (mode ?? composerFollowUpMode).rawValue,
                            attachments: optimisticAttachments
                        )
                    )
                    followUpsBySessionKey[key] = queue
                }
                Task { await loadFollowUps(for: key) }
            } else if response.disposition == "steered" {
                showToast("已插队引导当前对话")
                Task { await loadFollowUps(for: key) }
            }
        } catch {
            // Remove failed optimistic pending bubble and restore original draft + quote banner.
            messagesBySessionKey[key]?.removeAll { $0.id == pendingId }
            if overrideText == nil {
                if composerText.isEmpty && activeSessionKey == quoteKey {
                    composerText = rawText
                }
                if let quoteKey, let quotedReply, replyingToMessageBySessionKey[quoteKey] == nil {
                    replyingToMessageBySessionKey[quoteKey] = quotedReply
                }
                if composerAttachments.isEmpty && !pendingAttachments.isEmpty {
                    composerAttachments = pendingAttachments
                }
            }
            chatError = error.localizedDescription
            showToast("发送失败：\(error.localizedDescription)")
        }
    }

    public func stopActiveSession() async {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return }
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        if isDemoMode {
            reducerBySessionKey[key]?.finish()
            return
        }
        guard let client = apiClient else { return }
        do {
            try await client.stopSession(workspaceJid: wsJid, sessionId: sid)
            reducerBySessionKey[key]?.finish()
        } catch {
            chatError = error.localizedDescription
        }
    }

}
