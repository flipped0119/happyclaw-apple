import Foundation
import Observation
import HappyClawCore
import HappyClawKit
import HappyClawSession

/// Independent `@Observable` holder for per-account, per-scene session MRU switching history (FLP-500).
///
/// Kept completely outside `SceneSession` and `AppStore` to respect RFC-0001 boundaries while
/// automatically isolating history by `(accountId, sceneId)`, evicting stale entries when a scene
/// rebinds to a new account or signs out, and enforcing a hard scope cap.
@MainActor
@Observable
public final class HCSessionSwitchHistoryStore {
    public struct ScopeKey: Hashable, Sendable {
        public let accountId: String
        public let sceneId: String

        public init(accountId: String, sceneId: String) {
            self.accountId = accountId
            self.sceneId = sceneId
        }
    }

    public static let shared = HCSessionSwitchHistoryStore()
    public static let defaultMaxScopes = 16

    private var historiesByScope: [ScopeKey: HCSessionMRUHistory] = [:]
    @ObservationIgnored private var scopeAccessOrder: [ScopeKey] = []
    @ObservationIgnored private var lastAccountByScene: [String: String] = [:]
    @ObservationIgnored private let maxScopes: Int
    @ObservationIgnored private let maxEntriesPerScope: Int

    public init(
        maxScopes: Int = defaultMaxScopes,
        maxEntriesPerScope: Int = HCSessionMRUHistory.defaultMaxEntries
    ) {
        self.maxScopes = max(1, maxScopes)
        self.maxEntriesPerScope = max(1, maxEntriesPerScope)
    }

    public var scopeCount: Int { historiesByScope.count }

    /// Derives the isolation key for a live scene. Returns `nil` once the scene is disconnected
    /// or its bound `AccountSession` has been closed (sign-out / account switch).
    public static func scopeKey(for scene: SceneSession) -> ScopeKey? {
        guard !scene.isDisconnected else { return nil }
        if let account = scene.accountSession {
            guard !account.isClosed else { return nil }
            return ScopeKey(
                accountId: "acct:\(account.id.rawValue.uuidString)",
                sceneId: scene.id.rawValue.uuidString
            )
        }
        return ScopeKey(
            accountId: "store:\(UInt(bitPattern: ObjectIdentifier(scene.store)))",
            sceneId: scene.id.rawValue.uuidString
        )
    }

    public func recordActiveSession(for scene: SceneSession) {
        guard let scope = Self.scopeKey(for: scene) else {
            clearScene(scene.id.rawValue.uuidString)
            return
        }
        guard let workspaceJid = scene.selectedWorkspaceJid,
              let sessionId = scene.selectedSessionId else {
            evictPreviousAccountIfRebound(scope)
            return
        }
        record(
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            accountId: scope.accountId,
            sceneId: scope.sceneId
        )
    }

    /// Records both the departing active session (if not yet tracked) and the target session so
    /// even the very first switch on macOS or iPad immediately supports A ⇄ B round-trip toggling.
    public func recordTransition(
        in scene: SceneSession,
        toWorkspaceJid targetWorkspaceJid: String,
        sessionId targetSessionId: String
    ) {
        guard let scope = Self.scopeKey(for: scene) else {
            clearScene(scene.id.rawValue.uuidString)
            return
        }
        if let currentWs = scene.selectedWorkspaceJid,
           let currentSid = scene.selectedSessionId,
           (currentWs != targetWorkspaceJid || currentSid != targetSessionId) {
            record(
                workspaceJid: currentWs,
                sessionId: currentSid,
                accountId: scope.accountId,
                sceneId: scope.sceneId
            )
        }
        record(
            workspaceJid: targetWorkspaceJid,
            sessionId: targetSessionId,
            accountId: scope.accountId,
            sceneId: scope.sceneId
        )
    }

    public func record(
        workspaceJid: String,
        sessionId: String,
        accountId: String,
        sceneId: String
    ) {
        guard !accountId.isEmpty, !sceneId.isEmpty else { return }
        let scope = ScopeKey(accountId: accountId, sceneId: sceneId)
        evictPreviousAccountIfRebound(scope)
        guard !workspaceJid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }

        var history = historiesByScope[scope] ?? HCSessionMRUHistory(maxEntries: maxEntriesPerScope)
        let didChange = history.record(workspaceJid: workspaceJid, sessionId: sessionId)
        touchScope(scope)
        if didChange || historiesByScope[scope] == nil {
            historiesByScope[scope] = history
        }
        enforceScopeCap()
    }

    public func history(for scene: SceneSession) -> HCSessionMRUHistory {
        guard let scope = Self.scopeKey(for: scene) else {
            return HCSessionMRUHistory(maxEntries: maxEntriesPerScope)
        }
        return historiesByScope[scope] ?? HCSessionMRUHistory(maxEntries: maxEntriesPerScope)
    }

    public func history(accountId: String, sceneId: String) -> HCSessionMRUHistory {
        historiesByScope[ScopeKey(accountId: accountId, sceneId: sceneId)]
            ?? HCSessionMRUHistory(maxEntries: maxEntriesPerScope)
    }

    public func previousSession(
        for scene: SceneSession,
        isValid: ((HCSessionReference) -> Bool)? = nil
    ) -> HCSessionReference? {
        let current = currentReference(for: scene)
        return history(for: scene).previousSession(excludingCurrent: current, isValid: isValid)
    }

    public func recentSessions(
        for scene: SceneSession,
        limit: Int,
        isValid: ((HCSessionReference) -> Bool)? = nil
    ) -> [HCSessionReference] {
        let current = currentReference(for: scene)
        return history(for: scene).recentSessions(
            excludingCurrent: current,
            limit: limit,
            isValid: isValid
        )
    }

    public func clearAccount(_ accountId: String) {
        let removedKeys = historiesByScope.keys.filter { $0.accountId == accountId }
        guard !removedKeys.isEmpty else { return }
        for key in removedKeys {
            historiesByScope.removeValue(forKey: key)
            if lastAccountByScene[key.sceneId] == accountId {
                lastAccountByScene.removeValue(forKey: key.sceneId)
            }
        }
        let removedSet = Set(removedKeys)
        scopeAccessOrder.removeAll { removedSet.contains($0) }
    }

    public func clearScene(_ sceneId: String) {
        lastAccountByScene.removeValue(forKey: sceneId)
        let removedKeys = historiesByScope.keys.filter { $0.sceneId == sceneId }
        guard !removedKeys.isEmpty else { return }
        for key in removedKeys {
            historiesByScope.removeValue(forKey: key)
        }
        let removedSet = Set(removedKeys)
        scopeAccessOrder.removeAll { removedSet.contains($0) }
    }

    public func reset() {
        historiesByScope.removeAll()
        scopeAccessOrder.removeAll()
        lastAccountByScene.removeAll()
    }

    private func currentReference(for scene: SceneSession) -> HCSessionReference? {
        guard let wsJid = scene.selectedWorkspaceJid,
              let sid = scene.selectedSessionId else { return nil }
        return HCSessionReference(workspaceJid: wsJid, sessionId: sid)
    }

    private func evictPreviousAccountIfRebound(_ scope: ScopeKey) {
        if let previousAccount = lastAccountByScene[scope.sceneId],
           previousAccount != scope.accountId {
            let staleScope = ScopeKey(accountId: previousAccount, sceneId: scope.sceneId)
            historiesByScope.removeValue(forKey: staleScope)
            scopeAccessOrder.removeAll { $0 == staleScope }
        }
        lastAccountByScene[scope.sceneId] = scope.accountId
    }

    private func touchScope(_ scope: ScopeKey) {
        scopeAccessOrder.removeAll { $0 == scope }
        scopeAccessOrder.append(scope)
    }

    private func enforceScopeCap() {
        while scopeAccessOrder.count > maxScopes {
            let evicted = scopeAccessOrder.removeFirst()
            historiesByScope.removeValue(forKey: evicted)
            if lastAccountByScene[evicted.sceneId] == evicted.accountId {
                lastAccountByScene.removeValue(forKey: evicted.sceneId)
            }
        }
    }
}

