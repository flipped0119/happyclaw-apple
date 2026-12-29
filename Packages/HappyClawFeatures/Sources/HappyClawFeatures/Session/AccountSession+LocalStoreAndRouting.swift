import Foundation
import HappyClawCore
import HappyClawDiagnostics
import HappyClawKit
import HappyClawSession

@MainActor
public extension AccountSession {
    /// Exposes the read-only reactive message stream for `sessionKey` via
    /// `LocalStoreObservation` (backed by `GRDB.AsyncValueObservation`, RFC-0001 Amendment 2 D10, no `GRDBQuery`).
    func observeMessages(
        sessionKey: String,
        limit: Int? = LocalStoreReader.defaultObservedMessageLimit
    ) -> LocalStoreObservation<[ChatMessage]>? {
        localStoreReader?.observeMessages(sessionKey: sessionKey, limit: limit)
    }

    /// Exposes the read-only reactive session directory stream via `LocalStoreObservation`.
    func observeSessions(workspaceJid: String? = nil) -> LocalStoreObservation<[LocalSessionRow]>? {
        localStoreReader?.observeSessions(workspaceJid: workspaceJid)
    }

    /// Exposes the read-only reactive outbox stream via `LocalStoreObservation`.
    func observeOutbox(sessionKey: String? = nil) -> LocalStoreObservation<[LocalOutboxEntry]>? {
        localStoreReader?.observeOutbox(sessionKey: sessionKey)
    }

