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
    public static let humanInteractionDefaultsKeyPrefix = "happyclaw.human_interaction_ts.v1"

    @MainActor
    @Observable
    final class HumanInteractionRevisionBox {
        var value: UInt64 = 0
    }

    struct HumanInteractionCacheKey: Hashable {
        let defaultsID: ObjectIdentifier
        let accountId: String
    }

    private struct ObservedPersistentAccount: Equatable {
        let accountId: String
        let defaultsID: ObjectIdentifier
        let defaults: UserDefaults

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.accountId == rhs.accountId && lhs.defaultsID == rhs.defaultsID
        }
    }

    private var historiesByScope: [ScopeKey: HCSessionMRUHistory] = [:]
    public internal(set) var humanInteractionRevision: UInt64 = 0
    @ObservationIgnored var humanInteractionsByKey: [HumanInteractionCacheKey: HCHumanInteractionTimestamps] = [:]
    @ObservationIgnored var humanInteractionRevisionBoxes: [HumanInteractionCacheKey: HumanInteractionRevisionBox] = [:]
    @ObservationIgnored private var scopeAccessOrder: [ScopeKey] = []
    @ObservationIgnored private var lastAccountByScene: [String: String] = [:]
    @ObservationIgnored private var observedEnvironmentIDs: Set<ObjectIdentifier> = []
    @ObservationIgnored private var observationTasksByEnv: [ObjectIdentifier: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastAccountByEnv: [ObjectIdentifier: String] = [:]
    @ObservationIgnored private var lastPersistentAccountByEnv: [ObjectIdentifier: ObservedPersistentAccount] = [:]
    @ObservationIgnored private var lastScenesByEnv: [ObjectIdentifier: Set<SceneID>] = [:]
    @ObservationIgnored private let maxScopes: Int
    @ObservationIgnored private let maxEntriesPerScope: Int
    @ObservationIgnored let maxHumanInteractionEntries: Int
    @ObservationIgnored let userDefaults: UserDefaults
    @ObservationIgnored let isPersistent: Bool

    public init(
        maxScopes: Int = defaultMaxScopes,
        maxEntriesPerScope: Int = HCSessionMRUHistory.defaultMaxEntries,
        maxHumanInteractionEntries: Int = HCHumanInteractionTimestamps.defaultMaxEntries,
        userDefaults: UserDefaults = .standard,
        isPersistent: Bool = true
    ) {
        self.maxScopes = max(1, maxScopes)
        self.maxEntriesPerScope = max(1, maxEntriesPerScope)
        self.maxHumanInteractionEntries = max(1, maxHumanInteractionEntries)
        self.userDefaults = userDefaults
        self.isPersistent = isPersistent
    }

    public var scopeCount: Int { historiesByScope.count }
    var trackedSceneBindingCount: Int { lastAccountByScene.count }

    /// Schedules idempotent `@Observable` observation on `environment` (never mutating `@Observable`
    /// properties synchronously so it is safe to call from `Commands.body` or `View.onAppear`).
    /// Tracks every scene's selection across macOS/iPadOS/iOS, evicts histories immediately on
    /// `SceneSession.disconnect()`, and clears stale account histories on sign-out / account switch.
    public func ensureObserving(_ environment: AppEnvironment?) {
        guard let environment else { return }
        let envID = ObjectIdentifier(environment)
        guard observedEnvironmentIDs.insert(envID).inserted else { return }
        observationTasksByEnv[envID] = Task { @MainActor [weak self, weak environment] in
            guard let self else { return }
            self.observationTasksByEnv.removeValue(forKey: envID)
            guard let environment else {
                self.cleanupEnvironmentBookkeeping(envID: envID)
                return
            }
            self.observeEnvironment(environment, envID: envID)
        }
    }

    /// Synchronously attaches observation to `environment` and reconciles its current scenes/account.
    /// Safe outside SwiftUI `body` evaluation (for example in unit tests or imperative actions).
    public func attach(to environment: AppEnvironment) {
        let envID = ObjectIdentifier(environment)
        observationTasksByEnv.removeValue(forKey: envID)?.cancel()
        observedEnvironmentIDs.insert(envID)
        observeEnvironment(environment, envID: envID)
    }

    /// Reconciles MRU histories against `environment`'s current account session and `SceneRegistry`.
    public func sync(with environment: AppEnvironment) {
        let envID = ObjectIdentifier(environment)
        let currentSession = environment.currentSession
        let activeAccountId: String? = {
            guard let currentSession, !currentSession.isClosed else { return nil }
            return "acct:\(currentSession.id.rawValue.uuidString)"
        }()

        // Evict prior account's histories immediately upon sign-out or account switch,
        // even before the new account selects a session.
        if let previousAccountId = lastAccountByEnv[envID], previousAccountId != activeAccountId {
            clearAccount(previousAccountId)
        }
        if let activeAccountId {
            lastAccountByEnv[envID] = activeAccountId
        } else {
            lastAccountByEnv.removeValue(forKey: envID)
        }

        let activePersistentAccount: ObservedPersistentAccount? = {
            guard let currentSession, !currentSession.isClosed,
                  let key = Self.persistentAccountKey(for: currentSession.store, account: currentSession) else {
                return nil
            }
            let defaults = currentSession.store.userDefaults
            return ObservedPersistentAccount(accountId: key, defaultsID: ObjectIdentifier(defaults), defaults: defaults)
        }()
        if let previousPersistent = lastPersistentAccountByEnv[envID], previousPersistent != activePersistentAccount {
            clearHumanInteractions(
                forAccount: previousPersistent.accountId,
                removePersisted: activePersistentAccount == nil,
                userDefaults: previousPersistent.defaults
            )
        }
        if let activePersistentAccount {
            lastPersistentAccountByEnv[envID] = activePersistentAccount
        } else {
            lastPersistentAccountByEnv.removeValue(forKey: envID)
        }

        // Evict histories for any scenes unregistered by `SceneSession.disconnect()`.
        let registeredScenes = environment.sceneRegistry.scenes
        let currentSceneIDs = Set(registeredScenes.keys)
        if let previousSceneIDs = lastScenesByEnv[envID] {
            for disconnectedID in previousSceneIDs.subtracting(currentSceneIDs) {
                clearScene(disconnectedID.rawValue.uuidString)
            }
        }
        lastScenesByEnv[envID] = currentSceneIDs

        // Record each live scene's visible session (covers macOS sidebar clicks, iOS taps,
        // deep links, push routes, and keyboard cycling uniformly without touching SceneSession).
        let liveByID = Dictionary(
            environment.liveSceneSessions.map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        for (sceneID, registration) in registeredScenes {
            let sceneAccountId: String? = {
                if let activeAccountId { return activeAccountId }
                if let scene = liveByID[sceneID] {
                    return Self.scopeKey(for: scene)?.accountId
                }
                return nil
            }()
            guard let sceneAccountId,
                  let visibleKey = registration.visibleSessionKey else { continue }
            let (wsJid, sid) = SessionAddress.split(visibleKey)
            guard let sid, !wsJid.isEmpty, !sid.isEmpty else { continue }
            record(
                workspaceJid: wsJid,
                sessionId: sid,
                accountId: sceneAccountId,
                sceneId: sceneID.rawValue.uuidString
            )
        }
    }

    private func observeEnvironment(_ environment: AppEnvironment, envID: ObjectIdentifier) {
        guard observedEnvironmentIDs.contains(envID) else { return }
        sync(with: environment)
        withObservationTracking {
            _ = environment.currentSession?.id
            _ = environment.currentSession?.isClosed
            _ = environment.signedOutSubtreeID
            _ = environment.sceneRegistry.scenes
        } onChange: { [weak self, weak environment] in
            Task { @MainActor [weak self, weak environment] in
                guard let self else { return }
                guard let environment else {
                    self.cleanupEnvironmentBookkeeping(envID: envID)
                    return
                }
                guard self.observedEnvironmentIDs.contains(envID) else { return }
                self.observeEnvironment(environment, envID: envID)
            }
        }
    }

    private func cleanupEnvironmentBookkeeping(envID: ObjectIdentifier) {
        observedEnvironmentIDs.remove(envID)
        observationTasksByEnv.removeValue(forKey: envID)?.cancel()
        if let accountId = lastAccountByEnv.removeValue(forKey: envID) {
            clearAccount(accountId)
        }
        if let persistent = lastPersistentAccountByEnv.removeValue(forKey: envID) {
            clearHumanInteractions(
                forAccount: persistent.accountId,
                removePersisted: false,
                userDefaults: persistent.defaults
            )
        }
        if let sceneIDs = lastScenesByEnv.removeValue(forKey: envID) {
            for sceneID in sceneIDs {
                clearScene(sceneID.rawValue.uuidString)
            }
        }
    }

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
        ensureObserving(scene.environment)
        guard let scope = Self.scopeKey(for: scene) else {
            clearScene(scene.id.rawValue.uuidString)
            return
        }
        guard let workspaceJid = scene.selectedWorkspaceJid,
              let sessionId = scene.selectedSessionId else {
            evictPreviousAccountIfRebound(scope, retainBinding: false)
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
        ensureObserving(scene.environment)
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
        guard !workspaceJid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            evictPreviousAccountIfRebound(scope, retainBinding: false)
            return
        }
        evictPreviousAccountIfRebound(scope, retainBinding: true)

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
        clearHumanInteractions(forAccount: accountId, removePersisted: true)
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
        for task in observationTasksByEnv.values {
            task.cancel()
        }
        observationTasksByEnv.removeAll()
        observedEnvironmentIDs.removeAll()
        lastAccountByEnv.removeAll()
        lastPersistentAccountByEnv.removeAll()
        lastScenesByEnv.removeAll()
        historiesByScope.removeAll()
        scopeAccessOrder.removeAll()
        lastAccountByScene.removeAll()
        if !humanInteractionsByKey.isEmpty {
            let affectedKeys = Array(humanInteractionsByKey.keys)
            humanInteractionsByKey.removeAll()
            for key in affectedKeys {
                humanInteractionRevisionBoxes[key]?.value &+= 1
            }
            humanInteractionRevision &+= 1
        }
        humanInteractionRevisionBoxes.removeAll()
    }

    private func currentReference(for scene: SceneSession) -> HCSessionReference? {
        guard let wsJid = scene.selectedWorkspaceJid,
              let sid = scene.selectedSessionId else { return nil }
        return HCSessionReference(workspaceJid: wsJid, sessionId: sid)
    }

    private func evictPreviousAccountIfRebound(_ scope: ScopeKey, retainBinding: Bool) {
        if let previousAccount = lastAccountByScene[scope.sceneId],
           previousAccount != scope.accountId {
            let staleScope = ScopeKey(accountId: previousAccount, sceneId: scope.sceneId)
            historiesByScope.removeValue(forKey: staleScope)
            scopeAccessOrder.removeAll { $0 == staleScope }
            if !retainBinding {
                lastAccountByScene.removeValue(forKey: scope.sceneId)
            }
        }
        if retainBinding {
            lastAccountByScene[scope.sceneId] = scope.accountId
        }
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

    /// Returns `true` only when BOTH the workspace still exists in `store.workspaces` AND the
    /// session still exists in `store.sessionsByWorkspace[workspaceJid]`. Rejects sessions whose
    /// workspace was removed even if a cached session bucket remains.
    @MainActor
    static func isValidSession(_ ref: HCSessionReference, in store: AppStore) -> Bool {
        store.workspaces.contains(where: { $0.jid == ref.workspaceJid })
            && store.sessionsByWorkspace[ref.workspaceJid]?.contains(where: { $0.id == ref.sessionId }) == true
    }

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
        excludeCurrentFromActive: Bool = false,
        additionalExcludedActiveRefs: Set<HCSessionReference> = []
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
                    let isExcluded = (excludeCurrentFromActive && isCurrent)
                        || additionalExcludedActiveRefs.contains(ref)
                    if !isExcluded {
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
