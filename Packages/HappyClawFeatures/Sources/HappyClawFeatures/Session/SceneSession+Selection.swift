import Foundation
import HappyClawCore
import HappyClawDiagnostics
import HappyClawKit
import HappyClawSession
import HappyClawFeatureSupport

@MainActor
extension SceneSession {
    public var isLaunchSafeModeActive: Bool {
        launchSafeModeOverride ?? environment.launchGuard.isSafeMode
    }

    // MARK: - Session Selection & Initial Seeding

    /// Synchronous half of a session switch scoped strictly to this window: updates this scene's
    /// selection, restores per-session draft/attachments/quote without clobbering sibling scenes,
    /// publishes the visible session key to `SceneRegistry`, and triggers SWR cache hydration.
    @discardableResult
    public func applySessionSelection(
        workspaceJid: String,
        sessionId: String,
        switchToChat: Bool,
        markLoadingIfUncached: Bool = true
    ) -> String {
        applySessionSelection(
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            switchToChat: switchToChat,
            persistDefaults: true,
            isProvisionalSeed: false,
            markLoadingIfUncached: markLoadingIfUncached
        )
    }

    @discardableResult
    private func applySessionSelection(
        workspaceJid: String,
        sessionId: String,
        switchToChat: Bool,
        persistDefaults: Bool,
        isProvisionalSeed: Bool,
        markLoadingIfUncached: Bool = true
    ) -> String {
        let perf = HCPerf.begin(.sessionOpen)
        defer { HCPerf.end(perf) }
        HCPerf.mark("session.select", private: sessionId)
        let backing = store
        voiceDictation.cancel()
        let nextKey = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        stopSendGuard.activateSession(
            nextKey,
            isGenerating: backing.isSessionRunning(workspaceJid: workspaceJid, sessionId: sessionId)
        )
        backing.tracePrefetchTask?.cancel()
        backing.tracePrefetchTask = nil
        hasProvisionalCacheSeed = isProvisionalSeed
        // Images and large pastes created while no session was selected (cold start before the seed
        // lands, an empty workspace) live outside the per-session maps; carry them into the target
        // unless a submission is already in flight for them.
        let unkeyedAttachments = (activeSessionKey == nil && !isSubmittingDraft) ? composerAttachments : []
        let carriedPastedBlocks = (activeSessionKey == nil && !isSubmittingDraft) ? unkeyedPastedBlocks : []

        isApplyingSelectionBatch = true
        selectedWorkspaceJid = workspaceJid
        selectedSessionId = sessionId
        isApplyingSelectionBatch = false
        if !isDisconnected {
            environment.sceneRegistry.updateVisibleSession(scene: id, sessionKey: effectiveVisibleSessionKey, isMainWindow: isMainWindow)
        }
        if !chatDetailPath.isEmpty {
            chatDetailPath = []
        }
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
        if !isDisconnected, !isCompactConversationListRoot {
            let candidate = sessionId.isEmpty ? workspaceJid : key
            let visible = environment.sceneRegistry.visibleSessionKeys
            if visible.isEmpty || visible.contains(key) || (sessionId.isEmpty && visible.contains(workspaceJid)) {
                accountSession?.selectTransportChat(candidate)
            }
        }
        if !isCompactConversationListRoot {
            acknowledgeSessionViewed(key: key)
        }

        isSwitchingSessionDraft = true
        composerText = backing.draftsBySessionKey[backing.draftKey(key)]?.text ?? ""
        if !unkeyedAttachments.isEmpty {
            let current = attachmentsBySessionKey[key] ?? []
            let currentIds = Set(current.map(\.id))
            attachmentsBySessionKey[key] = current + unkeyedAttachments.filter { !currentIds.contains($0.id) }
        }
        if !carriedPastedBlocks.isEmpty {
            let current = pastedBlocksBySessionKey[key] ?? []
            let currentIds = Set(current.map(\.id))
            pastedBlocksBySessionKey[key] = current + carriedPastedBlocks.filter { !currentIds.contains($0.id) }
            unkeyedPastedBlocks = []
        } else if !isSubmittingDraft {
            unkeyedPastedBlocks = []
        }
        composerAttachments = attachmentsBySessionKey[key] ?? []
        composerFollowUpMode = .queue
        isSwitchingSessionDraft = false

        backing.scheduleHydrateCachedMessages(for: key)
        if markLoadingIfUncached, !isProvisionalSeed, backing.apiClient != nil, backing.messagesBySessionKey[key] == nil {
            backing.loadingMessageKeys.insert(key)
        }
        requestContentPlacement()
        return key
    }

