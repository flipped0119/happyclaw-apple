import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession

@MainActor
extension SceneSession {
    // MARK: - Session Selection & Initial Seeding

    /// Synchronous half of a session switch scoped strictly to this window: updates this scene's
    /// selection, restores per-session draft/attachments/quote without clobbering sibling scenes,
    /// publishes the visible session key to `SceneRegistry`, and triggers SWR cache hydration.
    @discardableResult
    public func applySessionSelection(
        workspaceJid: String,
        sessionId: String,
        switchToChat: Bool
    ) -> String {
        applySessionSelection(
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            switchToChat: switchToChat,
            persistDefaults: true,
            isProvisionalSeed: false
        )
    }

    @discardableResult
    private func applySessionSelection(
        workspaceJid: String,
        sessionId: String,
        switchToChat: Bool,
        persistDefaults: Bool,
        isProvisionalSeed: Bool
    ) -> String {
        let backing = store
        voiceDictation.cancel()
        backing.tracePrefetchTask?.cancel()
        backing.tracePrefetchTask = nil
        hasProvisionalCacheSeed = isProvisionalSeed

        selectedWorkspaceJid = workspaceJid
        selectedSessionId = sessionId
        expandedWorkspaces.insert(workspaceJid)
        if persistDefaults, backing.persistsSessionState {
            // Persisted as account-scoped "most recently active window" (last-writer-wins) state:
            // across multiple open windows, the latest selection updates the default restored on
            // the next launch or newly opened window rather than storing per-SceneID defaults.
            persistSelectionDefaults(workspaceJid: workspaceJid, sessionId: sessionId, backing: backing)
        }
        backing.chatError = nil
        if switchToChat {
            openChatDetail()
        }

        let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        let viewedAt = environment.now()
        backing.sharedData.systemUnreadCompletedAt.removeValue(forKey: key)
        if backing.sharedData.systemRunFailures[key] == true {
            backing.sharedData.systemAcknowledgedFailureAt[key] = viewedAt
        }

        isSwitchingSessionDraft = true
        composerText = backing.draftsBySessionKey[backing.draftKey(key)]?.text ?? ""
        let pending = backing.pendingDraft(for: key)
        if attachmentsBySessionKey[key] == nil, let pending, pending.originWindow == nil {
            if !pending.attachments.isEmpty {
                attachmentsBySessionKey[key] = pending.attachments
            }
            if replyingToMessageBySessionKey[key] == nil {
                replyingToMessageBySessionKey[key] = pending.quotedReply
            }
        }
        composerAttachments = attachmentsBySessionKey[key] ?? []
        composerFollowUpMode = pending?.mode ?? .queue
        isSwitchingSessionDraft = false

        backing.scheduleHydrateCachedMessages(for: key)
        if !isProvisionalSeed, backing.apiClient != nil, backing.messagesBySessionKey[key] == nil {
            backing.loadingMessageKeys.insert(key)
        }
        requestContentPlacement()
        return key
    }

    func persistSelectionDefaults(
        workspaceJid: String,
        sessionId: String?,
        backing: AppStore
    ) {
        guard backing.persistsSessionState else { return }
        backing.userDefaults.set(
            Array(expandedWorkspaces),
            forKey: backing.scopedDefaultsKey(AppStore.expandedWorkspacesDefaultsKey)
        )
        backing.userDefaults.set(
            workspaceJid,
            forKey: backing.scopedDefaultsKey(AppStore.lastWorkspaceDefaultsKey)
        )
        if let sessionId {
            backing.userDefaults.set(
                sessionId,
                forKey: backing.scopedDefaultsKey(AppStore.lastSessionDefaultsKey)
            )
            let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
            backing.activeEventRouter.enqueueLastSelectedSessionKeyCommit(key)
        } else {
            backing.userDefaults.removeObject(
                forKey: backing.scopedDefaultsKey(AppStore.lastSessionDefaultsKey)
            )
            backing.activeEventRouter.enqueueLastSelectedSessionKeyCommit(nil)
        }
    }

    var hasNonWhitespaceComposerDraft: Bool {
        composerText.contains { !$0.isWhitespace }
    }

    func clearSelectedSessionComposerState() {
        isSwitchingSessionDraft = true
        composerText = ""
        composerAttachments = []
        composerFollowUpMode = .queue
        isSwitchingSessionDraft = false
    }

