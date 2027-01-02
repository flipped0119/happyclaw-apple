import Foundation
import HappyClawKit
import HappyClawFeatureSupport

@MainActor
extension SceneSession {
    /// Returns `true` only when `message` is a user-sent message originating from THIS window's
    /// local outgoing draft (either still staged in `pendingOutgoing` with `originWindow == id.rawValue`,
    /// or already acknowledged by the server with `clientMessageId == lastSubmittedClientMessageId`).
    /// Prevents remote WebSocket messages from other devices, IM channels, or sibling windows from
    /// prematurely ending this window's `.messageSend` signpost interval.
    public func isLocalOutgoingTailMessage(_ message: ChatMessage?) -> Bool {
        guard let message, message.isEligibleForOutgoingEchoMatch else { return false }
        if store.pendingOutgoing[message.id]?.originWindow == id.rawValue {
            return true
        }
        if let submittedId = lastSubmittedClientMessageId,
           message.id == submittedId || message.clientMessageId == submittedId {
            return true
        }
        return false
    }

    /// User-initiated session switch entry point for split-view, quick-switcher, and macOS sidebars:
    /// begins a scene-scoped `.sessionOpen` signpost when transitioning to a different session,
    /// spawns `selectSession`, and cancels `.sessionOpen` if the switch is cancelled, closed, or
    /// superseded before landing on the target session.
    @discardableResult
    public func openSessionFromUserAction(
        workspaceJid: String,
        sessionId: String,
        switchToChat: Bool = false
    ) -> Task<Void, Never> {
        let scope = timingScope
        let didBeginTiming = HCInteractionTimingPolicy.shouldBeginSessionOpen(
            currentWorkspaceJid: selectedWorkspaceJid,
            currentSessionId: selectedSessionId,
            targetWorkspaceJid: workspaceJid,
            targetSessionId: sessionId
        )
        let timingToken: UInt64? = didBeginTiming
            ? HCInteractionTiming.begin(.sessionOpen, scope: scope)
            : nil
        HCSessionSwitchHistoryStore.shared.recordHumanInteraction(
            for: store,
            account: accountSession,
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            at: environment.now()
        )
        return Task {
            await selectSession(workspaceJid: workspaceJid, sessionId: sessionId, switchToChat: switchToChat)
            if let timingToken, !HCInteractionTimingPolicy.didEstablishTargetSession(
                isTaskCancelled: Task.isCancelled,
                isAccountClosed: accountSession?.isClosed ?? false,
                currentWorkspaceJid: selectedWorkspaceJid,
                currentSessionId: selectedSessionId,
                targetWorkspaceJid: workspaceJid,
                targetSessionId: sessionId
            ) {
                HCInteractionTiming.cancel(.sessionOpen, scope: scope, matchingToken: timingToken)
            }
        }
    }

    /// Compact-width NavigationStack tap entry point: begins a scene-scoped `.sessionOpen` signpost
    /// only when pushing a chat detail destination or switching sessions, synchronously selects the
    /// session via `beginSelectingSession`, and cancels `.sessionOpen` immediately if the account
    /// session is closed or selection failed to establish the target session.
    public func openCompactSessionFromUserAction(
        workspaceJid: String,
        sessionId: String,
        willPushNavigationDetail: Bool
    ) {
        let scope = timingScope
        let didBeginTiming = HCInteractionTimingPolicy.shouldBeginSessionOpen(
            currentWorkspaceJid: selectedWorkspaceJid,
            currentSessionId: selectedSessionId,
            targetWorkspaceJid: workspaceJid,
            targetSessionId: sessionId,
            pushesCompactNavigationDetail: willPushNavigationDetail
        )
        let timingToken: UInt64? = didBeginTiming
            ? HCInteractionTiming.begin(.sessionOpen, scope: scope)
            : nil
        HCSessionSwitchHistoryStore.shared.recordHumanInteraction(
            for: store,
            account: accountSession,
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            at: environment.now()
        )
        beginSelectingSession(workspaceJid: workspaceJid, sessionId: sessionId)
        if let timingToken, !HCInteractionTimingPolicy.didEstablishTargetSession(
            isTaskCancelled: false,
            isAccountClosed: accountSession?.isClosed ?? false,
            currentWorkspaceJid: selectedWorkspaceJid,
            currentSessionId: selectedSessionId,
            targetWorkspaceJid: workspaceJid,
            targetSessionId: sessionId
        ) {
            HCInteractionTiming.cancel(.sessionOpen, scope: scope, matchingToken: timingToken)
        }
    }
}
