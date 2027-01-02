import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawKit
import HappyClawSession
import HappyClawFeatureSupport

@MainActor
extension SceneSession {
    // MARK: - Inbox & Session Navigation

    public func openInboxSession(_ key: String) async {
        let (jid, sid) = SessionAddress.split(key)
        guard let sid else {
            store.showToast("该记录尚未关联会话")
            return
        }
        chatInboxPresented = false
        await selectSession(workspaceJid: jid, sessionId: sid, switchToChat: true)
    }

    // MARK: - Composer References & Attachments

    public func insertFileReferenceToComposer(_ path: String) {
        let token = "@\"\(path)\""
        if composerText.isEmpty {
            composerText = "\(token) "
        } else if composerText.hasSuffix(" ") || composerText.hasSuffix("\n") {
            composerText += "\(token) "
        } else {
            composerText += " \(token) "
        }
        store.showToast("已插入文件引用 \(token)")
    }

    public func addComposerAttachment(_ attachment: OutgoingImageAttachment) {
        guard composerAttachments.count < 10 else {
            store.showToast("单条消息最多附加 10 张图片")
            return
        }
        composerAttachments.append(attachment)
    }

    func addComposerAttachment(_ attachment: OutgoingImageAttachment, to sessionKey: String?, generation: UUID) {
        guard !store.taskScope.isClosed, !Task.isCancelled, store.taskScope.id == generation else { return }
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

    public func reviewTarget(path: String = "", agentId: String? = nil) -> WorkspaceReviewTarget? {
        guard let workspaceJid = selectedWorkspaceJid else { return nil }
        let explicit = agentId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSessionId = (explicit?.isEmpty == false ? explicit : nil) ?? selectedSessionId
        guard let resolvedSessionId else { return nil }
        return WorkspaceReviewTarget(
            generation: store.loginGeneration,
            workspaceJid: workspaceJid,
            sessionId: resolvedSessionId,
            path: path,
            userEpoch: store.sharedData.messageCacheUserEpoch
        )
    }

    public func reviewTarget(for attachment: MessageAttachment, chatJid: String) -> WorkspaceReviewTarget? {
        WorkspaceReviewTarget.forFileAttachment(
            attachment,
            chatJid: chatJid,
            generation: store.loginGeneration,
            fallbackWorkspaceJid: selectedWorkspaceJid,
            fallbackSessionId: selectedSessionId,
            userEpoch: store.sharedData.messageCacheUserEpoch
        )
    }

    public func uploadFileToActiveWorkspace(
        fileName: String,
        data: Data,
        mimeType: String = "application/octet-stream",
        subpath: String = "",
        insertReference: Bool = false,
        sessionKey: String? = nil
    ) async {
        let targetKey = sessionKey ?? activeSessionKey
        let normalizedSubpath = subpath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let fallbackPath = normalizedSubpath.isEmpty ? fileName : "\(normalizedSubpath)/\(fileName)"
        await store.uploadFileToActiveWorkspace(
            fileName: fileName,
            data: data,
            mimeType: mimeType,
            subpath: subpath,
            insertReference: false,
            sessionKey: targetKey
        )
        if insertReference, activeSessionKey == targetKey {
            insertFileReferenceToComposer(fallbackPath)
        }
    }

    // MARK: - Session Operations (Window-Scoped Target)

    /// Unified stop entry shared by all UI triggers (composer Stop button, Esc, `⌘.` command
    /// palette, menu bar `WindowCommands`, compact chrome, and chat surface).
    ///
    /// Enters `stopping` immediately on frame 0 via `stopSendGuard`, suppresses duplicates within
    /// 10 s `stopPatience`, automatically clears stale deduplication on retry after 10 s, pins the
    /// immutable `(workspaceJid, sessionId, accountSessionID)` target at invocation time, and rolls
    /// back local stopping immediately if the request explicitly fails while still generating.
    @discardableResult
    public func stopActiveSession() async -> Bool {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return false }
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        let originAccountID = accountSession?.id
        let isRunning = store.isSessionRunning(workspaceJid: wsJid, sessionId: sid)
        let hasStaleStoreStop = store.stoppingSessionKeys.contains(key)
        guard isRunning || hasStaleStoreStop else { return false }
        guard let request = stopSendGuard.beginStop(isGenerating: true, sessionKey: key) else {
            return false
        }
        return await dispatchGuardedStop(
            workspaceJid: wsJid,
            sessionId: sid,
            expectedAccountSessionID: originAccountID,
            request: request
        )
    }