    /// Selects a session inside this window without mutating sibling `SceneSession` instances.
    public func selectSession(
        workspaceJid: String,
        sessionId: String,
        switchToChat: Bool = false,
        loadContent: Bool = true
    ) async {
        let key = applySessionSelection(
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            switchToChat: switchToChat
        )
        guard loadContent, let session = accountSession, !session.isClosed else { return }
        await session.store.loadSessionContent(
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            key: key
        )
    }

    /// Compact-width tap entry: sets selection & cached draft synchronously before NavigationStack
    /// pushes the chat view, then loads network content asynchronously.
    public func beginSelectingSession(workspaceJid: String, sessionId: String) {
        guard selectedWorkspaceJid != workspaceJid || selectedSessionId != sessionId else { return }
        let key = applySessionSelection(
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            switchToChat: false
        )
        guard let session = accountSession, !session.isClosed else { return }
        let backing = session.store
        session.taskScope.spawn { [weak backing] in
            await backing?.loadSessionContent(workspaceJid: workspaceJid, sessionId: sessionId, key: key)
        }
    }

    /// Synchronously seeds or reconciles this window's workspace/session selection when data is
    /// already available in memory or SWR disk cache, spawning any needed content load in the
    /// account task scope. Ensures Frame 1 of cold launch, post-login refresh, and background scene
    /// rebuild mounts the active conversation directly without flashing an unseeded empty shell.
    public func seedSelectionSynchronouslyIfPossible() {
        guard let loadTarget = applySeedSelectionIfReady(respectPendingSystemRoute: true),
              let session = accountSession,
              !session.isClosed else { return }
        let backing = session.store
        session.taskScope.spawn { [weak backing] in
            guard let backing else { return }
            await Self.performSeedContentLoad(loadTarget, on: backing)
        }
    }

    /// Seeds an initial workspace/session for this window if nothing is selected yet, or reconciles
    /// a provisional SWR cache seed once live workspace hydration completes.
    public func seedSelectionIfNeeded(respectPendingSystemRoute: Bool = false) async {
        guard let loadTarget = applySeedSelectionIfReady(respectPendingSystemRoute: respectPendingSystemRoute),
              let session = accountSession,
              !session.isClosed else { return }
        await Self.performSeedContentLoad(loadTarget, on: session.store)
    }

    private static func performSeedContentLoad(_ target: SeedContentLoadTarget, on store: AppStore) async {
        if let sessionId = target.sessionId {
            await store.loadSessionContent(
                workspaceJid: target.workspaceJid,
                sessionId: sessionId,
                key: target.key
            )
        } else {
            await store.loadActiveModelSelection(
                force: false,
                workspaceJid: target.workspaceJid,
                sessionId: nil
            )
        }
    }

    static func preferredPriorityWorkspaceJid(
        store: AppStore,
        workspaces: [WorkspaceGroup],
        savedWs: String?
    ) -> String? {
        let valid: (String?) -> String? = { candidate in
            guard let candidate, workspaces.contains(where: { $0.jid == candidate }) else { return nil }
            return candidate
        }
        if let appEnvironment = store.appEnvironment,
           let accountSessionID = store.accountSession?.id {
            let boundScenes = appEnvironment.liveSceneSessions.filter {
                $0.accountSession?.id == accountSessionID && !$0.hasProvisionalCacheSeed
            }
            if let mainWs = boundScenes.first(where: { $0.isMainWindow && valid($0.selectedWorkspaceJid) != nil })?.selectedWorkspaceJid {
                return mainWs
            }
            if let sceneWs = boundScenes.compactMap({ valid($0.selectedWorkspaceJid) }).first {
                return sceneWs
            }
            return valid(savedWs) ?? valid(store.selectedWorkspaceJid) ?? workspaces.first?.jid
        }
        return valid(store.selectedWorkspaceJid) ?? valid(savedWs) ?? workspaces.first?.jid
    }

