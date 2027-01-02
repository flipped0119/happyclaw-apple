import Foundation
import HappyClawCore
import HappyClawDemo
import HappyClawDesignSystem
import HappyClawDiagnostics
import HappyClawKit
import HappyClawSession

@MainActor
extension AppStore {
    // MARK: - Foreground / Lifecycle Resync

    /// Called by `AppResumeController` once every scene is backgrounded; stop the sweep, flush writes.
    public func handleAppDidEnterBackground() {
        foregroundInboxTask?.cancel()
        foregroundInboxTask = nil
        flushPendingMessageCachePersists()
        HCCoalescedWrite.flush(localDraftWrite, draftPersistence)
    }

    var isLiveBootstrapPending: Bool {
        guard case .connected(demo: false) = connectionState, apiClient != nil else { return false }
        return needsLiveBootstrapAfterCacheHydration || (enableWebSocket && wsClient == nil)
    }

    /// Completes deferred live authentication (`client.me()`) and WebSocket/workspace bootstrap
    /// when cold start hydrated from disk cache offline. Single-flight across windows and triggers.
    @discardableResult
    func completePendingLiveBootstrapIfNeeded() async -> Bool {
        guard isLiveBootstrapPending else { return false }
        return await runLiveBootstrap(
            allowSignOutIfWorkspacesEmpty: false,
            initialUsername: nil,
            serverURLString: nil
        )
    }