    /// Opens (or attaches) the account-isolated SQLite `LocalStore`, runs the one-time legacy
    /// `HCStateCache` import on a background queue, hydrates offline cold-start state from
    /// `LocalStoreReader`, and starts D10 `AsyncValueObservation` listeners under `taskScope`.
    @discardableResult
    func mountLocalStoreIfNeeded(
        rootDirectory: URL?,
        cacheDirectory: URL?,
        allowDiskOpen: Bool
    ) async -> LocalStoreLegacyImportOutcome? {
        guard !shouldAbortLocalStoreMount else { return nil }
        let router = activeEventRouter
        var didPerformUserRecreationResetDuringMount = false
        var failedClosedToInMemory = false
        var routerAlreadyAttached = false

        if localStore == nil && !isMountingLocalStore {
            let resolvedServer = serverURL.isEmpty ? store.serverURLString : serverURL
            let resolvedUser = username ?? store.currentUser?.username
            if let resolvedUser, !resolvedServer.isEmpty {
                isMountingLocalStore = true
                defer {
                    isMountingLocalStore = false
                    store.ownership.mountFinished()
                }
                do {
                    let identity = try AccountIdentityKey(serverURL: resolvedServer, userId: resolvedUser)
                    if !isEphemeral && allowDiskOpen {
                        pendingDiskResetTarget = PendingDiskLocalStoreResetTarget(
                            account: identity,
                            rootDirectory: rootDirectory
                        )
                    }
                    var mountedCandidate: LocalStore?
                    while !shouldAbortLocalStoreMount {
                        let preWipeEpoch = store.sharedData.messageCacheUserEpoch
                        if hasPendingLocalStoreDiskWipe {
                            didPerformUserRecreationResetDuringMount = true
                            if !isEphemeral && allowDiskOpen && !failedClosedToInMemory {
                                var staleToClose: LocalStore?
                                do {
                                    let stale = try await LocalStore.openAsync(
                                        account: identity,
                                        rootDirectory: rootDirectory,
                                        now: store.now()
                                    )
                                    staleToClose = stale
                                    let discardedOutbox = try await retireStaleDiskLocalStore(stale, quarantinePendingOutbox: shouldQuarantinePendingLocalStoreOutbox)
                                    staleToClose = nil
                                    HCDiagnosticSink.record(
                                        category: .app,
                                        level: .warning,
                                        title: "Wiped pre-mount LocalStore after server user-id recreation",
                                        detail: "discardedOutbox=\(discardedOutbox)"
                                    )
                                    if store.sharedData.messageCacheUserEpoch == preWipeEpoch {
                                        store.markPendingLocalStoreDiskWipe(false)
                                    } else {
                                        continue
                                    }
                                } catch {
                                    Self.closeLocalStoreLoggingFailure(staleToClose, context: "pre-mount wipe failure")
                                    failedClosedToInMemory = true
                                    store.markPendingLocalStoreDiskWipe(true)
                                    HCDiagnosticSink.record(
                                        category: .app,
                                        level: .error,
                                        title: "Failed pre-mount LocalStore wipe; failing closed to isolated in-memory store",
                                        detail: error.localizedDescription
                                    )
                                }
                                guard !shouldAbortLocalStoreMount else { return nil }
                            } else if isEphemeral {
                                pendingPreMountDiskWipe = false
                                pendingPreMountQuarantineOutbox = false
                            }
                        }

                        let attemptEpoch = store.sharedData.messageCacheUserEpoch
                        if !isEphemeral && allowDiskOpen && !failedClosedToInMemory {
                            let candidate = try await LocalStore.openAsync(
                                account: identity,
                                rootDirectory: rootDirectory,
                                now: store.now()
                            )
                            var candidateTransferred = false
                            defer {
                                if !candidateTransferred {
                                    do {
                                        try candidate.close()
                                    } catch {
                                        HCDiagnosticSink.record(
                                            category: .app,
                                            level: .warning,
                                            title: "Failed to close unmounted candidate LocalStore",
                                            detail: error.localizedDescription
                                        )
                                    }
                                }
                            }
                            #if DEBUG
                            if let hook = localStoreOpenBeforeReturnHook {
                                await hook()
                            }
                            #endif
                            if shouldAbortLocalStoreMount {
                                return nil
                            }
                            // Epoch fence: if `reconcileAuthenticatedAccountUser` detected a `user.id`
                            // recreation while `openAsync` was suspended, `candidate` points at the previous
                            // user's on-disk SQLite file. Wipe it immediately and reopen clean (or fail closed).
                            if store.sharedData.messageCacheUserEpoch != attemptEpoch || hasPendingLocalStoreDiskWipe {
                                didPerformUserRecreationResetDuringMount = true
                                let wipeEpoch = store.sharedData.messageCacheUserEpoch
                                do {
                                    let discardedOutbox = try await retireStaleDiskLocalStore(candidate, quarantinePendingOutbox: shouldQuarantinePendingLocalStoreOutbox)
                                    candidateTransferred = true
                                    HCDiagnosticSink.record(
                                        category: .app,
                                        level: .warning,
                                        title: "Wiped mid-mount LocalStore after concurrent server user-id recreation",
                                        detail: "discardedOutbox=\(discardedOutbox)"
                                    )
                                    if store.sharedData.messageCacheUserEpoch == wipeEpoch {
                                        store.markPendingLocalStoreDiskWipe(false)
                                    }
                                    continue
                                } catch {
                                    failedClosedToInMemory = true
                                    store.markPendingLocalStoreDiskWipe(true)
                                    HCDiagnosticSink.record(
                                        category: .app,
                                        level: .error,
                                        title: "Failed mid-mount LocalStore wipe; failing closed to isolated in-memory store",
                                        detail: error.localizedDescription
                                    )
                                    continue
                                }
                            }

                            if let existingTemp = localStore, existingTemp !== candidate {
                                let didCutover: Bool
                                do {
                                    didCutover = try await router.cutoverTemporaryInMemoryStore(
                                        existingTemp,
                                        to: candidate
                                    )
                                } catch {
                                    Self.closeLocalStoreLoggingFailure(candidate, context: "failed cutover candidate")
                                    candidateTransferred = true
                                    throw error
                                }
                                if shouldAbortLocalStoreMount {
                                    return nil
                                }
                                if !didCutover || store.sharedData.messageCacheUserEpoch != attemptEpoch {
                                    // Retry ONLY when a concurrent user-id epoch reset actually superseded
                                    // `existingTemp`; never busy-loop if cutover declined due to stop/teardown.
                                    guard store.sharedData.messageCacheUserEpoch != attemptEpoch
                                        || localStore !== existingTemp else {
                                        if !shouldAbortLocalStoreMount {
                                            HCDiagnosticSink.record(
                                                category: .app,
                                                level: .warning,
                                                title: "Declined temporary in-memory LocalStore cutover during mount; staying in memory",
                                                detail: "epoch=\(attemptEpoch)"
                                            )
                                        }
                                        return nil
                                    }
                                    // Invariant before `continue` + `defer { candidate.close() }`: a post-cutover
                                    // user-id epoch change synchronously called `eventRouter.resetForAccountUserChange`,
                                    // rebinding `router.localStore` to a fresh temporary in-memory store (and
                                    // `migrationCommit` finished before `cutoverTemporaryInMemoryStore` returned).
                                    // Detach defensively if `router` ever still points at `candidate`.
                                    if router.isAttached(to: candidate) {
                                        _ = router.resetForAccountUserChange(
                                            temporaryStore: localStore !== candidate ? localStore : nil
                                        )
                                    }
                                    continue
                                }
                                Self.closeLocalStoreLoggingFailure(existingTemp, context: "migrated temporary in-memory store")
                                routerAlreadyAttached = true
                            }
                            pendingDiskResetTarget = nil
                            mountedCandidate = candidate
                            candidateTransferred = true
                            break
                        } else {
                            if let existingTemp = localStore, existingTemp.databaseURL == nil {
                                mountedCandidate = existingTemp
                                routerAlreadyAttached = true
                            } else {
                                mountedCandidate = try openInMemoryLocalStore(account: identity)
                            }
                            break
                        }
                    }
                    guard let mountedCandidate, !shouldAbortLocalStoreMount else {
                        if let mountedCandidate, mountedCandidate !== localStore {
                            Self.closeLocalStoreLoggingFailure(mountedCandidate, context: "unmounted aborted candidate")
                        }
                        return nil
                    }
                    localStore = mountedCandidate
                    localStoreMountFailed = failedClosedToInMemory
                } catch {
                    localStoreMountFailed = true
                    HCDiagnosticSink.record(
                        category: .app,
                        level: .error,
                        title: "Failed to open account LocalStore; falling back to legacy cache",
                        detail: "server=\(resolvedServer) error=\(error.localizedDescription)"
                    )
                    return .failedFallbackToLegacyBlob(reason: error.localizedDescription)
                }
            }
        }

        guard let mountedStore = localStore, !isClosed else { return nil }
        if !routerAlreadyAttached {
            await router.attach(localStore: mountedStore)
            guard !isClosed else { return nil }
        }

        var importOutcome: LocalStoreLegacyImportOutcome?
        if !isEphemeral,
           !didPerformUserRecreationResetDuringMount,
           !failedClosedToInMemory,
           !hasPendingLocalStoreDiskWipe,
           let cacheDirectory {
            let namespace = store.identityNamespace
            let resolvedServer = serverURL.isEmpty ? store.serverURLString : serverURL
            let candidateUserIds: [String] = [
                store.currentUser?.id,
                store.sharedData.cachedAccountUserId,
                store.currentUser?.username,
                username,
                "",
            ].compactMap { $0 }.reduce(into: []) { acc, val in
                if !acc.contains(val) { acc.append(val) }
            }
            let outcome = await router.importLegacyCacheIfNeeded(
                cacheDirectory: cacheDirectory,
                messageCacheKeyForSession: { sessionKey in
                    let fm = FileManager.default
                    for uid in candidateUserIds {
                        let key = AppStore.sessionMessagesCacheKey(
                            identityNamespace: namespace,
                            serverURL: resolvedServer,
                            userId: uid,
                            sessionKey: sessionKey
                        )
                        let fileURL = cacheDirectory.appendingPathComponent("\(key).json", isDirectory: false)
                        if fm.fileExists(atPath: fileURL.path) {
                            return key
                        }
                    }
                    return AppStore.sessionMessagesCacheKey(
                        identityNamespace: namespace,
                        serverURL: resolvedServer,
                        userId: candidateUserIds.first ?? "",
                        sessionKey: sessionKey
                    )
                },
                now: store.now()
            )
            importOutcome = outcome
        }
        guard !isClosed else { return importOutcome }

        await hydrateStoreFromLocalStore()
        startLocalStoreObservations()
        return importOutcome
    }