    static func reconcileSelectionAfterWorkspacesRefresh(
        store: AppStore,
        priorityJid: String?,
        savedWs: String?,
        loadedWorkspaceJids: Set<String>,
        hydratedSessionKeys: inout Set<String>
    ) async -> Bool {
        if let appEnvironment = store.appEnvironment {
            return await reconcileAfterWorkspacesRefresh(
                store: store,
                appEnvironment: appEnvironment,
                loadedWorkspaceJids: loadedWorkspaceJids,
                hydratedSessionKeys: &hydratedSessionKeys
            )
        }
        return await reconcileStandaloneStoreAfterWorkspacesRefresh(
            store: store,
            priorityJid: priorityJid,
            savedWs: savedWs
        )
    }

    private static func reconcileStandaloneStoreAfterWorkspacesRefresh(
        store: AppStore,
        priorityJid: String?,
        savedWs: String?
    ) async -> Bool {
        let scope = store.taskScope
        let list = store.workspaces
        let savedSession = store.userDefaults.string(forKey: store.scopedDefaultsKey(AppStore.lastSessionDefaultsKey))
        if store.selectedWorkspaceJid == nil {
            if let savedWs, let savedSession, list.contains(where: { $0.jid == savedWs }) {
                await store.ensureSessionLoaded(workspaceJid: savedWs, sessionId: savedSession)
                guard scope.isActive else { return false }
            }
            if let savedWs,
               list.contains(where: { $0.jid == savedWs }),
               let savedSession,
               store.sessionsByWorkspace[savedWs]?.contains(where: { $0.id == savedSession }) == true {
                await store.selectSession(workspaceJid: savedWs, sessionId: savedSession)
                guard scope.isActive else { return false }
            } else if let targetWs = priorityJid ?? list.first?.jid {
                store.selectedWorkspaceJid = targetWs
                if let firstSession = store.sessionsByWorkspace[targetWs]?.first {
                    await store.selectSession(workspaceJid: targetWs, sessionId: firstSession.id)
                    guard scope.isActive else { return false }
                } else {
                    store.selectedSessionId = nil
                    await store.loadActiveModelSelection(force: false)
                    guard scope.isActive else { return false }
                }
            }
        } else if let activeWs = store.selectedWorkspaceJid {
            let resolvedWs = list.contains(where: { $0.jid == activeWs }) ? activeWs : (list.first?.jid ?? activeWs)
            store.selectedWorkspaceJid = resolvedWs
            let candidateSid = store.selectedSessionId ?? (savedWs == resolvedWs ? savedSession : nil)
            if let candidateSid {
                await store.ensureSessionLoaded(workspaceJid: resolvedWs, sessionId: candidateSid)
                guard scope.isActive else { return false }
            }
            if let candidateSid,
               store.sessionsByWorkspace[resolvedWs]?.contains(where: { $0.id == candidateSid }) == true {
                await store.selectSession(workspaceJid: resolvedWs, sessionId: candidateSid)
                guard scope.isActive else { return false }
            } else if let firstSession = store.sessionsByWorkspace[resolvedWs]?.first {
                await store.selectSession(workspaceJid: resolvedWs, sessionId: firstSession.id)
                guard scope.isActive else { return false }
            } else {
                store.selectedSessionId = nil
                await store.loadActiveModelSelection(force: false)
                guard scope.isActive else { return false }
            }
        }
        return true
    }

