import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession

/// Coordinates writing failed, retried, or cancelled outgoing messages back into the **target
/// session's** persisted composer draft (Alma `5b210d40` / PM-560 parity).
///
/// Guarantees:
/// - Works regardless of whether the user stayed in the target session, already began typing a new
///   message, or switched to a different session.
/// - Prepends recovered text in front of any newer draft (idempotent on repeated recovery).
/// - Persists immediately to local drafts (and iCloud KVS if enabled) and smoothly syncs any open
///   scene currently viewing the target session.
/// - Preserves attachments and reply-quote metadata without leaking stale state into legacy
///   `AppStore` maps when `SceneSession` windows own the composer.
@MainActor
enum ComposerDraftRecoveryCoordinator {
    /// Pulls a pending/failed outbox message back into its target session's draft and removes it
    /// from `pendingOutgoing`. Succeeds even if the user has already switched to another session.
    @discardableResult
    static func editPendingMessage(
        id: String,
        store: AppStore,
        scene: SceneSession? = nil
    ) -> Bool {
        guard store.taskScope.isActive, let pending = store.pendingOutgoing[id], !pending.isSending else { return false }
        let restoredAttachments: [OutgoingImageAttachment]
        if !pending.attachments.isEmpty {
            restoredAttachments = pending.attachments
        } else if !pending.persistedAttachmentRefs.isEmpty {
            restoredAttachments = (try? HCMessageOutboxStore.loadAttachmentsSync(
                pending.persistedAttachmentRefs,
                in: store.outboxDirectory
            )) ?? []
        } else {
            restoredAttachments = []
        }
        store.discardPendingMessage(id)
        guard store.pendingOutgoing[id] == nil else { return false }

        recoverMessageToTargetDraft(
            store: store,
            originScene: scene,
            sessionKey: pending.sessionKey,
            draftText: pending.draftText,
            content: pending.content,
            attachments: restoredAttachments,
            quotedReply: pending.quotedReply
        )
        return true
    }

    /// Prepends an unsent/failed message back into `sessionKey`'s persisted draft and restores its
    /// attachments and reply quote, synchronizing any open scene viewing `sessionKey`.
    static func recoverMessageToTargetDraft(
        store: AppStore,
        originScene: SceneSession? = nil,
        sessionKey: String,
        draftText: String?,
        content: String,
        attachments: [OutgoingImageAttachment] = [],
        quotedReply: ChatMessage? = nil
    ) {
        guard store.taskScope.isActive else { return }
        let scopedKey = store.draftKey(sessionKey)
        let matchingScenes = matchingLiveScenes(for: store, originScene: originScene)
        let usesLegacyStoreComposer = matchingScenes.isEmpty

        // 1. Merge quote metadata strictly in the owning composer layer (scenes when present;
        //    legacy AppStore only when no SceneSession owns this store) to prevent zombie quotes.
        let existingQuote = existingQuote(
            for: sessionKey,
            store: store,
            originScene: originScene,
            scenes: matchingScenes,
            usesLegacyStoreComposer: usesLegacyStoreComposer
        )
        let quoteMerge = HCComposerDraftRecoveryPolicy.mergeQuote(recovered: quotedReply, existing: existingQuote)
        if let activeQuote = quoteMerge.activeQuote {
            if usesLegacyStoreComposer {
                store.replyingToMessageBySessionKey[sessionKey] = activeQuote
            } else {
                for scene in matchingScenes where scene.replyingToMessageBySessionKey[sessionKey] == nil {
                    scene.replyingToMessageBySessionKey[sessionKey] = activeQuote
                }
            }
        }

        // 2. Merge attachments into target session (preserving existing order, deduplicating by ID).
        if !attachments.isEmpty {
            if usesLegacyStoreComposer {
                let existingStoreAtts = store.activeSessionKey == sessionKey
                    ? store.composerAttachments
                    : (store.attachmentsBySessionKey[sessionKey] ?? [])
                let mergedStoreAtts = HCComposerDraftRecoveryPolicy.mergeAttachments(
                    existing: existingStoreAtts,
                    recovered: attachments,
                    id: \.id
                )
                store.attachmentsBySessionKey[sessionKey] = mergedStoreAtts
                if store.activeSessionKey == sessionKey {
                    store.isSwitchingSessionDraft = true
                    store.composerAttachments = mergedStoreAtts
                    store.isSwitchingSessionDraft = false
                }
            } else {
                for scene in matchingScenes {
                    let existingSceneAtts = scene.activeSessionKey == sessionKey
                        ? scene.composerAttachments
                        : (scene.attachmentsBySessionKey[sessionKey] ?? [])
                    let mergedSceneAtts = HCComposerDraftRecoveryPolicy.mergeAttachments(
                        existing: existingSceneAtts,
                        recovered: attachments,
                        id: \.id
                    )
                    scene.attachmentsBySessionKey[sessionKey] = mergedSceneAtts
                    if scene.activeSessionKey == sessionKey {
                        scene.isSwitchingSessionDraft = true
                        scene.composerAttachments = mergedSceneAtts
                        scene.isSwitchingSessionDraft = false
                    }
                }
            }
        }

        // 3. Prepend recovered text to the target session's persisted draft (idempotent).
        let recoverable = HCComposerDraftRecoveryPolicy.recoverableText(
            draftText: draftText,
            content: content,
            inlineQuote: quoteMerge.inlineRecoveredQuote
        )
        let existingDraft = currentExistingDraft(
            for: sessionKey,
            scopedKey: scopedKey,
            store: store,
            originScene: originScene,
            scenes: matchingScenes,
            usesLegacyStoreComposer: usesLegacyStoreComposer
        )
        let mergedText = HCComposerDraftRecoveryPolicy.prependRecoveredText(
            recoverable,
            toExistingDraft: existingDraft
        )

        if !mergedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let ts = HCDraftPersistencePolicy.nextMonotonicTimestamp(
                now: store.now().timeIntervalSince1970,
                existingUpdatedAt: store.draftsBySessionKey[scopedKey]?.updatedAt,
                deletionTimestamp: store.draftDeletions[scopedKey]
            )
            store.draftsBySessionKey[scopedKey] = SyncedDraft(text: mergedText, updatedAt: ts)
            store.saveLocalDrafts()
            store.pushCloudSnapshotIfEnabled()
        }