    /// Hydrates `AppStore`'s offline cold-start / account-switch projection from `LocalStoreReader`
    /// without clearing already-confirmed live data (stale-while-revalidate, zero blank screen).
    @discardableResult
    func hydrateStoreFromLocalStore() async -> Bool {
        guard !isClosed, let reader = localStoreReader else { return false }
        let scope = taskScope

        do {
            let token = identityGeneration
            let storedWorkspaces = try await reader.fetchWorkspaces()
            let storedSessions = try await reader.fetchSessions()
            let syncState = try await reader.fetchSyncState()
            let storedOutboxCount = try await reader.pendingOutboxCount()
            let storedAnchors = try await reader.fetchAllReadAnchors()
            guard scope.isActive, !isClosed, identityGeneration == token else { return false }

            var groupedSessions: [String: [SessionInfo]] = [:]
            for row in storedSessions {
                groupedSessions[row.workspaceJid, default: []].append(row.session)
            }
            for (jid, rows) in groupedSessions where store.sessionsByWorkspace[jid]?.isEmpty ?? true {
                store.sessionsByWorkspace[jid] = rows
            }

            if store.workspaces.isEmpty {
                if !storedWorkspaces.isEmpty {
                    store.workspaces = storedWorkspaces
                } else if !groupedSessions.isEmpty {
                    store.workspaces = groupedSessions.keys.sorted().map { jid in
                        WorkspaceGroup(jid: jid, name: jid, folder: jid)
                    }
                }
            }

            // Merge persisted SQLite read anchors without overwriting newer in-memory positions.
            // Compare scalar `timeIntervalSinceReferenceDate` instead of `Date.>=` so Xcode 27.2's
            // `@backDeployed(before: iOS 27.2)` weak import never jumps to NULL on earlier 27.2 betas.
            for (key, anchor) in storedAnchors {
                if let existing = store.lastReadAnchorBySessionKey[key],
                   existing.updatedAt.timeIntervalSinceReferenceDate >= anchor.updatedAt.timeIntervalSinceReferenceDate {
                    continue
                }
                store.lastReadAnchorBySessionKey[key] = StoredReadAnchor(
                    messageId: anchor.messageId,
                    updatedAt: anchor.updatedAt
                )
            }

            // Restore last selected session from `meta.last_selected_session_key`, account-scoped
            // `UserDefaults` (most-recently-active window), or first available session.
            let targetSessionKey: String? = {
                if let currentKey = store.activeSessionKey {
                    return currentKey
                }
                if let saved = syncState.lastSelectedSessionKey {
                    let (wsJid, sid) = SessionAddress.split(saved)
                    if let sid,
                       store.sessionsByWorkspace[wsJid]?.contains(where: { $0.id == sid }) == true {
                        return saved
                    }
                }
                if store.persistsSessionState,
                   let savedWs = store.userDefaults.string(forKey: store.scopedDefaultsKey(AppStore.lastWorkspaceDefaultsKey)),
                   let savedSid = store.userDefaults.string(forKey: store.scopedDefaultsKey(AppStore.lastSessionDefaultsKey)),
                   store.sessionsByWorkspace[savedWs]?.contains(where: { $0.id == savedSid }) == true {
                    return SessionAddress.runtimeJid(workspaceJid: savedWs, sessionId: savedSid)
                }
                if let firstWs = store.workspaces.first?.jid,
                   let firstSession = store.sessionsByWorkspace[firstWs]?.first {
                    return SessionAddress.runtimeJid(workspaceJid: firstWs, sessionId: firstSession.id)
                }
                return nil
            }()

            if let targetSessionKey {
                let (wsJid, sid) = SessionAddress.split(targetSessionKey)
                if let sid, store.selectedWorkspaceJid == nil {
                    store.selectedWorkspaceJid = wsJid
                    store.selectedSessionId = sid
                    store.expandedWorkspaces.insert(wsJid)
                }
                if store.messagesBySessionKey[targetSessionKey] == nil {
                    let tailMessages = try await reader.fetchMessages(
                        sessionKey: targetSessionKey,
                        limit: 100
                    )
                    guard scope.isActive, !isClosed else { return false }
                    if let seeded = store.sharedData.threadLedger.applyCacheSnapshot(
                        tailMessages,
                        for: targetSessionKey,
                        existing: store.messagesBySessionKey[targetSessionKey]
                    ) {
                        store.cachePlaceholderIdsBySessionKey[targetSessionKey] = Set(seeded.map(\.id))
                        store.messagesBySessionKey[targetSessionKey] = seeded
                        store.requestContentPlacement()
                        store.appEnvironment?.requestContentPlacement(for: targetSessionKey)
                    }
                }
            }

            observedSessions = storedSessions
            observedOutboxCount = storedOutboxCount
            return !store.workspaces.isEmpty || !storedSessions.isEmpty || storedOutboxCount > 0
        } catch {
            HCDiagnosticSink.record(
                category: .app,
                level: .error,
                title: "Failed to hydrate AccountSession from LocalStoreReader",
                detail: error.localizedDescription
            )
            return false
        }
    }

