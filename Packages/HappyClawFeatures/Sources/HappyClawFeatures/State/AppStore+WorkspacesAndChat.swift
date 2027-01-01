import Foundation
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit
import HappyClawSession
import HappyClawFeatureSupport

@MainActor
extension AppStore {
    // MARK: - Workspaces & Chat

    public func refreshWorkspaces(afterCurrent: Bool = false) async {
        let scope = taskScope, canContinue = AppLockActionGate.continuationCheck(for: self)
        let pageCheck = AppLockActionGate.pageCheck(for: self)
        guard canContinue(), let client = apiClient else { return }
        await refreshCoalescer.run(key: "workspaces", ttl: 5, force: true, afterCurrent: afterCurrent) {
            guard canContinue() else { return false }
            let busyRequest = self.beginBusy(\.isLoadingSessions)
            defer { self.endBusy(\.isLoadingSessions, request: busyRequest, scope: scope) }

            do {
                let bulkFetch = SessionPagingCoordinator.beginBulkSessionFetch(store: self), syncRev = self.activeEventRouter.beginSessionSyncRevision(), iconRevs = self.accountSession?.captureWorkspaceIconRevisions() ?? [:]
                defer { SessionPagingCoordinator.endBulkSessionFetch(store: self, token: bulkFetch.token); self.activeEventRouter.endSessionSyncRevision(syncRev.token) }
                let snapshot = try await client.fetchWorkspacesWithSessions(includeSessions: true, sessionsLimit: SessionListPaging.pageSize)
                guard canContinue() else { return false }
                let list = self.accountSession?.reconcileRefreshedWorkspaces(snapshot.workspaces, sinceIconRevisions: iconRevs) ?? snapshot.workspaces
                let bundledSessions = snapshot.sessionsByWorkspace
                self.workspaces = list
                self.saveStateCacheIfChanged("workspaces", value: self.accountSession?.confirmedWorkspacesSnapshot(from: list) ?? list)

                let savedWs = self.userDefaults.string(forKey: self.scopedDefaultsKey(Self.lastWorkspaceDefaultsKey))
                let priorityJid = SceneSession.preferredPriorityWorkspaceJid(store: self, workspaces: list, savedWs: savedWs)
                if self.appEnvironment == nil, let priorityJid, self.expandedWorkspaces.isEmpty {
                    self.expandedWorkspaces.insert(priorityJid)
                    if self.persistsSessionState {
                        self.userDefaults.set(Array(self.expandedWorkspaces), forKey: self.scopedDefaultsKey(Self.expandedWorkspacesDefaultsKey))
                    }
                }

                // Fast path: server returned `sessions_by_group` in the same round trip (1 RTT total).
                var firstError: String?, priorityLoaded = false
                if let bundledSessions {
                    var replaced: Set<String> = []
                    for (jid, sessions) in bundledSessions {
                        let rawPage = snapshot.sessionPagesByWorkspace?[jid], state = SessionListPaging.interpretBundled(sessions: sessions, page: rawPage)
                        let isAuth = snapshot.authoritativeSessionWorkspaces.contains(jid) && !(state == nil && rawPage?.hasMore == true)
                        if self.applyRefreshedSessionHead(workspaceJid: jid, head: sessions, state: state, sinceAgentStatusRevision: bulkFetch.revisions[jid] ?? 0, headSequence: bulkFetch.headSequence, isAuthoritative: isAuth) {
                            let accepted = SessionPagingCoordinator.acceptedServerSessionsForPinReconciliation(store: self, workspaceJid: jid, rawServerSessions: sessions, sinceAgentStatusRevision: bulkFetch.revisions[jid] ?? 0)
                            self.reconcileServerSessionPins(workspaceJid: jid, sessions: accepted)
                            if isAuth && state == nil && rawPage?.hasMore != true { replaced.insert(jid) }
                        }
                    }
                    self.saveStateCacheIfChanged("sessions_by_workspace", value: self.sessionsByWorkspace)
                    self.mirrorWorkspacesAndSessionsToEventRouter(workspaces: self.accountSession?.confirmedWorkspacesSnapshot(from: list) ?? list, replacedWorkspaceJids: replaced, sinceSessionMutationRevision: syncRev.revision)
                } else if let priorityJid {
                    guard canContinue() else { return false }
                    do {
                        let fetch = SessionPagingCoordinator.beginWorkspaceSessionFetch(store: self, workspaceJid: priorityJid), prioSync = self.activeEventRouter.beginSessionSyncRevision()
                        defer { SessionPagingCoordinator.endWorkspaceSessionFetch(store: self, workspaceJid: priorityJid, token: fetch.token); self.activeEventRouter.endSessionSyncRevision(prioSync.token) }
                        let window = try await Self.fetchSessionWindow(client: client, workspaceJid: priorityJid, minimumCount: self.sessionRefreshTarget(in: priorityJid), canContinue: pageCheck)
                        guard canContinue() else { return false }
                        if self.applyRefreshedSessionHead(workspaceJid: priorityJid, head: window.sessions, state: window.state, sinceAgentStatusRevision: fetch.revision, headSequence: fetch.headSequence, isAuthoritative: window.isAuthoritative) {
                            priorityLoaded = window.isAuthoritative; self.reconcileServerSessionPins(workspaceJid: priorityJid, sessions: SessionPagingCoordinator.acceptedServerSessionsForPinReconciliation(store: self, workspaceJid: priorityJid, rawServerSessions: window.sessions, sinceAgentStatusRevision: fetch.revision))
                            self.saveStateCacheIfChanged("sessions_by_workspace", value: self.sessionsByWorkspace)
                            let replaced: Set<String> = (window.isAuthoritative && window.state == nil) ? [priorityJid] : []
                            self.mirrorWorkspacesAndSessionsToEventRouter(workspaces: self.accountSession?.confirmedWorkspacesSnapshot() ?? self.workspaces, workspaceJid: priorityJid, replacedWorkspaceJids: replaced, sinceSessionMutationRevision: prioSync.revision)
                        }
                    } catch {
                        guard canContinue() else { return false }
                        firstError = error.localizedDescription
                    }
                }

                // Let SceneSession own window selection and its persisted defaults.
                var hydratedSessionKeys: Set<String> = []
                let initialLoadedJids = bundledSessions.map { Set($0.keys).filter { !self.sessionPaging.degradedPagingWorkspaces.contains($0) } }
                    ?? (priorityLoaded ? Set([priorityJid].compactMap { $0 }) : [])
                guard canContinue(), await SceneSession.reconcileSelectionAfterWorkspacesRefresh(
                    store: self, priorityJid: priorityJid, savedWs: savedWs,
                    loadedWorkspaceJids: initialLoadedJids, hydratedSessionKeys: &hydratedSessionKeys
                ), canContinue() else { return false }

                // Step B (only when server did not bundle sessions): warm up remaining workspaces with bounded concurrency.
                let remainingJids = bundledSessions == nil ? list.map(\.jid).filter { $0 != priorityJid } : []
                if !remainingJids.isEmpty {
                    let maxConcurrent = 3
                    var nextIndex = 0, acceptedFallbackJids: Set<String> = []
                    let completed = await withTaskGroup(of: SessionWindowFetchResult?.self) { group -> Bool in
                        guard canContinue() else { group.cancelAll(); return false }
                        var inFlightTokens: [(String, UUID, UUID)] = []
                        defer { for (jid, token, sToken) in inFlightTokens { SessionPagingCoordinator.endWorkspaceSessionFetch(store: self, workspaceJid: jid, token: token); self.activeEventRouter.endSessionSyncRevision(sToken) } }
                        @MainActor func enqueue(_ jid: String) {
                            guard !group.isCancelled, canContinue() else { group.cancelAll(); return }
                            let minimum = self.sessionRefreshTarget(in: jid), fetch = SessionPagingCoordinator.beginWorkspaceSessionFetch(store: self, workspaceJid: jid), sRev = self.activeEventRouter.beginSessionSyncRevision()
                            inFlightTokens.append((jid, fetch.token, sRev.token))
                            group.addTask {
                                if Task.isCancelled { return nil }
                                return await Self.fetchSessionWindowResult(client: client, workspaceJid: jid, minimumCount: minimum, agentStatusRevision: fetch.revision, headSequence: fetch.headSequence, fetchToken: fetch.token, routerSessionMutationRevision: sRev.revision, canContinue: pageCheck)
                            }
                        }
                        while nextIndex < min(maxConcurrent, remainingJids.count) { enqueue(remainingJids[nextIndex]); nextIndex += 1 }
                        for await result in group {
                            guard let result, !group.isCancelled, canContinue() else { group.cancelAll(); return false }
                            if let token = result.fetchToken, let idx = inFlightTokens.firstIndex(where: { $0.1 == token }) {
                                let (_, fTok, sTok) = inFlightTokens.remove(at: idx)
                                SessionPagingCoordinator.endWorkspaceSessionFetch(store: self, workspaceJid: result.workspaceJid, token: fTok)
                                self.activeEventRouter.endSessionSyncRevision(sTok)
                            }
                            if let sessions = result.sessions, self.applyRefreshedSessionHead(workspaceJid: result.workspaceJid, head: sessions, state: result.state, sinceAgentStatusRevision: result.agentStatusRevision, headSequence: result.headSequence, isAuthoritative: result.isAuthoritative) {
                                if result.isAuthoritative { acceptedFallbackJids.insert(result.workspaceJid) }
                                self.reconcileServerSessionPins(workspaceJid: result.workspaceJid, sessions: SessionPagingCoordinator.acceptedServerSessionsForPinReconciliation(store: self, workspaceJid: result.workspaceJid, rawServerSessions: sessions, sinceAgentStatusRevision: result.agentStatusRevision))
                                self.mirrorWorkspacesAndSessionsToEventRouter(workspaceJid: result.workspaceJid, replacedWorkspaceJids: (result.isAuthoritative && result.state == nil) ? [result.workspaceJid] : [], sinceSessionMutationRevision: result.routerSessionMutationRevision)
                            } else if result.sessions == nil, let errorMessage = result.errorMessage, firstError == nil { firstError = errorMessage }
                            if nextIndex < remainingJids.count { enqueue(remainingJids[nextIndex]); nextIndex += 1 }
                        }
                        return !group.isCancelled
                    }
                    guard completed, canContinue() else { return false }
                    self.saveStateCacheIfChanged("sessions_by_workspace", value: self.sessionsByWorkspace)
                    self.activeEventRouter.enqueueWorkspacesAndSessionsCommit(workspaces: self.accountSession?.confirmedWorkspacesSnapshot() ?? self.workspaces, sessions: [])
                    if let appEnvironment = self.appEnvironment {
                        guard canContinue(), await SceneSession.reconcileAfterWorkspacesRefresh(
                            store: self, appEnvironment: appEnvironment,
                            loadedWorkspaceJids: initialLoadedJids.union(acceptedFallbackJids),
                            hydratedSessionKeys: &hydratedSessionKeys
                        ), canContinue() else { return false }
                    }
                }

                if self.sessionsByWorkspace.values.allSatisfy(\.isEmpty), let firstError {
                    self.chatError = "加载会话列表失败：\(firstError)"
                }

                if let apnsHex = APNsPushCenter.shared.deviceTokenHex {
                    guard canContinue() else { return false }
                    await self.syncAPNsTokenToServer(apnsHex)
                    guard canContinue() else { return false }
                }
                return true
            } catch {
                guard canContinue() else { return false }
                self.chatError = error.localizedDescription
                return false
            }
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
        let scope = taskScope
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard AppLockActionGate.allows(self), let client = apiClient else { return }
        do {
            try await client.renameWorkspace(jid: jid, name: trimmed)
            guard scope.isActive, AppLockActionGate.allows(self) else { return }
            await AppLockActionGate.withExternalLockGuard { await self.refreshWorkspaces() }
            guard scope.isActive, AppLockActionGate.allows(self) else { return }
            showToast("已重命名工作区")
        } catch {
            guard scope.isActive, AppLockActionGate.allows(self) else { return }
            chatError = error.localizedDescription
            showToast("重命名失败：\(error.localizedDescription)")
        }
    }

    public func togglePinWorkspace(_ workspace: WorkspaceGroup) async {
        let scope = taskScope
        guard workspace.isHome != true && workspace.isMyHome != true else {
            showToast("主工作区默认固定在顶部")
            return
        }
        HCHaptics.medium()
        let targetPinned = !workspace.isPinned
        let previousPinnedAt = workspace.pinnedAt
        let optimisticTimestamp = targetPinned ? HCISO8601.plain.string(from: Date()) : nil
        func applyPin(_ value: String?) {
            workspaces = Self.sortWorkspaces(workspaces.map { $0.jid == workspace.jid ? $0.withPinnedAt(value) : $0 })
            if let accountSession { accountSession.persistConfirmedWorkspaces() } else { saveStateCacheIfChanged("workspaces", value: workspaces) }
        }
        applyPin(optimisticTimestamp)
        guard let client = apiClient else { return }
        do {
            let serverPinnedAt = try await client.setWorkspacePinned(workspaceJid: workspace.jid, pinned: targetPinned)
            guard scope.isActive else { return }
            applyPin(serverPinnedAt)
            showToast(targetPinned ? "已置顶工作区「\(workspace.name)」" : "已取消置顶「\(workspace.name)」")
        } catch {
            guard scope.isActive else { return }
            applyPin(previousPinnedAt)
            chatError = error.localizedDescription
            showToast("置顶失败：\(error.localizedDescription)")
        }
    }

    public func togglePinSession(workspaceJid: String, session: SessionInfo) async {
        let pinKey = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: session.id)
        if !SidebarCustomGroupCoordinator.isInsideSerializedSession(pinKey), let prefs = accountSession?.workspaceSidebarPrefs {
            _ = await SidebarCustomGroupCoordinator.togglePinSession(workspaceJid: workspaceJid, session: session, store: self, prefs: prefs)
            return
        }
        let scope = taskScope, identityGen = ownership.identityGeneration, userEpoch = sharedData.messageCacheUserEpoch
        guard AppLockActionGate.allows(self) else { return }
        HCHaptics.medium()
        let targetPinned = !session.isPinned
        let previous = sessionsByWorkspace[workspaceJid] ?? []
        let optimisticUpdatedAt = max(Date().timeIntervalSince1970, (pinnedSessionsByKey[pinKey]?.updatedAt ?? 0) + 0.001)
        let optimisticTimestamp = targetPinned ? HCISO8601.plain.string(from: Date()) : nil
        sessionsByWorkspace[workspaceJid] = SessionOrdering.sort(previous.map { $0.id == session.id ? $0.withPinnedAt(optimisticTimestamp) : $0 })
        pinnedSessionsByKey[pinKey] = SyncedSessionPin(pinned: targetPinned, pinnedAt: optimisticTimestamp, updatedAt: optimisticUpdatedAt)
        // Persist only settled pins so a locked failure needs no cache rollback.
        do {
            guard let client = apiClient else { throw HappyClawAPIError.unauthorized }
            let serverPinnedAt = try await client.setSessionPinned(workspaceJid: workspaceJid, sessionId: session.id, pinned: targetPinned)
            guard scope.isActive, admitsIdentity(identityGen), sharedData.messageCacheUserEpoch == userEpoch, AppLockActionGate.allows(self), pinnedSessionsByKey[pinKey]?.updatedAt == optimisticUpdatedAt else { return }
            sessionsByWorkspace[workspaceJid] = SessionOrdering.sort((sessionsByWorkspace[workspaceJid] ?? []).map { $0.id == session.id ? $0.withPinnedAt(serverPinnedAt) : $0 })
            let confirmedTs = max(Date().timeIntervalSince1970, optimisticUpdatedAt + 0.001)
            pinnedSessionsByKey[pinKey] = SyncedSessionPin(pinned: targetPinned, pinnedAt: serverPinnedAt, updatedAt: confirmedTs)
            saveLocalPinnedSessions()
            saveStateCacheIfChanged("sessions_by_workspace", value: sessionsByWorkspace)
            showToast(targetPinned ? "已置顶会话「\(session.name)」" : "已取消置顶「\(session.name)」")
        } catch {
            guard scope.isActive, admitsIdentity(identityGen), sharedData.messageCacheUserEpoch == userEpoch, pinnedSessionsByKey[pinKey]?.updatedAt == optimisticUpdatedAt else { return }
            let mayPublish = AppLockActionGate.allows(self)
            sessionsByWorkspace[workspaceJid] = SessionOrdering.sort((sessionsByWorkspace[workspaceJid] ?? []).map { $0.id == session.id ? $0.withPinnedAt(session.pinnedAt) : $0 })
            let rollbackTs = max(Date().timeIntervalSince1970, optimisticUpdatedAt + 0.001)
            pinnedSessionsByKey[pinKey] = SyncedSessionPin(pinned: session.isPinned, pinnedAt: session.pinnedAt, updatedAt: rollbackTs)
            guard mayPublish else { return }
            saveLocalPinnedSessions()
            saveStateCacheIfChanged("sessions_by_workspace", value: sessionsByWorkspace)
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
        let scope = taskScope
        if let target = workspaces.first(where: { $0.jid == jid }),
           target.isMyHome == true || target.isHome == true {
            chatError = "主工作区不可删除"
            return
        }
        guard let client = apiClient else { return }
        do {
            try await client.deleteWorkspace(jid: jid)
            guard scope.isActive else { return }
            accountSession?.backgroundTasksStore.removeWorkspace(workspaceJid: jid)
            appEnvironment?.dismissBackgroundTasksSheets(forWorkspaceJid: jid)
            if selectedWorkspaceJid == jid {
                selectedWorkspaceJid = nil
                selectedSessionId = nil
            }
            await refreshWorkspaces(afterCurrent: true)
            guard scope.isActive else { return }
            showToast("已删除工作区")
        } catch {
            guard scope.isActive else { return }
            chatError = error.localizedDescription
        }
    }

    public func renameSession(workspaceJid: String, sessionId: String, name: String) async {
        let scope = taskScope
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        guard !trimmed.isEmpty else { return }
        guard AppLockActionGate.allows(self), let client = apiClient else { return }
        do {
            try await client.renameSession(workspaceJid: workspaceJid, sessionId: sessionId, name: trimmed)
            guard scope.isActive, AppLockActionGate.allows(self) else { return }
            await AppLockActionGate.withExternalLockGuard { await self.refreshSessions(workspaceJid: workspaceJid) }
            guard scope.isActive, AppLockActionGate.allows(self) else { return }
            showToast("已重命名会话")
        } catch {
            guard scope.isActive, AppLockActionGate.allows(self) else { return }
            chatError = error.localizedDescription
        }
    }

    public func refreshSessions(workspaceJid: String) async {
        let scope = taskScope, enforceLock = AppLockActionGate.enforcesExternalContinuationLock
        guard AppLockActionGate.allowsContinuation(self, scope: scope, enforce: enforceLock), let client = apiClient else { return }
        do {
            let fetch = SessionPagingCoordinator.beginWorkspaceSessionFetch(store: self, workspaceJid: workspaceJid), syncRev = activeEventRouter.beginSessionSyncRevision()
            defer { SessionPagingCoordinator.endWorkspaceSessionFetch(store: self, workspaceJid: workspaceJid, token: fetch.token); activeEventRouter.endSessionSyncRevision(syncRev.token) }
            let window = try await Self.fetchSessionWindow(client: client, workspaceJid: workspaceJid, minimumCount: sessionRefreshTarget(in: workspaceJid), canContinue: AppLockActionGate.pageCheck(for: self))
            guard AppLockActionGate.allowsContinuation(self, scope: scope, enforce: enforceLock),
                  applyRefreshedSessionHead(workspaceJid: workspaceJid, head: window.sessions, state: window.state, sinceAgentStatusRevision: fetch.revision, headSequence: fetch.headSequence, isAuthoritative: window.isAuthoritative) else { return }
            let accepted = SessionPagingCoordinator.acceptedServerSessionsForPinReconciliation(store: self, workspaceJid: workspaceJid, rawServerSessions: window.sessions, sinceAgentStatusRevision: fetch.revision)
            reconcileServerSessionPins(workspaceJid: workspaceJid, sessions: accepted)
            let replaced: Set<String> = (window.isAuthoritative && window.state == nil) ? [workspaceJid] : []
            mirrorWorkspacesAndSessionsToEventRouter(workspaceJid: workspaceJid, replacedWorkspaceJids: replaced, sinceSessionMutationRevision: syncRev.revision)
        } catch {
            guard AppLockActionGate.allowsContinuation(self, scope: scope, enforce: enforceLock) else { return }
            chatError = error.localizedDescription
        }
    }

    public func selectSession(workspaceJid: String, sessionId: String, switchToChat: Bool = false) async {
        guard AppLockActionGate.allowsContinuation(self, scope: taskScope, enforce: AppLockActionGate.enforcesExternalContinuationLock) else { return }
        let key = applySessionSelection(workspaceJid: workspaceJid, sessionId: sessionId, switchToChat: switchToChat)
        await loadSessionContent(workspaceJid: workspaceJid, sessionId: sessionId, key: key)
    }

    /// Opens a session from a tap that is about to push the chat (compact width).
    ///
    /// The pushed `ChatFeatureView` renders from the store on its first frame, so the selection
    /// has to be in place before the push: otherwise that frame (and the whole push transition)
    /// shows the previously open session, or nothing, and the scroll surface is rebuilt halfway
    /// through the transition when the destination's `.task` finally selects the session. Here the
    /// title, the composer draft, the messages already in memory (or the loading indicator) and
    /// the disk-cache hydration are all set synchronously; only the network load is deferred.
    public func beginSelectingSession(workspaceJid: String, sessionId: String) {
        guard selectedWorkspaceJid != workspaceJid || selectedSessionId != sessionId else { return }
        let key = applySessionSelection(workspaceJid: workspaceJid, sessionId: sessionId, switchToChat: false)
        taskScope.spawn { [weak self] in
            await self?.loadSessionContent(workspaceJid: workspaceJid, sessionId: sessionId, key: key)
        }
    }

    /// The synchronous half of a session switch: selection, composer draft and attachments, disk
    /// cache hydration, and the loading flag the chat shows until the first page arrives.
    @discardableResult
    func applySessionSelection(workspaceJid: String, sessionId: String, switchToChat: Bool) -> String {
        tracePrefetchTask?.cancel()
        tracePrefetchTask = nil
        selectedWorkspaceJid = workspaceJid
        selectedSessionId = sessionId
        expandedWorkspaces.insert(workspaceJid)
        if persistsSessionState {
            userDefaults.set(Array(expandedWorkspaces), forKey: scopedDefaultsKey(Self.expandedWorkspacesDefaultsKey))
            userDefaults.set(workspaceJid, forKey: scopedDefaultsKey(Self.lastWorkspaceDefaultsKey))
            userDefaults.set(sessionId, forKey: scopedDefaultsKey(Self.lastSessionDefaultsKey))
        }
        chatError = nil
        if switchToChat {
            openChatDetail()
        }

        // Restore per-session saved composer draft (local UserDefaults + iCloud KVS merged)
        // and launch non-blocking off-MainActor SWR disk hydration concurrently with network I/O
        // so switching sessions never serializes the network request behind disk queue backlog.
        let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        if persistsSessionState {
            activeEventRouter.enqueueLastSelectedSessionKeyCommit(key)
        }
        let viewedAt = now()
        sharedData.threadLedger.markSessionEntered(key, at: viewedAt)
        sharedData.systemUnreadCompletedAt.removeValue(forKey: key)
        if sharedData.systemRunFailures[key] == true {
            sharedData.systemAcknowledgedFailureAt[key] = viewedAt
        }
        isSwitchingSessionDraft = true
        composerText = draftsBySessionKey[draftKey(key)]?.text ?? ""
        composerAttachments = attachmentsBySessionKey[key] ?? []
        composerFollowUpMode = .queue
        isSwitchingSessionDraft = false
        scheduleHydrateCachedMessages(for: key)
        // Show "loading" from the first frame instead of the empty-conversation hero; the load
        // below (or the one already in flight) clears it.
        if apiClient != nil {
            loadingMessageKeys.insert(key)
        }
        if activeSessionKey == key {
            requestContentPlacement()
        }
        return key
    }

    /// Hydrates lazy disk attachments onto restored outbox items for `key` so pending message
    /// bubbles can render thumbnails after a cold restart without injecting them back into the composer.
    func restoreOutboxAttachmentsForSelection(key: String, generation: UUID? = nil) async {
        let scope = taskScope, canContinue = AppLockActionGate.continuationCheck(for: self)
        let expectedGen = generation ?? scope.id
        let targets = pendingOutgoing.values.filter {
            $0.sessionKey == key && $0.attachments.isEmpty && !$0.persistedAttachmentRefs.isEmpty
        }
        for pending in targets {
            guard canContinue(), scope.id == expectedGen else { return }
            guard let current = pendingOutgoing[pending.id], current.attachments.isEmpty else { continue }
            guard let loaded = try? await loadOutboxAttachmentsForSelection(current.persistedAttachmentRefs, outboxDirectory) else { continue }
            guard canContinue(), scope.id == expectedGen else { return }
            guard pendingOutgoing[pending.id] != nil else { continue }
            pendingOutgoing[pending.id]?.attachments = loaded
        }
    }

    /// Coalesce concurrent selections of the same session until the running load clears its flags.
    func loadSessionContent(workspaceJid: String, sessionId: String, key: String, generation: UUID? = nil) async {
        let scope = taskScope, expectedGen = generation ?? scope.id, sessionEpoch = sessionPaging.sessionIdentityEpochByKey[key] ?? 0
        let canContinue = AppLockActionGate.continuationCheck(for: self), startUserEpoch = sharedData.messageCacheUserEpoch
        func isCurrent() -> Bool {
            canContinue() && scope.id == expectedGen && sharedData.messageCacheUserEpoch == startUserEpoch && (sessionPaging.sessionIdentityEpochByKey[key] ?? 0) == sessionEpoch
        }
        guard scope.isActive, scope.id == expectedGen, !sessionContentLoadsInFlight.contains(key) else { return }
        sessionContentLoadsInFlight.insert(key)
        defer {
            if !scope.isClosed, scope.id == expectedGen, (sessionPaging.sessionIdentityEpochByKey[key] ?? 0) == sessionEpoch {
                sessionContentLoadsInFlight.remove(key); loadingMessageKeys.remove(key)
            }
        }
        guard canContinue() else { return }
        await restoreOutboxAttachmentsForSelection(key: key, generation: expectedGen)
        guard isCurrent(), let client = apiClient else { return }
        loadingMessageKeys.insert(key)

        let modelRequestGen = modelSelectionRequestGenBySessionKey[key] ?? 0
        var hydratedViaSingleRTT = false
        let skipHydrate = await client.isSessionHydrationUnsupported(workspaceJid: workspaceJid)
        guard isCurrent() else { return }
        if !skipHydrate {
            let hydrateStartLiveGen = currentLiveMessageGen(for: key), hydrateContextTicket = sharedData.threadLedger.beginContextUsageFetch(for: key)
            let hydrateTicket = sharedData.threadLedger.beginFetch(for: key, at: now())
            let hydrateFollowUpTicket = sharedData.threadLedger.beginFollowUpFetch(for: key)
            do {
                let hydrated = try await client.fetchSessionHydration(workspaceJid: workspaceJid, sessionId: sessionId)
                guard !Task.isCancelled, apiClient === client, isCurrent() else { return }
                hydratedViaSingleRTT = true
                let existing = messagesBySessionKey[key] ?? []
                let merged = reconcileLatestMessagesPage(
                    fresh: hydrated.messages, hasMore: hydrated.hasMore, for: key,
                    startedAtLiveGen: hydrateStartLiveGen, ticket: hydrateTicket
                )
                SocketEventProjector(store: self).applyFetchedFollowUps(hydrated.followUps, ticket: hydrateFollowUpTicket, for: key)
                if let usage = hydrated.contextUsage, sharedData.threadLedger.commitContextUsageFetch(hydrateContextTicket, for: key) { contextUsageBySessionKey[key] = usage }
                if let selection = hydrated.modelSelection,
                   (modelSelectionRequestGenBySessionKey[key] ?? 0) == modelRequestGen,
                   sharedData.modelSelectionRollbackBySessionKey[key] == nil {
                    applyModelSelectionState(selection, workspaceJid: workspaceJid, sessionKey: key)
                    modelSelectionError = nil
                }
                if (existing.isEmpty || merged.last?.id != existing.last?.id) {
                    if activeSessionKey == key { requestContentPlacement() }
                    appEnvironment?.requestContentPlacement(for: key)
                }
            } catch {
                guard isCurrent() else { return }
            }
        }
        if !hydratedViaSingleRTT {
            let pageStartLiveGen = currentLiveMessageGen(for: key), pageContextTicket = sharedData.threadLedger.beginContextUsageFetch(for: key)
            let pageTicket = sharedData.threadLedger.beginFetch(for: key, at: now())
            let pageFollowUpTicket = sharedData.threadLedger.beginFollowUpFetch(for: key)
            let selectionFetchTask = Task { [weak self] in
                guard let self, self.sharedData.messageCacheUserEpoch == startUserEpoch, canContinue(), scope.id == expectedGen,
                      (self.sessionPaging.sessionIdentityEpochByKey[key] ?? 0) == sessionEpoch,
                      self.activeSessionKey == key || self.appEnvironment?.isSessionVisibleInAnyScene(key) == true else { return }
                await self.loadActiveModelSelection(force: true, workspaceJid: workspaceJid, sessionId: sessionId)
            }
            let refresh = MessagePageRefresh(store: self, key: key)
            async let pageTask = refresh.fetch(client: client, workspaceJid: workspaceJid, sessionId: sessionId)
            async let followUpsTask = try? client.fetchFollowUps(chatJid: key)
            async let ctxTask = try? client.fetchContextUsage(workspaceJid: workspaceJid, sessionId: sessionId)

            do {
                let page = try await pageTask
                guard !Task.isCancelled, apiClient === client, isCurrent() else { return }
                let existing = messagesBySessionKey[key] ?? []
                let merged = reconcileLatestMessagesPage(
                    fresh: page.messages, hasMore: page.hasMore, for: key,
                    startedAtLiveGen: pageStartLiveGen, ticket: pageTicket, delta: page.delta
                )
                if (existing.isEmpty || merged.last?.id != existing.last?.id) {
                    if activeSessionKey == key { requestContentPlacement() }
                    appEnvironment?.requestContentPlacement(for: key)
                }
            } catch {
                guard isCurrent() else { return }
                if activeSessionKey == key || appEnvironment?.isSessionVisibleInAnyScene(key) == true { chatError = error.localizedDescription }
            }
            if let followUps = await followUpsTask {
                guard isCurrent() else { return }
                SocketEventProjector(store: self).applyFetchedFollowUps(followUps, ticket: pageFollowUpTicket, for: key)
            }
            if let usage = await ctxTask, isCurrent(), sharedData.threadLedger.commitContextUsageFetch(pageContextTicket, for: key) {
                contextUsageBySessionKey[key] = usage
            }
            await selectionFetchTask.value
            guard isCurrent() else { return }
        }

        if activeSessionKey == key { scheduleTurnTracePrefetch(for: key, generation: expectedGen) }
    }

    public func loadActiveModelSelection(force: Bool = false, workspaceJid: String? = nil, sessionId: String? = nil) async {
        await SessionModelSelectionStore.bridged(to: self).loadActiveModelSelection(force: force, workspaceJid: workspaceJid, sessionId: sessionId)
    }

    public func loadOlderMessages(workspaceJid: String? = nil, sessionId: String? = nil) async {
        let scope = taskScope
        guard !isLoadingOlderMessages,
              let client = apiClient,
              let wsJid = workspaceJid ?? selectedWorkspaceJid,
              let sid = sessionId ?? selectedSessionId else { return }
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        guard hasMoreMessagesBySessionKey[key] == true,
              let loaded = messagesBySessionKey[key], let oldest = loaded.first
        else { return }

        let reconcileGen = authoritativeMessageReconcileGenBySessionKey[key] ?? 0
        let busyRequest = beginBusy(\.isLoadingOlderMessages)
        defer { endBusy(\.isLoadingOlderMessages, request: busyRequest, scope: scope) }

        do {
            let page = try await client.fetchMessagesPage(
                workspaceJid: wsJid,
                sessionId: sid,
                before: oldest.timestamp,
                beforeSequence: MessagePageOrdering.olderPageCursor(loaded)
            )
            guard scope.isActive else { return }
            guard (authoritativeMessageReconcileGenBySessionKey[key] ?? 0) == reconcileGen else { return }
            let existing = messagesBySessionKey[key] ?? []
            let existingIds = Set(existing.map(\.id))
            let persisted = page.messages.filter { !sharedData.threadLedger.isTombstoned($0.id, for: key) }
            let older = persisted.filter { !existingIds.contains($0.id) }
            messagesBySessionKey[key] = older + existing
            hasMoreMessagesBySessionKey[key] = page.hasMore && !older.isEmpty
            activeEventRouter.enqueueMessagesPageCommit(sessionKey: key, messages: persisted)
        } catch {
            guard scope.isActive else { return }
            chatError = error.localizedDescription
        }
    }

    @discardableResult
    public func createSession(in workspaceJid: String, name: String? = nil, model: ModelOptionItem? = nil, worktree: Bool = false) async -> SessionInfo? {
        let scope = taskScope, generation = ownership.identityGeneration
        guard AppLockActionGate.allows(self), !isCreatingSession else { return nil }
        let busyRequest = beginBusy(\.isCreatingSession)
        chatError = nil
        defer { endBusy(\.isCreatingSession, request: busyRequest, scope: scope) }
        guard let client = apiClient else { chatError = "尚未连接服务器"; return nil }
        do {
            let session = try await client.createSession(workspaceJid: workspaceJid, name: name, model: model, worktree: worktree)
            guard scope.isActive, admitsIdentity(generation), AppLockActionGate.allows(self) else { return nil }
            var list = sessionsByWorkspace[workspaceJid] ?? []
            list.removeAll { $0.id == session.id }
            list.insert(session, at: 0)
            sessionsByWorkspace[workspaceJid] = SessionOrdering.sort(list)
            let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: session.id)
            markAuthoritativeMessageReconcile(for: key); sharedData.threadLedger.clearSession(key, at: now())
            apiClient?.invalidateResponseCacheSoon(forMutationPath: "/follow-ups")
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
            openChatDetail()
            requestScrollToBottom()

            // Hydrate session metadata & model selection in parallel without flashing stale messages.
            async let sessionsTask: Void = AppLockActionGate.withExternalLockGuard { await self.refreshSessions(workspaceJid: workspaceJid) }
            let modelRequestGen = modelSelectionRequestGenBySessionKey[key] ?? 0
            async let selectionTask = try? client.fetchModelSelection(workspaceJid: workspaceJid, sessionId: session.id)
            let filesRequest = UUID()
            sharedData.fileRequestsByWorkspace[workspaceJid] = filesRequest
            async let filesTask = try? client.fetchFiles(workspaceJid: workspaceJid, sessionId: session.id)
            _ = await sessionsTask
            guard scope.isActive, admitsIdentity(generation), AppLockActionGate.allows(self) else { return nil }
            let selection = await selectionTask
            guard scope.isActive, admitsIdentity(generation), AppLockActionGate.allows(self) else { return nil }
            if let selection, (modelSelectionRequestGenBySessionKey[key] ?? 0) == modelRequestGen,
               sharedData.modelSelectionRollbackBySessionKey[key] == nil {
                applyModelSelectionState(selection, workspaceJid: workspaceJid, sessionKey: key)
            }
            let files = await filesTask
            guard scope.isActive, admitsIdentity(generation), AppLockActionGate.allows(self) else { return nil }
            if let files, sharedData.fileRequestsByWorkspace[workspaceJid] == filesRequest {
                // The new session's root listing resets the inspector path.
                currentFilesSubpathByWorkspace[workspaceJid] = ""
                filesByWorkspace[workspaceJid] = files
            }
            showToast("已新建会话")
            return session
        } catch {
            guard scope.isActive, admitsIdentity(generation), AppLockActionGate.allows(self) else { return nil }
            chatError = error.localizedDescription
            return nil
        }
    }

