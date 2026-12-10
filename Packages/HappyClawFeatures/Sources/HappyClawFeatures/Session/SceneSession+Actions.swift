import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession

@MainActor
extension SceneSession {
    // MARK: - Session Selection

    /// Synchronous half of a session switch scoped strictly to this window: updates this scene's
    /// selection, restores per-session draft/attachments/quote without clobbering sibling scenes,
    /// publishes the visible session key to `SceneRegistry`, and triggers SWR cache hydration.
    @discardableResult
    public func applySessionSelection(
        workspaceJid: String,
        sessionId: String,
        switchToChat: Bool
    ) -> String {
        let backing = store
        voiceDictation.cancel()
        backing.tracePrefetchTask?.cancel()
        backing.tracePrefetchTask = nil

        selectedWorkspaceJid = workspaceJid
        selectedSessionId = sessionId
        expandedWorkspaces.insert(workspaceJid)
        if backing.persistsSessionState {
            // Persisted as account-scoped "most recently active window" (last-writer-wins) state:
            // across multiple open windows, the latest selection updates the default restored on
            // the next launch or newly opened window rather than storing per-SceneID defaults.
            backing.userDefaults.set(
                Array(expandedWorkspaces),
                forKey: backing.scopedDefaultsKey(AppStore.expandedWorkspacesDefaultsKey)
            )
            backing.userDefaults.set(workspaceJid, forKey: backing.scopedDefaultsKey(AppStore.lastWorkspaceDefaultsKey))
            backing.userDefaults.set(sessionId, forKey: backing.scopedDefaultsKey(AppStore.lastSessionDefaultsKey))
        }
        backing.chatError = nil
        if switchToChat {
            openChatDetail()
        }

        let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        if backing.persistsSessionState {
            backing.activeEventRouter.enqueueLastSelectedSessionKeyCommit(key)
        }
        let viewedAt = environment.now()
        backing.sharedData.systemUnreadCompletedAt.removeValue(forKey: key)
        if backing.sharedData.systemRunFailures[key] == true {
            backing.sharedData.systemAcknowledgedFailureAt[key] = viewedAt
        }

        isSwitchingSessionDraft = true
        composerText = backing.draftsBySessionKey[backing.draftKey(key)]?.text ?? ""
        let pending = backing.pendingDraft(for: key)
        if attachmentsBySessionKey[key] == nil, let pending, pending.originWindow == nil {
            if !pending.attachments.isEmpty {
                attachmentsBySessionKey[key] = pending.attachments
            }
            if replyingToMessageBySessionKey[key] == nil {
                replyingToMessageBySessionKey[key] = pending.quotedReply
            }
        }
        composerAttachments = attachmentsBySessionKey[key] ?? []
        composerFollowUpMode = pending?.mode ?? .queue
        isSwitchingSessionDraft = false

        backing.scheduleHydrateCachedMessages(for: key)
        if backing.apiClient != nil {
            backing.loadingMessageKeys.insert(key)
        }
        requestContentPlacement()
        return key
    }

    /// Selects a session inside this window without mutating sibling `SceneSession` instances.
    public func selectSession(
        workspaceJid: String,
        sessionId: String,
        switchToChat: Bool = false,
        loadContent: Bool = true
    ) async {
        let key = applySessionSelection(
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            switchToChat: switchToChat
        )
        guard loadContent, let session = accountSession, !session.isClosed else { return }
        await session.store.loadSessionContent(
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            key: key
        )
    }

    /// Compact-width tap entry: sets selection & cached draft synchronously before NavigationStack
    /// pushes the chat view, then loads network content asynchronously.
    public func beginSelectingSession(workspaceJid: String, sessionId: String) {
        guard selectedWorkspaceJid != workspaceJid || selectedSessionId != sessionId else { return }
        let key = applySessionSelection(
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            switchToChat: false
        )
        guard let session = accountSession, !session.isClosed else { return }
        let backing = session.store
        session.taskScope.spawn { [weak backing] in
            await backing?.loadSessionContent(workspaceJid: workspaceJid, sessionId: sessionId, key: key)
        }
    }

    /// Seeds an initial workspace/session for this window if nothing is selected yet.
    public func seedSelectionIfNeeded() async {
        guard let session = accountSession, !session.isClosed else { return }
        let backing = session.store
        guard case .connected = backing.connectionState, selectedWorkspaceJid == nil else { return }
        let jid = backing.selectedWorkspaceJid ?? backing.workspaces.first?.jid
        guard let jid, backing.workspaces.contains(where: { $0.jid == jid }) else { return }
        let sid = (backing.selectedWorkspaceJid == jid ? backing.selectedSessionId : nil)
            ?? backing.sessionsByWorkspace[jid]?.first?.id
        guard let sid else { return }
        let key = SessionAddress.runtimeJid(workspaceJid: jid, sessionId: sid)
        await selectSession(
            workspaceJid: jid,
            sessionId: sid,
            switchToChat: backing.pendingOpenChatDetail,
            loadContent: backing.messagesBySessionKey[key] == nil
        )
    }