    static func reconcileAfterWorkspacesRefresh(
        store: AppStore,
        appEnvironment: AppEnvironment,
        loadedWorkspaceJids: Set<String>,
        hydratedSessionKeys: inout Set<String>
    ) async -> Bool {
        let scope = store.taskScope
        guard scope.isActive else { return false }
        let accountSessionID = store.accountSession?.id
        let initialList = store.workspaces
        let initialScenes = appEnvironment.liveSceneSessions.filter {
            accountSessionID != nil && $0.accountSession?.id == accountSessionID
        }
        let initialSavedWs = store.persistsSessionState
            ? store.userDefaults.string(forKey: store.scopedDefaultsKey(AppStore.lastWorkspaceDefaultsKey))
            : nil
        let initialSavedSid = store.persistsSessionState
            ? store.userDefaults.string(forKey: store.scopedDefaultsKey(AppStore.lastSessionDefaultsKey))
            : nil

        // Phase 0: Backfill pagination pages for saved or active sessions that reside beyond page 1.
        var targetsToEnsure: [(ws: String, sid: String)] = []
        let needsSavedTarget = initialScenes.isEmpty || initialScenes.contains {
            $0.selectedWorkspaceJid == nil || $0.hasProvisionalCacheSeed
        }
        if needsSavedTarget,
           let initialSavedWs,
           let initialSavedSid,
           loadedWorkspaceJids.contains(initialSavedWs),
           initialList.contains(where: { $0.jid == initialSavedWs }) {
            targetsToEnsure.append((initialSavedWs, initialSavedSid))
        }
        for scene in initialScenes where !scene.hasProvisionalCacheSeed {
            if let ws = scene.selectedWorkspaceJid,
               let sid = scene.selectedSessionId,
               loadedWorkspaceJids.contains(ws),
               initialList.contains(where: { $0.jid == ws }),
               !targetsToEnsure.contains(where: { $0.ws == ws && $0.sid == sid }) {
                targetsToEnsure.append((ws, sid))
            }
        }
        for target in targetsToEnsure {
            await store.ensureSessionLoaded(workspaceJid: target.ws, sessionId: target.sid)
            guard scope.isActive else { return false }
        }

        // Phase 1: Re-read live scenes and persisted defaults after suspension points, then apply all
        // window selection transitions synchronously on `@MainActor` with zero `await` inside the loop.
        let list = store.workspaces
        let scenes = appEnvironment.liveSceneSessions.filter {
            accountSessionID != nil && $0.accountSession?.id == accountSessionID
        }
        let savedWs = store.persistsSessionState
            ? store.userDefaults.string(forKey: store.scopedDefaultsKey(AppStore.lastWorkspaceDefaultsKey))
            : nil

        let allWorkspacesLoaded = list.allSatisfy { loadedWorkspaceJids.contains($0.jid) }
        let savedWorkspaceLoaded = savedWs.map { loadedWorkspaceJids.contains($0) } ?? allWorkspacesLoaded
        if store.currentUser != nil, allWorkspacesLoaded || savedWorkspaceLoaded {
            store.needsLiveBootstrapAfterCacheHydration = false
        }

        let alreadyHydratedKeys = hydratedSessionKeys
        var loadsByKey: [String: PendingSceneContentLoad] = [:]
        var orderedLoadKeys: [String] = []
        func enqueueLoad(for scene: SceneSession, target: SeedContentLoadTarget) {
            guard !alreadyHydratedKeys.contains(target.key) else { return }
            if var existing = loadsByKey[target.key] {
                existing.sceneInstanceIDs.insert(scene.instanceID)
                loadsByKey[target.key] = existing
            } else {
                loadsByKey[target.key] = PendingSceneContentLoad(
                    target: target,
                    sceneInstanceIDs: [scene.instanceID]
                )
                orderedLoadKeys.append(target.key)
            }
        }

        func enqueueWorkspaceModelLoadIfIdle(for scene: SceneSession, workspaceJid: String) {
            guard store.resume.resyncTask == nil else { return }
            enqueueLoad(
                for: scene,
                target: SeedContentLoadTarget(
                    workspaceJid: workspaceJid,
                    sessionId: nil,
                    key: "workspace-models:\(workspaceJid)"
                )
            )
        }

        for scene in scenes {
            if list.isEmpty {
                scene.hasProvisionalCacheSeed = false
                scene.selectedWorkspaceJid = nil
                scene.selectedSessionId = nil
                scene.clearSelectedSessionComposerState()
                continue
            }
            let canUpgradeEmpty = scene.selectedWorkspaceJid != nil
                && scene.selectedSessionId == nil
                && scene.newSessionWorkspaceJid == nil
                && !scene.hasNonWhitespaceComposerDraft
                && scene.composerAttachments.isEmpty
            if scene.selectedWorkspaceJid == nil || scene.hasProvisionalCacheSeed || canUpgradeEmpty {
                // Resolve `candidateWs` with the exact priority order used by `resolveSeedSelection`
                // (`sceneSelected -> saved -> storeSelected -> first`, ignoring `sceneSelected` on
                // provisional cache-seed upgrades) so we never seed before that workspace's page 1 loads.
                let candidateWs = preferredSeedWorkspaceJid(
                    workspaceJids: list.map(\.jid),
                    isProvisionalReconcile: scene.hasProvisionalCacheSeed,
                    sceneSelectedWorkspaceJid: scene.selectedWorkspaceJid,
                    savedWorkspaceJid: savedWs,
                    storeSelectedWorkspaceJid: store.selectedWorkspaceJid
                )
                guard let candidateWs, loadedWorkspaceJids.contains(candidateWs) else { continue }
                if let target = scene.applySeedSelectionIfReady(respectPendingSystemRoute: true) {
                    enqueueLoad(for: scene, target: target)
                } else if store.resume.resyncTask == nil,
                          let ws = scene.selectedWorkspaceJid,
                          loadedWorkspaceJids.contains(ws) {
                    if let sid = scene.selectedSessionId {
                        let key = SessionAddress.runtimeJid(workspaceJid: ws, sessionId: sid)
                        enqueueLoad(for: scene, target: SeedContentLoadTarget(workspaceJid: ws, sessionId: sid, key: key))
                    } else {
                        enqueueWorkspaceModelLoadIfIdle(for: scene, workspaceJid: ws)
                    }
                }
                continue
            }

            guard let currentWs = scene.selectedWorkspaceJid else { continue }
            if list.contains(where: { $0.jid == currentWs }) {
                guard loadedWorkspaceJids.contains(currentWs) else { continue }
                if let currentSid = scene.selectedSessionId {
                    if store.sessionsByWorkspace[currentWs]?.contains(where: { $0.id == currentSid }) == true {
                        // Refresh active session messages, modelSelection, followUps, and contextUsage on
                        // explicit workspace refresh unless SyncCoordinator's foreground resync already owns it.
                        if store.resume.resyncTask == nil {
                            let key = SessionAddress.runtimeJid(workspaceJid: currentWs, sessionId: currentSid)
                            enqueueLoad(
                                for: scene,
                                target: SeedContentLoadTarget(workspaceJid: currentWs, sessionId: currentSid, key: key)
                            )
                        }
                    } else if let nextSession = store.sessionsByWorkspace[currentWs]?.first {
                        let key = scene.applySessionSelection(
                            workspaceJid: currentWs,
                            sessionId: nextSession.id,
                            switchToChat: false
                        )
                        enqueueLoad(
                            for: scene,
                            target: SeedContentLoadTarget(workspaceJid: currentWs, sessionId: nextSession.id, key: key)
                        )
                    } else {
                        scene.selectedSessionId = nil
                        scene.clearSelectedSessionComposerState()
                        // Multi-window guard: only clear the persisted session default when account-level
                        // UserDefaults still pointed to this window's now-empty workspace, avoiding clobbering
                        // a newer default written by a sibling window in another valid workspace.
                        if store.persistsSessionState,
                           store.userDefaults.string(forKey: store.scopedDefaultsKey(AppStore.lastWorkspaceDefaultsKey)) == currentWs {
                            scene.persistSelectionDefaults(workspaceJid: currentWs, sessionId: nil, backing: store)
                        }
                        enqueueWorkspaceModelLoadIfIdle(for: scene, workspaceJid: currentWs)
                    }
                } else {
                    enqueueWorkspaceModelLoadIfIdle(for: scene, workspaceJid: currentWs)
                }
            } else if let fallbackWs = list.first?.jid, loadedWorkspaceJids.contains(fallbackWs) {
                if let nextSession = store.sessionsByWorkspace[fallbackWs]?.first {
                    let key = scene.applySessionSelection(
                        workspaceJid: fallbackWs,
                        sessionId: nextSession.id,
                        switchToChat: false
                    )
                    enqueueLoad(
                        for: scene,
                        target: SeedContentLoadTarget(workspaceJid: fallbackWs, sessionId: nextSession.id, key: key)
                    )
                } else {
                    scene.selectedWorkspaceJid = fallbackWs
                    scene.selectedSessionId = nil
                    scene.clearSelectedSessionComposerState()
                    scene.expandedWorkspaces.insert(fallbackWs)
                    // Multi-window guard: only rewrite account-level UserDefaults when it still pointed to
                    // this window's removed workspace (`currentWs`), preserving sibling windows' defaults.
                    if store.persistsSessionState,
                       store.userDefaults.string(forKey: store.scopedDefaultsKey(AppStore.lastWorkspaceDefaultsKey)) == currentWs {
                        scene.persistSelectionDefaults(workspaceJid: fallbackWs, sessionId: nil, backing: store)
                    }
                    enqueueWorkspaceModelLoadIfIdle(for: scene, workspaceJid: fallbackWs)
                }
            }
        }

        // Phase 2: Hydrate session content concurrently for scenes still pinned to their target session.
        let pendingLoads = orderedLoadKeys.compactMap { loadsByKey[$0] }
        for item in pendingLoads {
            hydratedSessionKeys.insert(item.target.key)
        }
        if !pendingLoads.isEmpty {
            await withTaskGroup(of: Void.self) { group in
                for item in pendingLoads {
                    group.addTask {
                        await loadReconciledSceneContent(
                            item,
                            accountSessionID: accountSessionID,
                            appEnvironment: appEnvironment,
                            store: store
                        )
                    }
                }
            }
        }
        return scope.isActive
    }

