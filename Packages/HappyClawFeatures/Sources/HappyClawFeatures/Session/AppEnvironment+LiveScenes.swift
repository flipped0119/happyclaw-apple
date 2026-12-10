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

    func applyRestoredOutboxAttachments(_ loaded: [OutgoingImageAttachment], for key: String) {
        for scene in liveSceneSessions {
            scene.applyRestoredOutboxAttachments(loaded, for: key)
        }
    }

    func acknowledgePendingMessageInScenes(_ pending: PendingOutgoingMessage, sameRevision: Bool) {
        for scene in liveSceneSessions {
            scene.acknowledgePendingMessage(pending, sameRevision: sameRevision)
        }
    }

    func handleDeletedSession(workspaceJid: String, sessionId: String) async {
        guard let store = currentSession?.store else { return }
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
}