    public func deleteSession(workspaceJid: String, sessionId: String) async {
        let scope = taskScope
        guard AppLockActionGate.allows(self), let client = apiClient else { return }
        if case let .protectedInCustomGroup(groupName) = SidebarCustomGroupCoordinator.deleteEligibility(workspaceJid: workspaceJid, sessionId: sessionId, prefs: accountSession?.workspaceSidebarPrefs) { showToast(HCSidebarSessionRemovalPolicy.protectionMessage(groupName: groupName)); return }
        do {
            try await client.deleteSession(workspaceJid: workspaceJid, sessionId: sessionId)
            guard scope.isActive, AppLockActionGate.allows(self) else { return }
            let deletedKey = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
            markAuthoritativeMessageReconcile(for: deletedKey); sharedData.threadLedger.clearSession(deletedKey, at: now())
            apiClient?.invalidateResponseCacheSoon(forMutationPath: "/follow-ups")
            messagesBySessionKey.removeValue(forKey: deletedKey)
            cachePlaceholderIdsBySessionKey.removeValue(forKey: deletedKey)
            serverConfirmedSessions.insert(deletedKey)
            evictCachedMessages(for: deletedKey)
            sessionPaging.sessionIdentityEpochByKey[deletedKey, default: 0] += 1; accountSession?.workspaceSidebarPrefs.removeSessionMetadata(for: deletedKey); SidebarCustomGroupCoordinator.invalidateSession(deletedKey, in: accountSession?.workspaceSidebarPrefs)
            activeEventRouter.enqueueSessionDeletionCommit(sessionKey: deletedKey)
            await AppLockActionGate.withExternalLockGuard { await self.refreshSessions(workspaceJid: workspaceJid) }
            guard scope.isActive, AppLockActionGate.allows(self) else { return }
            if appEnvironment == nil, selectedWorkspaceJid == workspaceJid && selectedSessionId == sessionId {
                if let next = sessionsByWorkspace[workspaceJid]?.first {
                    await selectSession(workspaceJid: workspaceJid, sessionId: next.id)
                    guard scope.isActive, AppLockActionGate.allows(self) else { return }
                } else {
                    selectedSessionId = nil
                }
            }
            await appEnvironment?.handleDeletedSession(workspaceJid: workspaceJid, sessionId: sessionId)
            guard scope.isActive, AppLockActionGate.allows(self) else { return }
            showToast("已删除会话")
        } catch {
            guard scope.isActive, AppLockActionGate.allows(self) else { return }
            chatError = error.localizedDescription
        }
    }