    private static func loadReconciledSceneContent(
        _ item: PendingSceneContentLoad,
        accountSessionID: AccountSessionID?,
        appEnvironment: AppEnvironment,
        store: AppStore
    ) async {
        guard store.taskScope.isActive else { return }
        let stillSelectedInLiveScene = appEnvironment.liveSceneSessions.contains { candidate in
            item.sceneInstanceIDs.contains(candidate.instanceID)
                && candidate.accountSession?.id == accountSessionID
                && candidate.selectedWorkspaceJid == item.target.workspaceJid
                && candidate.selectedSessionId == item.target.sessionId
        }
        guard stillSelectedInLiveScene else { return }
        await performSeedContentLoad(item.target, on: store)
    }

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
        var hasComposerDraftText: Bool
        var hasComposerAttachments: Bool
        var selectedTab: AppTab
        var chatInboxPresented: Bool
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
        guard inputs.isConnected, !inputs.workspaceJids.isEmpty, !inputs.hasBlockingPendingSystemRoute else {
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
            || (isProvisionalReconcile && inputs.selectedTab == .chat && !inputs.chatInboxPresented)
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

    private struct SeedContentLoadTarget: Sendable {
        let workspaceJid: String
        let sessionId: String?
        let key: String
    }

    private struct PendingSceneContentLoad: Sendable {
        let target: SeedContentLoadTarget
        var sceneInstanceIDs: Set<UUID>
    }

    private func applySeedSelectionIfReady(respectPendingSystemRoute: Bool) -> SeedContentLoadTarget? {
        guard let session = accountSession, !session.isClosed else { return nil }
        let backing = session.store
        guard case .connected = backing.connectionState, !backing.workspaces.isEmpty else {
            return nil
        }
        let isAwaitingInitialLiveWorkspaces = backing.needsLiveBootstrapAfterCacheHydration
            && (backing.currentUser == nil || backing.isLoadingSessions || backing.pendingLiveBootstrapTask != nil)
        let isProvisionalReconcile = hasProvisionalCacheSeed && !isAwaitingInitialLiveWorkspaces
        let hasComposerDraft = hasNonWhitespaceComposerDraft
        let canUpgradeZeroSessionSelection = selectedWorkspaceJid != nil
            && selectedSessionId == nil
            && newSessionWorkspaceJid == nil
            && !hasComposerDraft
            && composerAttachments.isEmpty
        // Fast-path exit before allocating collection snapshots when this window is already seeded.
        guard selectedWorkspaceJid == nil || isProvisionalReconcile || canUpgradeZeroSessionSelection else {
            return nil
        }
        let hasBlockingRoute = respectPendingSystemRoute
            && isMainWindow
            && !AppLockCoordinator.shared.isLocked
            && environment.sceneRegistry.pendingRoute(
                for: session.id,
                allowSignedOutRoute: !session.isEphemeral
            ) != nil
        guard !hasBlockingRoute else { return nil }

        let savedWs = backing.persistsSessionState
            ? backing.userDefaults.string(forKey: backing.scopedDefaultsKey(AppStore.lastWorkspaceDefaultsKey)) : nil
        let savedSid = backing.persistsSessionState
            ? backing.userDefaults.string(forKey: backing.scopedDefaultsKey(AppStore.lastSessionDefaultsKey)) : nil

        // Probe only candidate workspaces and runtimeJid keys instead of snapshotting every loaded session.
        let candidateWorkspaces = Set([selectedWorkspaceJid, savedWs, backing.selectedWorkspaceJid, backing.workspaces.first?.jid].compactMap { $0 })
        var sessionIdsByWorkspace: [String: [String]] = [:]
        var candidateKeys = Set<String>()
        for ws in candidateWorkspaces {
            let ids = backing.sessionsByWorkspace[ws]?.map(\.id) ?? []
            if !ids.isEmpty { sessionIdsByWorkspace[ws] = ids }
            for sid in [selectedSessionId, savedSid, backing.selectedSessionId, ids.first].compactMap({ $0 }) {
                candidateKeys.insert(SessionAddress.runtimeJid(workspaceJid: ws, sessionId: sid))
            }
        }
        let populatedCandidateKeys = candidateKeys.filter { backing.messagesBySessionKey[$0] != nil }
        let placeholderCandidateKeys = candidateKeys.filter { !(backing.cachePlaceholderIdsBySessionKey[$0]?.isEmpty ?? true) }

        let inputs = SeedSelectionInputs(
            isConnected: true, workspaceJids: backing.workspaces.map(\.jid),
            sessionIdsByWorkspace: sessionIdsByWorkspace, hasBlockingPendingSystemRoute: false,
            needsLiveBootstrapAfterCacheHydration: backing.needsLiveBootstrapAfterCacheHydration,
            hasAuthenticatedUser: backing.currentUser != nil, isLoadingSessions: backing.isLoadingSessions,
            hasPendingLiveBootstrapTask: backing.pendingLiveBootstrapTask != nil,
            storeSelectedWorkspaceJid: backing.selectedWorkspaceJid, storeSelectedSessionId: backing.selectedSessionId,
            pendingOpenChatDetail: backing.pendingOpenChatDetail, populatedMessageSessionKeys: populatedCandidateKeys,
            nonEmptyPlaceholderSessionKeys: placeholderCandidateKeys, persistsSessionState: backing.persistsSessionState,
            savedWorkspaceJid: savedWs, savedSessionId: savedSid,
            sceneSelectedWorkspaceJid: selectedWorkspaceJid, sceneSelectedSessionId: selectedSessionId,
            sceneExpandedWorkspaces: expandedWorkspaces, hasProvisionalCacheSeed: hasProvisionalCacheSeed,
            hasActiveNewSessionSheet: newSessionWorkspaceJid != nil, hasComposerDraftText: hasComposerDraft,
            hasComposerAttachments: !composerAttachments.isEmpty, selectedTab: selectedTab,
            chatInboxPresented: chatInboxPresented
        )

        switch Self.resolveSeedSelection(inputs) {
        case .noOp:
            return nil
        case let .seedEmptyWorkspace(workspaceJid, isProvisional, persistDefaults):
            selectedWorkspaceJid = workspaceJid
            expandedWorkspaces.insert(workspaceJid)
            hasProvisionalCacheSeed = isProvisional
            if persistDefaults { persistSelectionDefaults(workspaceJid: workspaceJid, sessionId: nil, backing: backing) }
            let needsWorkspaceModels = !isProvisional && backing.modelOptionsByWorkspace[workspaceJid] == nil
            return needsWorkspaceModels ? SeedContentLoadTarget(workspaceJid: workspaceJid, sessionId: nil, key: "workspace-models:\(workspaceJid)") : nil
        case let .finalizeMatchingProvisionalSeed(workspaceJid, sessionId, key, persistDefaults, loadContent):
            hasProvisionalCacheSeed = false
            if persistDefaults { persistSelectionDefaults(workspaceJid: workspaceJid, sessionId: sessionId, backing: backing) }
            return loadContent ? SeedContentLoadTarget(workspaceJid: workspaceJid, sessionId: sessionId, key: key) : nil
        case let .selectSession(workspaceJid, sessionId, key, switchToChat, persistDefaults, isProvisional, loadContent):
            _ = applySessionSelection(
                workspaceJid: workspaceJid, sessionId: sessionId,
                switchToChat: switchToChat, persistDefaults: persistDefaults, isProvisionalSeed: isProvisional
            )
            return loadContent ? SeedContentLoadTarget(workspaceJid: workspaceJid, sessionId: sessionId, key: key) : nil
        }
    }
}