    /// Starts reactive GRDB `AsyncValueObservation` consumers (D10) under `taskScope`.
    func startLocalStoreObservations() {
        guard !isClosed, let reader = localStoreReader else { return }
        let scope = taskScope

        taskScope.spawnKeyed("localstore-observe-sessions") { [weak self] in
            do {
                for try await rows in reader.observeSessions() {
                    guard let self, scope.isActive, !self.isClosed else { break }
                    self.observedSessions = rows
                }
            } catch is CancellationError {
                return
            } catch {
                HCDiagnosticSink.record(
                    category: .app,
                    level: .warning,
                    title: "LocalStoreReader observeSessions stream ended with error",
                    detail: error.localizedDescription
                )
            }
        }

        taskScope.spawnKeyed("localstore-observe-outbox") { [weak self] in
            do {
                for try await entries in reader.observeOutbox() {
                    guard let self, scope.isActive, !self.isClosed else { break }
                    self.observedOutboxCount = entries.count
                }
            } catch is CancellationError {
                return
            } catch {
                HCDiagnosticSink.record(
                    category: .app,
                    level: .warning,
                    title: "LocalStoreReader observeOutbox stream ended with error",
                    detail: error.localizedDescription
                )
            }
        }
    }
}

// MARK: - Outbox Dual-Write Conversion Helpers (#113)

