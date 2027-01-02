import Foundation
import HappyClawCore
import HappyClawKit

extension SceneSession {
    // MARK: - Pure Initial & Post-Cache-Hydration Seed Decision Table

    struct SeedSelectionInputs: Equatable, Sendable {
        var isConnected: Bool
        var workspaceJids: [String]
        var sessionIdsByWorkspace: [String: [String]]
        var hasBlockingPendingSystemRoute: Bool
        var needsLiveBootstrapAfterCacheHydration: Bool
        var hasAuthenticatedUser: Bool
        var isLoadingSessions: Bool
        var hasPendingLiveBootstrapTask: Bool
        var storeSelectedWorkspaceJid: String?
        var storeSelectedSessionId: String?
        var pendingOpenChatDetail: Bool
        var populatedMessageSessionKeys: Set<String>
        var nonEmptyPlaceholderSessionKeys: Set<String>
        var persistsSessionState: Bool
        var savedWorkspaceJid: String?
        var savedSessionId: String?
        var sceneSelectedWorkspaceJid: String?
        var sceneSelectedSessionId: String?
        var sceneExpandedWorkspaces: Set<String>
        var hasProvisionalCacheSeed: Bool
        var hasActiveNewSessionSheet: Bool
        var hasActiveWorkspaceFilesSheet: Bool = false
        var hasComposerDraftText: Bool
        var hasComposerAttachments: Bool
        var selectedTab: AppTab
        var chatInboxPresented: Bool
        var isCompactConversationListRoot: Bool = false
        var isSafeMode: Bool = false
    }

    enum SeedSelectionDecision: Equatable, Sendable {
        case noOp
        case seedEmptyWorkspace(workspaceJid: String, isProvisional: Bool, persistDefaults: Bool)
        case finalizeMatchingProvisionalSeed(
            workspaceJid: String,
            sessionId: String,
            key: String,
            persistDefaults: Bool,
            loadContent: Bool
        )
        case selectSession(
            workspaceJid: String,
            sessionId: String,
            key: String,
            switchToChat: Bool,
            persistDefaults: Bool,
            isProvisional: Bool,
            loadContent: Bool
        )
    }

    /// Shared workspace priority rule used by both `reconcileAfterWorkspacesRefresh` and `resolveSeedSelection`.
    nonisolated static func preferredSeedWorkspaceJid(
        workspaceJids: [String],
        isProvisionalReconcile: Bool,
        sceneSelectedWorkspaceJid: String?,
        savedWorkspaceJid: String?,
        storeSelectedWorkspaceJid: String?
    ) -> String? {
        let valid: (String?) -> String? = { candidate in
            guard let candidate, workspaceJids.contains(candidate) else { return nil }
            return candidate
        }
        if !isProvisionalReconcile, let existingWs = valid(sceneSelectedWorkspaceJid) {
            return existingWs
        }
        return valid(savedWorkspaceJid) ?? valid(storeSelectedWorkspaceJid) ?? workspaceJids.first
    }