    @discardableResult
    public func selectModel(_ option: ModelOptionItem, effort: String? = nil, workspaceJid: String? = nil, sessionId: String? = nil) async -> Bool {
        await SessionModelSelectionStore.bridged(to: self).selectModel(option, effort: effort, workspaceJid: workspaceJid, sessionId: sessionId)
    }

    public func applyEffortTarget(
        _ target: SessionModelSelectionState.EffortSwitchTarget,
        in selection: SessionModelSelectionState,
        workspaceJid: String? = nil,
        sessionId: String? = nil
    ) async {
        await SessionModelSelectionStore.bridged(to: self).applyEffortTarget(target, in: selection, workspaceJid: workspaceJid, sessionId: sessionId)
    }

    @discardableResult
    public func selectEffort(_ effort: String, workspaceJid: String? = nil, sessionId: String? = nil) async -> Bool {
        await SessionModelSelectionStore.bridged(to: self).selectEffort(effort, workspaceJid: workspaceJid, sessionId: sessionId)
    }

    @discardableResult
    public func resetModelToDefault(workspaceJid: String? = nil, sessionId: String? = nil) async -> Bool {
        await SessionModelSelectionStore.bridged(to: self).resetModelToDefault(workspaceJid: workspaceJid, sessionId: sessionId)
    }