    @discardableResult
    func runLiveBootstrap(
        allowSignOutIfWorkspacesEmpty: Bool,
        initialUsername: String?,
        serverURLString explicitServerURL: String?
    ) async -> Bool {
        if let existing = pendingLiveBootstrapTask {
            return await existing.value
        }
        let scope = taskScope
        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self, scope.isActive else { return false }
            guard let client = self.apiClient else { return false }
            let token = await client.currentSessionToken()
            guard scope.isActive,
                  let token, !token.isEmpty else { return false }
            let baseURL = await client.baseURL
            let serverURL = explicitServerURL ?? (self.serverURLString.isEmpty ? baseURL.absoluteString : self.serverURLString)
            do {
                let me = try await client.me()
                guard scope.isActive else { return false }
                let previousUsername = initialUsername ?? self.keychain.load()?.username
                if let previousUsername, me.user.username != previousUsername {
                    if self.persistsSessionState, let cacheDir = self.stateCacheDirectory {
                        HCStateCache.clearAll(in: cacheDir)
                    }
                    ParsedTextCaches.removeAll()
                    self.workspaces = []
                    self.sessionsByWorkspace = [:]
                    self.resetSessionPaging()
                    self.selectedWorkspaceJid = nil
                    self.selectedSessionId = nil
                }
                self.activateIdentity(serverURL: serverURL, username: me.user.username)
                self.chatError = nil
                self.reconcileAuthenticatedAccountUser(me.user)
                await self.ownership.verification?.value
                guard scope.isActive, self.apiClient === client else { return false }
                self.connectionState = .connected(demo: false)
                self.accountSession?.markLive(serverURL: serverURL, username: me.user.username)
                self.mirrorExtensionCredentials()
                await self.bootstrapConnectedState(baseURL: baseURL, token: token)
                guard scope.isActive else { return false }
                self.needsLiveBootstrapAfterCacheHydration = false
                return true
            } catch HappyClawAPIError.unauthorized {
                guard scope.isActive else { return false }
                let hasPending = !self.pendingOutgoing.isEmpty
                let message = hasPending
                    ? "上次登录会话已过期，请重新登录（未发送的消息已保留）。"
                    : "上次登录会话已过期，请重新登录。"
                _ = self.closeAccountSession(reason: .expired, authError: message)
                return false
            } catch {
                guard scope.isActive else { return false }
                if allowSignOutIfWorkspacesEmpty && self.workspaces.isEmpty {
                    self.needsLiveBootstrapAfterCacheHydration = false
                    if let appEnvironment = self.appEnvironment, self.accountSession?.state == .restoring {
                        _ = appEnvironment.closeCurrentSession(reason: .cancelled, authError: error.localizedDescription)
                    } else {
                        self.apiClient = nil
                        self.connectionState = .signedOut
                        self.authError = error.localizedDescription
                    }
                } else {
                    // Keep cached UI browsable offline and surface a non-destructive reconnect banner.
                    // `needsLiveBootstrapAfterCacheHydration` stays true so foreground/network recovery
                    // fetches `client.me()` and brings up WebSocket + fresh workspaces cleanly.
                    self.needsLiveBootstrapAfterCacheHydration = true
                    self.chatError = "暂时无法连接服务器（\(error.localizedDescription)），当前显示本地缓存。"
                }
                return false
            }
        }
        pendingLiveBootstrapTask = task
        let result = await task.value
        if !scope.isClosed && pendingLiveBootstrapTask == task {
            pendingLiveBootstrapTask = nil
        }
        return result
    }

    public func handleNetworkPathRestored() async {
        await resume.handle(.networkRestored)?.value
        schedulePendingOutboxDrain(resetRetryBudget: true)
        for task in sharedData.outboxDrainTasks.values { await task.value }
    }

    public func reconnectChat() async {
        guard case .connected = connectionState else { return }
        await resume.requestReconnect()?.value
    }

    // MARK: - WebSocket Stream

    func startWebSocket(baseURL: URL, token: String) {
        let scope = taskScope
        wsListenerTask?.cancel()
        let eventTransport = sharedData.activeEventTransport ?? transports.events
        let ws = HappyClawWebSocketClient(
            baseURL: baseURL,
            sessionToken: token,
            eventTransport: eventTransport, deviceId: sharedData.pushController?.identity?.deviceId,
            initialActiveChatJid: accountSession?.transportChatJid ?? activeSessionKey
        )
        wsClient = ws
        if activeEventRouter.onTransportCursorMutation == nil { activeEventRouter.onTransportCursorMutation = { [weak self] seq, sid, gen in guard let self, self.taskScope.isActive, let ws = self.wsClient else { return }; if let seq { await ws.acknowledgeCommittedCursor(seq: seq, streamId: sid, generation: gen) } else { await ws.invalidateResumeCursor(generation: gen) } } }
        wsListenerTask = taskScope.spawnKeyed("ws-listener") { [weak self] in
            let stream = await ws.frames(deferResumeCursorToConsumer: true) // seq/streamId/resume-ack go to the single writer (#111)
            for await frame in stream {
                guard let self, scope.isActive, self.wsClient === ws else { break }
                await self.activeEventRouter.consume(socketFrame: frame)
            }
            // The client counts a frame on receipt. If this listener stops while the client lives
            // on, a counted frame was dropped: make the next connect fresh so it pulls once (#109 F1).
            if self?.wsClient === ws { await ws.invalidateResumeCursor() }
        }
    }

    public func handleSocketEvent(_ event: HappyClawSocketEvent) {
        activeEventRouter.routeLiveEventNonBlocking(event)
    }

    func applyCommittedSocketEvent(_ event: HappyClawSocketEvent) {
        SocketEventProjector(store: self).applyCommittedSocketEvent(event)
    }

    nonisolated static func shouldRestoreStreamSnapshot(runId: String?, activeRunId: String?, runnerState: String?) -> Bool {
        ChatMessageReconciler.shouldRestoreStreamSnapshot(runId: runId, activeRunId: activeRunId, runnerState: runnerState)
    }

    static func isTerminalAssistantSourceKind(_ sourceKind: String?) -> Bool {
        ChatMessageReconciler.isTerminalAssistantSourceKind(sourceKind)
    }

    func recordRecentWebSocketMessage(id: String, for chatJid: String) {
        SocketEventProjector(store: self).recordRecentWebSocketMessage(id: id, for: chatJid)
    }

    func latestPersistedTerminalAssistantMessageId(for chatJid: String) -> String? {
        SocketEventProjector(store: self).latestPersistedTerminalAssistantMessageId(for: chatJid)
    }

    func schedulePostCompletionSync(for chatJid: String, scope: AccountTaskScope? = nil) {
        SocketEventProjector(store: self).schedulePostCompletionSync(for: chatJid, scope: scope)
    }

    func scheduleSocketSyncTask(_ operation: @escaping @MainActor () async -> Void) {
        SocketEventProjector(store: self).scheduleSocketSyncTask(operation)
    }

    func flushPendingStreamDeltas(for chatJid: String) {
        activeEventRouter.flushStreamDeltas(for: chatJid)
    }

    func flushAllPendingStreamDeltas() { activeEventRouter.flushAllStreamDeltas() }

    func reconcileIncomingMessage(_ message: ChatMessage, in key: String) {
        SocketEventProjector(store: self).reconcileIncomingMessage(message, in: key)
    }

    func reconcileAgentReply(
        chatJid key: String,
        text: String,
        runId: String?,
        steps: [StreamingStep]?
    ) {
        SocketEventProjector(store: self).reconcileAgentReply(chatJid: key, text: text, runId: runId, steps: steps)
    }

    static func canReplaceSyntheticReply(synthetic: ChatMessage, incoming: ChatMessage) -> Bool {
        ChatMessageReconciler.canReplaceSyntheticReply(synthetic: synthetic, incoming: incoming)
    }

    func matchingSyntheticReplyIndex(for incoming: ChatMessage, in list: [ChatMessage]) -> Int? {
        ChatMessageReconciler.matchingSyntheticReplyIndex(for: incoming, in: list)
    }

    func messagesRepresentSameAssistantReply(_ lhs: ChatMessage, _ rhs: ChatMessage) -> Bool {
        ChatMessageReconciler.messagesRepresentSameAssistantReply(lhs, rhs)
    }

    func mergeMessage(incoming: ChatMessage, existing: ChatMessage) -> ChatMessage {
        SocketEventProjector(store: self).mergeMessage(incoming: incoming, existing: existing)
    }

    @discardableResult
    func reconcileLatestMessagesPage(
        fresh: [ChatMessage],
        hasMore: Bool,
        for key: String,
        startedAtLiveGen: UInt64? = nil,
        ticket: ThreadStateLedger.FetchTicket? = nil,
        delta: MessageDeltaPage? = nil
    ) -> [ChatMessage] {
        SocketEventProjector(store: self).reconcileLatestMessagesPage(
            fresh: fresh, hasMore: hasMore, for: key, startedAtLiveGen: startedAtLiveGen, ticket: ticket,
            delta: delta
        )
    }

    func mergeMessageLists(
        fresh: [ChatMessage],
        existing: [ChatMessage],
        hasMore: Bool? = nil,
        sessionKey: String? = nil,
        inFlightLiveIds: Set<String> = [],
        hasAuthoritativeLiveGen: Bool = false
    ) -> [ChatMessage] {
        SocketEventProjector(store: self).mergeMessageLists(
            fresh: fresh, existing: existing, hasMore: hasMore, sessionKey: sessionKey,
            inFlightLiveIds: inFlightLiveIds, hasAuthoritativeLiveGen: hasAuthoritativeLiveGen)
    }

    static func monotonicTimestamp(after latestExisting: String?) -> String {
        ChatMessageReconciler.monotonicTimestamp(after: latestExisting)
    }

    func applyFollowUpTransitionToMessages(chatJid: String, transition: FollowUpTransition) {
        SocketEventProjector(store: self).applyFollowUpTransitionToMessages(chatJid: chatJid, transition: transition)
    }

    func syncFollowUpContentIntoMessages(chatJid: String, items: [QueuedFollowUp]) {
        SocketEventProjector(store: self).syncFollowUpContentIntoMessages(chatJid: chatJid, items: items)
    }

    func appendMessageIfNeeded(_ message: ChatMessage, to key: String) {
        SocketEventProjector(store: self).appendMessageIfNeeded(message, to: key)
    }

    func startRun(chatJid: String, runId: String?) {
        SocketEventProjector(store: self).startRun(chatJid: chatJid, runId: runId)
    }

    public func normalizeServerURL(_ raw: String) -> String {
        ServerURLPolicy.normalize(raw)
    }

    func resolveAllowedServerURL(_ raw: String, toastPrefix: String? = nil) -> ServerURLPolicy.Evaluation? {
        let resolution = ServerURLPolicy.resolve(raw)
        guard case let .allowed(evaluation) = resolution else {
            if let reason = resolution.failureReason {
                authError = reason.message
                if let toastPrefix { showToast("\(toastPrefix)：\(reason.toastSummary)") }
            }
            return nil
        }
        return evaluation
    }

    // MARK: - Interactive Full-Platform Demo Mode

    public func enterDemoMode(hub customHub: DemoHub? = nil) {
        if let appEnvironment {
            _ = appEnvironment.enterDemoSession(hub: customHub)
            return
        }
        let closeReason: AccountCloseReason = (persistsSessionState && currentUser != nil) ? .enterDemo : .switchAccount
        // Signed-in real account -> `.enterDemo` clears credentials, revokes server session/APNs, keeps outbox/drafts/anchors.
        _ = closeAccountSession(reason: closeReason)
        #if DEBUG
        let hub = customHub ?? DemoHub(configuration: DemoHub.Configuration.fromProcessArguments())
        #else
        let hub = customHub ?? DemoHub(configuration: .standard)
        #endif
        populateDemoSessionState(hub: hub)
    }

    func populateDemoSessionState(hub: DemoHub) {
        let demoURL = DemoHub.baseURL
        let hubTransports = hub.transports
        sharedData.activeSessionPersistsState = hubTransports.persistsState
        sharedData.activeEventTransport = hubTransports.events
        connectionState = .connected(demo: true)
        activateIdentity(serverURL: demoURL.absoluteString, username: HappyClawFixtures.demoUser.username)
        apiClient = hub.makeAPIClient()
        authError = nil
        chatError = nil
        mfaChallenge = nil
        syntheticReplyIdBySessionKey = [:]
        unmatchedAssistantMessageIdBySessionKey = [:]
        serverURLString = demoURL.absoluteString
        wsConnected = true

        do {
            let bootstrap = try hub.decodeInitialBootstrap()
            currentUser = bootstrap.user
            accountSession?.seedVoiceTranscriptionStatus(bootstrap.audioTranscribeStatus)
            workspaces = bootstrap.workspaces
            expandedWorkspaces = Set(workspaces.map(\.jid))
            for ws in workspaces {
                sessionsByWorkspace[ws.jid] = bootstrap.sessionsByWorkspace[ws.jid] ?? []
                if let page = bootstrap.sessionPagesByWorkspace[ws.jid] {
                    sessionPageStateByWorkspace[ws.jid] = SessionPageState(total: page.total, hasMore: page.hasMore)
                }
                filesByWorkspace[ws.jid] = bootstrap.files
                modelOptionsByWorkspace[ws.jid] = bootstrap.modelSelection.options
            }
            selectedWorkspaceJid = bootstrap.selectedWorkspaceJid
            selectedSessionId = bootstrap.selectedSessionId
            if let wsJid = selectedWorkspaceJid, let key = activeSessionKey {
                messagesBySessionKey[key] = bootstrap.initialMessages
                hasMoreMessagesBySessionKey[key] = bootstrap.hasMoreMessages
                contextUsageBySessionKey[key] = bootstrap.contextUsage
                applyModelSelectionState(bootstrap.modelSelection, workspaceJid: wsJid, sessionKey: key)
                sharedData.autocompleteRootFilesBySessionKey[key] = bootstrap.files
                serverConfirmedSessions.insert(key)
            }
            accountSession?.agentDirectory.seed(bootstrap.agentProfiles)
            sharedData.automationsStore.replaceItems(bootstrap.automations)
            sharedData.automationsStore.seedRuns(bootstrap.automationRunsById)
            sharedData.workItemsStore.applyOverview(bootstrap.workItems)
            skills = bootstrap.skills
            loadedPlatformCounts = [.workItems]
        } catch {
            HCDiagnosticsLog.shared.record(
                category: .app,
                level: .error,
                title: "DemoHub 首帧初始化解码失败",
                detail: error.localizedDescription
            )
            #if DEBUG
            assertionFailure("DemoHub initial bootstrap decode failed: \(error)")
            #endif
            currentUser = HappyClawFixtures.demoUser
            chatError = "演示数据初始化失败：\(error.localizedDescription)"
        }

        // Do not set `pendingOpenChatDetail = true` during automatic demo seeding so compact
        // cold launches land cleanly on the conversation list unless explicitly routed (FLP-533).
        updateLocalBadge(count: pendingInboxCount)

        if enableWebSocket {
            startWebSocket(baseURL: demoURL, token: DemoHub.sessionToken)
        }
    }

    /// Async full-wire Demo sign-in exercising `DemoHub` over `HTTPTransport` + `EventTransport`
    /// through the standard authenticated bootstrap path.
    public func signInDemo(hub customHub: DemoHub? = nil) async {
        enterDemoMode(hub: customHub)
        let targetStore = appEnvironment?.activeStore ?? self
        guard let client = targetStore.apiClient else { return }
        let scope = targetStore.taskScope
        if let me = try? await client.me(), scope.isActive {
            targetStore.currentUser = me.user
        }
        await targetStore.refreshWorkspaces()
    }
}