    /// Pure decision table for initial and post-cache-hydration workspace/session seeding.
    nonisolated static func resolveSeedSelection(_ inputs: SeedSelectionInputs) -> SeedSelectionDecision {
        guard inputs.isConnected, !inputs.isSafeMode, !inputs.workspaceJids.isEmpty, !inputs.hasBlockingPendingSystemRoute,
              !(inputs.hasActiveWorkspaceFilesSheet
                && inputs.sceneSelectedWorkspaceJid.map(inputs.workspaceJids.contains) == true) else {
            return .noOp
        }
        let isAwaitingInitialLiveWorkspaces = inputs.needsLiveBootstrapAfterCacheHydration
            && (!inputs.hasAuthenticatedUser || inputs.isLoadingSessions || inputs.hasPendingLiveBootstrapTask)
        let isProvisionalReconcile = inputs.hasProvisionalCacheSeed && !isAwaitingInitialLiveWorkspaces
        let canUpgradeZeroSessionSelection = inputs.sceneSelectedWorkspaceJid != nil
            && inputs.sceneSelectedSessionId == nil
            && !inputs.hasActiveNewSessionSheet
            && !inputs.hasComposerDraftText
            && !inputs.hasComposerAttachments
        guard inputs.sceneSelectedWorkspaceJid == nil || isProvisionalReconcile || canUpgradeZeroSessionSelection else {
            return .noOp
        }
        let validSession: (String, String?) -> String? = { wsJid, candidate in
            guard let candidate, inputs.sessionIdsByWorkspace[wsJid]?.contains(candidate) == true else { return nil }
            return candidate
        }
        guard let jid = preferredSeedWorkspaceJid(
            workspaceJids: inputs.workspaceJids,
            isProvisionalReconcile: isProvisionalReconcile,
            sceneSelectedWorkspaceJid: inputs.sceneSelectedWorkspaceJid,
            savedWorkspaceJid: inputs.savedWorkspaceJid,
            storeSelectedWorkspaceJid: inputs.storeSelectedWorkspaceJid
        ) else { return .noOp }

        // Require a paired `savedWorkspaceJid == jid` match so an orphaned `savedSessionId` cannot
        // accidentally attach to an unrelated workspace when `savedWorkspaceJid` is absent.
        let sid = (inputs.savedWorkspaceJid == jid ? validSession(jid, inputs.savedSessionId) : nil)
            ?? (inputs.storeSelectedWorkspaceJid == jid ? validSession(jid, inputs.storeSelectedSessionId) : nil)
            ?? inputs.sessionIdsByWorkspace[jid]?.first

        guard let sid else {
            let needsWorkspaceUpdate = inputs.sceneSelectedWorkspaceJid != jid
                || !inputs.sceneExpandedWorkspaces.contains(jid)
                || inputs.hasProvisionalCacheSeed != isAwaitingInitialLiveWorkspaces
            guard needsWorkspaceUpdate else { return .noOp }
            return .seedEmptyWorkspace(
                workspaceJid: jid,
                isProvisional: isAwaitingInitialLiveWorkspaces,
                persistDefaults: !isAwaitingInitialLiveWorkspaces && inputs.persistsSessionState
            )
        }

        let key = SessionAddress.runtimeJid(workspaceJid: jid, sessionId: sid)
        let needsLiveContent = !inputs.populatedMessageSessionKeys.contains(key)
            || inputs.nonEmptyPlaceholderSessionKeys.contains(key)

        if isProvisionalReconcile,
           inputs.sceneSelectedWorkspaceJid == jid,
           inputs.sceneSelectedSessionId == sid {
            return .finalizeMatchingProvisionalSeed(
                workspaceJid: jid,
                sessionId: sid,
                key: key,
                persistDefaults: inputs.persistsSessionState,
                loadContent: needsLiveContent
            )
        }

        let shouldSwitchToChat = inputs.pendingOpenChatDetail
            || (isProvisionalReconcile
                && inputs.selectedTab == .chat
                && !inputs.chatInboxPresented
                && !inputs.isCompactConversationListRoot)
        let shouldLoadContent = !isAwaitingInitialLiveWorkspaces && needsLiveContent
        return .selectSession(
            workspaceJid: jid,
            sessionId: sid,
            key: key,
            switchToChat: shouldSwitchToChat,
            persistDefaults: !isAwaitingInitialLiveWorkspaces && inputs.persistsSessionState,
            isProvisional: isAwaitingInitialLiveWorkspaces,
            loadContent: shouldLoadContent
        )
    }

    var effectiveVisibleSessionKey: String? {
        isCompactConversationListRoot ? nil : activeSessionKey
    }

    func acknowledgeVisibleSessionIfForegrounded(isAppLocked: Bool) {
        guard !isDisconnected,
              !isAppLocked,
              HCShellChromePolicy.section(for: selectedTab) == .chat,
              !settingsSheetPresented,
              !chatInboxPresented,
              let visibleKey = effectiveVisibleSessionKey,
              environment.sceneRegistry.visibleSessionKeys.contains(visibleKey) else {
            return
        }
        acknowledgeSessionViewed(key: visibleKey)
    }

    func publishVisibleSession() {
        guard !isDisconnected else { return }
        let visibleKey = effectiveVisibleSessionKey
        environment.sceneRegistry.updateVisibleSession(
            scene: id,
            sessionKey: visibleKey,
            isMainWindow: isMainWindow
        )
        guard !isApplyingSelectionBatch else { return }
        let visible = environment.sceneRegistry.visibleSessionKeys
        if let key = visibleKey {
            // Background windows must not steal `activeChatJid` from foreground windows.
            if visible.contains(key) {
                accountSession?.selectTransportChat(key)
            }
        } else if let active = accountSession?.transportChatJid, !visible.contains(active) {
            accountSession?.selectTransportChat(visible.first)
        }
    }
}