extension PendingOutgoingMessage {
    func asLocalOutboxEntry() -> LocalOutboxEntry {
        LocalOutboxEntry(
            clientMessageId: id,
            sessionKey: sessionKey,
            content: content,
            mode: mode,
            timestamp: timestamp,
            createdAt: createdAt,
            error: error,
            autoRetryCount: autoRetryCount,
            canAutoRetry: canAutoRetry,
            attachmentRefs: persistedAttachmentRefs.map {
                LocalOutboxAttachmentRef(
                    id: $0.id,
                    type: $0.type,
                    mimeType: $0.mimeType,
                    fileName: $0.fileName,
                    fileKey: $0.fileKey
                )
            },
            quotedReply: quotedReply,
            draftText: draftText,
            draftUpdatedAt: draftUpdatedAt,
            draftClearedOnPersist: draftClearedOnPersist ? true : nil,
            hasDispatched: hasDispatched ? true : nil
        )
    }
}

extension LocalOutboxEntry {
    func asPendingOutgoingMessage(now: Date) -> PendingOutgoingMessage {
        let withinDedupWindow = now.timeIntervalSince(createdAt) < HCMessageOutboxStore.serverDedupWindow
        let resolvedCanAutoRetry = withinDedupWindow ? canAutoRetry : false
        let resolvedError: String? = withinDedupWindow
            ? error
            : "已超过 24 小时自动重发窗口，请确认历史记录后手动重试或删除。"
        return PendingOutgoingMessage(
            id: clientMessageId,
            sessionKey: sessionKey,
            content: content,
            attachments: [],
            persistedAttachmentRefs: attachmentRefs.map {
                OutboxAttachmentRef(
                    id: $0.id,
                    type: $0.type,
                    mimeType: $0.mimeType,
                    fileName: $0.fileName,
                    fileKey: $0.fileKey
                )
            },
            mode: mode,
            timestamp: timestamp,
            createdAt: createdAt,
            error: resolvedError,
            isSending: false,
            autoRetryCount: 0,
            canAutoRetry: resolvedCanAutoRetry,
            isWaitingAutoRetry: false,
            hasDispatched: hasDispatched ?? false,
            quotedReply: quotedReply,
            draftText: draftText,
            draftUpdatedAt: draftUpdatedAt,
            originWindow: nil,
            draftClearedOnPersist: draftClearedOnPersist ?? false
        )
    }
}