    func applyModelSelectionState(
        _ state: SessionModelSelectionState,
        workspaceJid: String,
        sessionKey: String
    ) {
        SessionModelSelectionStore.bridged(to: self).applyModelSelectionState(state, workspaceJid: workspaceJid, sessionKey: sessionKey)
    }

    /// Fetch the full-resolution original binary image for a message attachment that was
    /// delivered as a 480px thumbnail in `GET /messages` (`hasOriginal == true`).
    public func loadOriginalAttachment(chatJid: String, messageId: String, index: Int) async -> Data? {
        let scope = taskScope
        guard let client = apiClient else { return nil }
        let result = try? await client.fetchOriginalAttachment(
            chatJid: chatJid,
            messageId: messageId,
            index: index
        )
        guard scope.isActive else { return nil }
        return result
    }

    public func uploadFileToActiveWorkspace(
        fileName: String,
        data: Data,
        mimeType: String = "application/octet-stream",
        subpath: String = "",
        insertReference: Bool = false,
        sessionKey: String? = nil
    ) async {
        let scope = taskScope
        let targetSessionKey = sessionKey ?? activeSessionKey
        let split = targetSessionKey.map(SessionAddress.split)
        guard let wsJid = split?.0 ?? selectedWorkspaceJid ?? workspaces.first?.jid else {
            showToast("上传失败：请先选择工作区")
            return
        }
        let targetSessionId: String? = {
            if let sid = split?.1, !sid.isEmpty { return sid }
            if selectedWorkspaceJid == wsJid, let sid = selectedSessionId, !sid.isEmpty { return sid }
            return nil
        }()
        let normalizedSubpath = subpath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let fallbackPath = normalizedSubpath.isEmpty ? fileName : "\(normalizedSubpath)/\(fileName)"
        guard let client = apiClient else {
            showToast("上传失败：尚未连接到服务器")
            return
        }
        let busyRequest = beginBusy(\.isUploadingFile)
        chatError = nil
        defer { endBusy(\.isUploadingFile, request: busyRequest, scope: scope) }
        do {
            let uploaded = try await client.uploadWorkspaceFile(
                workspaceJid: wsJid,
                fileName: fileName,
                data: data,
                mimeType: mimeType,
                subpath: normalizedSubpath,
                sessionId: targetSessionId
            )
            guard scope.isActive else { return }
            if let sid = targetSessionId, activeSessionKey == targetSessionKey {
                let request = UUID()
                sharedData.fileRequestsByWorkspace[wsJid] = request
                let refreshSubpath = currentFilesSubpath(for: wsJid)
                do {
                    let files = try await client.fetchFiles(workspaceJid: wsJid, sessionId: sid, subpath: refreshSubpath)
                    guard scope.isActive, activeSessionKey == targetSessionKey else { return }
                    if sharedData.fileRequestsByWorkspace[wsJid] == request { filesByWorkspace[wsJid] = files }
                } catch {
                    guard scope.isActive else { return }
                    showToast("文件已上传，刷新列表失败：\(error.localizedDescription)")
                }
            }
            guard scope.isActive else { return }
            let uploadedPath = uploaded.first?.path ?? uploaded.first?.name ?? fallbackPath
            let uploadedName = uploaded.first?.name ?? fileName
            if insertReference, activeSessionKey == targetSessionKey {
                insertFileReferenceToComposer(uploadedPath)
            } else {
                showToast("已上传 \(uploadedName) 到工作区")
            }
        } catch {
            guard scope.isActive else { return }
            chatError = error.localizedDescription
            showToast("上传失败：\(error.localizedDescription)")
        }
    }