    /// Clears unread completion markers and acknowledges run failure state once a session is
    /// actually visible in this window.
    func acknowledgeSessionViewed(key: String) {
        let backing = store
        let viewedAt = environment.now()
        backing.sharedData.systemUnreadCompletedAt.removeValue(forKey: key)
        if backing.sharedData.systemRunFailures[key] == true {
            backing.sharedData.systemAcknowledgedFailureAt[key] = viewedAt
        }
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
        unkeyedPastedBlocks = []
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
        let targetKey = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        let canLoad = loadContent && (accountSession.map { !$0.isClosed } ?? false)
        let hasActiveLoad = accountSession?.isSessionContentLoadOrResyncInFlight(for: targetKey) == true
        let key = applySessionSelection(
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            switchToChat: switchToChat,
            markLoadingIfUncached: canLoad || hasActiveLoad
        )
        guard loadContent, let session = accountSession, !session.isClosed else { return }
        await Self.loadSelectedSessionContent(
            session: session,
            environment: environment,
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            key: key
        )
    }

    /// Compact-width tap entry: sets selection & cached draft synchronously before NavigationStack
    /// pushes the chat view, then loads network content asynchronously.
    public func beginSelectingSession(workspaceJid: String, sessionId: String) {
        let targetKey = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        if selectedWorkspaceJid == workspaceJid && selectedSessionId == sessionId {
            guard let session = accountSession, !session.isClosed,
                  session.store.messagesBySessionKey[targetKey] == nil,
                  !session.isSessionContentLoadOrResyncInFlight(for: targetKey) else {
                return
            }
        }
        let key = applySessionSelection(
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            switchToChat: false,
            markLoadingIfUncached: accountSession.map { !$0.isClosed } ?? false
        )
        guard let session = accountSession, !session.isClosed else { return }
        let env = environment
        session.taskScope.spawn { [weak session, weak env] in
            guard let session, let env, !session.isClosed else { return }
            await Self.loadSelectedSessionContent(
                session: session,
                environment: env,
                workspaceJid: workspaceJid,
                sessionId: sessionId,
                key: key
            )
        }
    }