// MARK: - EventRouterProjectionSink on AppStore (#111)

@MainActor
extension AppStore: EventRouterProjectionSink {
    /// Active single-writer `EventRouter` (from `AccountSession` when hosted, or standalone fallback).
    var activeEventRouter: EventRouter {
        if let router = accountSession?.activeEventRouter {
            return router
        }
        return sharedData.eventRouter
    }

    public func eventRouterDidEmitStreamBatch(_ batch: LiveTurnStreamBatch) {
        let chatJid = batch.sessionKey
        guard !batch.events.isEmpty else { return }
        let perf = HCPerf.begin(.streamDelta)
        defer { HCPerf.end(perf) }
        var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
        var mutated = false
        for payload in batch.events {
            if let runId = payload.runId, !runId.isEmpty {
                if SocketEventProjector(store: self).effectiveActiveRunId(for: chatJid) != runId,
                   startedRunIdsBySessionKey[chatJid]?.contains(runId) == true {
                    continue
                }
                startRun(chatJid: chatJid, runId: runId)
                reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            }
            accountSession?.handleSubagentStreamEvent(sessionKey: chatJid, payload: payload)
            if SocketEventProjector(store: self).isInterruptedOrHoldingFrozenBackup(for: chatJid) { continue }
            reducer.apply(payload, nowMs: now().timeIntervalSince1970 * 1000)
            mutated = true
        }
        if mutated {
            reducerBySessionKey[chatJid] = reducer
        }
    }

    public func eventRouterDidCommitSocketEvent(_ event: HappyClawSocketEvent) {
        if accountSession?.handleBackgroundTasksSocketEvent(event) == true { return }
        applyCommittedSocketEvent(event)
    }

    public func eventRouterDidDetectGap(_ reason: WSGapReason) {
        HCDiagnosticSink.record(
            category: .websocket,
            level: .warning,
            title: "EventRouter detected WebSocket sequence/stream gap",
            detail: "\(reason)"
        )
        accountSession?.backgroundTasksStore.markAllStale()
        accountSession?.handleWebSocketSequenceGap()
        _ = resume.handle(.sequenceGap)
    }

    /// Dual-writes the current in-memory outbox mutations into `LocalStore` via `EventRouter`.
    func mirrorOutboxUpsertToEventRouter(_ pending: PendingOutgoingMessage) {
        guard persistsSessionState else { return }
        activeEventRouter.enqueueOutboxUpsert(pending.asLocalOutboxEntry())
    }

    func mirrorOutboxStatusToEventRouter(_ pending: PendingOutgoingMessage) {
        guard persistsSessionState else { return }
        activeEventRouter.enqueueOutboxStatusUpdate(
            clientMessageId: pending.id,
            error: pending.error,
            autoRetryCount: pending.autoRetryCount,
            canAutoRetry: pending.canAutoRetry
        )
    }

    func mirrorOutboxRemovalToEventRouter(clientMessageId: String) {
        guard persistsSessionState else { return }
        activeEventRouter.enqueueOutboxRemoval(clientMessageId: clientMessageId)
    }

    func mirrorWorkspacesAndSessionsToEventRouter(workspaces: [WorkspaceGroup]? = nil, workspaceJid: String? = nil, replacedWorkspaceJids: Set<String> = [], deletedSessionKeys: [String] = [], sinceSessionMutationRevision: UInt64? = nil) {
        let currentNow = now()
        let rows: [LocalSessionRow] = if let workspaceJid {
            (sessionsByWorkspace[workspaceJid] ?? []).map { LocalSessionRow(workspaceJid: workspaceJid, session: $0, updatedAt: currentNow) }
        } else {
            sessionsByWorkspace.flatMap { jid, sessions in sessions.map { LocalSessionRow(workspaceJid: jid, session: $0, updatedAt: currentNow) } }
        }
        activeEventRouter.enqueueWorkspacesAndSessionsCommit(workspaces: workspaces, sessions: rows, replacedWorkspaceJids: replacedWorkspaceJids, deletedSessionKeys: deletedSessionKeys, sinceSessionMutationRevision: sinceSessionMutationRevision)
    }