    public func clearActiveHistory(sessionKey: String? = nil) async {
        let scope = taskScope
        guard let key = sessionKey ?? activeSessionKey else { return }
        let (wsJid, sessionId) = SessionAddress.split(key)
        guard let sid = sessionId else { return }
        guard !sendingSessionKeys.contains(key) else {
            showToast("请等待消息发送完成后再清空上下文")
            return
        }
        if activeSessionKey == key, composerText.trimmingCharacters(in: .whitespacesAndNewlines) == "/clear" { composerText = "" }
        guard let client = apiClient else { return }
        guard !sharedData.outboxReadFailed else {
            showToast("待发消息读取失败，请恢复后再清空上下文。")
            return
        }
        let queued = pendingOutgoing.filter { $0.value.sessionKey == key }
        // A crash between the server reset and local deletion must not replay pre-reset input.
        if !queued.isEmpty {
            for id in queued.keys {
                pendingOutgoing[id]?.canAutoRetry = false
                pendingOutgoing[id]?.isWaitingAutoRetry = false
                pendingOutgoing[id]?.error = "已暂停重发，请核对会话重置状态。"
            }
            guard persistPendingOutbox() else {
                pendingOutgoing.merge(queued, uniquingKeysWith: { _, original in original })
                return
            }
            cancelOutboxRetryTask(for: key)
        }
        sendingSessionKeys.insert(key)
        defer { if !scope.isClosed { sendingSessionKeys.remove(key) } }
        do {
            try await client.resetSession(workspaceJid: wsJid, sessionId: sid)
            guard scope.isActive else { return }
            markAuthoritativeMessageReconcile(for: key); sharedData.threadLedger.clearSession(key, at: now())
            apiClient?.invalidateResponseCacheSoon(forMutationPath: "/follow-ups")
            if !queued.isEmpty {
                pendingOutgoing = pendingOutgoing.filter { $0.value.sessionKey != key }
                persistPendingOutbox()
            }
            messagesBySessionKey[key] = []
            hasMoreMessagesBySessionKey[key] = false
            recentWebSocketMessageIdsBySessionKey.removeValue(forKey: key)
            followUpsBySessionKey[key] = []
            cachePlaceholderIdsBySessionKey.removeValue(forKey: key)
            serverConfirmedSessions.insert(key)
            evictCachedMessages(for: key)
            reducerBySessionKey[key]?.reset()
            accountSession?.backgroundTasksStore.clearSession(sessionKey: key)
            showToast("已重置当前会话上下文")
        } catch {
            guard scope.isActive else { return }
            chatError = error.localizedDescription
        }
    }

