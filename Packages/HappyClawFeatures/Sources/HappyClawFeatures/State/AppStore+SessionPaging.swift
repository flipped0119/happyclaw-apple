import Foundation
import HappyClawCore
import HappyClawKit

@MainActor
extension AppStore {
    // MARK: - Session list server paging

    func resetSessionPaging() {
        SessionPagingCoordinator.resetSessionPaging(store: self)
    }

    func sessionRefreshTarget(in workspaceJid: String) -> Int {
        SessionPagingCoordinator.sessionRefreshTarget(store: self, in: workspaceJid)
    }

    @inline(never)
    nonisolated static func fetchSessionWindow(
        client: HappyClawAPIClient,
        workspaceJid: String,
        minimumCount: Int = SessionListPaging.pageSize, canContinue: (@Sendable () async -> Bool)? = nil
    ) async throws -> (sessions: [SessionInfo], state: SessionPageState?, isAuthoritative: Bool) {
        try await SessionPagingCoordinator.fetchSessionWindow(client: client, workspaceJid: workspaceJid, minimumCount: minimumCount, canContinue: canContinue)
    }

    @inline(never)
    nonisolated static func fetchSessionWindowResult(client: HappyClawAPIClient, workspaceJid: String, minimumCount: Int, agentStatusRevision: Int = 0, headSequence: Int? = nil, fetchToken: UUID? = nil, routerSessionMutationRevision: UInt64? = nil, canContinue: (@Sendable () async -> Bool)? = nil) async -> SessionWindowFetchResult {
        await SessionPagingCoordinator.fetchSessionWindowResult(client: client, workspaceJid: workspaceJid, minimumCount: minimumCount, agentStatusRevision: agentStatusRevision, headSequence: headSequence, fetchToken: fetchToken, routerSessionMutationRevision: routerSessionMutationRevision, canContinue: canContinue)
    }

    func applySessionWindow(workspaceJid: String, sessions: [SessionInfo], state: SessionPageState?, sinceAgentStatusRevision: Int? = nil) {
        SessionPagingCoordinator.applySessionWindow(store: self, workspaceJid: workspaceJid, sessions: sessions, state: state, sinceAgentStatusRevision: sinceAgentStatusRevision)
    }

    @discardableResult
    func applyRefreshedSessionHead(workspaceJid: String, head: [SessionInfo], state: SessionPageState?, sinceAgentStatusRevision: Int? = nil, headSequence: Int? = nil, isAuthoritative: Bool = true) -> Bool {
        SessionPagingCoordinator.applyRefreshedSessionHead(store: self, workspaceJid: workspaceJid, head: head, state: state, sinceAgentStatusRevision: sinceAgentStatusRevision, headSequence: headSequence, isAuthoritative: isAuthoritative)
    }

    public func hasMoreSessions(in workspaceJid: String) -> Bool {
        SessionPagingCoordinator.hasMoreSessions(store: self, in: workspaceJid)
    }

    public func unloadedSessionCount(in workspaceJid: String) -> Int {
        SessionPagingCoordinator.unloadedSessionCount(store: self, in: workspaceJid)
    }

    public func sessionTotal(in workspaceJid: String) -> Int {
        SessionPagingCoordinator.sessionTotal(store: self, in: workspaceJid)
    }

    @discardableResult
    public func loadMoreSessions(workspaceJid: String, userInitiated: Bool = true, reportsFailure: Bool = true) async -> SessionPageLoadOutcome {
        await SessionPagingCoordinator.loadMoreSessions(store: self, workspaceJid: workspaceJid, userInitiated: userInitiated, reportsFailure: reportsFailure)
    }

    public func loadAllSessionPages(workspaceJids: [String]? = nil) async {
        await SessionPagingCoordinator.loadAllSessionPages(store: self, workspaceJids: workspaceJids)
    }

    @discardableResult
    public func ensureSessionLoaded(workspaceJid: String, sessionId: String) async -> Bool {
        await SessionPagingCoordinator.ensureSessionLoaded(store: self, workspaceJid: workspaceJid, sessionId: sessionId)
    }

    func feedFrontierCut<Item>(_ items: [Item], session: (Item) -> SessionInfo, workspaceJids: [String]) -> (visible: [Item], frontierWorkspaceJid: String?, frontier: SessionInfo?) {
        SessionPagingCoordinator.feedFrontierCut(store: self, items, session: session, workspaceJids: workspaceJids)
    }
}