    // MARK: - LocalStore Cold-Start Hydration & Outbox Dual-Write Bridge (#113)

    func fetchCachedMessagesFromLocalStoreOrLegacy(
        sessionKey: String,
        cacheKey: String,
        directory: URL?
    ) async -> [ChatMessage]? {
        if let reader = accountSession?.localStoreReader {
            do {
                let rows = try await reader.fetchMessages(sessionKey: sessionKey, limit: 100)
                if !rows.isEmpty {
                    return rows
                }
            } catch {
                HCDiagnosticSink.record(
                    category: .app,
                    level: .warning,
                    title: "LocalStoreReader message hydration failed; falling back to legacy blob",
                    detail: "session=\(sessionKey) error=\(error.localizedDescription)"
                )
            }
        }
        guard let directory else { return nil }
        return await HCStateCache.loadAsync(cacheKey, as: [ChatMessage].self, in: directory)
    }

    func hydrateColdStartFromLocalStoreAndLegacyCache(scope: AccountTaskScope) async {
        if persistsSessionState, sharedData.cachedAccountUserId == nil {
            sharedData.cachedAccountUserId = userDefaults.string(forKey: scopedDefaultsKey(Self.lastUserIdDefaultsKey))
        }
        if let accountSession {
            _ = await accountSession.mountLocalStoreIfNeeded(
                rootDirectory: appEnvironment?.localStoreRootDirectory,
                cacheDirectory: stateCacheDirectory,
                allowDiskOpen: appEnvironment?.allowsDiskLocalStore ?? false
            )
            guard scope.isActive else { return }
        }
        hydrateFromDiskCache()
    }

    /// Hydrates cached directory snapshots and seeds `store.selectedWorkspaceJid` / `selectedSessionId`
    /// (preferring persisted `lastWorkspaceDefaultsKey` / `lastSessionDefaultsKey`, falling back to
    /// `workspaces.first`) so standalone stores and first-frame SWR message hydration start warm.
    ///
    /// - Note: `SceneSession.resolveSeedSelection` treats `store.selectedWorkspaceJid` only as a
    ///   tertiary fallback behind any non-provisional `SceneSession` selection and persisted
    ///   `UserDefaults` keys, so this fallback never clobbers window state or a saved workspace that
    ///   arrives later during live bootstrap.
    func hydrateFromDiskCache() {
        guard persistsSessionState, let cacheDir = stateCacheDirectory else { return }
        if sharedData.cachedAccountUserId == nil {
            sharedData.cachedAccountUserId = userDefaults.string(forKey: scopedDefaultsKey(Self.lastUserIdDefaultsKey))
        }
        if workspaces.isEmpty,
           let cachedWorkspaces = HCStateCache.load("workspaces", as: [WorkspaceGroup].self, in: cacheDir),
           !cachedWorkspaces.isEmpty {
            workspaces = cachedWorkspaces
        }
        if sessionsByWorkspace.isEmpty,
           let cachedSessions = HCStateCache.load("sessions_by_workspace", as: [String: [SessionInfo]].self, in: cacheDir) {
            sessionsByWorkspace = cachedSessions
        }
        if let cachedAgents = HCStateCache.load("agent_profiles", as: [AgentProfile].self, in: cacheDir) {
            accountSession?.agentDirectory.seed(cachedAgents)
        }
        if let cachedAutomations = HCStateCache.load("automations", as: [AutomationItem].self, in: cacheDir) {
            sharedData.automationsStore.replaceItems(cachedAutomations)
        }
        if let cachedWorkItems = HCStateCache.load("work_items", as: [WorkItem].self, in: cacheDir) {
            sharedData.workItemsStore.seedCachedOverview(cachedWorkItems)
        }
        if selectedWorkspaceJid == nil,
           let seed = SceneSession.resolveInitialCacheSeedSelection(
               workspaces: workspaces,
               sessionsByWorkspace: sessionsByWorkspace,
               savedWorkspaceJid: userDefaults.string(forKey: scopedDefaultsKey(Self.lastWorkspaceDefaultsKey)),
               savedSessionId: userDefaults.string(forKey: scopedDefaultsKey(Self.lastSessionDefaultsKey)),
               persistsSessionState: persistsSessionState
           ) {
            selectedWorkspaceJid = seed.workspaceJid
            selectedSessionId = seed.sessionId
            expandedWorkspaces.insert(seed.workspaceJid)
        }
        if let wsJid = selectedWorkspaceJid, let sid = selectedSessionId {
            let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
            if messagesBySessionKey[key] == nil {
                scheduleHydrateCachedMessages(for: key)
            }
        }
    }