/// Lightweight cross-workspace running & pending-attention signal snapshot for quick switching.
/// Reads only transition-level key sets (never per-token reducers) so navigation chrome and
/// switcher sheets never rebuild on every streamed delta.
struct HCSessionQuickSwitchSignals: Equatable, Sendable {
    let runningKeys: Set<String>
    let pendingKeys: Set<String>

    @MainActor
    static func collect(from store: AppStore) -> HCSessionQuickSwitchSignals {
        let shared = store.sharedData
        var pending = shared.waitingQuestionSessionKeys
        pending.formUnion(shared.workItemsStore.waitingAnswerKeys)
        pending.formUnion(shared.usageLimitWaits.keys)
        if let serverQuestions = shared.inboxQuestionsStore.serverQuestions, !serverQuestions.isEmpty {
            for (key, question) in serverQuestions {
                let messages = store.messagesBySessionKey[key] ?? []
                if !PendingInbox.isAnsweredLocally(turnId: question.turnId, messages: messages) {
                    pending.insert(key)
                }
            }
        }
        for item in shared.workItemsStore.needsMeItems where WorkItemPolicy.needsPerson(item) {
            guard let jid = item.workspaceJid else { continue }
            let workspaceSessions = store.sessionsByWorkspace[jid] ?? []
            if let sid = item.agentId, !sid.isEmpty,
               workspaceSessions.contains(where: { $0.id == sid }) {
                pending.insert(SessionAddress.runtimeJid(workspaceJid: jid, sessionId: sid))
            } else if let originSid = item.originAgentId, !originSid.isEmpty {
                pending.insert(SessionAddress.runtimeJid(workspaceJid: jid, sessionId: originSid))
            } else if let sid = item.agentId, !sid.isEmpty {
                pending.insert(SessionAddress.runtimeJid(workspaceJid: jid, sessionId: sid))
            }
        }

        var running: Set<String> = []
        for ws in store.workspaces {
            for sess in store.sessionsByWorkspace[ws.jid] ?? [] {
                let key = SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: sess.id)
                if store.isSessionRunning(workspaceJid: ws.jid, sessionId: sess.id)
                    || shared.stoppingSessionKeys.contains(key) {
                    running.insert(key)
                }
            }
        }
        return HCSessionQuickSwitchSignals(runningKeys: running, pendingKeys: pending)
    }
}

/// Pure policy driving the quick-switch-first sections ("运行中与待处理" + "最近切换") and
/// Return-key search jump target in `QuickWorkspaceSwitcherSheet` and `ChatTitleCapsule` (FLP-500).
enum QuickWorkspaceSwitcherQuickSectionsPolicy {
    static let maxActiveInSheet = 8
    static let maxRecentInSheet = 5

    enum ActiveStatus: Int, Equatable, Sendable {
        case pending = 0
        case running = 1
    }

    struct ActiveEntry: Identifiable, Equatable, Sendable {
        let workspace: WorkspaceGroup
        let session: SessionInfo
        let status: ActiveStatus
        let isCurrent: Bool
        let isPreviousSession: Bool

        var id: String { "active::\(workspace.jid)::\(session.id)" }
        var reference: HCSessionReference {
            HCSessionReference(workspaceJid: workspace.jid, sessionId: session.id)
        }
    }

    struct RecentEntry: Identifiable, Equatable, Sendable {
        let workspace: WorkspaceGroup
        let session: SessionInfo
        let isPreviousSession: Bool

        var id: String { "recent::\(workspace.jid)::\(session.id)" }
        var reference: HCSessionReference {
            HCSessionReference(workspaceJid: workspace.jid, sessionId: session.id)
        }
    }

    struct Sections: Equatable, Sendable {
        let activeEntries: [ActiveEntry]
        let recentEntries: [RecentEntry]
    }