    /// Synchronous entry point for UI button/shortcut taps that need 0-frame `stopping` feedback
    /// before launching the async stop task (shares the exact same guard & patience recovery path
    /// as `stopActiveSession()`).
    @discardableResult
    public func beginGuardedStopActiveSession(isGenerating: Bool) -> Bool {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return false }
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        let originAccountID = accountSession?.id
        guard let request = stopSendGuard.beginStop(isGenerating: isGenerating, sessionKey: key) else {
            return false
        }
        Task { @MainActor in
            _ = await self.dispatchGuardedStop(
                workspaceJid: wsJid,
                sessionId: sid,
                expectedAccountSessionID: originAccountID,
                request: request
            )
        }
        return true
    }

    /// Explicit force-retry overload (primarily for deterministic tests exercising deduplication).
    @discardableResult
    public func stopActiveSession(forceRetryAfterPatience: Bool) async -> Bool {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return false }
        return await stopSession(
            workspaceJid: wsJid,
            sessionId: sid,
            expectedAccountSessionID: accountSession?.id,
            forceRetryAfterPatience: forceRetryAfterPatience
        )
    }

    private func dispatchGuardedStop(
        workspaceJid: String,
        sessionId: String,
        expectedAccountSessionID: AccountSessionID?,
        request: HCStopSendGuardController.StopRequest
    ) async -> Bool {
        let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        let guardController = stopSendGuard
        let delivered = await stopSession(
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            expectedAccountSessionID: expectedAccountSessionID,
            forceRetryAfterPatience: request.isPatienceRetry
        )
        if !delivered,
           accountSession?.id == expectedAccountSessionID,
           store.isSessionRunning(workspaceJid: workspaceJid, sessionId: sessionId) {
            guardController.cancelStop(token: request.token, sessionKey: key)
        }
        return delivered
    }

    /// Dispatches an account-scoped interrupt request for a fixed `(workspaceJid, sessionId)` target.
    ///
    /// Runs inside `store.taskScope.spawnKeyed("stop-request:\(key)")` with a per-session monotonic
    /// dispatch generation fence so:
    /// - closing the initiating window (`SceneSession.disconnect()`) never cancels an in-flight
    ///   stop request or leaves `store.stoppingSessionKeys` stranded for sibling windows;
    /// - ordinary duplicate stops never cancel an in-flight stop request;
    /// - a 10 s patience retry isolates any late result from the cancelled superseded request.
    @discardableResult
    public func stopSession(
        workspaceJid: String,
        sessionId: String,
        expectedAccountSessionID: AccountSessionID? = nil,
        forceRetryAfterPatience: Bool = false
    ) async -> Bool {
        if let expectedAccountSessionID, accountSession?.id != expectedAccountSessionID {
            return false
        }
        let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        let backing = store
        let guardController = stopSendGuard
        if forceRetryAfterPatience {
            // 10s stop-patience expired while a previous interrupt request remained hung or wedged:
            // cancel the superseded account-scoped stop task and clear store deduplication.
            backing.taskScope.cancel(key: "stop-request:\(key)")
            backing.cancelInterruptFallback(for: key)
            backing.stoppingSessionKeys.remove(key)
        } else if backing.stoppingSessionKeys.contains(key) {
            // Ordinary duplicate stop (e.g. sibling window command palette) must not cancel the
            // already in-flight account-scoped stop request.
            return false
        }
        let dispatchGeneration = guardController.nextDispatchGeneration(for: key)
        final class DeliveryBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set(_ next: Bool) { lock.withLock { value = next } }
            func get() -> Bool { lock.withLock { value } }
        }
        let box = DeliveryBox()
        let task = backing.taskScope.spawnKeyed("stop-request:\(key)") { @MainActor in
            let delivered = await backing.interruptSession(workspaceJid: workspaceJid, sessionId: sessionId)
            // Fence late completions from cancelled/superseded stop attempts so they never leak
            // results or overwrite state belonging to a newer patience retry.
            guard !Task.isCancelled,
                  guardController.isCurrentDispatchGeneration(dispatchGeneration, for: key) else {
                return
            }
            box.set(delivered)
        }
        await task.value
        guard guardController.isCurrentDispatchGeneration(dispatchGeneration, for: key) else {
            return false
        }
        return box.get()
    }

    public func clearActiveHistory(sessionKey: String? = nil) async {
        await store.clearActiveHistory(sessionKey: sessionKey ?? activeSessionKey)
    }

    /// Queue-row actions (steer / interrupt / edit / reorder / cancel) on this window's session, or
    /// on `sessionKey` captured when the row was shown. Never falls back to the store-level selection,
    /// which a window's session switch does not update. Interrupt permission follows the target key.
    @discardableResult
    public func actOnFollowUp(
        messageId: String,
        action: FollowUpQueueAction,
        content: String? = nil,
        sessionKey: String? = nil
    ) async -> Bool {
        guard let key = sessionKey ?? activeSessionKey else { return false }
        return await store.actOnFollowUp(
            messageId: messageId,
            action: action,
            content: content,
            sessionKey: key
        )
    }

    public func loadOlderMessages() async {
        guard !isLoadingOlderMessages,
              let wsJid = selectedWorkspaceJid,
              let sid = selectedSessionId else { return }
        isLoadingOlderMessages = true
        defer { isLoadingOlderMessages = false }
        await store.loadOlderMessages(workspaceJid: wsJid, sessionId: sid)
    }

    public func browseWorkspaceFiles(subpath: String) async {
        let backing = store
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return }
        let normalized = subpath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let scope = backing.taskScope
        let listingKey = WorkspaceFileListingKey(workspaceJid: wsJid, sessionId: sid, subpath: normalized)
        backing.currentFilesSubpathByWorkspace[wsJid] = normalized
        backing.filesByWorkspace[wsJid] = backing.sharedData.fileListingCache[listingKey] ?? []
        guard let client = backing.apiClient else {
            backing.chatError = "尚未连接服务器"
            return
        }
        let request = UUID()
        fileBrowseRequest = request
        backing.sharedData.fileRequestsByWorkspace[wsJid] = request
        isLoadingFiles = true
        defer {
            if !scope.isClosed, fileBrowseRequest == request {
                isLoadingFiles = false
            }
        }
        do {
            let entries = try await client.fetchFiles(workspaceJid: wsJid, sessionId: sid, subpath: normalized)
            guard scope.isActive else { return }
            guard backing.sharedData.fileRequestsByWorkspace[wsJid] == request,
                  fileBrowseRequest == request,
                  selectedWorkspaceJid == wsJid,
                  selectedSessionId == sid else { return }
            backing.filesByWorkspace[wsJid] = entries
            backing.sharedData.fileListingCache[listingKey] = entries
            backing.chatError = nil
        } catch {
            guard scope.isActive else { return }
            guard backing.sharedData.fileRequestsByWorkspace[wsJid] == request,
                  fileBrowseRequest == request,
                  selectedWorkspaceJid == wsJid,
                  selectedSessionId == sid else { return }
            backing.filesByWorkspace[wsJid] = []
            backing.sharedData.fileListingCache[listingKey] = nil
            backing.chatError = "加载文件列表失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Model Selection & Autocomplete (Window-Scoped Target)

    public func loadActiveModelSelection(force: Bool = false) async {
        await store.loadActiveModelSelection(
            force: force,
            workspaceJid: selectedWorkspaceJid,
            sessionId: selectedSessionId
        )
    }

    @discardableResult
    public func selectModel(_ option: ModelOptionItem, effort: String? = nil) async -> Bool {
        await store.selectModel(
            option,
            effort: effort,
            workspaceJid: selectedWorkspaceJid,
            sessionId: selectedSessionId
        )
    }

    public func applyEffortTarget(
        _ target: SessionModelSelectionState.EffortSwitchTarget,
        in selection: SessionModelSelectionState
    ) async {
        await store.applyEffortTarget(
            target,
            in: selection,
            workspaceJid: selectedWorkspaceJid,
            sessionId: selectedSessionId
        )
    }

    @discardableResult
    public func selectEffort(_ effort: String) async -> Bool {
        await store.selectEffort(
            effort,
            workspaceJid: selectedWorkspaceJid,
            sessionId: selectedSessionId
        )
    }

    @discardableResult
    public func resetModelToDefault() async -> Bool {
        await store.resetModelToDefault(
            workspaceJid: selectedWorkspaceJid,
            sessionId: selectedSessionId
        )
    }

    public func loadAutocompleteRootFilesForActiveSession() async {
        await store.loadAutocompleteRootFiles(
            workspaceJid: selectedWorkspaceJid,
            sessionId: selectedSessionId
        )
    }

    // MARK: - Read Anchors (Shared Account Backing)

    public func rememberReadAnchor(_ messageId: String?, for sessionKey: String, now: Date? = nil) {
        store.rememberReadAnchor(messageId, for: sessionKey, now: now ?? environment.now())
    }

    public func initialScrollPlacement(for sessionKey: String) -> HCChatScrollPolicy.InitialPlacement {
        store.initialScrollPlacement(for: sessionKey)
    }

    // MARK: - System Route Execution (Window-Scoped)

    /// Routes a system action (push tap, App Intent, deep link) to THIS window without mutating
    /// sibling `SceneSession` instances.
    @discardableResult
    public func applySystemRoute(
        _ route: HCSystemRoute,
        send: Bool = false,
        appLock: AppLockCoordinator? = nil,
        expectedAccountID: AccountSessionID? = nil,
        expectedIdentityGeneration: UUID? = nil,
        skipContentFetch: Bool = false,
        trigger: HCSystemRouteTrigger? = nil
    ) async -> Bool {
        let lock = appLock ?? .shared
        guard let session = accountSession, !session.isClosed else { return false }
        let backing = session.store
        guard !lock.effectiveIsLocked else {
            if !send {
                environment.sceneRegistry.enqueuePendingRoute(route, accountSessionID: session.id, trigger: trigger)
                backing.schedulePendingAppLockDrain(on: lock)
            }
            return false
        }
        guard case .connected = backing.connectionState else {
            if !send {
                environment.sceneRegistry.enqueuePendingRoute(route, accountSessionID: session.id, trigger: trigger)
            }
            backing.showToast("请先登录，再继续快捷操作")
            return false
        }

        let scope = session.taskScope
        switch route {
        case .pending:
            openInbox()
            return true
        case let .workItem(workItemId):
            presentedWorkItemDetailID = workItemId
            return true
        case let .tab(target):
            switch target {
            case .chat: selectedTab = .chat
            case .agents: selectedTab = .agents
            case .automations: selectedTab = .automations
            case .platform: selectedTab = .platform
            case .inbox: openInbox()
            case .settings: openPlatformDestination(.appearance)
            }
            return true
        case let .newTask(_, prompt, _), let .ask(prompt, _, _):
            if send {
                return await SystemRouteSendCoordinator(store: backing, scene: self, lock: lock).resolveAndSend(
                    route, expectedAccountID: expectedAccountID, expectedIdentityGeneration: expectedIdentityGeneration
                )
            }
            if prompt.count > 32_000 {
                backing.showToast("提示词不能为空且不能超过 32000 字符")
                return false
            }
        case .session, .files, .voiceAsk:
            break
        }

        if backing.workspaces.isEmpty { await backing.refreshWorkspaces() }
        guard scope.isActive, !lock.effectiveIsLocked else { return false }

        let targetWorkspaceQuery: String?
        switch route {
        case let .newTask(value, _, _), let .session(value, _):
            targetWorkspaceQuery = value
        case let .ask(_, optionalWs, _), let .files(optionalWs, _), let .voiceAsk(optionalWs):
            targetWorkspaceQuery = optionalWs
        case .pending, .tab, .workItem:
            return true
        }

        guard let ws = SystemRouteTarget.workspace(
            targetWorkspaceQuery, fallback: selectedWorkspaceJid, store: backing
        ) else { return false }

        switch route {
        case let .session(_, id):
            let targetKey = SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: id)
            let effectiveSkipFetch = skipContentFetch && session.isSessionContentLoadOrResyncInFlight(for: targetKey)
            if !effectiveSkipFetch {
                await backing.refreshSessions(workspaceJid: ws.jid)
                guard scope.isActive, !lock.effectiveIsLocked else { return false }
                await backing.ensureSessionLoaded(workspaceJid: ws.jid, sessionId: id)
                guard scope.isActive, !lock.effectiveIsLocked else { return false }
                guard backing.sessionsByWorkspace[ws.jid]?.contains(where: { $0.id == id }) == true else {
                    backing.showToast("会话不存在或已删除")
                    return false
                }
                await selectSession(workspaceJid: ws.jid, sessionId: id, switchToChat: true, loadContent: true)
            } else {
                _ = applySessionSelection(workspaceJid: ws.jid, sessionId: id, switchToChat: true)
            }
        case let .files(_, subpath):
            if SystemRouteTarget.shouldClearSession(
                for: ws.jid, selectedWorkspace: selectedWorkspaceJid, selectedSession: selectedSessionId, store: backing
            ) {
                if selectedSessionId == nil,
                   !composerText.isEmpty || !composerAttachments.isEmpty || !unkeyedPastedBlocks.isEmpty {
                    backing.showToast("请先发送或清空当前草稿，再切换工作区文件")
                    return false
                }
                isApplyingSelectionBatch = true
                selectedSessionId = nil
                selectedWorkspaceJid = ws.jid
                isApplyingSelectionBatch = false
                clearSelectedSessionComposerState()
                publishVisibleSession()
            }
            pendingFilesBrowserSubpath = HCSystemRoute.normalizedFilesSubpath(subpath)
            openWorkspaceFiles()
            return true
        case .voiceAsk:
            selectedTab = .chat
            await backing.refreshSessions(workspaceJid: ws.jid)
            guard scope.isActive, !lock.effectiveIsLocked else { return false }
            let list = backing.sessionsByWorkspace[ws.jid] ?? []
            let targetSession = (selectedWorkspaceJid == ws.jid ? list.first { $0.id == selectedSessionId } : nil) ?? list.first
            if let targetSession {
                await selectSession(workspaceJid: ws.jid, sessionId: targetSession.id, switchToChat: true, loadContent: true)
            } else {
                selectedWorkspaceJid = ws.jid
                selectedSessionId = nil
                openChatDetail()
            }
            guard scope.isActive, !lock.effectiveIsLocked else { return false }
            // Only an unexpired `.trustedAppIntent` bound to this active session may auto-start the microphone.
            // External URLs (`happyclaw://voice-ask`) or expired triggers only navigate to the composer.
            if let trigger,
               trigger.allowsAutoVoiceActivation(at: environment.now(), sessionUUID: session.id.rawValue),
               voiceDictation.state == .idle {
                voiceDictation.toggle(
                    environment: environment,
                    scene: self,
                    currentText: composerText
                ) { [weak self] nextText in
                    self?.composerText = nextText
                }
            }
            return true
        case let .newTask(_, prompt, newSession), let .ask(prompt, _, newSession):
            if !composerText.isEmpty || !composerAttachments.isEmpty || !composerPastedBlocks.isEmpty {
                backing.showToast("请先发送或清空当前草稿，再发起快捷任务")
                return false
            }
            if newSession {
                isSwitchingSessionDraft = true
                selectedWorkspaceJid = ws.jid
                selectedSessionId = nil
                unkeyedPastedBlocks = []
                composerText = prompt
                isSwitchingSessionDraft = false
                newSessionWorkspaceJid = ws.jid
                backing.showToast(prompt.isEmpty ? "请确认创建新会话" : "请确认创建新会话；提示词已填入草稿")
                return true
            }
            await backing.refreshSessions(workspaceJid: ws.jid)
            guard scope.isActive, !lock.effectiveIsLocked else { return false }
            let list = backing.sessionsByWorkspace[ws.jid] ?? []
            let targetSession = (selectedWorkspaceJid == ws.jid ? list.first { $0.id == selectedSessionId } : nil) ?? list.first
            guard scope.isActive, !lock.effectiveIsLocked, let targetSession else {
                if scope.isActive, !lock.effectiveIsLocked {
                    backing.showToast("无法打开会话，请先创建会话")
                }
                return false
            }
            await selectSession(workspaceJid: ws.jid, sessionId: targetSession.id, switchToChat: true, loadContent: true)
            guard scope.isActive, !lock.effectiveIsLocked else { return false }
            guard composerText.isEmpty, composerAttachments.isEmpty, composerPastedBlocks.isEmpty else {
                backing.showToast("目标会话已有草稿，请处理后重试")
                return false
            }
            composerText = prompt
        case .pending, .tab, .workItem:
            break
        }
        return scope.isActive && !lock.effectiveIsLocked
    }
    public func addPastedTextBlock(_ text: String) {
        composerPastedBlocks.append(HCPastedTextBlock(text: text))
    }

    public func removePastedTextBlock(id: UUID) {
        composerPastedBlocks.removeAll { $0.id == id }
    }

    /// The files sheet is attached to the chat view, so it can only appear while the chat tab is
    /// mounted; switching first keeps the menu command and deep link from arming a sheet that
    /// would pop up later, out of context.
    func openWorkspaceFiles() {
        selectedTab = .chat
        showWorkspaceFilesSheet = true
    }

    /// The menu command needs a workspace and a free window: with another sheet up the flag would
    /// linger and the files sheet would appear only after that sheet closes.
    var canOpenWorkspaceFilesFromCommand: Bool {
        selectedWorkspace != nil && !escapeModalState.anyPresented
    }
}

@MainActor
extension AppStore {
    public func addComposerAttachment(_ attachment: OutgoingImageAttachment) {
        guard composerAttachments.count < 10 else {
            showToast("单条消息最多附加 10 张图片")
            return
        }
        composerAttachments.append(attachment)
    }

    /// Photo loading can finish after navigation or an identity change.
    func addComposerAttachment(_ attachment: OutgoingImageAttachment, to sessionKey: String?, generation: UUID) {
        guard !taskScope.isClosed, !Task.isCancelled, taskScope.id == generation else { return }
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
}