    @discardableResult
    public func sendCurrentDraft(overrideText: String? = nil, mode: FollowUpMode? = nil) async -> Bool {
        guard maySubmitOutbox else { return false }
        return await ChatOutboxCoordinator.forStore(self).sendCurrentDraft(overrideText: overrideText, mode: mode)
    }
    public func outboxHead(forSessionKey key: String) -> PendingOutgoingMessage? {
        ChatOutboxCoordinator.forStore(self).outboxHead(forSessionKey: key)
    }
    /// True when this pending message is queued behind an earlier message in the same session
    /// that stopped auto-retrying (permanent failure or >24h expired).
    public func isPendingBlockedByFailedHead(_ pending: PendingOutgoingMessage) -> Bool {
        ChatOutboxCoordinator.forStore(self).isPendingBlockedByFailedHead(pending)
    }
    func enqueueOutgoing(_ message: PendingOutgoingMessage, onPersisted: (() -> Void)? = nil) async -> Bool {
        guard maySubmitOutbox else { return false }
        return await ChatOutboxCoordinator.forStore(self).enqueueOutgoing(message, onPersisted: onPersisted)
    }
    func cancelOutboxRetryTask(for sessionKey: String) {
        ChatOutboxCoordinator.forStore(self).cancelOutboxRetryTask(for: sessionKey)
    }
    func cancelAllOutboxTasks() {
        ChatOutboxCoordinator.forStore(self).cancelAllOutboxTasks()
    }
    func schedulePendingOutboxDrain(forSessionKey key: String? = nil, resetRetryBudget: Bool = false) {
        guard maySubmitOutbox else { return }
        ChatOutboxCoordinator.forStore(self).schedulePendingOutboxDrain(forSessionKey: key, resetRetryBudget: resetRetryBudget)
    }