    private static func loadSelectedSessionContent(
        session: AccountSession,
        environment: AppEnvironment,
        workspaceJid: String,
        sessionId: String,
        key: String
    ) async {
        let backing = session.store
        session.taskScope.spawn { [weak session] in
            await session?.loadBackgroundTasksIfStale(workspaceJid: workspaceJid, sessionId: sessionId)
        }
        let joinedPressPrefetch = session.sessionPressPrefetcher.isInFlight(for: key)
        let reconcileGenBefore = backing.authoritativeMessageReconcileGenBySessionKey[key] ?? 0
        await backing.loadSessionContent(
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            key: key
        )
        if joinedPressPrefetch {
            // Wait for the already-running press-prefetch (1-RTT `/hydrate` or fallback) to finish
            // before deciding whether `/model-selection` is still missing, avoiding a duplicate
            // round-trip on `/hydrate`-capable servers.
            await session.sessionPressPrefetcher.awaitInFlightTask(for: key)
        }
        guard !session.isClosed, !Task.isCancelled else { return }
        // Only mark the session fresh after an authoritative fetch actually reconciled.
        let reconcileGenAfter = backing.authoritativeMessageReconcileGenBySessionKey[key] ?? 0
        if reconcileGenAfter != reconcileGenBefore {
            session.sessionPressPrefetcher.markFresh(key: key)
        }
        // If this tap joined an in-flight press-prefetch against an older server without `/hydrate`,
        // ensure model selection is fetched only if the session is still visible and idle.
        let stillVisible = backing.activeSessionKey == key
            || environment.isSessionVisibleInAnyScene(key)
            || backing.appEnvironment?.isSessionVisibleInAnyScene(key) == true
        if joinedPressPrefetch,
           stillVisible,
           !backing.sessionContentLoadsInFlight.contains(key),
           backing.modelSelectionBySessionKey[key] == nil {
            await backing.loadActiveModelSelection(
                force: false,
                workspaceJid: workspaceJid,
                sessionId: sessionId
            )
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
        let canContinue = AppLockActionGate.continuationCheck(for: store)
        guard canContinue() else { return }
        if let sessionId = target.sessionId {
            if let account = store.accountSession, !account.isClosed {
                account.taskScope.spawn { [weak account] in
                    guard canContinue() else { return }
                    await account?.loadBackgroundTasksIfStale(
                        workspaceJid: target.workspaceJid,
                        sessionId: sessionId
                    )
                }
            }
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
        let canContinue = AppLockActionGate.continuationCheck(for: store)
        guard canContinue() else { return false }
        let reconciled: Bool
        if let appEnvironment = store.appEnvironment {
            reconciled = await reconcileAfterWorkspacesRefresh(
                store: store, appEnvironment: appEnvironment,
                loadedWorkspaceJids: loadedWorkspaceJids, hydratedSessionKeys: &hydratedSessionKeys
            )
        } else {
            reconciled = await reconcileStandaloneStoreAfterWorkspacesRefresh(
                store: store, priorityJid: priorityJid, savedWs: savedWs
            )
        }
        return reconciled && canContinue()
    }

    private static func reconcileStandaloneStoreAfterWorkspacesRefresh(
        store: AppStore,
        priorityJid: String?,
        savedWs: String?
    ) async -> Bool {
        let canContinue = AppLockActionGate.continuationCheck(for: store)
        guard canContinue() else { return false }
        if HCLaunchGuard.shared.isSafeMode, store.selectedSessionId == nil {
            return canContinue()
        }
        let list = store.workspaces
        let savedSession = store.userDefaults.string(forKey: store.scopedDefaultsKey(AppStore.lastSessionDefaultsKey))
        let workspace: String
        let candidate: String?
        if let active = store.selectedWorkspaceJid {
            workspace = list.contains(where: { $0.jid == active }) ? active : (list.first?.jid ?? active)
            candidate = store.selectedSessionId ?? (savedWs == workspace ? savedSession : nil)
        } else {
            if let savedWs, let savedSession, list.contains(where: { $0.jid == savedWs }) {
                await store.ensureSessionLoaded(workspaceJid: savedWs, sessionId: savedSession)
                guard canContinue() else { return false }
                if store.sessionsByWorkspace[savedWs]?.contains(where: { $0.id == savedSession }) == true {
                    await store.selectSession(workspaceJid: savedWs, sessionId: savedSession)
                    return canContinue()
                }
            }
            guard let target = priorityJid ?? list.first?.jid else { return true }
            workspace = target
            candidate = nil
        }
        if let candidate {
            guard canContinue() else { return false }
            await store.ensureSessionLoaded(workspaceJid: workspace, sessionId: candidate)
        }
        // Defer even the workspace assignment until any backfill has settled.
        guard canContinue() else { return false }
        store.selectedWorkspaceJid = workspace
        let sessions = store.sessionsByWorkspace[workspace] ?? []
        if let selected = sessions.first(where: { $0.id == candidate }) ?? sessions.first {
            await store.selectSession(workspaceJid: workspace, sessionId: selected.id)
        } else {
            store.selectedSessionId = nil
            await store.loadActiveModelSelection(force: false)
        }
        return canContinue()
    }

    static func reconcileAfterWorkspacesRefresh(
        store: AppStore,
        appEnvironment: AppEnvironment,
        loadedWorkspaceJids: Set<String>,
        hydratedSessionKeys: inout Set<String>
    ) async -> Bool {
        let canContinue = AppLockActionGate.continuationCheck(for: store)
        guard canContinue() else { return false }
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
            guard canContinue() else { return false }
            await store.ensureSessionLoaded(workspaceJid: target.ws, sessionId: target.sid)
            guard canContinue() else { return false }
        }

        // Phase 1: Re-read live scenes and persisted defaults after suspension points, then apply all
        // window selection transitions synchronously on `@MainActor` with zero `await` inside the loop.
        guard canContinue() else { return false }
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
            guard canContinue() else { return false }
            if list.isEmpty {
                scene.hasProvisionalCacheSeed = false
                scene.selectedWorkspaceJid = nil
                scene.selectedSessionId = nil
                scene.clearSelectedSessionComposerState()
                continue
            }
            // The files browser uses the live selection. A nil session means workspace-level files.
            if scene.showWorkspaceFilesSheet,
               let currentWs = scene.selectedWorkspaceJid,
               list.contains(where: { $0.jid == currentWs }) {
                continue
            }
            let canUpgradeEmpty = scene.selectedWorkspaceJid != nil
                && scene.selectedSessionId == nil
                && scene.newSessionWorkspaceJid == nil
                && !scene.hasNonWhitespaceComposerDraft
                && scene.composerAttachments.isEmpty
                && scene.composerPastedBlocks.isEmpty
            if scene.selectedWorkspaceJid == nil || scene.hasProvisionalCacheSeed || canUpgradeEmpty {
                // In crash-loop safe mode, skip auto-restoring the last session so the user lands
                // safely on the conversation list and chooses a conversation manually.
                if scene.isLaunchSafeModeActive {
                    continue
                }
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
        guard canContinue() else { return false }
        let pendingLoads = orderedLoadKeys.compactMap { loadsByKey[$0] }
        for item in pendingLoads {
            hydratedSessionKeys.insert(item.target.key)
        }
        if !pendingLoads.isEmpty {
            let completed = await withTaskGroup(of: Bool.self) { group -> Bool in
                for item in pendingLoads {
                    guard canContinue() else { group.cancelAll(); return false }
                    group.addTask {
                        await loadReconciledSceneContent(
                            item,
                            accountSessionID: accountSessionID,
                            appEnvironment: appEnvironment,
                            store: store
                        )
                    }
                }
                for await loaded in group {
                    guard loaded, canContinue() else { group.cancelAll(); return false }
                }
                return true
            }
            guard completed else { return false }
        }
        return canContinue()
    }

    private static func loadReconciledSceneContent(
        _ item: PendingSceneContentLoad,
        accountSessionID: AccountSessionID?,
        appEnvironment: AppEnvironment,
        store: AppStore
    ) async -> Bool {
        let canContinue = AppLockActionGate.continuationCheck(for: store)
        guard canContinue() else { return false }
        let stillSelectedInLiveScene = appEnvironment.liveSceneSessions.contains { candidate in
            item.sceneInstanceIDs.contains(candidate.instanceID)
                && candidate.accountSession?.id == accountSessionID
                && candidate.selectedWorkspaceJid == item.target.workspaceJid
                && candidate.selectedSessionId == item.target.sessionId
        }
        guard stillSelectedInLiveScene else { return true }
        await performSeedContentLoad(item.target, on: store)
        return canContinue()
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
        guard !isLaunchSafeModeActive else {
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
            && composerPastedBlocks.isEmpty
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
            hasActiveNewSessionSheet: newSessionWorkspaceJid != nil,
            hasActiveWorkspaceFilesSheet: showWorkspaceFilesSheet, hasComposerDraftText: hasComposerDraft,
            hasComposerAttachments: !composerAttachments.isEmpty || !composerPastedBlocks.isEmpty, selectedTab: selectedTab,
            chatInboxPresented: chatInboxPresented,
            isCompactConversationListRoot: isCompactConversationListRoot,
            isSafeMode: isLaunchSafeModeActive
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