    public func openInboxSession(_ key: String) async {
        let (jid, sid) = SessionAddress.split(key)
        guard let sid else {
            store.showToast("该记录尚未关联会话")
            return
        }
        chatInboxPresented = false
        await selectSession(workspaceJid: jid, sessionId: sid, switchToChat: true)
    }

    // MARK: - Composer, Send & Outbox

    @discardableResult
    public func sendCurrentDraft(overrideText: String? = nil, mode: FollowUpMode? = nil) async -> Bool {
        let backing = store
        voiceDictation.cancel()
        if overrideText == nil, !composerPastedBlocks.isEmpty, !isSending {
            // Fold chips into the draft so the existing draft-preservation path owns them.
            composerText = HCComposerPastePolicy.merge(text: composerText, blocks: composerPastedBlocks.map(\.text))
            composerPastedBlocks = []
        }
        let scope = backing.taskScope
        let submittedDraftText = overrideText == nil ? composerText : nil
        let rawText = (overrideText ?? composerText).trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingAttachments = overrideText == nil ? composerAttachments : []
        guard !rawText.isEmpty || !pendingAttachments.isEmpty else { return false }
        guard !isSending else { return false }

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

        let resolvedWorkspaceJid: String
        if let currentWs = selectedWorkspaceJid {
            resolvedWorkspaceJid = currentWs
        } else if let firstWs = backing.workspaces.first?.jid {
            selectedWorkspaceJid = firstWs
            resolvedWorkspaceJid = firstWs
        } else {
            let msg = "尚无可用工作区，请创建工作区或点击刷新"
            backing.chatError = msg
            backing.showToast("发送失败：\(msg)")
            return false
        }

        let resolvedSessionId: String
        if let currentSid = selectedSessionId {
            resolvedSessionId = currentSid
        } else if let existingSid = backing.sessionsByWorkspace[resolvedWorkspaceJid]?.first?.id {
            selectedSessionId = existingSid
            resolvedSessionId = existingSid
        } else {
            let originWorkspace = selectedWorkspaceJid
            let originSession = selectedSessionId
            let preservedText = submittedDraftText
            let preservedAttachments = pendingAttachments
            guard let created = await backing.createSession(in: resolvedWorkspaceJid) else {
                guard scope.isActive else { return false }
                let reason = backing.chatError ?? "无法自动创建新会话，请稍后重试"
                backing.showToast("发送失败：\(reason)")
                return false
            }
            guard scope.isActive else { return false }
            if selectedWorkspaceJid == originWorkspace && selectedSessionId == originSession {
                selectedWorkspaceJid = resolvedWorkspaceJid
                selectedSessionId = created.id
                expandedWorkspaces.insert(resolvedWorkspaceJid)
                if let preservedText {
                    isSwitchingSessionDraft = true
                    composerText = preservedText
                    composerAttachments = preservedAttachments
                    isSwitchingSessionDraft = false
                }
            }
            resolvedSessionId = created.id
        }

        let wsJid = resolvedWorkspaceJid
        let sid = resolvedSessionId
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        let restored = overrideText == nil ? backing.pendingDraft(for: key) : nil
        let matchingMode = restored.flatMap { item in
            item.content == text && item.matchesAttachments(pendingAttachments) ? item.mode : nil
        }
        let targetIsStreaming = backing.reducerBySessionKey[key]?.isStreaming == true
        let effectiveFollowUpMode = mode ?? matchingMode ?? (targetIsStreaming ? composerFollowUpMode : .queue)
        if text == "/clear", pendingAttachments.isEmpty {
            contextResetTarget = key
            return false
        }
        guard !backing.sendingSessionKeys.contains(key), !backing.stagingSessionKeys.contains(key) else {
            backing.showToast("此会话正在发送消息，请稍后重试")
            return false
        }

        if activeSessionKey == key {
            composerFollowUpMode = .queue
        }
        let previous = backing.pendingOutgoing.values.first { item in
            item.sessionKey == key && item.content == text && item.mode == effectiveFollowUpMode
                && item.matchesAttachments(pendingAttachments) && !item.isSending
        }
        if let existing = matchingMode == effectiveFollowUpMode ? restored : previous {
            return await backing.retryOutboxHead(existing)
        }
        backing.saveLocalDrafts()
        backing.pushCloudSnapshotIfEnabled()

        let currentTime = environment.now()
        let pending = PendingOutgoingMessage(
            id: UUID().uuidString.lowercased(),
            sessionKey: key,
            content: text,
            attachments: pendingAttachments,
            mode: effectiveFollowUpMode,
            timestamp: ISO8601DateFormatter().string(from: currentTime),
            createdAt: currentTime,
            isSending: false,
            quotedReply: quotedReply,
            draftText: submittedDraftText,
            draftUpdatedAt: overrideText == nil ? backing.draftsBySessionKey[backing.draftKey(key)]?.updatedAt : nil,
            originWindow: id.rawValue
        )
        return await backing.enqueueOutgoing(pending)
    }

