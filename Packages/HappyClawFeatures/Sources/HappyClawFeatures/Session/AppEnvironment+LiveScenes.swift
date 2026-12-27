import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession

/// Fan-out helpers that apply an account-level change to every live scene.
extension AppEnvironment {
    func isSessionVisibleInAnyScene(_ key: String) -> Bool {
        liveSceneSessions.contains { $0.activeSessionKey == key }
    }

    func cancelVoiceDictationInScenes(matching session: AccountSession? = nil) {
        for scene in liveSceneSessions where session == nil || scene.accountSession === session {
            scene.voiceDictation.cancel()
        }
    }

    func requestContentPlacement(for key: String) {
        for scene in liveSceneSessions where scene.activeSessionKey == key {
            scene.requestContentPlacement()
        }
    }

    func requestScrollToBottom(for key: String) {
        for scene in liveSceneSessions where scene.activeSessionKey == key {
            scene.requestScrollToBottom()
        }
    }

    func clearCommittedDraftInScenes(
        store: AppStore,
        sessionKey: String,
        submittedText: String,
        submittedPastedBlockIds: Set<UUID> = [],
        submittedAttachmentIds: Set<String> = [],
        submittedQuoteId: String? = nil,
        sameRevision: Bool,
        excludingSceneID: SceneID? = nil
    ) {
        for scene in liveSceneSessions where scene.id != excludingSceneID && scene.accountSession?.store === store {
            scene.clearCommittedDraft(
                sessionKey: sessionKey,
                submittedText: submittedText,
                submittedPastedBlockIds: submittedPastedBlockIds,
                submittedAttachmentIds: submittedAttachmentIds,
                submittedQuoteId: submittedQuoteId,
                sameRevision: sameRevision
            )
        }
    }

    func syncComposerDraftsFromStore(_ store: AppStore, onlyScopedKeys: Set<String>? = nil) {
        for scene in liveSceneSessions where scene.accountSession?.store === store {
            scene.syncComposerDraftFromStore(onlyScopedKeys: onlyScopedKeys)
        }
    }

    func handleDeletedSession(workspaceJid: String, sessionId: String) async {
        let deletedKey = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        currentSession?.backgroundTasksStore.removeSession(sessionKey: deletedKey)
        for scene in liveSceneSessions {
            if let sheet = scene.backgroundTasksSheet,
               sheet.workspaceJid == workspaceJid && sheet.sessionId == sessionId {
                scene.backgroundTasksSheet = nil
            }
        }
        guard let store = currentSession?.store else { return }
        store.sharedData.systemUnreadCompletedAt[deletedKey] = nil
        store.sharedData.systemRunFailures[deletedKey] = nil
        store.sharedData.waitingQuestionSessionKeys.remove(deletedKey)
        store.sharedData.usageLimitWaits[deletedKey] = nil
        let nextSession = store.sessionsByWorkspace[workspaceJid]?.first
        for scene in liveSceneSessions
        where scene.selectedWorkspaceJid == workspaceJid && scene.selectedSessionId == sessionId {
            if let nextSession {
                await scene.selectSession(workspaceJid: workspaceJid, sessionId: nextSession.id)
            } else {
                scene.selectedSessionId = nil
                scene.clearSelectedSessionComposerState()
                if store.persistsSessionState,
                   store.userDefaults.string(forKey: store.scopedDefaultsKey(AppStore.lastWorkspaceDefaultsKey)) == workspaceJid {
                    scene.persistSelectionDefaults(workspaceJid: workspaceJid, sessionId: nil, backing: store)
                }
            }
        }
    }

    func dismissBackgroundTasksSheets(forWorkspaceJid workspaceJid: String) {
        for scene in liveSceneSessions where scene.backgroundTasksSheet?.workspaceJid == workspaceJid {
            scene.backgroundTasksSheet = nil
        }
    }
}