    /// Replays persisted/waiting outbox messages in strict FIFO order per session,
    /// reusing each entry's original `clientMessageId` so HappyClaw never executes duplicates.
    public func drainPendingOutbox(
        forSessionKey targetSessionKey: String? = nil,
        resetRetryBudget: Bool = false,
        now overrideNow: (() -> Date)? = nil
    ) async {
        guard maySubmitOutbox else { return }
        await ChatOutboxCoordinator.forStore(self).drainPendingOutbox(forSessionKey: targetSessionKey, resetRetryBudget: resetRetryBudget, now: overrideNow)
    }

    func acknowledgePendingMessage(_ id: String) {
        ChatOutboxCoordinator.forStore(self).acknowledgePendingMessage(id)
    }

    func reconcilePendingEcho(_ message: ChatMessage) {
        ChatOutboxCoordinator.forStore(self).reconcilePendingEcho(message)
    }

    func retryOutboxHead(_ pending: PendingOutgoingMessage) async -> Bool {
        guard maySubmitOutbox else { return false }
        return await ChatOutboxCoordinator.forStore(self).retryOutboxHead(pending)
    }

    public func retryPendingMessage(_ id: String) async {
        guard maySubmitOutbox else { return }
        await ChatOutboxCoordinator.forStore(self).retryPendingMessage(id)
    }