    public func retryPendingMessage(_ id: String) async {
        voiceDictation.cancel()
        await store.retryPendingMessage(id)
    }

    public func retryInterruptedReply(_ message: ChatMessage) async {
        voiceDictation.cancel()
        await store.retryInterruptedReply(message)
    }

    public func editPendingMessage(_ id: String) {
        let backing = store
        guard let pending = backing.pendingOutgoing[id], !pending.isSending,
              pending.sessionKey == activeSessionKey else { return }
        if let quote = pending.quotedReply, replyingToMessage == nil {
            replyingToMessage = quote
        }
        if composerText != pending.draftText {
            composerText = [composerText, pending.draftText ?? pending.content]
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")
        }
        let restoredAttachments: [OutgoingImageAttachment]
        if !pending.attachments.isEmpty {
            restoredAttachments = pending.attachments
        } else if !pending.persistedAttachmentRefs.isEmpty {
            restoredAttachments = (try? HCMessageOutboxStore.loadAttachmentsSync(
                pending.persistedAttachmentRefs,
                in: backing.outboxDirectory
            )) ?? []
        } else {
            restoredAttachments = []
        }
        let existing = Set(composerAttachments.map(\.id))
        composerAttachments += restoredAttachments.filter { !existing.contains($0.id) }
        backing.discardPendingMessage(id)
    }

    func applyRestoredOutboxAttachments(_ loaded: [OutgoingImageAttachment], for key: String) {
        let current = attachmentsBySessionKey[key] ?? []
        let currentIds = Set(current.map(\.id))
        let merged = loaded.filter { !currentIds.contains($0.id) } + current
        attachmentsBySessionKey[key] = merged
        if activeSessionKey == key {
            isSwitchingSessionDraft = true
            composerAttachments = merged
            isSwitchingSessionDraft = false
        }
    }

    func acknowledgePendingMessage(_ pending: PendingOutgoingMessage, sameRevision: Bool) {
        let key = pending.sessionKey
        if let quote = pending.quotedReply, replyingToMessageBySessionKey[key]?.id == quote.id {
            replyingToMessageBySessionKey.removeValue(forKey: key)
        }
        guard let submitted = pending.draftText else { return }
        if activeSessionKey == key {
            if sameRevision && composerText == submitted {
                isSwitchingSessionDraft = true
                composerText = ""
                isSwitchingSessionDraft = false
            }
            if composerAttachments == pending.attachments {
                composerAttachments = []
            }
        } else if attachmentsBySessionKey[key] == pending.attachments {
            attachmentsBySessionKey[key] = []
        }
    }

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