        // 4. Smoothly sync any open composer currently displaying `sessionKey`.
        if usesLegacyStoreComposer {
            if store.activeSessionKey == sessionKey, store.composerText != mergedText {
                store.isSwitchingSessionDraft = true
                store.composerText = mergedText
                store.isSwitchingSessionDraft = false
            }
        } else {
            for scene in matchingScenes where scene.activeSessionKey == sessionKey {
                if scene.composerText != mergedText {
                    scene.isSwitchingSessionDraft = true
                    scene.composerText = mergedText
                    scene.isSwitchingSessionDraft = false
                }
            }
        }
    }

    private static func matchingLiveScenes(for store: AppStore, originScene: SceneSession?) -> [SceneSession] {
        var scenes: [SceneSession] = []
        var seen = Set<ObjectIdentifier>()
        if let originScene, originScene.store === store {
            seen.insert(ObjectIdentifier(originScene))
            scenes.append(originScene)
        }
        if let env = store.appEnvironment {
            for candidate in env.liveSceneSessions where candidate.accountSession?.store === store {
                if seen.insert(ObjectIdentifier(candidate)).inserted {
                    scenes.append(candidate)
                }
            }
        }
        return scenes
    }

    private static func existingQuote(
        for sessionKey: String,
        store: AppStore,
        originScene: SceneSession?,
        scenes: [SceneSession],
        usesLegacyStoreComposer: Bool
    ) -> ChatMessage? {
        if usesLegacyStoreComposer {
            return store.replyingToMessageBySessionKey[sessionKey]
        }
        if let q = originScene?.replyingToMessageBySessionKey[sessionKey] { return q }
        for scene in scenes {
            if let q = scene.replyingToMessageBySessionKey[sessionKey] { return q }
        }
        return nil
    }

    private static func currentExistingDraft(
        for sessionKey: String,
        scopedKey: String,
        store: AppStore,
        originScene: SceneSession?,
        scenes: [SceneSession],
        usesLegacyStoreComposer: Bool
    ) -> String {
        if usesLegacyStoreComposer {
            if store.activeSessionKey == sessionKey, !store.composerText.isEmpty {
                return store.composerText
            }
            return store.draftsBySessionKey[scopedKey]?.text ?? ""
        }
        if let originScene, originScene.activeSessionKey == sessionKey, !originScene.composerText.isEmpty {
            return originScene.composerText
        }
        for scene in scenes where scene.activeSessionKey == sessionKey && !scene.composerText.isEmpty {
            return scene.composerText
        }
        return store.draftsBySessionKey[scopedKey]?.text ?? ""
    }
}