    public func editPendingMessage(_ id: String) {
        ChatOutboxCoordinator.forStore(self).editPendingMessage(id)
    }

    public func discardPendingMessage(_ id: String) {
        ChatOutboxCoordinator.forStore(self).discardPendingMessage(id)
    }

    public func retryInterruptedReply(_ message: ChatMessage) async {
        await ChatOutboxCoordinator.forStore(self).retryInterruptedReply(message)
    }

    /// Precisely interrupts a specific session (`POST /api/groups/:runtimeJid/interrupt`)
    /// without killing the warm container or affecting sibling sessions in the same workspace.
    @discardableResult
    public func interruptSession(workspaceJid: String, sessionId: String) async -> Bool {
        let scope = taskScope
        let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        guard AppLockActionGate.allows(self), !stoppingSessionKeys.contains(key) else { return false }

        guard let client = apiClient else { return false }
        stoppingSessionKeys.insert(key)
        do {
            let interrupted = try await client.interruptSession(workspaceJid: workspaceJid, sessionId: sessionId)
            guard scope.isActive else { return false }
            guard AppLockActionGate.allows(self) else {
                stoppingSessionKeys.remove(key)
                cancelInterruptFallback(for: key)
                return false
            }
            if !interrupted {
                stoppingSessionKeys.remove(key)
                cancelInterruptFallback(for: key)
                flushPendingStreamDeltas(for: key)
                activeRunIdBySessionKey[key] = nil
                runnerStates[key] = "idle"
                markSessionIdleLocally(workspaceJid: workspaceJid, sessionId: sessionId)
                if var reducer = reducerBySessionKey[key], reducer.isStreaming || reducer.isInterrupted {
                    reducer.reset()
                    reducerBySessionKey[key] = reducer
                }
                return false
            }
            // Interrupt signal delivered; backend `status:interrupted` + `interrupt_partial`
            // will freeze and settle the UI. Schedule a 10s fallback in case WS events are missed.
            scheduleInterruptFallback(for: key, scope: scope)
            return true
        } catch {
            guard scope.isActive else { return false }
            stoppingSessionKeys.remove(key)
            guard AppLockActionGate.allows(self) else { return false }
            let message = error.localizedDescription
            if activeSessionKey == key { chatError = message }
            showToast("停止失败：\(message)")
            return false
        }
    }

    public func stopActiveSession() async {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return }
        _ = await interruptSession(workspaceJid: wsJid, sessionId: sid)
    }

    func cancelInterruptFallback(for key: String) {
        interruptFallbackTasks.removeValue(forKey: key)?.cancel()
    }

    func scheduleInterruptFallback(for key: String, scope: AccountTaskScope? = nil, delay: Duration = .seconds(10)) {
        let scope = scope ?? taskScope
        cancelInterruptFallback(for: key)
        interruptFallbackTasks[key] = taskScope.spawnKeyed("interrupt-fallback:\(key)") { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, scope.isActive else { return }
            self.interruptFallbackTasks.removeValue(forKey: key)
            let wasStopping = self.stoppingSessionKeys.remove(key) != nil
            guard AppLockActionGate.allows(self) else { return }
            let isFrozen = self.reducerBySessionKey[key]?.isInterrupted == true
            if isFrozen {
                var reducer = self.reducerBySessionKey[key] ?? StreamTurnReducer()
                let pendingText = reducer.partialText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !pendingText.isEmpty {
                    self.reconcileAgentReply(chatJid: key, text: reducer.partialText,
                                             runId: self.activeRunIdBySessionKey[key], steps: reducer.steps.isEmpty ? nil : reducer.steps)
                }
                reducer.reset()
                self.reducerBySessionKey[key] = reducer
            }
            if wasStopping || isFrozen {
                let (wsJid, sid) = SessionAddress.split(key)
                if let sid, let client = self.apiClient {
                    let fallbackStartLiveGen = self.currentLiveMessageGen(for: key)
                    let fallbackTicket = self.sharedData.threadLedger.beginFetch(for: key, at: self.now())
                    if let page = try? await client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid), scope.isActive, AppLockActionGate.allows(self) {
                        _ = self.reconcileLatestMessagesPage(
                            fresh: page.messages, hasMore: page.hasMore, for: key,
                            startedAtLiveGen: fallbackStartLiveGen, ticket: fallbackTicket
                        )
                    }
                }
            }
        }
    }

    func markSessionIdleLocally(workspaceJid: String, sessionId: String) {
        guard var list = sessionsByWorkspace[workspaceJid],
              let idx = list.firstIndex(where: { $0.id == sessionId }),
              list[idx].isRunning else { return }
        list[idx] = list[idx].withStatus("idle")
        sessionsByWorkspace[workspaceJid] = list
    }

}
