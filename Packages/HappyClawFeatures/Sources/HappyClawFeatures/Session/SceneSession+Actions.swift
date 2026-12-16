import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession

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

    // MARK: - Composer, Send & Outbox

    @discardableResult
    public func sendCurrentDraft(overrideText: String? = nil, mode: FollowUpMode? = nil) async -> Bool {
        await sendCurrentDraft(overrideText: overrideText, mode: mode, submissionToken: nil)
    }

    @discardableResult
    func sendCurrentDraft(overrideText: String? = nil, mode: FollowUpMode? = nil, submissionToken: UUID?) async -> Bool {
        let token: UUID
        if let submissionToken {
            guard submittingDraftToken == submissionToken else { return false }
            token = submissionToken
        } else {
            guard let reserved = beginDraftSubmission() else { return false }
            token = reserved
        }
        defer { endDraftSubmission(token) }

        let backing = store
        voiceDictation.cancel()
        let scope = backing.taskScope
        let submittedRawComposerText = overrideText == nil ? composerText : nil
        let submittedPastedBlocks = overrideText == nil ? composerPastedBlocks : []
        let mergedDraftText: String = {
            if let overrideText { return overrideText }
            if submittedPastedBlocks.isEmpty { return composerText }
            return HCComposerPastePolicy.merge(text: composerText, blocks: submittedPastedBlocks.map(\.text))
        }()
        let rawText = mergedDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingAttachments = overrideText == nil ? composerAttachments : []
        guard !rawText.isEmpty || !pendingAttachments.isEmpty else { return false }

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
        var ownsTargetSessionDraft = true
        var deferredSelectExistingSession = false
        if let currentSid = selectedSessionId {
            resolvedSessionId = currentSid
        } else if let existingSid = backing.sessionsByWorkspace[resolvedWorkspaceJid]?.first?.id {
            resolvedSessionId = existingSid
            let existingKey = SessionAddress.runtimeJid(workspaceJid: resolvedWorkspaceJid, sessionId: existingSid)
            let scoped = backing.draftKey(existingKey)
            if backing.draftsBySessionKey[scoped] != nil {
                // Target session already holds an unsent draft: defer selecting it until outbox
                // persist succeeds so validation/disk failures never let edits clobber its draft.
                ownsTargetSessionDraft = false
                deferredSelectExistingSession = true
            } else {
                let livePastedBlocks = unkeyedPastedBlocks
                let liveAttachments = composerAttachments
                let liveText = composerText
                selectedSessionId = existingSid
                if !livePastedBlocks.isEmpty {
                    let current = pastedBlocksBySessionKey[existingKey] ?? []
                    let currentIds = Set(current.map(\.id))
                    pastedBlocksBySessionKey[existingKey] = current + livePastedBlocks.filter { !currentIds.contains($0.id) }
                    unkeyedPastedBlocks = []
                }
                let currentAtts = attachmentsBySessionKey[existingKey] ?? []
                let currentAttIds = Set(currentAtts.map(\.id))
                let mergedAtts = currentAtts + liveAttachments.filter { !currentAttIds.contains($0.id) }
                if !mergedAtts.isEmpty {
                    attachmentsBySessionKey[existingKey] = mergedAtts
                }
                isSwitchingSessionDraft = true
                composerAttachments = mergedAtts
                isSwitchingSessionDraft = false
                if overrideText == nil, !liveText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let ts = HCDraftPersistencePolicy.nextMonotonicTimestamp(
                        now: environment.now().timeIntervalSince1970,
                        existingUpdatedAt: nil,
                        deletionTimestamp: backing.draftDeletions[scoped]
                    )
                    backing.draftsBySessionKey[scoped] = SyncedDraft(text: liveText, updatedAt: ts)
                    backing.scheduleDebouncedDraftPersistence()
                }
            }
        } else {
            let originWorkspace = selectedWorkspaceJid
            let originSession = selectedSessionId
            guard let created = await backing.createSession(in: resolvedWorkspaceJid) else {
                guard scope.isActive else { return false }
                let reason = backing.chatError ?? "无法自动创建新会话，请稍后重试"
                backing.showToast("发送失败：\(reason)")
                return false
            }
            guard scope.isActive else { return false }
            if selectedWorkspaceJid == originWorkspace && selectedSessionId == originSession {
                let livePastedBlocks = unkeyedPastedBlocks
                let liveAttachments = composerAttachments
                let liveText = composerText
                selectedWorkspaceJid = resolvedWorkspaceJid
                selectedSessionId = created.id
                expandedWorkspaces.insert(resolvedWorkspaceJid)
                let newKey = SessionAddress.runtimeJid(workspaceJid: resolvedWorkspaceJid, sessionId: created.id)
                if !livePastedBlocks.isEmpty {
                    pastedBlocksBySessionKey[newKey] = livePastedBlocks
                    unkeyedPastedBlocks = []
                }
                if !liveAttachments.isEmpty {
                    attachmentsBySessionKey[newKey] = liveAttachments
                }
                if !liveText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let scoped = backing.draftKey(newKey)
                    let ts = HCDraftPersistencePolicy.nextMonotonicTimestamp(
                        now: environment.now().timeIntervalSince1970,
                        existingUpdatedAt: backing.draftsBySessionKey[scoped]?.updatedAt,
                        deletionTimestamp: backing.draftDeletions[scoped]
                    )
                    backing.draftsBySessionKey[scoped] = SyncedDraft(text: liveText, updatedAt: ts)
                    backing.scheduleDebouncedDraftPersistence()
                }
            }
            resolvedSessionId = created.id
        }

        let wsJid = resolvedWorkspaceJid
        let sid = resolvedSessionId
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        let targetIsStreaming = backing.reducerBySessionKey[key]?.isStreaming == true
        let effectiveFollowUpMode = mode ?? (targetIsStreaming ? composerFollowUpMode : .queue)
        if text == "/clear", pendingAttachments.isEmpty, submittedPastedBlocks.isEmpty {
            contextResetTarget = key
            return false
        }
        guard !backing.sendingSessionKeys.contains(key), !backing.stagingSessionKeys.contains(key) else {
            backing.showToast("此会话正在发送消息，请稍后重试")
            return false
        }
        if overrideText != nil,
           let existing = backing.pendingOutgoing.values.first(where: { item in
               item.sessionKey == key && item.draftText == nil && item.content == text
                   && item.mode == effectiveFollowUpMode && item.matchesAttachments(pendingAttachments)
                   && !item.isSending
           }) {
            endDraftSubmission(token)
            return await backing.retryOutboxHead(existing)
        }

        let submittedDraftUpdatedAt = (overrideText == nil && ownsTargetSessionDraft)
            ? backing.draftsBySessionKey[backing.draftKey(key)]?.updatedAt
            : nil
        let submittedPastedBlockIds = Set(submittedPastedBlocks.map(\.id))
        let submittedAttachmentIds = Set(pendingAttachments.map(\.id))
        let submittedQuoteId = quotedReply?.id
        let currentTime = environment.now()
        let pending = PendingOutgoingMessage(
            id: UUID().uuidString.lowercased(),
            sessionKey: key,
            content: text,
            attachments: pendingAttachments,
            mode: effectiveFollowUpMode,
            timestamp: HCISO8601.plain.string(from: currentTime),
            createdAt: currentTime,
            isSending: false,
            quotedReply: quotedReply,
            draftText: overrideText == nil ? mergedDraftText : nil,
            draftUpdatedAt: submittedDraftUpdatedAt,
            originWindow: id.rawValue,
            draftClearedOnPersist: true
        )
        let env = environment
        let originSceneID = id
        lastSubmittedClientMessageId = pending.id
        return await backing.enqueueOutgoing(pending) { [weak self, weak backing] in
            self?.endDraftSubmission(token)
            guard let backing, backing.taskScope.isActive else { return }
            let selfMatchesStore = self?.accountSession?.store === backing
            if selfMatchesStore, let self {
                if deferredSelectExistingSession && self.selectedWorkspaceJid == wsJid && self.selectedSessionId == nil {
                    self.selectedSessionId = sid
                    let existingAtts = self.attachmentsBySessionKey[key] ?? []
                    let remainingUnkeyed = self.composerAttachments.filter { !submittedAttachmentIds.contains($0.id) }
                    let existingIds = Set(existingAtts.map(\.id))
                    let merged = existingAtts + remainingUnkeyed.filter { !existingIds.contains($0.id) }
                    if !merged.isEmpty { self.attachmentsBySessionKey[key] = merged }
                    self.isSwitchingSessionDraft = true
                    self.composerAttachments = merged
                    self.isSwitchingSessionDraft = false
                }
                if self.activeSessionKey == key {
                    self.composerFollowUpMode = .queue
                }
            }
            guard let submittedRaw = submittedRawComposerText else { return }
            let draft = backing.draftsBySessionKey[backing.draftKey(key)]
            let sameRevision = !ownsTargetSessionDraft || draft == nil || submittedDraftUpdatedAt == draft?.updatedAt
            if selfMatchesStore {
                self?.clearCommittedDraft(
                    sessionKey: key,
                    submittedText: submittedRaw,
                    submittedPastedBlockIds: submittedPastedBlockIds,
                    submittedAttachmentIds: submittedAttachmentIds,
                    submittedQuoteId: submittedQuoteId,
                    sameRevision: sameRevision
                )
                if !ownsTargetSessionDraft, let self, self.activeSessionKey == key,
                   self.composerText.isEmpty, let preservedDraft = draft?.text, !preservedDraft.isEmpty {
                    self.isSwitchingSessionDraft = true
                    self.composerText = preservedDraft
                    self.isSwitchingSessionDraft = false
                }
            }
            env.clearCommittedDraftInScenes(
                store: backing,
                sessionKey: key,
                submittedText: submittedRaw,
                submittedPastedBlockIds: submittedPastedBlockIds,
                submittedAttachmentIds: submittedAttachmentIds,
                submittedQuoteId: submittedQuoteId,
                sameRevision: ownsTargetSessionDraft && sameRevision,
                excludingSceneID: originSceneID
            )
            if ownsTargetSessionDraft, sameRevision, let draft, draft.text == submittedRaw {
                backing.deleteDraft(for: key)
                backing.saveLocalDrafts()
                backing.pushCloudSnapshotIfEnabled()
            }
        }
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
        backing.discardPendingMessage(id)
        guard backing.pendingOutgoing[id] == nil else { return }
        if let quote = pending.quotedReply, replyingToMessage == nil {
            replyingToMessage = quote
        }
        if composerText != pending.draftText {
            composerText = [composerText, pending.draftText ?? pending.content]
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")
        }
        let existing = Set(composerAttachments.map(\.id))
        composerAttachments += restoredAttachments.filter { !existing.contains($0.id) }
    }

    func clearCommittedDraft(
        sessionKey key: String,
        submittedText: String,
        submittedPastedBlockIds: Set<UUID>,
        submittedAttachmentIds: Set<String>,
        submittedQuoteId: String?,
        sameRevision: Bool
    ) {
        if let quoteId = submittedQuoteId, replyingToMessageBySessionKey[key]?.id == quoteId {
            replyingToMessageBySessionKey.removeValue(forKey: key)
        }
        if !submittedPastedBlockIds.isEmpty {
            for mapKey in Array(pastedBlocksBySessionKey.keys) {
                if var blocks = pastedBlocksBySessionKey[mapKey] {
                    blocks.removeAll { submittedPastedBlockIds.contains($0.id) }
                    pastedBlocksBySessionKey[mapKey] = blocks.isEmpty ? nil : blocks
                }
            }
            unkeyedPastedBlocks.removeAll { submittedPastedBlockIds.contains($0.id) }
        }
        if !submittedAttachmentIds.isEmpty {
            for mapKey in Array(attachmentsBySessionKey.keys) {
                attachmentsBySessionKey[mapKey]?.removeAll { submittedAttachmentIds.contains($0.id) }
            }
            composerAttachments.removeAll { submittedAttachmentIds.contains($0.id) }
        }
        if activeSessionKey == key {
            if sameRevision && composerText == submittedText {
                isSwitchingSessionDraft = true
                composerText = ""
                isSwitchingSessionDraft = false
            }
        }
    }

    func syncComposerDraftFromStore() {
        guard !isSubmittingDraft, let key = activeSessionKey else { return }
        let next = store.draftsBySessionKey[store.draftKey(key)]?.text ?? ""
        if next.isEmpty && composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
        guard composerText != next else { return }
        isSwitchingSessionDraft = true
        composerText = next
        isSwitchingSessionDraft = false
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

    public func reviewTarget(path: String = "", agentId: String? = nil) -> WorkspaceReviewTarget? {
        guard let workspaceJid = selectedWorkspaceJid else { return nil }
        let explicit = agentId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSessionId = (explicit?.isEmpty == false ? explicit : nil) ?? selectedSessionId
        guard let resolvedSessionId else { return nil }
        return WorkspaceReviewTarget(
            generation: store.loginGeneration,
            workspaceJid: workspaceJid,
            sessionId: resolvedSessionId,
            path: path
        )
    }

    public func reviewTarget(for attachment: MessageAttachment, chatJid: String) -> WorkspaceReviewTarget? {
        WorkspaceReviewTarget.forFileAttachment(
            attachment,
            chatJid: chatJid,
            generation: store.loginGeneration,
            fallbackWorkspaceJid: selectedWorkspaceJid,
            fallbackSessionId: selectedSessionId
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
            if !subpath.isEmpty {
                pendingFilesBrowserSubpath = subpath
            }
            openWorkspaceFiles()
            return true
        case let .newTask(_, prompt, newSession), let .ask(prompt, _, newSession):
            if !composerText.isEmpty || !composerAttachments.isEmpty || !composerPastedBlocks.isEmpty {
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
            guard composerText.isEmpty, composerAttachments.isEmpty, composerPastedBlocks.isEmpty else {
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