    static func buildSections(
        workspaces: [WorkspaceGroup],
        sessionsByWorkspace: [String: [SessionInfo]],
        current: HCSessionReference?,
        mru: HCSessionMRUHistory,
        runningKeys: Set<String>,
        pendingKeys: Set<String>,
        activeLimit: Int = maxActiveInSheet,
        recentLimit: Int = maxRecentInSheet,
        excludeCurrentFromActive: Bool = false
    ) -> Sections {
        var sessionsByRef: [HCSessionReference: (WorkspaceGroup, SessionInfo)] = [:]
        var mruRankByRef: [HCSessionReference: Int] = [:]
        for (idx, ref) in mru.entries.enumerated() where mruRankByRef[ref] == nil {
            mruRankByRef[ref] = idx
        }

        struct RankedActive {
            let entry: ActiveEntry
            let mruRank: Int
            let orderIndex: Int
        }

        var activeCandidates: [RankedActive] = []
        var orderIndex = 0
        for ws in workspaces {
            for sess in sessionsByWorkspace[ws.jid] ?? [] {
                let ref = HCSessionReference(workspaceJid: ws.jid, sessionId: sess.id)
                sessionsByRef[ref] = (ws, sess)
            }
        }

        let previousRef = mru.previousSession(excludingCurrent: current) { sessionsByRef[$0] != nil }

        for ws in workspaces {
            for sess in sessionsByWorkspace[ws.jid] ?? [] {
                let ref = HCSessionReference(workspaceJid: ws.jid, sessionId: sess.id)
                let key = ref.runtimeKey
                let status: ActiveStatus?
                if pendingKeys.contains(key) {
                    status = .pending
                } else if runningKeys.contains(key) {
                    status = .running
                } else {
                    status = nil
                }
                if let status {
                    let isCurrent = (ref == current)
                    if !excludeCurrentFromActive || !isCurrent {
                        let entry = ActiveEntry(
                            workspace: ws,
                            session: sess,
                            status: status,
                            isCurrent: isCurrent,
                            isPreviousSession: ref == previousRef
                        )
                        activeCandidates.append(
                            RankedActive(
                                entry: entry,
                                mruRank: mruRankByRef[ref] ?? Int.max,
                                orderIndex: orderIndex
                            )
                        )
                    }
                }
                orderIndex += 1
            }
        }

        activeCandidates.sort { lhs, rhs in
            if lhs.entry.status.rawValue != rhs.entry.status.rawValue {
                return lhs.entry.status.rawValue < rhs.entry.status.rawValue
            }
            if lhs.entry.isCurrent != rhs.entry.isCurrent {
                return !lhs.entry.isCurrent && rhs.entry.isCurrent
            }
            if lhs.mruRank != rhs.mruRank {
                return lhs.mruRank < rhs.mruRank
            }
            return lhs.orderIndex < rhs.orderIndex
        }

        let clampedActiveLimit = max(0, activeLimit)
        let activeEntries = Array(activeCandidates.prefix(clampedActiveLimit).map(\.entry))
        let activeRefs = Set(activeEntries.map(\.reference))

        let clampedRecentLimit = max(0, recentLimit)
        var recentEntries: [RecentEntry] = []
        if clampedRecentLimit > 0 {
            recentEntries.reserveCapacity(clampedRecentLimit)
            for ref in mru.entries {
                guard ref != current, !activeRefs.contains(ref) else { continue }
                guard let (ws, sess) = sessionsByRef[ref] else { continue }
                recentEntries.append(
                    RecentEntry(
                        workspace: ws,
                        session: sess,
                        isPreviousSession: ref == previousRef
                    )
                )
                if recentEntries.count == clampedRecentLimit { break }
            }
        }

        return Sections(activeEntries: activeEntries, recentEntries: recentEntries)
    }

    /// Resolves the first switchable session row in search results for Return/Submit activation.
    static func firstSearchMatch(
        in rows: [QuickWorkspaceSwitcherLayoutPolicy.FlatRow]
    ) -> HCSessionReference? {
        for row in rows {
            if case let .session(ws, sess) = row {
                return HCSessionReference(workspaceJid: ws.jid, sessionId: sess.id)
            }
        }
        return nil
    }
}
