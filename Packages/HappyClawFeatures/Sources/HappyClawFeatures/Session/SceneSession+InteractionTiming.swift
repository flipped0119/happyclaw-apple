import Foundation

@MainActor
extension SceneSession {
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
