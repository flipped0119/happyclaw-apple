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
                if let previousUsername, me.user.username != previousUsername {
                    self.loadPersistedOutbox()
                }
                self.reconcileAuthenticatedAccountUser(me.user)
                self.chatError = nil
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
            eventTransport: eventTransport
        )
        wsClient = ws

        wsListenerTask = taskScope.spawnKeyed("ws-listener") { [weak self] in
            let stream = await ws.frames() // seq/streamId/resume-ack go to the single writer (#111)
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
        let scope = taskScope
        defer { schedulePendingBadgeRefresh() }
        switch event {
        case let .usageLimitWait(wait):
            usageLimitWaits[wait.sessionKey] = wait.resumeAt == nil ? nil : wait
        case let .contextUsage(chatJid, usage):
            contextUsageBySessionKey[chatJid] = usage
        case let .runnerState(chatJid, state):
            if runnerStates[chatJid] != state { runnerStates[chatJid] = state }
        case let .workItemUpdated(item):
            sharedData.workItemsStore.merge(item)
        case let .automationChanged(id, deleted):
            if deleted {
                sharedData.automationsStore.recordDeletion(id: id)
            } else {
                scheduleSocketSyncTask { [weak self] in
                    guard let self, scope.isActive else { return }
                    await self.sharedData.automationsStore.loadOverview(access: AutomationAccess(store: self), force: true, afterCurrent: true)
                }
            }
        case let .automationRunUpdated(id, run):
            sharedData.automationsStore.recordRun(id: id, run: run)
        case .channelAccountStatus, .backgroundTasksUpdated:
            // 渠道状态只在 Web 查看；保持兼容解码，但不触发原生管理页请求。
            break

        case let .connected(resuming):
            recentWebSocketMessageIdsBySessionKey = [:]
            sharedData.lastWebSocketConnectedAt = now()
            wsConnected = true
            HCDiagnosticsLog.shared.record(category: .websocket, level: .info, title: "WebSocket 已连接")
            // The handshake outcome decides any pull (SyncCoordinator); nothing is fetched here.
            resume.handle(.socketConnected(resuming: resuming))
        case let .disconnected(_, closeCode):
            wsConnected = false
            sharedData.hasSyncedActiveRunSnapshot = false
            recentWebSocketMessageIdsBySessionKey = [:]
            if HappyClawWebSocketClient.isAuthFailureCloseCode(closeCode), case .connected(demo: false) = connectionState {
                HCDiagnosticsLog.shared.record(category: .websocket, level: .warning, title: "WebSocket 鉴权失效（\(closeCode ?? 0)）")
                _ = closeAccountSession(reason: .expired, authError: pendingOutgoing.isEmpty ? "登录会话已失效，请重新登录。" : "登录会话已失效，请重新登录（未发送的消息已保留）。")
            } else { HCDiagnosticsLog.shared.record(category: .websocket, level: .warning, title: "WebSocket 断开，准备重连") }
        case let .resumed(replayed, gap):
            if gap {
                recentWebSocketMessageIdsBySessionKey = [:]
            }
            HCDiagnosticsLog.shared.record(
                category: .websocket,
                level: gap ? .warning : .info,
                title: gap ? "WS 断点续传存在缺口（已补发 \(replayed) 帧）" : "WS 无损断点续传（补发 \(replayed) 帧）"
            )
            resume.handle(.socketResumed(gap: gap))
        case let .newMessage(chatJid, message):
            recordRecentWebSocketMessage(id: message.id, for: chatJid)
            recordLiveMessageArrival(id: message.id, sendKey: message.sendKey, for: chatJid)
            if message.hasTrace == true, let turn = message.turnId {
                scheduleSocketSyncTask { [weak self] in
                    guard let self, scope.isActive else { return }
                    await self.loadInboxTrace(chatJid: chatJid, turnId: turn)
                }
            }
            if message.isSystemMessage {
                reconcileIncomingMessage(message, in: chatJid)
                if message.content == "query_interrupted" {
                    stoppingSessionKeys.remove(chatJid)
                    runnerStates[chatJid] = "idle"
                    let (wsJid, sid) = SessionAddress.split(chatJid)
                    if let sid { markSessionIdleLocally(workspaceJid: wsJid, sessionId: sid) }
                }
            } else if message.isFromMe {
                let finishesReply = Self.isTerminalAssistantSourceKind(message.sourceKind)
                let isScheduledResult = message.sourceKind == "scheduled_task_result"
                let activeRunId = activeRunIdBySessionKey[chatJid]
                let matchesCurrentRun = activeRunId == nil
                    || message.deliveryRunId == nil
                    || message.deliveryRunId?.isEmpty == true
                    || activeRunId == message.deliveryRunId
                let settlesActiveRun = finishesReply && !isScheduledResult && matchesCurrentRun

                if settlesActiveRun {
                    flushPendingStreamDeltas(for: chatJid)
                }
                var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
                let enriched: ChatMessage
                if message.steps == nil, !reducer.steps.isEmpty, settlesActiveRun {
                    enriched = message.with { $0.steps = reducer.steps }
                } else {
                    enriched = message
                }
                reconcileIncomingMessage(enriched, in: chatJid)
                if finishesReply {
                    completedReplyGenerationBySessionKey[chatJid, default: 0] &+= 1
                }
                if settlesActiveRun {
                    // Cancel ONLY the delayed retry polling loop — Pass 0's follow-ups and
                    // context-usage requests run in an independent socketSyncTask so they finish
                    // updating the queued tray and context meter even when WS new_message wins the race.
                    postCompletionRetryTasksBySessionKey.removeValue(forKey: chatJid)?.cancel()
                    stoppingSessionKeys.remove(chatJid)
                    cancelInterruptFallback(for: chatJid)
                    if chatJid == activeSessionKey && !message.isInterruptedPartial {
                        HCHaptics.success()
                    }
                    reducer.reset()
                    reducerBySessionKey[chatJid] = reducer
                    activeRunIdBySessionKey[chatJid] = nil
                    runnerStates[chatJid] = "idle"
                    let (wsJid, sid) = SessionAddress.split(chatJid)
                    if let sid { markSessionIdleLocally(workspaceJid: wsJid, sessionId: sid) }
                }
            } else {
                reconcileIncomingMessage(message, in: chatJid)
            }
        case let .messageDeleted(chatJid, messageId):
            sharedData.threadLedger.addTombstone(messageId, for: chatJid, at: now())
            if var recent = recentWebSocketMessageIdsBySessionKey[chatJid] {
                recent.removeAll { $0 == messageId }
                recentWebSocketMessageIdsBySessionKey[chatJid] = recent
            }
            sharedData.liveMessageArrivalGenBySessionKey[chatJid]?.removeValue(forKey: messageId)
            if var list = messagesBySessionKey[chatJid] {
                list.removeAll { $0.id == messageId }
                messagesBySessionKey[chatJid] = list
                markAuthoritativeMessageReconcile(for: chatJid)
                serverConfirmedSessions.insert(chatJid)
                persistCachedMessages(for: chatJid)
            }
            if var queued = followUpsBySessionKey[chatJid] {
                queued.removeAll { $0.id == messageId }
                followUpsBySessionKey[chatJid] = queued
            }
        case let .messageTrace(chatJid, messageId, turnId):
            scheduleSocketSyncTask { [weak self] in
                guard let self, scope.isActive else { return }
                await self.loadInboxTrace(chatJid: chatJid, turnId: turnId)
            }
            if var list = messagesBySessionKey[chatJid],
               let idx = list.firstIndex(where: { $0.id == messageId }) {
                list[idx] = list[idx].with {
                    $0.turnId = $0.turnId ?? turnId
                    $0.hasTrace = true
                }
                messagesBySessionKey[chatJid] = list
            }
        case let .streamEvent(chatJid, payload):
            if payload.eventType == "status", payload.statusText == "interrupted" {
                flushPendingStreamDeltas(for: chatJid)
                stoppingSessionKeys.remove(chatJid)
                runnerStates[chatJid] = "idle"
                let (wsJid, sid) = SessionAddress.split(chatJid)
                if let sid { markSessionIdleLocally(workspaceJid: wsJid, sessionId: sid) }
                var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
                if reducer.isStreaming || !reducer.partialText.isEmpty || !reducer.steps.isEmpty {
                    reducer.freezeForInterrupt()
                    reducerBySessionKey[chatJid] = reducer
                    scheduleInterruptFallback(for: chatJid, scope: scope)
                } else {
                    cancelInterruptFallback(for: chatJid)
                }
                return
            }
            if let runId = payload.runId, !runId.isEmpty {
                // The standard server labels deltas with the exact run ID. Adopt a
                // new run before applying its first delta, even if run_started is late.
                if activeRunIdBySessionKey[chatJid] != runId,
                   startedRunIdsBySessionKey[chatJid]?.contains(runId) == true { return }
                startRun(chatJid: chatJid, runId: runId)
            }
            // Keep a stopped card frozen until its terminal message arrives or a new run starts.
            if reducerBySessionKey[chatJid]?.isInterrupted == true {
                return
            }
            flushPendingStreamDeltas(for: chatJid)
            var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            reducer.apply(payload, nowMs: now().timeIntervalSince1970 * 1000)
            reducerBySessionKey[chatJid] = reducer
        case let .activeRunSnapshot(runs, queuedChatJids, waits):
            // Flush before replacing run ids, or late deltas of a finished run are dropped.
            flushAllPendingStreamDeltas()
            usageLimitWaits = Dictionary(waits.filter { $0.resumeAt != nil }.map { ($0.sessionKey, $0) }, uniquingKeysWith: { _, new in new })
            let previouslyActiveRunIds = activeRunIdBySessionKey
            let previouslyActiveKeys = Set(previouslyActiveRunIds.keys)
            var nextRunnerStates = Dictionary(runs.map { ($0.chatJid, "running") }, uniquingKeysWith: { _, latest in latest })
            for (jid, sessions) in sessionsByWorkspace { for s in sessions where s.isRunning { let k = SessionAddress.runtimeJid(workspaceJid: jid, sessionId: s.id); if nextRunnerStates[k] == nil { nextRunnerStates[k] = "idle" } } }
            if runnerStates != nextRunnerStates { runnerStates = nextRunnerStates }
            if !sharedData.hasSyncedActiveRunSnapshot { sharedData.hasSyncedActiveRunSnapshot = true }
            let activeMap = Dictionary(runs.map { ($0.chatJid, $0) }, uniquingKeysWith: { _, latest in latest })
            let activeOrQueued = Set(runs.map(\.chatJid)).union(queuedChatJids)

            for run in runs {
                let parsedStart = run.startedAt.flatMap(HCISO8601.date(from:)) ?? Date()
                startRun(chatJid: run.chatJid, runId: run.runId)
                var reducer = reducerBySessionKey[run.chatJid] ?? StreamTurnReducer()
                reducer.start(startedAt: parsedStart)
                reducerBySessionKey[run.chatJid] = reducer
            }
            activeRunIdBySessionKey = Dictionary(runs.map { ($0.chatJid, $0.runId) }, uniquingKeysWith: { _, latest in latest })
            let candidateKeys = previouslyActiveKeys.union(reducerBySessionKey.keys)
            var idleTransitionKeys: [String] = []
            for key in candidateKeys {
                // Keep a frozen interrupted turn untouched so its `interrupt_partial` message
                // or 10s interrupt fallback handles settlement cleanly.
                if reducerBySessionKey[key]?.isInterrupted == true {
                    continue
                }
                let wasStreaming = reducerBySessionKey[key]?.isStreaming == true || previouslyActiveKeys.contains(key)
                if wasStreaming && !activeOrQueued.contains(key) && activeMap[key] == nil {
                    flushPendingStreamDeltas(for: key)
                    if var reducer = reducerBySessionKey[key] {
                        reducer.finish()
                        let pendingText = reducer.partialText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !pendingText.isEmpty {
                            reconcileAgentReply(
                                chatJid: key,
                                text: reducer.partialText,
                                runId: previouslyActiveRunIds[key],
                                steps: reducer.steps.isEmpty ? nil : reducer.steps
                            )
                            reducer.reset()
                        }
                        reducerBySessionKey[key] = reducer
                    }
                    idleTransitionKeys.append(key)
                }
            }
            // Prioritize the currently visible session and cap background post-completion syncs
            // so reconnecting after many idle background runs does not trigger an N*3 request burst.
            var keysToSync: [String] = []
            if let activeKey = activeSessionKey, idleTransitionKeys.contains(activeKey) {
                keysToSync.append(activeKey)
            }
            let backgroundLimit = 3
            let maxSyncCount = keysToSync.isEmpty ? backgroundLimit : backgroundLimit + 1
            for key in idleTransitionKeys.sorted() where key != activeSessionKey {
                if keysToSync.count >= maxSyncCount {
                    break
                }
                keysToSync.append(key)
            }
            for key in keysToSync {
                schedulePostCompletionSync(for: key, scope: scope)
            }
        case let .streamSnapshot(chatJid, runId, snapshot):
            guard Self.shouldRestoreStreamSnapshot(
                runId: runId,
                activeRunId: activeRunIdBySessionKey[chatJid],
                runnerState: runnerStates[chatJid]
            ) else { return }
            flushPendingStreamDeltas(for: chatJid)
            startRun(chatJid: chatJid, runId: runId)
            var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            reducer.applySnapshot(
                snapshot,
                requestedAt: sharedData.lastWebSocketConnectedAt,
                nowMs: now().timeIntervalSince1970 * 1000
            )
            reducerBySessionKey[chatJid] = reducer
        case let .followUpUpdate(chatJid, items, transition):
            followUpsBySessionKey[chatJid] = keepingAcceptedPromotions(items, chatJid: chatJid)
            if let transition {
                applyFollowUpTransitionToMessages(chatJid: chatJid, transition: transition)
            }
            syncFollowUpContentIntoMessages(chatJid: chatJid, items: items)
            if let transition, transition.deliveryStatus == "released" {
                let list = messagesBySessionKey[chatJid] ?? []
                if !list.contains(where: { $0.id == transition.id }), let client = apiClient {
                    let (wsJid, sid) = SessionAddress.split(chatJid)
                    if let sid {
                        scheduleSocketSyncTask { [weak self] in
                            guard let self, scope.isActive, self.apiClient === client else { return }
                            let liveGen = self.currentLiveMessageGen(for: chatJid)
                            let ticket = self.sharedData.threadLedger.beginFetch(for: chatJid, at: self.now())
                            if let page = try? await client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid),
                               scope.isActive, self.apiClient === client {
                                _ = self.reconcileLatestMessagesPage(
                                    fresh: page.messages, hasMore: page.hasMore, for: chatJid,
                                    startedAtLiveGen: liveGen, ticket: ticket
                                )
                            }
                        }
                    }
                }
            }
        case let .runStarted(chatJid, runId):
            usageLimitWaits[chatJid] = nil
            if runnerStates[chatJid] != "running" { runnerStates[chatJid] = "running" }
            startRun(chatJid: chatJid, runId: runId)
        case let .agentReply(chatJid, text, runId):
            if let runId, let active = activeRunIdBySessionKey[chatJid], !runId.isEmpty, runId != active {
                // Persist the older reply without finishing or consuming the active run's steps.
                if !text.isEmpty { reconcileAgentReply(chatJid: chatJid, text: text, runId: runId, steps: nil) }
                return
            }
            flushPendingStreamDeltas(for: chatJid)
            var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            reducer.finish()
            let finalText = text.isEmpty ? reducer.partialText : text
            if !finalText.isEmpty || !reducer.steps.isEmpty {
                reconcileAgentReply(
                    chatJid: chatJid,
                    text: finalText,
                    runId: runId,
                    steps: reducer.steps.isEmpty ? nil : reducer.steps
                )
            }
            reducer.reset()
            reducerBySessionKey[chatJid] = reducer
        case let .runFinished(chatJid, runId):
            if let runId,
               let activeId = activeRunIdBySessionKey[chatJid],
               !runId.isEmpty && !activeId.isEmpty && runId != activeId {
                // A newer queued run has already started. Leave the active reducer intact,
                // but still sync messages & follow-ups so the finished run's persisted reply lands.
                schedulePostCompletionSync(for: chatJid, scope: scope)
                return
            }
            flushPendingStreamDeltas(for: chatJid)
            stoppingSessionKeys.remove(chatJid)
            cancelInterruptFallback(for: chatJid)
            activeRunIdBySessionKey[chatJid] = nil
            if runnerStates[chatJid] != "idle" { runnerStates[chatJid] = "idle" }
            let (finishedWsJid, finishedSid) = SessionAddress.split(chatJid)
            if let finishedSid { markSessionIdleLocally(workspaceJid: finishedWsJid, sessionId: finishedSid) }
            // Server often emits `run_finished` slightly before `new_message` / `agent_reply`.
            // Promote any un-committed streamed text/steps into a synthetic reply instead of
            // blanking the screen, then reconcile with the persisted DB record on fetch.
            if var reducer = reducerBySessionKey[chatJid] {
                let wasInterrupted = reducer.isInterrupted
                reducer.finish()
                let pendingText = reducer.partialText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !pendingText.isEmpty {
                    reconcileAgentReply(
                        chatJid: chatJid,
                        text: reducer.partialText,
                        runId: runId,
                        steps: reducer.steps.isEmpty ? nil : reducer.steps
                    )
                    reducer.reset()
                } else if wasInterrupted {
                    reducer.reset()
                }
                reducerBySessionKey[chatJid] = reducer
            }
            if sharedData.systemRunFailures[chatJid] != true {
                sharedData.systemRunFailureAt.removeValue(forKey: chatJid)
                let isCurrentlyViewing = (activeSessionKey == chatJid && selectedTab == .chat)
                    || (sharedData.resume.sceneRegistry?.visibleSessionKeys.contains(chatJid) == true)
                if !isCurrentlyViewing {
                    sharedData.systemUnreadCompletedAt[chatJid] = now()
                }
            }
            schedulePostCompletionSync(for: chatJid, scope: scope)
        case let .agentError(chatJid, message):
            sharedData.systemRunFailures[chatJid] = true
            sharedData.systemRunFailureAt[chatJid] = now()
            sharedData.systemAcknowledgedFailureAt.removeValue(forKey: chatJid)
            sharedData.systemUnreadCompletedAt.removeValue(forKey: chatJid)
            stoppingSessionKeys.remove(chatJid)
            cancelInterruptFallback(for: chatJid)
            runnerStates[chatJid] = "idle"
            flushPendingStreamDeltas(for: chatJid)
            let runId = activeRunIdBySessionKey.removeValue(forKey: chatJid)
            var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            reducer.finish()
            let id = runId.flatMap { $0.isEmpty ? nil : "reply-\($0)" } ?? "reply-\(UUID().uuidString)"
            let failed = ChatMessage(id: id, chatJid: chatJid, sender: "assistant", senderName: "HappyClaw",
                content: reducer.partialText, timestamp: Self.monotonicTimestamp(after: messagesBySessionKey[chatJid]?.map(\.displayTimestamp).filter { !$0.isEmpty }.max()),
                isFromMe: true, turnId: runId, deliveryRunId: runId, steps: reducer.steps)
            appendMessageIfNeeded(failed, to: chatJid)
            interruptedReplyErrors[id] = message
            reducer.reset()
            reducerBySessionKey[chatJid] = reducer
            if chatJid == activeSessionKey {
                chatError = message
            }
        }
    }

    /// The server pushes `stream_snapshot` right after `active_run_snapshot` on every (re)connect, but its
    /// snapshot map can outlive the run (e.g. `run_finished` whose runId no longer matched the server's
    /// projection). Restoring such a snapshot revived a finished conversation as "正在思考与生成回复…"
    /// until the next reconnect or the 30-minute server-side expiry. Only restore a run the server has just
    /// reported live: its runId must be the active run; without a runId the runner must be running.
    nonisolated static func shouldRestoreStreamSnapshot(runId: String?, activeRunId: String?, runnerState: String?) -> Bool {
        if let runId, !runId.isEmpty {
            return activeRunId == runId
        }
        return runnerState == "running"
    }

    static func isTerminalAssistantSourceKind(_ sourceKind: String?) -> Bool {
        guard let sourceKind, !sourceKind.isEmpty else { return true }
        switch sourceKind {
        case "sdk_final",
             "proactive_sdk_fallback",
             "interrupt_partial",
             "overflow_partial",
             "compact_partial",
             "scheduled_task_result",
             "legacy":
            return true
        default:
            return false
        }
    }

    /// Tracks the 16 most recent live WebSocket message IDs per session so a concurrent REST tail
    /// fetch cannot drop a message whose timestamp ties `newestFreshTs`. 16 comfortably covers any
    /// burst of live frames arriving during a single REST round-trip while bounding memory.
    func recordRecentWebSocketMessage(id: String, for chatJid: String) {
        var recent = recentWebSocketMessageIdsBySessionKey[chatJid, default: []]
        if let idx = recent.firstIndex(of: id) {
            recent.remove(at: idx)
        }
        recent.append(id)
        if recent.count > 16 {
            recent = Array(recent.suffix(16))
        }
        recentWebSocketMessageIdsBySessionKey[chatJid] = recent
    }

    func latestPersistedTerminalAssistantMessageId(for chatJid: String) -> String? {
        messagesBySessionKey[chatJid]?.last(where: { msg in
            msg.isFromMe
                && !msg.id.hasPrefix("reply-")
                && Self.isTerminalAssistantSourceKind(msg.sourceKind)
        })?.id
    }

    /// Low-latency post-completion sync:
    /// 1. Pass 0 runs in an independent `socketSyncTasks` entry (never cancelled by a racing WS
    ///    `new_message`) and fires `/messages`, `/follow-ups`, and `/context-usage` concurrently,
    ///    applying `/messages` first for minimal latency while still completing `/follow-ups` and
    ///    `/context-usage` updates.
    /// 2. Only the delayed retry loop lives in `postCompletionRetryTasksBySessionKey[chatJid]`, so
    ///    an incoming terminal WS `new_message` cancels redundant retry polling without aborting
    ///    Pass 0's `/follow-ups` or `/context-usage` refresh.
    func schedulePostCompletionSync(for chatJid: String, scope: AccountTaskScope? = nil) {
        let scope = scope ?? taskScope
        guard let client = apiClient else { return }
        let (wsJid, sid) = SessionAddress.split(chatJid)
        guard let sid else { return }

        let startingReplyGen = completedReplyGenerationBySessionKey[chatJid, default: 0]
        let startingPersistedAssistantId = latestPersistedTerminalAssistantMessageId(for: chatJid)

        @MainActor
        func applyMessagesPage(
            _ page: (messages: [ChatMessage], hasMore: Bool)?,
            startedAtLiveGen: UInt64,
            ticket: ThreadStateLedger.FetchTicket
        ) {
            guard let page, scope.isActive, self.apiClient === client else { return }
            _ = self.reconcileLatestMessagesPage(
                fresh: page.messages, hasMore: page.hasMore, for: chatJid,
                startedAtLiveGen: startedAtLiveGen, ticket: ticket
            )
        }

        @MainActor
        func applyFollowUps(_ rawItems: [QueuedFollowUp]?) {
            guard let rawItems, scope.isActive, self.apiClient === client else { return }
            self.followUpsBySessionKey[chatJid] = self.keepingAcceptedPromotions(rawItems, chatJid: chatJid)
            self.syncFollowUpContentIntoMessages(chatJid: chatJid, items: self.followUpsBySessionKey[chatJid] ?? [])
        }

        @MainActor
        func isSettled() -> Bool {
            if self.completedReplyGenerationBySessionKey[chatJid, default: 0] != startingReplyGen {
                return true
            }
            if self.syntheticReplyIdBySessionKey[chatJid] != nil {
                return false
            }
            return self.latestPersistedTerminalAssistantMessageId(for: chatJid) != startingPersistedAssistantId
        }

        // Pass 0: tracked under `taskScope` & `socketSyncTasks` so only session close cancels it.
        let pass0TaskId = UUID()
        let pass0Task = taskScope.spawn { [weak self] in
            defer { self?.socketSyncTasks.removeValue(forKey: pass0TaskId) }
            guard let self, scope.isActive, self.apiClient === client else { return }

            let pass0LiveGen = self.currentLiveMessageGen(for: chatJid)
            let pass0Ticket = self.sharedData.threadLedger.beginFetch(for: chatJid, at: self.now())
            async let pageTask = try? client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid)
            async let followUpsTask = try? client.fetchFollowUps(chatJid: chatJid)
            async let contextTask = try? client.fetchContextUsage(workspaceJid: wsJid, sessionId: sid)

            applyMessagesPage(await pageTask, startedAtLiveGen: pass0LiveGen, ticket: pass0Ticket)
            applyFollowUps(await followUpsTask)
            if let ctx = await contextTask, scope.isActive, self.apiClient === client {
                self.contextUsageBySessionKey[chatJid] = ctx
            }
        }
        socketSyncTasks[pass0TaskId] = pass0Task

        // Delayed retry loop: cancelled immediately when WS `new_message` settles the reply.
        postCompletionRetryTasksBySessionKey.removeValue(forKey: chatJid)?.cancel()
        postCompletionRetryTasksBySessionKey[chatJid] = taskScope.spawnKeyed("post-completion:\(chatJid)") { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.postCompletionRetryTasksBySessionKey[chatJid] = nil
                }
            }

            await pass0Task.value
            guard scope.isActive, self.apiClient === client, !isSettled() else { return }

            // Bounded follow-up passes when `run_finished` raced ahead of DB write / WS `new_message`.
            for delay in self.completionSyncDelays {
                try? await Task.sleep(for: delay)
                guard scope.isActive, self.apiClient === client, !isSettled() else { return }

                let retryLiveGen = self.currentLiveMessageGen(for: chatJid)
                let retryTicket = self.sharedData.threadLedger.beginFetch(for: chatJid, at: self.now())
                async let retryPage = try? client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid)
                async let retryFollowUps = try? client.fetchFollowUps(chatJid: chatJid)
                applyMessagesPage(await retryPage, startedAtLiveGen: retryLiveGen, ticket: retryTicket)
                applyFollowUps(await retryFollowUps)
                if isSettled() { return }
            }
        }
    }

    func scheduleSocketSyncTask(_ operation: @escaping @MainActor () async -> Void) {
        let scope = taskScope
        let taskId = UUID()
        socketSyncTasks[taskId] = taskScope.spawn { [weak self] in
            defer { self?.socketSyncTasks.removeValue(forKey: taskId) }
            guard self != nil, scope.isActive else { return }
            await operation()
        }
    }

    func flushPendingStreamDeltas(for chatJid: String) {
        activeEventRouter.flushStreamDeltas(for: chatJid)
    }

    func flushAllPendingStreamDeltas() { activeEventRouter.flushAllStreamDeltas() }

    func reconcileIncomingMessage(_ message: ChatMessage, in key: String) {
        reconcilePendingEcho(message)
        var list = messagesBySessionKey[key] ?? []
        if let existingIndex = list.firstIndex(where: { $0.id == message.id }) {
            list[existingIndex] = mergeMessage(incoming: message, existing: list[existingIndex])
            messagesBySessionKey[key] = list
            schedulePersistCachedMessages(for: key)
            return
        }

        if message.isFromMe {
            let isTerminal = Self.isTerminalAssistantSourceKind(message.sourceKind)
            if isTerminal, let syntheticIndex = matchingSyntheticReplyIndex(for: message, in: list) {
                let replacedId = list[syntheticIndex].id
                list[syntheticIndex] = mergeMessage(incoming: message, existing: list[syntheticIndex])
                messagesBySessionKey[key] = list
                if syntheticReplyIdBySessionKey[key] == replacedId {
                    syntheticReplyIdBySessionKey[key] = list.last(where: { $0.isFromMe && $0.id.hasPrefix("reply-") })?.id
                }
                schedulePersistCachedMessages(for: key)
                return
            }

            list.append(message)
            messagesBySessionKey[key] = list
            if isTerminal && message.sourceKind != "scheduled_task_result" {
                unmatchedAssistantMessageIdBySessionKey[key] = message.id
            }
            schedulePersistCachedMessages(for: key)
            return
        }

        if let clientMessageId = message.clientMessageId, !clientMessageId.isEmpty,
           let localIndex = list.firstIndex(where: { $0.id.hasPrefix("local-") && $0.clientMessageId == clientMessageId }) {
            list[localIndex] = mergeMessage(incoming: message, existing: list[localIndex])
            messagesBySessionKey[key] = list
            syntheticReplyIdBySessionKey[key] = nil
            unmatchedAssistantMessageIdBySessionKey[key] = nil
            schedulePersistCachedMessages(for: key)
            return
        }

        syntheticReplyIdBySessionKey[key] = nil
        unmatchedAssistantMessageIdBySessionKey[key] = nil
        // Only an exact `clientMessageId` settles a pending outbox entry; an untagged same-text echo
        // temporarily hides an in-flight dispatched bubble so a failed HTTP send remains recoverable.
        if let cid = message.clientMessageId, !cid.isEmpty {
            if pendingOutgoing[cid] != nil { acknowledgePendingMessage(cid) }
        } else if let matchedId = PendingOutgoingMessage.matchUntaggedEcho(
            message, in: pendingOutgoing, sessionKey: key, currentUserId: currentUser?.id
        ) {
            pendingOutgoing[matchedId]?.hiddenByTextEcho = true
        }
        list.append(message)
        messagesBySessionKey[key] = list
        schedulePersistCachedMessages(for: key)
    }

    func reconcileAgentReply(
        chatJid key: String,
        text: String,
        runId: String?,
        steps: [StreamingStep]?
    ) {
        var list = messagesBySessionKey[key] ?? []
        let syntheticId = runId.flatMap { $0.isEmpty ? nil : "reply-\($0)" } ?? "reply-\(UUID().uuidString)"
        let syntheticTimestamp = Self.monotonicTimestamp(after: list.map(\.displayTimestamp).filter { !$0.isEmpty }.max())
        let synthetic = ChatMessage(
            id: syntheticId,
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: text,
            timestamp: syntheticTimestamp,
            isFromMe: true,
            turnId: runId,
            deliveryRunId: runId,
            steps: steps
        )

        if let unmatchedId = unmatchedAssistantMessageIdBySessionKey[key],
           let existingIndex = list.lastIndex(where: { $0.id == unmatchedId }),
           Self.canReplaceSyntheticReply(synthetic: synthetic, incoming: list[existingIndex]),
           messagesRepresentSameAssistantReply(list[existingIndex], synthetic) {
            list[existingIndex] = mergeMessage(incoming: list[existingIndex], existing: synthetic)
            messagesBySessionKey[key] = list
            unmatchedAssistantMessageIdBySessionKey[key] = nil
            schedulePersistCachedMessages(for: key)
            return
        }

        if let existingIndex = list.firstIndex(where: { $0.id == synthetic.id }) {
            list[existingIndex] = mergeMessage(incoming: synthetic, existing: list[existingIndex])
            messagesBySessionKey[key] = list
            syntheticReplyIdBySessionKey[key] = synthetic.id
            recordLiveMessageArrival(id: synthetic.id, sendKey: synthetic.sendKey, for: key)
            return
        }

        list.append(synthetic)
        messagesBySessionKey[key] = list
        syntheticReplyIdBySessionKey[key] = synthetic.id
        recordLiveMessageArrival(id: synthetic.id, sendKey: synthetic.sendKey, for: key)
    }

    static func canReplaceSyntheticReply(synthetic: ChatMessage, incoming: ChatMessage) -> Bool {
        guard incoming.isFromMe, Self.isTerminalAssistantSourceKind(incoming.sourceKind) else {
            return false
        }
        // Scheduled task results are independent out-of-band messages and must never swallow a live turn's synthetic reply.
        if incoming.sourceKind == "scheduled_task_result" {
            return false
        }
        if let sRun = synthetic.deliveryRunId, !sRun.isEmpty,
           let iRun = incoming.deliveryRunId, !iRun.isEmpty,
           sRun != iRun {
            return false
        }
        return true
    }

    func matchingSyntheticReplyIndex(for incoming: ChatMessage, in list: [ChatMessage]) -> Int? {
        let lastUserIndex = list.lastIndex(where: { !$0.isFromMe }) ?? -1
        let candidateIndices = list.indices.filter { idx in
            idx > lastUserIndex && list[idx].isFromMe && list[idx].id.hasPrefix("reply-")
        }
        guard !candidateIndices.isEmpty else { return nil }

        // 1. Exact match by deliveryRunId, turnId, or trimmed content across all unreplaced synthetics.
        if let exactIdx = candidateIndices.last(where: { idx in
            Self.canReplaceSyntheticReply(synthetic: list[idx], incoming: incoming)
                && messagesRepresentSameAssistantReply(list[idx], incoming)
        }) {
            return exactIdx
        }

        // 2. Unique prefix match when streamed text was slightly truncated before final persistence.
        let incomingTrimmed = incoming.content.trimmingCharacters(in: .whitespacesAndNewlines)
        if !incomingTrimmed.isEmpty {
            let prefixMatches = candidateIndices.filter { idx in
                guard Self.canReplaceSyntheticReply(synthetic: list[idx], incoming: incoming) else { return false }
                let syntheticTrimmed = list[idx].content.trimmingCharacters(in: .whitespacesAndNewlines)
                return !syntheticTrimmed.isEmpty && (incomingTrimmed.hasPrefix(syntheticTrimmed) || syntheticTrimmed.hasPrefix(incomingTrimmed))
            }
            if prefixMatches.count == 1 {
                return prefixMatches[0]
            }
        }

        // 3. Single-synthetic fallback: only safe when there is exactly ONE unreplaced synthetic
        //    after the last user message (refuses blind tail replacement across consecutive runs).
        if candidateIndices.count == 1,
           Self.canReplaceSyntheticReply(synthetic: list[candidateIndices[0]], incoming: incoming) {
            return candidateIndices[0]
        }

        return nil
    }

    func messagesRepresentSameAssistantReply(_ lhs: ChatMessage, _ rhs: ChatMessage) -> Bool {
        if let lhsRun = lhs.deliveryRunId, !lhsRun.isEmpty,
           let rhsRun = rhs.deliveryRunId, !rhsRun.isEmpty {
            return lhsRun == rhsRun
        }
        if let lhsTurn = lhs.turnId, !lhsTurn.isEmpty, lhsTurn == rhs.turnId {
            return true
        }
        let lhsText = lhs.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhsText = rhs.content.trimmingCharacters(in: .whitespacesAndNewlines)
        return !lhsText.isEmpty && lhsText == rhsText
    }

    func mergeMessage(incoming: ChatMessage, existing: ChatMessage) -> ChatMessage {
        if let error = interruptedReplyErrors.removeValue(forKey: existing.id) { interruptedReplyErrors[incoming.id] = error }
        let resolvedSteps: [StreamingStep]?
        if let incomingSteps = incoming.steps, !incomingSteps.isEmpty {
            resolvedSteps = incomingSteps
        } else {
            resolvedSteps = existing.steps
        }
        let resolvedAttachments: [MessageAttachment]?
        if let incomingAttachments = incoming.attachments, !incomingAttachments.isEmpty {
            resolvedAttachments = incomingAttachments
        } else {
            resolvedAttachments = existing.attachments
        }
        return ChatMessage(
            id: incoming.id,
            chatJid: incoming.chatJid,
            sender: incoming.sender,
            senderName: incoming.senderName,
            content: incoming.content.isEmpty ? existing.content : incoming.content,
            timestamp: incoming.timestamp,
            isFromMe: incoming.isFromMe,
            turnId: incoming.turnId ?? existing.turnId,
            hasTrace: incoming.hasTrace ?? existing.hasTrace,
            deliveryStatus: incoming.deliveryStatus ?? existing.deliveryStatus,
            deliveryMode: incoming.deliveryMode ?? existing.deliveryMode,
            deliveryUpdatedAt: incoming.deliveryUpdatedAt ?? existing.deliveryUpdatedAt,
            deliveryRunId: incoming.deliveryRunId ?? existing.deliveryRunId,
            clientMessageId: incoming.clientMessageId ?? existing.clientMessageId,
            sourceKind: incoming.sourceKind ?? existing.sourceKind,
            finalizationReason: incoming.finalizationReason ?? existing.finalizationReason,
            steps: resolvedSteps,
            attachments: resolvedAttachments,
            workflowRuns: incoming.workflowRuns ?? existing.workflowRuns,
            ingestSequence: incoming.ingestSequence ?? existing.ingestSequence
        )
    }

    /// Reconciles an authoritative latest message page from the server (`/hydrate` or `/messages`)
    /// through `ThreadStateLedger.reconcileSnapshot` (timestamp recency fence + out-of-order
    /// `FetchTicket` rejection + tombstone & live-write protection).
    @discardableResult
    func reconcileLatestMessagesPage(
        fresh: [ChatMessage],
        hasMore: Bool,
        for key: String,
        startedAtLiveGen: UInt64? = nil,
        ticket: ThreadStateLedger.FetchTicket? = nil
    ) -> [ChatMessage] {
        let rawExisting = messagesBySessionKey[key] ?? []
        let inFlightLiveIds: Set<String>
        if let startedAtLiveGen {
            let arrivals = sharedData.liveMessageArrivalGenBySessionKey[key] ?? [:]
            inFlightLiveIds = Set(arrivals.compactMap { $0.value > startedAtLiveGen ? $0.key : nil })
        } else {
            inFlightLiveIds = Set(recentWebSocketMessageIdsBySessionKey[key] ?? [])
        }
        let extraLiveIds = fresh.isEmpty ? inFlightLiveIds : inFlightLiveIds.union(recentWebSocketMessageIdsBySessionKey[key] ?? [])
        let placeholderIds = cachePlaceholderIdsBySessionKey[key] ?? []
        let requestedAt = ticket?.requestedAt ?? now()
        let result = sharedData.threadLedger.reconcileSnapshot(
            prev: rawExisting,
            snapshot: fresh,
            requestedAt: requestedAt,
            for: key,
            hasMore: hasMore,
            placeholderIds: placeholderIds,
            ticket: ticket,
            activeSyntheticId: syntheticReplyIdBySessionKey[key],
            extraInFlightLiveIds: extraLiveIds,
            canReplaceSynthetic: { Self.canReplaceSyntheticReply(synthetic: $0, incoming: $1) },
            mergeMessage: { self.mergeMessage(incoming: $0, existing: $1) }
        )
        if result.isStale {
            return rawExisting
        }
        for message in fresh { reconcilePendingEcho(message) }
        let lost = sharedData.threadLedger.findIllegitimatelyLostMessages(prev: rawExisting, next: result.messages, for: key, now: now())
        if !lost.isEmpty {
            HCDiagnosticSink.record(category: .websocket, level: .warning, title: "ThreadStateLedger VanishGuard triggered",
                                    detail: "session=\(key) lost=\(lost.map(\.id).joined(separator: ","))")
        }

        markAuthoritativeMessageReconcile(for: key)
        cachePlaceholderIdsBySessionKey.removeValue(forKey: key)
        serverConfirmedSessions.insert(key)
        let merged = result.messages
        let mergedIds = Set(merged.map(\.id))
        let freshIds = Set(fresh.map(\.id))

        if var recent = recentWebSocketMessageIdsBySessionKey[key] {
            if fresh.isEmpty {
                recent.removeAll { !mergedIds.contains($0) }
            } else {
                recent.removeAll { freshIds.contains($0) }
            }
            recentWebSocketMessageIdsBySessionKey[key] = recent.isEmpty ? nil : recent
        }
        if let sid = syntheticReplyIdBySessionKey[key], !mergedIds.contains(sid) {
            syntheticReplyIdBySessionKey[key] = nil
        }
        if let uid = unmatchedAssistantMessageIdBySessionKey[key], !mergedIds.contains(uid) {
            unmatchedAssistantMessageIdBySessionKey[key] = nil
        }
        messagesBySessionKey[key] = merged

        if fresh.isEmpty {
            hasMoreMessagesBySessionKey[key] = false
            if merged.contains(where: { !Self.isEphemeralMessage($0) }) {
                persistCachedMessages(for: key)
            } else {
                evictCachedMessages(for: key)
                activeEventRouter.enqueueMessagesPageCommit(sessionKey: key, messages: [], replaceAll: true)
            }
            return merged
        }

        let nonEmptyFreshTs = fresh.map(\.displayTimestamp).filter { !$0.isEmpty }
        let oldestFreshTs = nonEmptyFreshTs.min()
        let newestFreshTs = nonEmptyFreshTs.max()
        let existingNonPlaceholder = rawExisting.filter { !(placeholderIds.contains($0.id) && !freshIds.contains($0.id)) }
        let existingHasOverlap = existingNonPlaceholder.contains { old in
            guard !Self.isEphemeralMessage(old) else { return false }
            if freshIds.contains(old.id) { return true }
            if let oldestFreshTs, let newestFreshTs {
                return old.displayTimestamp >= oldestFreshTs && old.displayTimestamp <= newestFreshTs
            }
            return false
        }
        let existingHadOlderHistory = oldestFreshTs.map { oldest in
            existingNonPlaceholder.contains { !Self.isEphemeralMessage($0) && $0.displayTimestamp < oldest }
        } ?? false
        let preservedOlderHistory = hasMore && existingHasOverlap && existingHadOlderHistory

        activeEventRouter.enqueueMessagesPageCommit(sessionKey: key, messages: fresh)
        hasMoreMessagesBySessionKey[key] = !hasMore ? false : (preservedOlderHistory ? (hasMoreMessagesBySessionKey[key] ?? true) : true)
        persistCachedMessages(for: key)
        return merged
    }

    /// Thin compatibility wrapper delegating directly to `ThreadStateLedger.reconcileSnapshot`
    /// so every unit test exercises the exact same merge engine as `reconcileLatestMessagesPage`.
    func mergeMessageLists(
        fresh: [ChatMessage],
        existing: [ChatMessage],
        hasMore: Bool? = nil,
        sessionKey: String? = nil,
        inFlightLiveIds: Set<String> = [],
        hasAuthoritativeLiveGen: Bool = false
    ) -> [ChatMessage] {
        for message in fresh { reconcilePendingEcho(message) }
        if fresh.isEmpty && hasMore == nil { return existing }
        let targetKey = sessionKey ?? "__merge_ephemeral__"
        let recentWsIds = Set(sessionKey.flatMap { recentWebSocketMessageIdsBySessionKey[$0] } ?? [])
        let activeSyntheticId = sessionKey.flatMap { syntheticReplyIdBySessionKey[$0] }
            ?? syntheticReplyIdBySessionKey.values.first
        var scratch = sharedData.threadLedger
        let result = scratch.reconcileSnapshot(
            prev: existing,
            snapshot: fresh,
            requestedAt: now(),
            for: targetKey,
            hasMore: hasMore,
            activeSyntheticId: activeSyntheticId,
            extraInFlightLiveIds: inFlightLiveIds.union(recentWsIds),
            preserveNewerByTimestamp: !hasAuthoritativeLiveGen,
            canReplaceSynthetic: { Self.canReplaceSyntheticReply(synthetic: $0, incoming: $1) },
            mergeMessage: { self.mergeMessage(incoming: $0, existing: $1) }
        )
        let seenIds = Set(result.messages.map(\.id))
        if let sessionKey {
            if let sid = syntheticReplyIdBySessionKey[sessionKey], !seenIds.contains(sid) {
                syntheticReplyIdBySessionKey[sessionKey] = nil
            }
        } else {
            for key in Array(syntheticReplyIdBySessionKey.keys) {
                if let sid = syntheticReplyIdBySessionKey[key], !seenIds.contains(sid) {
                    syntheticReplyIdBySessionKey[key] = nil
                }
            }
        }
        return result.messages.sorted { lhs, rhs in
            if lhs.displayTimestamp == rhs.displayTimestamp {
                return lhs.id < rhs.id
            }
            return lhs.displayTimestamp < rhs.displayTimestamp
        }
    }

    /// Generates an ISO-8601 UTC timestamp guaranteed to sort strictly after `latestExisting`
    /// even when the device clock lags behind the server clock.
    static func monotonicTimestamp(after latestExisting: String?) -> String {
        let fractional = HCISO8601.fractional
        var target = Date()
        if let latestExisting, !latestExisting.isEmpty {
            if let parsed = HCISO8601.date(from: latestExisting) {
                let minNext = parsed.addingTimeInterval(0.001)
                if minNext > target {
                    target = minNext
                }
            }
        }
        return fractional.string(from: target)
    }

    func applyFollowUpTransitionToMessages(chatJid: String, transition: FollowUpTransition) {
        guard var list = messagesBySessionKey[chatJid],
              let idx = list.firstIndex(where: { $0.id == transition.id }) else { return }
        list[idx] = list[idx].with {
            $0.deliveryStatus = transition.deliveryStatus
            $0.deliveryUpdatedAt = transition.deliveryUpdatedAt
            $0.deliveryRunId = transition.deliveryRunId ?? $0.deliveryRunId
        }
        messagesBySessionKey[chatJid] = list
    }

    func syncFollowUpContentIntoMessages(chatJid: String, items: [QueuedFollowUp]) {
        guard !items.isEmpty, var list = messagesBySessionKey[chatJid], !list.isEmpty else { return }
        let byId = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var changed = false
        for idx in list.indices {
            let old = list[idx]
            guard let item = byId[old.id] else { continue }
            if old.content != item.content || old.deliveryStatus != item.deliveryStatus || old.attachments != item.attachments {
                list[idx] = old.with {
                    $0.content = item.content
                    $0.deliveryStatus = item.deliveryStatus
                    $0.deliveryMode = item.deliveryMode ?? old.deliveryMode
                    $0.deliveryUpdatedAt = item.deliveryUpdatedAt ?? old.deliveryUpdatedAt
                    $0.attachments = item.attachments ?? old.attachments
                }
                changed = true
            }
        }
        if changed {
            messagesBySessionKey[chatJid] = list
        }
    }

    func appendMessageIfNeeded(_ message: ChatMessage, to key: String) {
        if !message.isFromMe {
            syntheticReplyIdBySessionKey[key] = nil
            unmatchedAssistantMessageIdBySessionKey[key] = nil
        }
        var list = messagesBySessionKey[key] ?? []
        if !list.contains(where: { $0.id == message.id }) {
            list.append(message)
            messagesBySessionKey[key] = list
            recordLiveMessageArrival(id: message.id, sendKey: message.sendKey, for: key)
        }
    }

    /// REST acknowledgements and WebSocket starts can arrive in either order.
    func startRun(chatJid: String, runId: String?) {
        let previous = activeRunIdBySessionKey[chatJid]
        if let runId, !runId.isEmpty, startedRunIdsBySessionKey[chatJid]?.contains(runId) == true { return }
        flushPendingStreamDeltas(for: chatJid)
        var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
        if let runId, !runId.isEmpty {
            activeRunIdBySessionKey[chatJid] = runId
            var recent = startedRunIdsBySessionKey[chatJid, default: []]
            recent.append(runId)
            startedRunIdsBySessionKey[chatJid] = Array(recent.suffix(8))
            if let previous, !previous.isEmpty, previous != runId {
                // Back-to-back queued run started before `run_finished`/`new_message` of the
                // previous run arrived: preserve the previous run's streamed text instead of
                // discarding it on reset (unless it was already frozen for interrupt).
                if !reducer.isInterrupted {
                    let previousText = reducer.partialText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !previousText.isEmpty {
                        reconcileAgentReply(
                            chatJid: chatJid,
                            text: reducer.partialText,
                            runId: previous,
                            steps: reducer.steps.isEmpty ? nil : reducer.steps
                        )
                    }
                }
                reducer.reset()
            }
        }
        if !reducer.isStreaming {
            stoppingSessionKeys.remove(chatJid)
            cancelInterruptFallback(for: chatJid)
            sharedData.systemLastRunIDs[chatJid] = runId ?? UUID().uuidString
            sharedData.systemRunFailures[chatJid] = false
            sharedData.systemRunFailureAt.removeValue(forKey: chatJid)
            sharedData.systemAcknowledgedFailureAt.removeValue(forKey: chatJid)
            sharedData.systemUnreadCompletedAt.removeValue(forKey: chatJid)
            reducer.reset()
            reducer.start()
        } else if let runId { sharedData.systemLastRunIDs[chatJid] = runId }
        reducerBySessionKey[chatJid] = reducer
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

        pendingOpenChatDetail = true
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