    @discardableResult
    func persistPendingOutbox() -> Bool {
        guard persistsSessionState else { return true }
        guard maySubmitOutbox, let owner = ownership.verifiedUserId else { return false }
        guard !sharedData.outboxReadFailed else { return false }
        do {
            guard try OwnedOutbox.save(Array(pendingOutgoing.values), in: outboxDirectory, owner: owner) else {
                throw CocoaError(.fileWriteUnknown)
            }
        } catch is OwnedOutbox.OwnerConflict {
            quarantineUnexpectedOutbox(owner: owner)
            return false
        } catch {
            let message = "待发消息保存失败，请检查设备存储空间后重试。"
            chatError = message
            showToast(message)
            return false
        }
        for item in pendingOutgoing.values {
            mirrorOutboxUpsertToEventRouter(item)
        }
        return true
    }

    func loadPersistedOutbox(now overrideNow: Date? = nil, mergeIntoExisting: Bool = false) {
        guard maySubmitOutbox, let owner = ownership.verifiedUserId, let dir = outboxDirectory else { return }
        do {
            let protectedFileKeys: Set<String> = mergeIntoExisting
                ? Set(pendingOutgoing.values.flatMap { $0.persistedAttachmentRefs.map(\.fileKey) }) : []
            guard let report = try OwnedOutbox.load(
                in: dir, owner: owner, now: overrideNow ?? now(), protectedAttachmentFileKeys: protectedFileKeys
            ) else {
                sharedData.outboxReadFailed = false
                return
            }
            if mergeIntoExisting {
                for item in report.items {
                    if var promoted = pendingOutgoing[item.id] {
                        if promoted.promotePersistedFlags(
                            draftCleared: item.draftClearedOnPersist,
                            dispatched: item.hasDispatched,
                            chunkFinishInFlight: item.chunkFinishInFlight,
                            incomingError: item.error,
                            preparedAttachments: item.preparedAttachments
                        ) {
                            pendingOutgoing[item.id] = promoted
                            mirrorOutboxUpsertToEventRouter(promoted)
                        }
                    } else {
                        pendingOutgoing[item.id] = item
                        mirrorOutboxUpsertToEventRouter(item)
                    }
                }
            } else {
                pendingOutgoing = Dictionary(report.items.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            }
            sharedData.outboxReadFailed = false
            if report.quarantinedManifest {
                showToast("检测到损坏或版本不兼容的待发消息清单，已隔离备份，不影响发送新消息。")
            } else if report.skippedCorruptedCount > 0 {
                showToast("有 \(report.skippedCorruptedCount) 条待发消息的本地附件损坏，已隔离备份，其余消息可正常发送。")
            }
        } catch is OwnedOutbox.OwnerConflict {
            quarantineUnexpectedOutbox(owner: owner)
        } catch {
            sharedData.outboxReadFailed = true
            let message = "待发消息读取失败，已暂停发送。可点击下方按钮丢弃无法恢复的待发消息。"
            chatError = message
            showToast(message)
        }
    }

    /// Escape hatch when the local outbox directory is unreadable due to a persistent filesystem error.
    public func discardUnrecoverableOutbox() {
        cancelAllOutboxTasks()
        let idsToRemove = Array(pendingOutgoing.keys)
        guard let owner = ownership.verifiedUserId, let outboxDirectory,
              OwnedOutbox.clearVerified(in: outboxDirectory, owner: owner, discardUnreadable: true) else { return }
        pendingOutgoing = [:]
        for id in idsToRemove {
            mirrorOutboxRemovalToEventRouter(clientMessageId: id)
        }
        sharedData.outboxReadFailed = false
        chatError = nil
        showToast("已清理无法恢复的待发消息，可以正常发送。")
    }
}
