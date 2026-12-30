import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawKit
import HappyClawSession

@MainActor
extension SceneSession {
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
        guard backing.maySubmitOutbox else { return false }
        let identityGeneration = backing.ownership.identityGeneration
        func ownsSubmission() -> Bool {
            backing.admitsIdentity(identityGeneration) && backing.maySubmitOutbox
        }
        voiceDictation.cancel()
        let submittedRawComposerText = overrideText == nil ? composerText : nil
        let submittedPastedBlocks = overrideText == nil ? composerPastedBlocks : []
        let submittedPastedBlockIds = Set(submittedPastedBlocks.map(\.id))
        defer {
            if ownsSubmission(), activeSessionKey != nil && !submittedPastedBlockIds.isEmpty {
                unkeyedPastedBlocks.removeAll { submittedPastedBlockIds.contains($0.id) }
            }
        }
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
            return HCWorkItemReportCardPolicy.formatQuotedMessage(quotedReply, replyText: rawText)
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
                guard ownsSubmission() else { return false }
                let reason = backing.chatError ?? "无法自动创建新会话，请稍后重试"
                backing.showToast("发送失败：\(reason)")
                return false
            }
            guard ownsSubmission() else { return false }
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
                if liveText != submittedRawComposerText {
                    ownsTargetSessionDraft = false
                }
            }
            resolvedSessionId = created.id
        }

        let wsJid = resolvedWorkspaceJid
        let sid = resolvedSessionId
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        let targetIsStreaming = backing.isSessionRunning(workspaceJid: wsJid, sessionId: sid)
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
            if deferredSelectExistingSession && selectedWorkspaceJid == wsJid && selectedSessionId == nil
                && composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                selectedSessionId = sid
                if !unkeyedPastedBlocks.isEmpty {
                    let current = pastedBlocksBySessionKey[key] ?? []
                    let currentIds = Set(current.map(\.id))
                    pastedBlocksBySessionKey[key] = current + unkeyedPastedBlocks.filter { !currentIds.contains($0.id) }
                    unkeyedPastedBlocks = []
                }
                let existingAtts = attachmentsBySessionKey[key] ?? []
                let existingIds = Set(existingAtts.map(\.id))
                let merged = existingAtts + composerAttachments.filter { !existingIds.contains($0.id) }
                if !merged.isEmpty { attachmentsBySessionKey[key] = merged }
                isSwitchingSessionDraft = true
                composerAttachments = merged
                if let preserved = backing.draftsBySessionKey[backing.draftKey(key)]?.text, !preserved.isEmpty {
                    composerText = preserved
                }
                isSwitchingSessionDraft = false
            }
            endDraftSubmission(token)
            guard ownsSubmission() else { return false }
            return await backing.retryOutboxHead(existing)
        }

        let submittedDraftUpdatedAt = (overrideText == nil && ownsTargetSessionDraft)
            ? backing.draftsBySessionKey[backing.draftKey(key)]?.updatedAt
            : nil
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
        guard ownsSubmission() else { return false }
        lastSubmittedClientMessageId = pending.id
        var didPersistToOutbox = false
        let sent = await backing.enqueueOutgoing(pending) { [weak self, weak backing] in
            guard let backing, backing.admitsIdentity(identityGeneration), backing.maySubmitOutbox else { return }
            didPersistToOutbox = true
            self?.endDraftSubmission(token)
            let selfMatchesStore = self?.accountSession?.store === backing
            let draft = backing.draftsBySessionKey[backing.draftKey(key)]
            if selfMatchesStore, let self {
                let safeToSelectDeferred: Bool = {
                    if let submittedRaw = submittedRawComposerText {
                        return self.composerText == submittedRaw
                    }
                    return self.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }()
                if deferredSelectExistingSession && safeToSelectDeferred && self.selectedWorkspaceJid == wsJid && self.selectedSessionId == nil {
                    self.selectedSessionId = sid
                    let remainingBlocks = self.unkeyedPastedBlocks.filter { !submittedPastedBlockIds.contains($0.id) }
                    if !remainingBlocks.isEmpty {
                        let current = self.pastedBlocksBySessionKey[key] ?? []
                        let currentIds = Set(current.map(\.id))
                        self.pastedBlocksBySessionKey[key] = current + remainingBlocks.filter { !currentIds.contains($0.id) }
                    }
                    self.unkeyedPastedBlocks = []
                    let existingAtts = self.attachmentsBySessionKey[key] ?? []
                    let remainingUnkeyed = self.composerAttachments.filter { !submittedAttachmentIds.contains($0.id) }
                    let existingIds = Set(existingAtts.map(\.id))
                    let merged = existingAtts + remainingUnkeyed.filter { !existingIds.contains($0.id) }
                    if !merged.isEmpty { self.attachmentsBySessionKey[key] = merged }
                    self.isSwitchingSessionDraft = true
                    self.composerAttachments = merged
                    if submittedRawComposerText == nil, let preserved = draft?.text, !preserved.isEmpty {
                        self.composerText = preserved
                    }
                    self.isSwitchingSessionDraft = false
                }
                if self.activeSessionKey == key {
                    self.composerFollowUpMode = .queue
                }
            }
            guard let submittedRaw = submittedRawComposerText else { return }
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
                if let self, self.activeSessionKey == key {
                    if !ownsTargetSessionDraft, self.composerText.isEmpty, let preservedDraft = draft?.text, !preservedDraft.isEmpty {
                        self.isSwitchingSessionDraft = true
                        self.composerText = preservedDraft
                        self.isSwitchingSessionDraft = false
                    } else if ownsTargetSessionDraft, !sameRevision, !submittedRaw.isEmpty, self.composerText == submittedRaw {
                        // A sibling scene or cloud sync updated this session's draft during async staging;
                        // replace our stale pre-send snapshot with the newer draft instead of leaving sent text behind.
                        self.isSwitchingSessionDraft = true
                        self.composerText = draft?.text ?? ""
                        self.isSwitchingSessionDraft = false
                    }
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
            let scopedDraftKey = backing.draftKey(key)
            let exceededLocalCap = submittedRaw.utf8.count > CloudSyncEngine.maxLocalDraftsTotalUTF8Bytes - scopedDraftKey.utf8.count
            if ownsTargetSessionDraft, sameRevision, let draft,
               draft.text == submittedRaw || (exceededLocalCap && submittedDraftUpdatedAt != nil && submittedRaw.hasPrefix(draft.text)) {
                backing.deleteDraft(for: key)
                backing.saveLocalDrafts()
                backing.pushCloudSnapshotIfEnabled()
            }
        }
        guard ownsSubmission() else { return false }
        // If staging/outbox persistence failed before `onPersisted` ran and the user already moved
        // to another session (or submitted an override prompt not in the composer), prepend the
        // unsent message into the target session's persisted draft so it is never lost (Alma PM-560).
        // When `overrideText == nil` and pasted blocks remain in `pastedBlocksBySessionKey[key]`,
        // recover only `submittedRawComposerText` so those pasted blocks are never duplicated inline.
        let shouldRecoverStagingFailure = (overrideText != nil) || (ownsTargetSessionDraft && activeSessionKey != key)
        if !sent, !didPersistToOutbox, backing.pendingOutgoing[pending.id] == nil,
           shouldRecoverStagingFailure {
            let recoveryDraftText: String? = {
                if overrideText != nil { return pending.content }
                if !submittedPastedBlocks.isEmpty,
                   let storedBlocks = pastedBlocksBySessionKey[key],
                   submittedPastedBlockIds.isSubset(of: Set(storedBlocks.map(\.id))) {
                    return submittedRawComposerText ?? ""
                }
                return pending.draftText
            }()
            ComposerDraftRecoveryCoordinator.recoverMessageToTargetDraft(
                store: backing,
                originScene: self,
                sessionKey: key,
                draftText: recoveryDraftText,
                content: pending.content,
                attachments: pending.attachments,
                quotedReply: pending.quotedReply
            )
        }
        return sent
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
        ComposerDraftRecoveryCoordinator.editPendingMessage(id: id, store: store, scene: self)
    }

    /// Prepends an unsent/failed/stopped prompt back into `sessionKey`'s persisted draft (even if
    /// the user has already switched to another session or started typing a newer draft).
    public func recoverUnsentMessageToDraft(
        sessionKey: String,
        text: String,
        attachments: [OutgoingImageAttachment] = [],
        quotedReply: ChatMessage? = nil
    ) {
        ComposerDraftRecoveryCoordinator.recoverMessageToTargetDraft(
            store: store,
            originScene: self,
            sessionKey: sessionKey,
            draftText: text,
            content: text,
            attachments: attachments,
            quotedReply: quotedReply
        )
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

    /// Expands a collapsed pasted text block back into `composerText` for inline editing
    /// and removes the chip from `composerPastedBlocks`.
    @discardableResult
    public func expandPastedTextBlockToComposer(id: UUID) -> Bool {
        guard !isSubmittingDraft,
              let index = composerPastedBlocks.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let block = composerPastedBlocks[index]
        composerText = HCComposerPastePolicy.expandBlock(block.text, into: composerText)
        composerPastedBlocks.remove(at: index)
        return true
    }

    func syncComposerDraftFromStore(onlyScopedKeys: Set<String>? = nil) {
        guard !isSubmittingDraft, let key = activeSessionKey else { return }
        let scoped = store.draftKey(key)
        if let onlyScopedKeys, !onlyScopedKeys.contains(scoped) { return }
        let next = store.draftsBySessionKey[scoped]?.text ?? ""
        if next.isEmpty && composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
        guard composerText != next else { return }
        isSwitchingSessionDraft = true
        composerText = next
        isSwitchingSessionDraft = false
    }
}