    public func reviewTarget(path: String = "") -> WorkspaceReviewTarget? {
        guard let workspaceJid = selectedWorkspaceJid, let sessionId = selectedSessionId else { return nil }
        return WorkspaceReviewTarget(
            generation: store.loginGeneration,
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            path: path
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

    public func stopActiveSession() async {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return }
        _ = await store.interruptSession(workspaceJid: wsJid, sessionId: sid)
    }

    public func clearActiveHistory(sessionKey: String? = nil) async {
        await store.clearActiveHistory(sessionKey: sessionKey ?? activeSessionKey)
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
        skipContentFetch: Bool = false
    ) async -> Bool {
        let lock = appLock ?? .shared
        guard let session = accountSession, !session.isClosed else { return false }
        let backing = session.store
        guard !lock.isLocked else {
            if !send {
                environment.sceneRegistry.enqueuePendingRoute(route, accountSessionID: session.id)
                backing.schedulePendingAppLockDrain(on: lock)
            }
            return false
        }
        guard case .connected = backing.connectionState else {
            if !send {
                environment.sceneRegistry.enqueuePendingRoute(route, accountSessionID: session.id)
            }
            backing.showToast("请先登录，再继续快捷操作")
            return false
        }

        let scope = session.taskScope
        switch route {
        case .pending:
            openInbox()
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
            if prompt.count > 32_000 || (send && prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                backing.showToast("提示词不能为空且不能超过 32000 字符")
                return false
            }
        case .session, .files:
            break
        }

        if backing.workspaces.isEmpty { await backing.refreshWorkspaces() }
        guard scope.isActive, !lock.isLocked else { return false }

        let targetWorkspaceQuery: String?
        switch route {
        case let .newTask(value, _, _), let .session(value, _):
            targetWorkspaceQuery = value
        case let .ask(_, optionalWs, _), let .files(optionalWs, _):
            targetWorkspaceQuery = optionalWs
        case .pending, .tab:
            return true
        }

        let ws: WorkspaceGroup
        if let query = targetWorkspaceQuery, !query.isEmpty {
            let exactIDs = backing.workspaces.filter { $0.jid == query }
            let matches = exactIDs.isEmpty ? backing.workspaces.filter { $0.name == query } : exactIDs
            guard matches.count == 1, let matched = matches.first else {
                backing.showToast("找不到唯一工作区「\(query)」，请检查当前服务器与工作区名称")
                return false
            }
            ws = matched
        } else if let fallback = selectedWorkspace
            ?? backing.workspaces.first(where: { $0.isMyHome == true || $0.isHome == true })
            ?? backing.workspaces.first {
            ws = fallback
        } else {
            backing.showToast("当前没有可用的工作区")
            return false
        }

        switch route {
        case let .session(_, id):
            if !skipContentFetch {
                await backing.refreshSessions(workspaceJid: ws.jid)
                guard scope.isActive, !lock.isLocked else { return false }
                await backing.ensureSessionLoaded(workspaceJid: ws.jid, sessionId: id)
                guard scope.isActive, !lock.isLocked else { return false }
                guard backing.sessionsByWorkspace[ws.jid]?.contains(where: { $0.id == id }) == true else {
                    backing.showToast("会话不存在或已删除")
                    return false
                }
                await selectSession(workspaceJid: ws.jid, sessionId: id, switchToChat: true, loadContent: true)
            } else {
                _ = applySessionSelection(workspaceJid: ws.jid, sessionId: id, switchToChat: true)
            }
        case let .files(_, subpath):
            selectedWorkspaceJid = ws.jid
            selectedTab = .chat
            if !subpath.isEmpty {
                pendingFilesBrowserSubpath = subpath
            }
            showWorkspaceFilesSheet = true
            return true
        case let .newTask(_, prompt, newSession), let .ask(prompt, _, newSession):
            if !composerText.isEmpty || !composerAttachments.isEmpty {
                backing.showToast("请先发送或清空当前草稿，再发起快捷任务")
                return false
            }
            let targetSession: SessionInfo?
            if newSession && !send {
                isSwitchingSessionDraft = true
                selectedWorkspaceJid = ws.jid
                selectedSessionId = nil
                composerText = prompt
                isSwitchingSessionDraft = false
                newSessionWorkspaceJid = ws.jid
                backing.showToast("请确认创建新会话；提示词已填入草稿")
                return true
            }
            if newSession {
                targetSession = await backing.createSession(in: ws.jid)
            } else {
                await backing.refreshSessions(workspaceJid: ws.jid)
                guard scope.isActive, !lock.isLocked else { return false }
                let list = backing.sessionsByWorkspace[ws.jid] ?? []
                targetSession = (selectedWorkspaceJid == ws.jid ? list.first { $0.id == selectedSessionId } : nil) ?? list.first
            }
            guard scope.isActive, !lock.isLocked, let targetSession else {
                if scope.isActive, !lock.isLocked {
                    backing.showToast("无法打开会话，请先创建会话")
                }
                return false
            }
            await selectSession(workspaceJid: ws.jid, sessionId: targetSession.id, switchToChat: true, loadContent: true)
            guard scope.isActive, !lock.isLocked else { return false }
            guard composerText.isEmpty, composerAttachments.isEmpty else {
                backing.showToast("目标会话已有草稿，请处理后重试")
                return false
            }
            composerText = prompt
            if send {
                return await sendCurrentDraft()
            }
        case .pending, .tab:
            break
        }
        return scope.isActive && !lock.isLocked
    }
    public func addPastedTextBlock(_ text: String) {
        composerPastedBlocks.append(HCPastedTextBlock(text: text))
    }

    public func removePastedTextBlock(id: UUID) {
        composerPastedBlocks.removeAll { $0.id == id }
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
