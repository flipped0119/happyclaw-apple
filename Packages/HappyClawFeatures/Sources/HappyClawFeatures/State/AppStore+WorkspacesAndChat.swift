import Foundation
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

@MainActor
extension AppStore {
    // MARK: - Workspaces & Chat

    public func refreshWorkspaces() async {
        let generation = loginGeneration
        guard !isDemoMode, let client = apiClient else { return }
        await refreshCoalescer.run(key: "workspaces", ttl: 5, force: true) {
            self.isLoadingSessions = true
            defer { if self.loginGeneration == generation { self.isLoadingSessions = false } }

            do {
                let (list, bundledSessions) = try await client.fetchWorkspacesWithSessions(includeSessions: true)
                guard self.isCurrentGeneration(generation) else { return false }
                self.workspaces = list
                HCStateCache.saveIfChanged("workspaces", value: list, in: self.stateCacheDirectory)

                let savedWs = self.userDefaults.string(forKey: self.scopedDefaultsKey(Self.lastWorkspaceDefaultsKey))
                let priorityJid = self.selectedWorkspaceJid
                    ?? (savedWs.flatMap { id in list.contains(where: { $0.jid == id }) ? id : nil })
                    ?? list.first?.jid
                if let priorityJid, self.expandedWorkspaces.isEmpty {
                    self.expandedWorkspaces.insert(priorityJid)
                    self.userDefaults.set(Array(self.expandedWorkspaces), forKey: self.scopedDefaultsKey(Self.expandedWorkspacesDefaultsKey))
                }

                // Fast path: server returned `sessions_by_group` in the same round trip (1 RTT total).
                var firstError: String?
                if let bundledSessions {
                    for (jid, sessions) in bundledSessions {
                        self.sessionsByWorkspace[jid] = sessions
                    }
                    HCStateCache.saveIfChanged("sessions_by_workspace", value: self.sessionsByWorkspace, in: self.stateCacheDirectory)
                } else if let priorityJid {
                    // Fallback for older servers: fetch priority workspace first so chat paints immediately.
                    do {
                        let prioritySessions = try await client.fetchSessions(workspaceJid: priorityJid)
                        guard self.isCurrentGeneration(generation) else { return false }
                        self.sessionsByWorkspace[priorityJid] = prioritySessions
                        HCStateCache.saveIfChanged("sessions_by_workspace", value: self.sessionsByWorkspace, in: self.stateCacheDirectory)
                    } catch {
                        guard self.isCurrentGeneration(generation) else { return false }
                        firstError = error.localizedDescription
                    }
                }

                // Select & hydrate the active conversation immediately without waiting for other workspaces.
                // Important: even when `selectedWorkspaceJid` was restored from SWR disk cache, we MUST
                // refresh the active session so its messages, model selection, and follow-ups stay live.
                if self.selectedWorkspaceJid == nil {
                    let savedSession = self.userDefaults.string(forKey: self.scopedDefaultsKey(Self.lastSessionDefaultsKey))
                    if let savedWs,
                       list.contains(where: { $0.jid == savedWs }),
                       let savedSession,
                       self.sessionsByWorkspace[savedWs]?.contains(where: { $0.id == savedSession }) == true {
                        await self.selectSession(workspaceJid: savedWs, sessionId: savedSession)
                        guard self.isCurrentGeneration(generation) else { return false }
                    } else if let targetWs = priorityJid ?? list.first?.jid {
                        self.selectedWorkspaceJid = targetWs
                        if let firstSession = self.sessionsByWorkspace[targetWs]?.first {
                            await self.selectSession(workspaceJid: targetWs, sessionId: firstSession.id)
                            guard self.isCurrentGeneration(generation) else { return false }
                        }
                    }
                } else if let activeWs = self.selectedWorkspaceJid {
                    let resolvedWs = list.contains(where: { $0.jid == activeWs }) ? activeWs : (list.first?.jid ?? activeWs)
                    self.selectedWorkspaceJid = resolvedWs
                    if let activeSid = self.selectedSessionId,
                       self.sessionsByWorkspace[resolvedWs]?.contains(where: { $0.id == activeSid }) == true {
                        await self.selectSession(workspaceJid: resolvedWs, sessionId: activeSid)
                        guard self.isCurrentGeneration(generation) else { return false }
                    } else if let firstSession = self.sessionsByWorkspace[resolvedWs]?.first {
                        await self.selectSession(workspaceJid: resolvedWs, sessionId: firstSession.id)
                        guard self.isCurrentGeneration(generation) else { return false }
                    } else {
                        self.selectedSessionId = nil
                        await self.loadActiveModelSelection(force: false)
                        guard self.isCurrentGeneration(generation) else { return false }
                    }
                }

                // Step B (only when server did not bundle sessions): warm up remaining workspaces with bounded concurrency.
                let remainingJids = bundledSessions == nil ? list.map(\.jid).filter { $0 != priorityJid } : []
                if !remainingJids.isEmpty {
                    let maxConcurrent = 3
                    var nextIndex = 0
                    await withTaskGroup(of: (String, Result<[SessionInfo], any Error>).self) { group in
                        guard self.isCurrentGeneration(generation) else { return }
                        while nextIndex < min(maxConcurrent, remainingJids.count) {
                            let jid = remainingJids[nextIndex]
                            nextIndex += 1
                            group.addTask {
                                do {
                                    return (jid, .success(try await client.fetchSessions(workspaceJid: jid)))
                                } catch {
                                    return (jid, .failure(error))
                                }
                            }
                        }
                        for await (jid, outcome) in group {
                            guard self.isCurrentGeneration(generation) else { group.cancelAll(); break }
                            switch outcome {
                            case let .success(sessions):
                                self.sessionsByWorkspace[jid] = sessions
                            case let .failure(error):
                                if firstError == nil { firstError = error.localizedDescription }
                            }
                            if nextIndex < remainingJids.count {
                                let nextJid = remainingJids[nextIndex]
                                nextIndex += 1
                                group.addTask {
                                    do {
                                        return (nextJid, .success(try await client.fetchSessions(workspaceJid: nextJid)))
                                    } catch {
                                        return (nextJid, .failure(error))
                                    }
                                }
                            }
                        }
                    }
                    guard self.isCurrentGeneration(generation) else { return false }
                    HCStateCache.saveIfChanged("sessions_by_workspace", value: self.sessionsByWorkspace, in: self.stateCacheDirectory)
                }

                if self.sessionsByWorkspace.values.allSatisfy(\.isEmpty), let firstError {
                    self.chatError = "加载会话列表失败：\(firstError)"
                }

                if let apnsHex = APNsPushCenter.shared.deviceTokenHex {
                    await self.syncAPNsTokenToServer(apnsHex)
                    guard self.isCurrentGeneration(generation) else { return false }
                }
                return true
            } catch {
                guard self.isCurrentGeneration(generation) else { return false }
                self.chatError = error.localizedDescription
                return false
            }
        }
    }

    public func createWorkspace(name: String, folder: String = "", executionMode: String = "host") async {
        let generation = loginGeneration
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedFolder = folder.trimmingCharacters(in: .whitespacesAndNewlines)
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
                workMode: executionMode,
                kind: "workspace",
                isHome: false,
                isMyHome: false,
                executionMode: executionMode,
                agentProfileName: "HappyClaw",
                agentProfileAvatarEmoji: "✦",
                lastMessageTime: ISO8601DateFormatter().string(from: Date())
            )
            workspaces.append(ws)
            expandedWorkspaces.insert(ws.jid)
            await createSession(in: ws.jid)
            guard self.isCurrentGeneration(generation) else { return }
            showToast("已创建工作区「\(trimmedName)」")
            return
        }

        guard let client = apiClient else { return }
        do {
            let created = try await client.createWorkspace(
                name: trimmedName,
                folder: trimmedFolder.isEmpty ? nil : trimmedFolder,
                executionMode: executionMode
            )
            guard self.isCurrentGeneration(generation) else { return }
            await refreshWorkspaces()
            guard self.isCurrentGeneration(generation) else { return }
            expandedWorkspaces.insert(created.jid)
            showToast("已创建工作区「\(created.name)」")
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            chatError = error.localizedDescription
        }
    }

    public func renameWorkspace(jid: String, name: String) async {
        let generation = loginGeneration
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
            guard self.isCurrentGeneration(generation) else { return }
            await refreshWorkspaces()
            guard self.isCurrentGeneration(generation) else { return }
            showToast("已重命名工作区")
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            chatError = error.localizedDescription
            showToast("重命名失败：\(error.localizedDescription)")
        }
    }

    public func togglePinWorkspace(_ workspace: WorkspaceGroup) async {
        let generation = loginGeneration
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
            guard self.isCurrentGeneration(generation) else { return }
            workspaces = Self.sortWorkspaces(
                workspaces.map { $0.jid == workspace.jid ? $0.withPinnedAt(serverPinnedAt) : $0 }
            )
            HCStateCache.saveIfChanged("workspaces", value: workspaces, in: stateCacheDirectory)
            showToast(targetPinned ? "已置顶工作区「\(workspace.name)」" : "已取消置顶「\(workspace.name)」")
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            workspaces = previous
            HCStateCache.saveIfChanged("workspaces", value: workspaces, in: stateCacheDirectory)
            chatError = error.localizedDescription
            showToast("置顶失败：\(error.localizedDescription)")
        }
    }

    public func togglePinSession(workspaceJid: String, session: SessionInfo) async {
        let generation = loginGeneration
        HCHaptics.medium()
        let targetPinned = !session.isPinned
        let previous = sessionsByWorkspace[workspaceJid] ?? []
        let optimisticTimestamp = targetPinned ? ISO8601DateFormatter().string(from: Date()) : nil
        let updated = previous.map { $0.id == session.id ? $0.withPinnedAt(optimisticTimestamp) : $0 }
        sessionsByWorkspace[workspaceJid] = SessionOrdering.sort(updated)
        if !isDemoMode {
            HCStateCache.saveIfChanged("sessions_by_workspace", value: sessionsByWorkspace, in: stateCacheDirectory)
        }
        if isDemoMode {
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
            guard self.isCurrentGeneration(generation) else { return }
            let synced = (sessionsByWorkspace[workspaceJid] ?? []).map {
                $0.id == session.id ? $0.withPinnedAt(serverPinnedAt) : $0
            }
            sessionsByWorkspace[workspaceJid] = SessionOrdering.sort(synced)
            HCStateCache.saveIfChanged("sessions_by_workspace", value: sessionsByWorkspace, in: stateCacheDirectory)
            showToast(targetPinned ? "已置顶会话「\(session.name)」" : "已取消置顶「\(session.name)」")
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            sessionsByWorkspace[workspaceJid] = previous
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
        let generation = loginGeneration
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
            guard self.isCurrentGeneration(generation) else { return }
            if selectedWorkspaceJid == jid {
                selectedWorkspaceJid = nil
                selectedSessionId = nil
            }
            await refreshWorkspaces()
            guard self.isCurrentGeneration(generation) else { return }
            showToast("已删除工作区")
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            chatError = error.localizedDescription
        }
    }

    public func renameSession(workspaceJid: String, sessionId: String, name: String) async {
        let generation = loginGeneration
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
            guard self.isCurrentGeneration(generation) else { return }
            await refreshSessions(workspaceJid: workspaceJid)
            guard self.isCurrentGeneration(generation) else { return }
            showToast("已重命名会话")
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            chatError = error.localizedDescription
        }
    }

    public func refreshSessions(workspaceJid: String) async {
        let generation = loginGeneration
        guard !isDemoMode, let client = apiClient else { return }
        do {
            let sessions = try await client.fetchSessions(workspaceJid: workspaceJid)
            guard self.isCurrentGeneration(generation) else { return }
            sessionsByWorkspace[workspaceJid] = sessions
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            chatError = error.localizedDescription
        }
    }

    public func selectSession(workspaceJid: String, sessionId: String, switchToChat: Bool = false) async {
        let generation = loginGeneration
        let workspaceChanged = selectedWorkspaceJid != workspaceJid
        selectedWorkspaceJid = workspaceJid
        selectedSessionId = sessionId
        expandedWorkspaces.insert(workspaceJid)
        userDefaults.set(Array(expandedWorkspaces), forKey: scopedDefaultsKey(Self.expandedWorkspacesDefaultsKey))
        if !isDemoMode {
            userDefaults.set(workspaceJid, forKey: scopedDefaultsKey(Self.lastWorkspaceDefaultsKey))
            userDefaults.set(sessionId, forKey: scopedDefaultsKey(Self.lastSessionDefaultsKey))
        }
        chatError = nil
        composerFollowUpMode = .queue
        if switchToChat {
            openChatDetail()
        }

        // Restore per-session saved composer draft (local UserDefaults + iCloud KVS merged)
        let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        isSwitchingSessionDraft = true
        composerText = draftsBySessionKey[draftKey(key)]?.text ?? ""
        composerAttachments = attachmentsBySessionKey[key] ?? []
        isSending = sendingSessionKeys.contains(key)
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
        do {
            let hydrated = try await client.fetchSessionHydration(
                workspaceJid: workspaceJid,
                sessionId: sessionId
            )
            guard self.isCurrentGeneration(generation) else { return }
            hydratedViaSingleRTT = true
            let existing = messagesBySessionKey[key] ?? []
            messagesBySessionKey[key] = mergeMessageLists(fresh: hydrated.messages, existing: existing)
            hasMoreMessagesBySessionKey[key] = hydrated.hasMore
            followUpsBySessionKey[key] = hydrated.followUps
            syncFollowUpContentIntoMessages(chatJid: key, items: hydrated.followUps)
            if let usage = hydrated.contextUsage {
                contextUsageBySessionKey[key] = usage
            }
            if let selection = hydrated.modelSelection {
                applyModelSelectionState(selection, workspaceJid: workspaceJid, sessionKey: key)
                modelSelectionError = nil
            }
            requestScrollToBottom()
        } catch HappyClawAPIError.serverError(status: 404, _, _) {
            guard self.isCurrentGeneration(generation) else { return }
            // Older server without `/hydrate`: fall back cleanly to concurrent endpoints below.
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            // Non-404 transient failure: still attempt fallback endpoints before surfacing chatError.
        }

        if !hydratedViaSingleRTT {
            let selectionFetchTask = Task { [weak self] in
                guard let self, self.isCurrentGeneration(generation), self.activeSessionKey == key else { return }
                await self.loadActiveModelSelection(force: true)
                guard self.isCurrentGeneration(generation) else { return }
            }
            async let pageTask = client.fetchMessagesPage(workspaceJid: workspaceJid, sessionId: sessionId)
            async let followUpsTask = try? client.fetchFollowUps(chatJid: key)
            async let ctxTask = try? client.fetchContextUsage(workspaceJid: workspaceJid, sessionId: sessionId)

            do {
                let page = try await pageTask
                guard self.isCurrentGeneration(generation) else { return }
                let existing = messagesBySessionKey[key] ?? []
                messagesBySessionKey[key] = mergeMessageLists(fresh: page.messages, existing: existing)
                hasMoreMessagesBySessionKey[key] = page.hasMore
                requestScrollToBottom()
            } catch {
                guard self.isCurrentGeneration(generation) else { return }
                chatError = error.localizedDescription
            }
            if let followUps = await followUpsTask {
                guard self.isCurrentGeneration(generation) else { return }
                followUpsBySessionKey[key] = followUps
                syncFollowUpContentIntoMessages(chatJid: key, items: followUps)
            }
            if let usage = await ctxTask {
                guard self.isCurrentGeneration(generation) else { return }
                contextUsageBySessionKey[key] = usage
            }
            await selectionFetchTask.value
            guard self.isCurrentGeneration(generation) else { return }
        }

        if let files = await filesTask {
            guard self.isCurrentGeneration(generation) else { return }
            filesByWorkspace[workspaceJid] = files
        }
        if workspaceChanged, let memories = await memoryTask {
            guard self.isCurrentGeneration(generation) else { return }
            memoryItems = memories
        }
    }

    /// Explicitly load or retry model connections & selection for the active session/workspace.
    /// Surfaces real errors instead of silently showing "暂无可用模型连接".
    public func loadActiveModelSelection(force: Bool = false) async {
        let generation = loginGeneration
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
        defer { if self.loginGeneration == generation { isLoadingModelSelection = false } }
        do {
            if let sid, let key {
                let selection = try await client.fetchModelSelection(workspaceJid: wsJid, sessionId: sid)
                guard self.isCurrentGeneration(generation) else { return }
                applyModelSelectionState(selection, workspaceJid: wsJid, sessionKey: key)
            } else {
                let options = try await client.fetchModelOptions(workspaceJid: wsJid)
                guard self.isCurrentGeneration(generation) else { return }
                modelOptionsByWorkspace[wsJid] = options
            }
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            // Fall back to workspace-level model-options if session-level query failed (e.g. session not ready yet).
            if let fallbackOptions = try? await client.fetchModelOptions(workspaceJid: wsJid),
               !fallbackOptions.isEmpty {
                guard self.isCurrentGeneration(generation) else { return }
                modelOptionsByWorkspace[wsJid] = fallbackOptions
                modelSelectionError = nil
            } else {
                guard isCurrentGeneration(generation) else { return }
                modelSelectionError = error.localizedDescription
            }
        }
    }

    public func loadOlderMessages() async {
        let generation = loginGeneration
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
        defer { if self.loginGeneration == generation { isLoadingOlderMessages = false } }

        do {
            let page = try await client.fetchMessagesPage(
                workspaceJid: wsJid,
                sessionId: sid,
                limit: 50,
                before: oldest.timestamp
            )
            guard self.isCurrentGeneration(generation) else { return }
            let existing = messagesBySessionKey[key] ?? []
            let existingIds = Set(existing.map(\.id))
            let older = page.messages.filter { !existingIds.contains($0.id) }
            messagesBySessionKey[key] = older + existing
            hasMoreMessagesBySessionKey[key] = page.hasMore && !older.isEmpty
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            chatError = error.localizedDescription
        }
    }

    @discardableResult
    public func createSession(in workspaceJid: String, name: String? = nil) async -> SessionInfo? {
        let generation = loginGeneration
        guard !isCreatingSession else { return nil }
        isCreatingSession = true
        chatError = nil
        defer { if self.loginGeneration == generation { isCreatingSession = false } }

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
            guard self.isCurrentGeneration(generation) else { return nil }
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
            guard self.isCurrentGeneration(generation) else { return nil }
            if let selection = await selectionTask {
                guard self.isCurrentGeneration(generation) else { return nil }
                applyModelSelectionState(selection, workspaceJid: workspaceJid, sessionKey: key)
            }
            if let files = await filesTask {
                guard self.isCurrentGeneration(generation) else { return nil }
                filesByWorkspace[workspaceJid] = files
            }
            showToast("已新建会话")
            return session
        } catch {
            guard self.isCurrentGeneration(generation) else { return nil }
            chatError = error.localizedDescription
            return nil
        }
    }

    public func deleteSession(workspaceJid: String, sessionId: String) async {
        let generation = loginGeneration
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
            guard self.isCurrentGeneration(generation) else { return }
            await refreshSessions(workspaceJid: workspaceJid)
            guard self.isCurrentGeneration(generation) else { return }
            if selectedWorkspaceJid == workspaceJid && selectedSessionId == sessionId {
                if let next = sessionsByWorkspace[workspaceJid]?.first {
                    await selectSession(workspaceJid: workspaceJid, sessionId: next.id)
                    guard self.isCurrentGeneration(generation) else { return }
                } else {
                    selectedSessionId = nil
                }
            }
            showToast("已删除会话")
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            chatError = error.localizedDescription
        }
    }

    public func selectModel(_ option: ModelOptionItem, effort: String? = nil) async {
        let generation = loginGeneration
        guard option.usable else {
            chatError = option.needsReauth ? "该 Codex 连接需要重新授权" : "当前连接暂不可用"
            return
        }
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId, let key = activeSessionKey else { return }
        let chosenEffort = effort ?? option.defaultEffort
        let effectiveName = option.isRelayPassthrough ? (option.provider ?? "中转站默认") : option.displayName
        modelSummaryBySessionKey[key] = SessionModelSummary(
            modelConfigId: option.modelConfigId,
            connectionName: option.provider,
            model: option.model.isEmpty ? effectiveName : option.model,
            effort: chosenEffort,
            isCustomSelection: true
        )
        if isDemoMode {
            let base = modelSelectionBySessionKey[key] ?? HappyClawFixtures.demoModelSelectionState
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
            guard self.isCurrentGeneration(generation) else { return }
            applyModelSelectionState(updated, workspaceJid: wsJid, sessionKey: key)
            showToast("已切换至 \(effectiveName)")
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            chatError = error.localizedDescription
        }
    }

    public func selectEffort(_ effort: String) async {
        let generation = loginGeneration
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId, let key = activeSessionKey else { return }
        let current = activeModelSelection
        let targetConfigId = current?.isCustomSelection == true
            ? current?.selectedModelConfigId
            : current?.defaultModelConfigId
        let targetModel = current?.isCustomSelection == true
            ? current?.selectedModel
            : current?.defaultModel

        if isDemoMode {
            let base = current ?? HappyClawFixtures.demoModelSelectionState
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
            if let existing = modelSummaryBySessionKey[key] {
                modelSummaryBySessionKey[key] = SessionModelSummary(
                    modelConfigId: existing.modelConfigId,
                    connectionName: existing.connectionName,
                    model: existing.model,
                    effort: effort,
                    isCustomSelection: targetConfigId != nil
                )
            }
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
            guard self.isCurrentGeneration(generation) else { return }
            applyModelSelectionState(updated, workspaceJid: wsJid, sessionKey: key)
            showToast("推理强度已切换为 \(effort)")
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            chatError = error.localizedDescription
        }
    }

    public func resetModelToDefault() async {
        let generation = loginGeneration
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
            guard self.isCurrentGeneration(generation) else { return }
            applyModelSelectionState(updated, workspaceJid: wsJid, sessionKey: key)
            showToast("已恢复默认模型")
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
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

    /// Photo loading can finish after navigation or an identity change.
    func addComposerAttachment(_ attachment: OutgoingImageAttachment, to sessionKey: String?, generation: UUID) {
        guard isCurrentGeneration(generation) else { return }
        if activeSessionKey == sessionKey {
            addComposerAttachment(attachment)
        } else if let sessionKey, (attachmentsBySessionKey[sessionKey]?.count ?? 0) < 10 {
            attachmentsBySessionKey[sessionKey, default: []].append(attachment)
        }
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
        let generation = loginGeneration
        guard !isDemoMode, let client = apiClient else { return nil }
        let result = try? await client.fetchOriginalAttachment(
            chatJid: chatJid,
            messageId: messageId,
            index: index
        )
        guard isCurrentGeneration(generation) else { return nil }
        return result
    }

    public func uploadFileToActiveWorkspace(
        fileName: String,
        data: Data,
        mimeType: String = "application/octet-stream",
        insertReference: Bool = false
    ) async {
        let generation = loginGeneration
        let targetSessionKey = activeSessionKey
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
        defer { if self.loginGeneration == generation { isUploadingFile = false } }
        do {
            let uploaded = try await client.uploadWorkspaceFile(
                workspaceJid: wsJid,
                fileName: fileName,
                data: data,
                mimeType: mimeType
            )
            guard self.isCurrentGeneration(generation) else { return }
            if let sid = selectedSessionId,
               let files = try? await client.fetchFiles(workspaceJid: wsJid, sessionId: sid) {
                guard self.isCurrentGeneration(generation) else { return }
                filesByWorkspace[wsJid] = files
            }
            guard isCurrentGeneration(generation) else { return }
            let uploadedPath = uploaded.first?.path ?? uploaded.first?.name ?? fileName
            let uploadedName = uploaded.first?.name ?? fileName
            if insertReference, activeSessionKey == targetSessionKey {
                insertFileReferenceToComposer(uploadedPath)
            } else {
                showToast("已上传 \(uploadedName) 到工作区")
            }
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            chatError = error.localizedDescription
            showToast("上传失败：\(error.localizedDescription)")
        }
    }

    public func clearActiveHistory() async {
        let generation = loginGeneration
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
            guard self.isCurrentGeneration(generation) else { return }
            messagesBySessionKey[key] = []
            reducerBySessionKey[key]?.reset()
            showToast("已重置当前会话上下文")
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            chatError = error.localizedDescription
        }
    }

    public func sendCurrentDraft(overrideText: String? = nil, mode: FollowUpMode? = nil) async {
        let generation = loginGeneration
        let text = (overrideText ?? composerText).trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingAttachments = overrideText == nil ? composerAttachments : []
        guard !text.isEmpty || !pendingAttachments.isEmpty else { return }
        guard !isSending else { return }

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
                guard isCurrentGeneration(generation) else { return }
                let reason = chatError ?? "无法自动创建新会话，请稍后重试"
                showToast("发送失败：\(reason)")
                return
            }
            guard isCurrentGeneration(generation) else { return }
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
        deleteDraft(for: key)
        saveLocalDrafts()
        if !isDemoMode {
            pushCloudSnapshotIfEnabled()
        }

        if isDemoMode {
            requestScrollToBottom()
            await simulateDemoReply(sessionKey: key, prompt: text, attachments: pendingAttachments)
            guard self.isCurrentGeneration(generation) else { return }
            return
        }

        guard let client = apiClient else {
            if overrideText == nil {
                if composerText.isEmpty { composerText = text }
                if composerAttachments.isEmpty && !pendingAttachments.isEmpty {
                    composerAttachments = pendingAttachments
                }
            }
            let msg = "尚未连接到 HappyClaw 服务器"
            chatError = msg
            showToast("发送失败：\(msg)")
            return
        }
        sendingSessionKeys.insert(key)
        isSending = activeSessionKey.map { sendingSessionKeys.contains($0) } ?? false
        chatError = nil
        defer {
            if loginGeneration == generation {
                sendingSessionKeys.remove(key)
                isSending = activeSessionKey.map { sendingSessionKeys.contains($0) } ?? false
            }
        }

        do {
            let response = try await client.sendMessage(
                workspaceJid: wsJid,
                sessionId: sid,
                content: text,
                attachments: pendingAttachments,
                followUpBehavior: effectiveFollowUpMode
            )
            guard self.isCurrentGeneration(generation) else { return }
            if response.cleared == true {
                messagesBySessionKey[key] = []
                followUpsBySessionKey[key] = []
                reducerBySessionKey[key]?.reset()
                showToast("已清空当前会话上下文")
                return
            }
            let messageId = response.messageId ?? UUID().uuidString
            let timestamp = response.timestamp ?? ISO8601DateFormatter().string(from: Date())
            let optimisticAttachments = pendingAttachments.isEmpty
                ? nil
                : pendingAttachments.map { $0.asMessageAttachment() }
            let isQueued = response.disposition == "queued"
            let optimistic = ChatMessage(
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
            appendMessageIfNeeded(optimistic, to: key)
            requestScrollToBottom()
            if response.disposition == "started" {
                startRun(chatJid: key, runId: response.runId)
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
                Task {
                    guard isCurrentGeneration(generation) else { return }
                    await loadFollowUps(for: key)
                }
            } else if response.disposition == "steered" {
                showToast("已插队引导当前对话")
                Task {
                    guard isCurrentGeneration(generation) else { return }
                    await loadFollowUps(for: key)
                }
            }
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            if overrideText == nil {
                if activeSessionKey == key {
                    if composerText.isEmpty { composerText = text }
                    if composerAttachments.isEmpty { composerAttachments = pendingAttachments }
                } else {
                    let draftKey = draftKey(key)
                    if draftsBySessionKey[draftKey] == nil {
                        draftsBySessionKey[draftKey] = SyncedDraft(text: text)
                    }
                    if attachmentsBySessionKey[key]?.isEmpty != false {
                        attachmentsBySessionKey[key] = pendingAttachments
                    }
                    scheduleDebouncedDraftPersistence()
                }
            }
            chatError = error.localizedDescription
            showToast("发送失败：\(error.localizedDescription)")
        }
    }

    public func stopActiveSession() async {
        let generation = loginGeneration
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return }
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        if isDemoMode {
            reducerBySessionKey[key]?.finish()
            return
        }
        guard let client = apiClient else { return }
        do {
            try await client.stopSession(workspaceJid: wsJid, sessionId: sid)
            guard self.isCurrentGeneration(generation) else { return }
            reducerBySessionKey[key]?.finish()
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            chatError = error.localizedDescription
        }
    }

}
