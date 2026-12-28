import Foundation
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDiagnostics
import HappyClawKit
import HappyClawSession

@MainActor
struct SocketEventProjector {
    let store: AppStore

    init(store: AppStore) {
        self.store = store
    }

    func applyCommittedSocketEvent(_ event: HappyClawSocketEvent) {
        let scope = store.taskScope
        defer { store.schedulePendingBadgeRefresh() }
        switch event {
        case let .usageLimitWait(wait):
            store.usageLimitWaits[wait.sessionKey] = wait.resumeAt == nil ? nil : wait
        case let .contextUsage(chatJid, usage):
            store.contextUsageBySessionKey[chatJid] = usage
        case let .runnerState(chatJid, state):
            if store.runnerStates[chatJid] != state { store.runnerStates[chatJid] = state }
        case let .workItemUpdated(item):
            store.sharedData.workItemsStore.merge(item)
        case let .agentStatus(event):
            SessionPagingCoordinator.applyAgentStatus(store: store, event: event)
        case let .automationChanged(id, deleted):
            if deleted {
                store.sharedData.automationsStore.recordDeletion(id: id)
            } else {
                scheduleSocketSyncTask { [weak store = self.store] in
                    guard let store, scope.isActive else { return }
                    await store.sharedData.automationsStore.loadOverview(access: AutomationAccess(store: store), force: true, afterCurrent: true)
                }
            }
        case let .automationRunUpdated(id, run):
            store.sharedData.automationsStore.recordRun(id: id, run: run)
        case .channelAccountStatus, .backgroundTasksUpdated:
            // 渠道状态只在 Web 查看；保持兼容解码，但不触发原生管理页请求。
            break
        case let .fleetSnapshot(frame): applyFleetSnapshotFrame(frame)

        case let .connected(resuming):
            store.recentWebSocketMessageIdsBySessionKey = [:]
            store.sharedData.lastWebSocketConnectedAt = store.now()
            store.wsConnected = true
            HCDiagnosticsLog.shared.record(category: .websocket, level: .info, title: "WebSocket 已连接")
            // The handshake outcome decides any pull (SyncCoordinator); nothing is fetched here.
            store.accountSession?.handleWebSocketConnected(resuming: resuming)
            (store.accountSession?.devicePolicyCoordinator as? APNsDevicePolicyCoordinator)?.handleWebSocketConnectedForPendingRebind()
            store.appEnvironment?.retryLiveActivityActivationIfNeeded()
            store.resume.handle(.socketConnected(resuming: resuming))
        case let .disconnected(_, closeCode):
            store.wsConnected = false
            store.sharedData.hasSyncedActiveRunSnapshot = false
            store.accountSession?.handleWebSocketDisconnected()
            store.recentWebSocketMessageIdsBySessionKey = [:]
            if HappyClawWebSocketClient.isAuthFailureCloseCode(closeCode), case .connected(demo: false) = store.connectionState {
                HCDiagnosticsLog.shared.record(category: .websocket, level: .warning, title: "WebSocket 鉴权失效（\(closeCode ?? 0)）")
                _ = store.closeAccountSession(reason: .expired, authError: store.pendingOutgoing.isEmpty ? "登录会话已失效，请重新登录。" : "登录会话已失效，请重新登录（未发送的消息已保留）。")
            } else { HCDiagnosticsLog.shared.record(category: .websocket, level: .warning, title: "WebSocket 断开，准备重连") }
        case let .resumed(replayed, gap):
            if gap {
                store.recentWebSocketMessageIdsBySessionKey = [:]
            }
            HCDiagnosticsLog.shared.record(
                category: .websocket,
                level: gap ? .warning : .info,
                title: gap ? "WS 断点续传存在缺口（已补发 \(replayed) 帧）" : "WS 无损断点续传（补发 \(replayed) 帧）"
            )
            store.resume.handle(.socketResumed(gap: gap))
            store.accountSession?.handleWebSocketResumed(gap: gap)
        case let .newMessage(chatJid, message):
            recordRecentWebSocketMessage(id: message.id, for: chatJid)
            store.recordLiveMessageArrival(id: message.id, sendKey: message.sendKey, for: chatJid)
            if message.hasTrace == true, let turn = message.turnId {
                scheduleSocketSyncTask { [weak store = self.store] in
                    guard let store, scope.isActive else { return }
                    await store.loadInboxTrace(chatJid: chatJid, turnId: turn)
                }
            }
            if message.isSystemMessage {
                reconcileIncomingMessage(message, in: chatJid)
                if message.content == "query_interrupted" {
                    store.stoppingSessionKeys.remove(chatJid)
                    store.runnerStates[chatJid] = "idle"
                    let (wsJid, sid) = SessionAddress.split(chatJid)
                    if let sid { store.markSessionIdleLocally(workspaceJid: wsJid, sessionId: sid) }
                }
            } else if message.isFromMe {
                let activeReducerSnapshot = store.reducerBySessionKey[chatJid]
                let activeRunId = effectiveActiveRunId(for: chatJid)
                let ownedLiveWorkflows = activeOrFrozenWorkflowRuns(for: chatJid)
                let existingList = store.messagesBySessionKey[chatJid] ?? []
                let existingExactMessage = existingList.first(where: { $0.id == message.id })
                let isHistoricalExactReplay: Bool = {
                    guard let existing = existingExactMessage else { return false }
                    // Use ONLY deliveryRunId (not turnId) as conclusive run ownership; turnId and
                    // deliveryRunId are distinct namespaces on HappyClaw server messages.
                    if let activeRunId, !activeRunId.isEmpty,
                       let existingDeliveryRunId = existing.deliveryRunId, !existingDeliveryRunId.isEmpty,
                       existingDeliveryRunId != activeRunId {
                        return true
                    }
                    if let activeRunId, !activeRunId.isEmpty,
                       existing.deliveryRunId == activeRunId || message.deliveryRunId == activeRunId {
                        return false
                    }
                    // Workflow-only REST-first reply matching an active/frozen workflow belongs to the active run,
                    // while explicitly conflicting workflow identities prove a historical replay.
                    if !ownedLiveWorkflows.isEmpty {
                        let candidateRuns = (existing.workflowRuns ?? []) + (message.workflowRuns ?? [])
                        if ownedLiveWorkflows.contains(where: { WorkflowSubagentRunsView.matchingRun(for: $0, in: candidateRuns) != nil }) {
                            return false
                        }
                        if HCWorkflowProjection.hasConflictingWorkflowIdentities(ownedLiveWorkflows, candidateRuns) {
                            return true
                        }
                    }
                    guard activeReducerSnapshot?.isStreaming == true || (activeRunId?.isEmpty == false) else {
                        return true
                    }
                    if let runStart = activeReducerSnapshot?.runStartedAt,
                       let existingDate = HCISO8601.date(from: existing.displayTimestamp),
                       existingDate.timeIntervalSince1970 < runStart.timeIntervalSince1970 - 1.0 {
                        return true
                    }
                    let activeText = (activeReducerSnapshot?.partialText ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let existingText = existing.content.trimmingCharacters(in: .whitespacesAndNewlines)
                    if activeText.isEmpty || existingText.isEmpty { return true }
                    return !existingText.hasPrefix(activeText) && !activeText.hasPrefix(existingText)
                }()
                let hasPendingForeignSynthetic = Self.hasPendingForeignSynthetic(
                    in: existingList,
                    activeRunId: activeRunId,
                    isActiveStreaming: activeReducerSnapshot?.isStreaming == true
                        || activeReducerSnapshot?.isInterrupted == true
                        || !ownedLiveWorkflows.isEmpty
                )
                let matchesActiveLiveWorkflow: Bool = {
                    guard !ownedLiveWorkflows.isEmpty else { return false }
                    let candidateRuns = (message.workflowRuns ?? []) + (existingExactMessage?.workflowRuns ?? [])
                    guard !candidateRuns.isEmpty else { return false }
                    return HCWorkflowProjection.hasCompatibleWorkflowMatch(ownedLiveWorkflows, candidateRuns)
                }()
                let matchesEarlierSyntheticForDifferentTurn: Bool = {
                    guard !isHistoricalExactReplay,
                          existingExactMessage == nil,
                          !matchesActiveLiveWorkflow,
                          ((message.deliveryRunId?.isEmpty ?? true) || (activeRunId?.isEmpty ?? true)) else {
                        return false
                    }
                    // Even when an active streaming turn has not yet adopted a server runId,
                    // conflicting workflow identities or a positive match against a pending
                    // synthetic proves this delayed reply belongs to an earlier turn.
                    if HCWorkflowProjection.hasConflictingWorkflowIdentities(
                        ownedLiveWorkflows,
                        message.workflowRuns
                    ) {
                        return true
                    }
                    guard activeReducerSnapshot?.isStreaming == true
                            || activeReducerSnapshot?.isInterrupted == true
                            || !ownedLiveWorkflows.isEmpty
                            || (activeRunId?.isEmpty == false),
                          let syntheticIdx = ChatMessageReconciler.matchingSyntheticReplyIndex(
                              for: message, in: existingList, allowSingletonFallback: false
                          ) else {
                        return false
                    }
                    let synthetic = existingList[syntheticIdx]
                    if let activeRunId, !activeRunId.isEmpty {
                        return synthetic.deliveryRunId != activeRunId
                    }
                    return true
                }()
                let rawSettlement = ChatMessageReconciler.activeRunSettlement(
                    for: message, activeRunId: activeRunId
                )
                let settlesActiveRun = rawSettlement.settlesActiveRun
                    && !isHistoricalExactReplay
                    && !matchesEarlierSyntheticForDifferentTurn
                    && !isStaleRunIdForCurrentTurn(message.deliveryRunId, chatJid: chatJid)
                let allowSingletonSyntheticFallback = !hasPendingForeignSynthetic

                if settlesActiveRun {
                    store.flushPendingStreamDeltas(for: chatJid)
                }
                var reducer = store.reducerBySessionKey[chatJid] ?? StreamTurnReducer()
                var enriched = message
                if settlesActiveRun {
                    let effectiveRunId = (message.deliveryRunId?.isEmpty == false ? message.deliveryRunId : nil) ?? activeRunId
                    let savedFrozen: (runId: String?, runs: [WorkflowRunSnapshot])? = {
                        guard let candidate = store.sharedData.frozenInterruptWorkflowRunsBySessionKey[chatJid] else {
                            return nil
                        }
                        if candidate.runId == nil || effectiveRunId == nil || candidate.runId == effectiveRunId {
                            return store.sharedData.frozenInterruptWorkflowRunsBySessionKey.removeValue(forKey: chatJid)
                        }
                        return nil
                    }()
                    if enriched.steps == nil, !reducer.steps.isEmpty {
                        enriched = enriched.with { $0.steps = reducer.steps }
                    }
                    if matchesActiveLiveWorkflow, (enriched.deliveryRunId?.isEmpty ?? true),
                       let activeRunId, !activeRunId.isEmpty {
                        enriched = enriched.with { $0.deliveryRunId = activeRunId }
                    }
                    let sourceLiveRuns = !reducer.workflowRuns.isEmpty ? reducer.workflowRuns : (savedFrozen?.runs ?? [])
                    if !sourceLiveRuns.isEmpty {
                        var settledReducer = StreamTurnReducer()
                        settledReducer.workflowRuns = sourceLiveRuns
                        let nowMs = store.now().timeIntervalSince1970 * 1000
                        if message.isInterruptedPartial {
                            settledReducer.freezeForInterrupt(at: nowMs)
                        } else {
                            settledReducer.finish(at: nowMs)
                        }
                        let mergedRuns = HCWorkflowProjection.merge(
                            live: settledReducer.workflowRuns,
                            settled: enriched.workflowRuns ?? []
                        )
                        if !mergedRuns.isEmpty {
                            enriched = enriched.with { $0.workflowRuns = mergedRuns }
                        }
                    }
                }
                reconcileIncomingMessage(
                    enriched,
                    in: chatJid,
                    allowSingletonSyntheticFallback: allowSingletonSyntheticFallback,
                    activeLiveRunId: settlesActiveRun ? activeRunId : nil,
                    activeLiveWorkflowRuns: settlesActiveRun ? ownedLiveWorkflows : []
                )
                if rawSettlement.finishesReply {
                    store.completedReplyGenerationBySessionKey[chatJid, default: 0] &+= 1
                }
                if settlesActiveRun {
                    // Cancel ONLY the delayed retry polling loop — Pass 0's follow-ups and
                    // context-usage requests run in an independent socketSyncTask so they finish
                    // updating the queued tray and context meter even when WS new_message wins the race.
                    store.postCompletionRetryTasksBySessionKey.removeValue(forKey: chatJid)?.cancel()
                    store.stoppingSessionKeys.remove(chatJid)
                    invalidateInterruptFallback(for: chatJid)
                    if chatJid == store.activeSessionKey && !message.isInterruptedPartial {
                        HCHaptics.success()
                    }
                    reducer.reset()
                    store.reducerBySessionKey[chatJid] = reducer
                    store.activeRunIdBySessionKey[chatJid] = nil
                    store.sharedData.reducerOwnerRunIdBySessionKey.removeValue(forKey: chatJid)
                    store.runnerStates[chatJid] = "idle"
                    let (wsJid, sid) = SessionAddress.split(chatJid)
                    if let sid { store.markSessionIdleLocally(workspaceJid: wsJid, sessionId: sid) }
                }
            } else {
                reconcileIncomingMessage(message, in: chatJid)
            }
        case let .messageDeleted(chatJid, messageId):
            store.sharedData.threadLedger.addTombstone(messageId, for: chatJid, at: store.now())
            if var recent = store.recentWebSocketMessageIdsBySessionKey[chatJid] {
                recent.removeAll { $0 == messageId }
                store.recentWebSocketMessageIdsBySessionKey[chatJid] = recent
            }
            store.sharedData.liveMessageArrivalGenBySessionKey[chatJid]?.removeValue(forKey: messageId)
            if var list = store.messagesBySessionKey[chatJid] {
                list.removeAll { $0.id == messageId }
                store.messagesBySessionKey[chatJid] = list
                store.markAuthoritativeMessageReconcile(for: chatJid)
                store.serverConfirmedSessions.insert(chatJid)
                store.persistCachedMessages(for: chatJid)
            }
            if var queued = store.followUpsBySessionKey[chatJid] {
                queued.removeAll { $0.id == messageId }
                store.followUpsBySessionKey[chatJid] = queued
            }
            noteAuthoritativeFollowUpMutation(for: chatJid, deletedMessageId: messageId)
        case let .messageTrace(chatJid, messageId, turnId):
            scheduleSocketSyncTask { [weak store = self.store] in
                guard let store, scope.isActive else { return }
                await store.loadInboxTrace(chatJid: chatJid, turnId: turnId)
            }
            if var list = store.messagesBySessionKey[chatJid],
               let idx = list.firstIndex(where: { $0.id == messageId }) {
                list[idx] = list[idx].with {
                    $0.turnId = $0.turnId ?? turnId
                    $0.hasTrace = true
                }
                store.messagesBySessionKey[chatJid] = list
            }
        case let .streamEvent(chatJid, payload):
            let effectiveActiveRun = effectiveActiveRunId(for: chatJid)
            // Fence stale run frames before handling interruption so a delayed `status:interrupted`
            // from an older run never freezes a newly started queued run on the same session,
            // while still accepting frames from the retained reducer owner across queued-only snapshots.
            if let runId = payload.runId, !runId.isEmpty,
               effectiveActiveRun != runId,
               store.startedRunIdsBySessionKey[chatJid]?.contains(runId) == true {
                return
            }
            if payload.eventType == "status", payload.statusText == "interrupted" {
                // Reject any explicit runId that conflicts with the currently active run regardless of
                // whether the old runId is still within the bounded `startedRunIdsBySessionKey` window.
                if let runId = payload.runId, !runId.isEmpty,
                   let activeRunId = effectiveActiveRun, !activeRunId.isEmpty,
                   runId != activeRunId {
                    return
                }
                store.flushPendingStreamDeltas(for: chatJid)
                store.stoppingSessionKeys.remove(chatJid)
                store.runnerStates[chatJid] = "idle"
                let (wsJid, sid) = SessionAddress.split(chatJid)
                if let sid { store.markSessionIdleLocally(workspaceJid: wsJid, sessionId: sid) }
                var reducer = store.reducerBySessionKey[chatJid] ?? StreamTurnReducer()
                if reducer.isStreaming || !reducer.partialText.isEmpty || !reducer.steps.isEmpty || !reducer.workflowRuns.isEmpty {
                    let adoptedInterruptRunId = Self.normalizedRunId(effectiveActiveRun) ?? Self.normalizedRunId(payload.runId)
                    if let adoptedInterruptRunId {
                        store.activeRunIdBySessionKey[chatJid] = adoptedInterruptRunId
                        store.sharedData.reducerOwnerRunIdBySessionKey[chatJid] = adoptedInterruptRunId
                        var recent = store.startedRunIdsBySessionKey[chatJid, default: []]
                        if !recent.contains(adoptedInterruptRunId) {
                            recent.append(adoptedInterruptRunId)
                            store.startedRunIdsBySessionKey[chatJid] = Array(recent.suffix(8))
                        }
                    }
                    reducer.freezeForInterrupt(at: store.now().timeIntervalSince1970 * 1000)
                    store.reducerBySessionKey[chatJid] = reducer
                    if !reducer.workflowRuns.isEmpty {
                        store.sharedData.frozenInterruptWorkflowRunsBySessionKey[chatJid] = (
                            runId: adoptedInterruptRunId,
                            runs: reducer.workflowRuns
                        )
                    } else {
                        store.sharedData.frozenInterruptWorkflowRunsBySessionKey.removeValue(forKey: chatJid)
                    }
                    scheduleInterruptFallback(for: chatJid, scope: scope)
                } else if let saved = store.sharedData.frozenInterruptWorkflowRunsBySessionKey[chatJid],
                          !saved.runs.isEmpty,
                          Self.normalizedRunId(saved.runId) == nil
                            || Self.normalizedRunId(payload.runId) == nil
                            || Self.normalizedRunId(saved.runId) == Self.normalizedRunId(payload.runId) {
                    // Repeated `status:interrupted` after legacy reducer reset: keep the frozen
                    // workflow backup and independent fallback intact idempotently.
                } else {
                    store.sharedData.frozenInterruptWorkflowRunsBySessionKey.removeValue(forKey: chatJid)
                    invalidateInterruptFallback(for: chatJid)
                }
                return
            }
            if let runId = payload.runId, !runId.isEmpty {
                // The standard server labels deltas with the exact run ID. Adopt a
                // new run before applying its first delta, even if run_started is late.
                if effectiveActiveRun != runId,
                   store.startedRunIdsBySessionKey[chatJid]?.contains(runId) == true { return }
                startRun(chatJid: chatJid, runId: runId)
            }
            // Keep a stopped card (or frozen backup after legacy reducer reset) frozen until its
            // terminal message arrives or a new run starts.
            if isInterruptedOrHoldingFrozenBackup(for: chatJid) {
                return
            }
            store.flushPendingStreamDeltas(for: chatJid)
            var reducer = store.reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            reducer.apply(payload, nowMs: store.now().timeIntervalSince1970 * 1000)
            store.reducerBySessionKey[chatJid] = reducer
        case let .activeRunSnapshot(runs, queuedChatJids, waits):
            // Flush before replacing run ids, or late deltas of a finished run are dropped.
            store.flushAllPendingStreamDeltas()
            store.usageLimitWaits = Dictionary(waits.filter { $0.resumeAt != nil }.map { ($0.sessionKey, $0) }, uniquingKeysWith: { _, latest in latest })
            let previouslyActiveRunIds = store.activeRunIdBySessionKey
            let previouslyStreamingKeys = store.sharedData.streamingSessionKeys
            let previouslyActiveKeys = Set(previouslyActiveRunIds.keys)
            var nextRunnerStates = Dictionary(runs.map { ($0.chatJid, "running") }, uniquingKeysWith: { _, latest in latest })
            for (jid, sessions) in store.sessionsByWorkspace {
                for session in sessions where session.isRunning {
                    let key = SessionAddress.runtimeJid(workspaceJid: jid, sessionId: session.id)
                    if nextRunnerStates[key] == nil { nextRunnerStates[key] = "idle" }
                }
            }
            if store.runnerStates != nextRunnerStates { store.runnerStates = nextRunnerStates }
            if !store.sharedData.hasSyncedActiveRunSnapshot { store.sharedData.hasSyncedActiveRunSnapshot = true }
            let activeMap = Dictionary(runs.map { ($0.chatJid, $0) }, uniquingKeysWith: { _, latest in latest })
            let activeOrQueued = Set(runs.map(\.chatJid)).union(queuedChatJids)

            for run in runs {
                let parsedStart = run.startedAt.flatMap(HCISO8601.date(from:)) ?? Date()
                startRun(chatJid: run.chatJid, runId: run.runId)
                var reducer = store.reducerBySessionKey[run.chatJid] ?? StreamTurnReducer()
                if let saved = store.sharedData.frozenInterruptWorkflowRunsBySessionKey.removeValue(forKey: run.chatJid),
                   reducer.workflowRuns.isEmpty,
                   !saved.runs.isEmpty,
                   (saved.runId == nil || saved.runId == run.runId) {
                    reducer.workflowRuns = saved.runs
                }
                reducer.start(startedAt: parsedStart)
                store.reducerBySessionKey[run.chatJid] = reducer
                invalidateInterruptFallback(for: run.chatJid)
            }
            store.activeRunIdBySessionKey = Dictionary(runs.map { ($0.chatJid, $0.runId) }, uniquingKeysWith: { _, latest in latest })
            store.accountSession?.handleActiveRunSnapshotApplied(runs: runs, previouslyActiveRunIds: previouslyActiveRunIds, previouslyStreamingKeys: previouslyStreamingKeys)
            let candidateKeys = previouslyActiveKeys.union(store.reducerBySessionKey.keys)
            var idleTransitionKeys: [String] = []
            for key in candidateKeys {
                // Keep a frozen interrupted turn untouched so its `interrupt_partial` message
                // or 10s interrupt fallback handles settlement cleanly.
                if store.reducerBySessionKey[key]?.isInterrupted == true {
                    continue
                }
                let wasStreaming = store.reducerBySessionKey[key]?.isStreaming == true || previouslyActiveKeys.contains(key)
                if wasStreaming && !activeOrQueued.contains(key) && activeMap[key] == nil {
                    store.flushPendingStreamDeltas(for: key)
                    if var reducer = store.reducerBySessionKey[key] {
                        let ownerRunId = previouslyActiveRunIds[key] ?? store.sharedData.reducerOwnerRunIdBySessionKey[key]
                        reducer.finish(at: store.now().timeIntervalSince1970 * 1000)
                        let pendingText = reducer.partialText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !pendingText.isEmpty || !reducer.workflowRuns.isEmpty {
                            reconcileAgentReply(
                                chatJid: key,
                                text: reducer.partialText,
                                runId: ownerRunId,
                                steps: reducer.steps.isEmpty ? nil : reducer.steps,
                                workflowRuns: reducer.workflowRuns.isEmpty ? nil : reducer.workflowRuns
                            )
                            reducer.reset()
                            store.sharedData.reducerOwnerRunIdBySessionKey.removeValue(forKey: key)
                        }
                        store.reducerBySessionKey[key] = reducer
                    }
                    idleTransitionKeys.append(key)
                }
            }
            // Prioritize the currently visible session and cap background post-completion syncs
            // so reconnecting after many idle background runs does not trigger an N*3 request burst.
            let keysToSync = ChatMessageReconciler.selectIdleTransitionSyncKeys(
                idleTransitionKeys: idleTransitionKeys, activeSessionKey: store.activeSessionKey
            )
            for key in keysToSync {
                schedulePostCompletionSync(for: key, scope: scope)
            }
        case let .streamSnapshot(chatJid, runId, snapshot):
            guard ChatMessageReconciler.shouldRestoreStreamSnapshot(
                runId: runId,
                activeRunId: store.activeRunIdBySessionKey[chatJid],
                runnerState: store.runnerStates[chatJid]
            ) else { return }
            store.flushPendingStreamDeltas(for: chatJid)
            startRun(chatJid: chatJid, runId: runId)
            var reducer = store.reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            let fence = store.accountSession?.consumeStreamSnapshotFence(for: chatJid, runId: runId)
            reducer.applySnapshot(
                snapshot,
                requestedAt: fence?.requestedAt ?? store.sharedData.lastWebSocketConnectedAt,
                nowMs: store.now().timeIntervalSince1970 * 1000
            )
            store.reducerBySessionKey[chatJid] = reducer
            if fence?.satisfiesLatestInvalidation ?? true { store.sharedData.pendingStreamSnapshotSessionKeys.remove(chatJid) }
            if reducer.isInterrupted,
               !reducer.partialText.isEmpty || !reducer.steps.isEmpty || !reducer.workflowRuns.isEmpty {
                if !reducer.workflowRuns.isEmpty {
                    store.sharedData.frozenInterruptWorkflowRunsBySessionKey[chatJid] = (
                        runId: Self.normalizedRunId(runId) ?? Self.normalizedRunId(effectiveActiveRunId(for: chatJid)),
                        runs: reducer.workflowRuns
                    )
                }
                scheduleInterruptFallback(for: chatJid, scope: scope)
            }
        case let .followUpUpdate(chatJid, items, transition):
            noteAuthoritativeFollowUpMutation(for: chatJid)
            store.followUpsBySessionKey[chatJid] = store.keepingAcceptedPromotions(items, chatJid: chatJid)
            if let transition {
                applyFollowUpTransitionToMessages(chatJid: chatJid, transition: transition)
            }
            syncFollowUpContentIntoMessages(chatJid: chatJid, items: items, recordAsLiveWrite: true)
            if let transition, transition.deliveryStatus == "released" {
                let list = store.messagesBySessionKey[chatJid] ?? []
                if !list.contains(where: { $0.id == transition.id }), let client = store.apiClient {
                    let (wsJid, sid) = SessionAddress.split(chatJid)
                    if let sid {
                        scheduleSocketSyncTask { [weak store = self.store] in
                            guard scope.isActive, store?.apiClient === client,
                                  let liveGen = store?.currentLiveMessageGen(for: chatJid),
                                  let now = store?.now(),
                                  let ticket = store?.sharedData.threadLedger.beginFetch(for: chatJid, at: now) else { return }
                            if let page = try? await client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid),
                               let store, scope.isActive, store.apiClient === client {
                                SocketEventProjector(store: store).reconcileLatestMessagesPage(
                                    fresh: page.messages, hasMore: page.hasMore, for: chatJid,
                                    startedAtLiveGen: liveGen, ticket: ticket
                                )
                            }
                        }
                    }
                }
            }
        case let .runStarted(chatJid, runId):
            store.usageLimitWaits[chatJid] = nil
            if store.runnerStates[chatJid] != "running" { store.runnerStates[chatJid] = "running" }
            startRun(chatJid: chatJid, runId: runId)
        case let .agentReply(chatJid, text, runId):
            let activeOwner = effectiveActiveRunId(for: chatJid)
            if isStaleRunIdForCurrentTurn(runId, chatJid: chatJid) {
                // Persist the older reply without finishing or consuming the active/frozen turn's workflows.
                if !text.isEmpty {
                    reconcileAgentReply(
                        chatJid: chatJid,
                        text: text,
                        runId: runId,
                        steps: nil,
                        allowFrozenFallback: false
                    )
                }
                return
            }
            store.flushPendingStreamDeltas(for: chatJid)
            let effectiveRunId = (runId?.isEmpty == false) ? runId : activeOwner
            var reducer = store.reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            reducer.finish(at: store.now().timeIntervalSince1970 * 1000)
            let finalText = text.isEmpty ? reducer.partialText : text
            if !finalText.isEmpty || !reducer.steps.isEmpty || !reducer.workflowRuns.isEmpty {
                reconcileAgentReply(
                    chatJid: chatJid,
                    text: finalText,
                    runId: effectiveRunId,
                    steps: reducer.steps.isEmpty ? nil : reducer.steps,
                    workflowRuns: reducer.workflowRuns.isEmpty ? nil : reducer.workflowRuns
                )
            }
            reducer.reset()
            store.sharedData.reducerOwnerRunIdBySessionKey.removeValue(forKey: chatJid)
            store.reducerBySessionKey[chatJid] = reducer
        case let .runFinished(chatJid, runId):
            if isStaleRunIdForCurrentTurn(runId, chatJid: chatJid) {
                // A newer queued run (tagged or untagged) is active. Leave the active reducer intact,
                // but still sync messages & follow-ups so the finished run's persisted reply lands.
                schedulePostCompletionSync(for: chatJid, scope: scope)
                return
            }
            store.flushPendingStreamDeltas(for: chatJid)
            store.stoppingSessionKeys.remove(chatJid)
            invalidateInterruptFallback(for: chatJid)
            let effectiveRunId = (runId?.isEmpty == false) ? runId : (store.activeRunIdBySessionKey[chatJid] ?? store.sharedData.reducerOwnerRunIdBySessionKey[chatJid])
            store.activeRunIdBySessionKey[chatJid] = nil
            store.sharedData.reducerOwnerRunIdBySessionKey.removeValue(forKey: chatJid)
            if store.runnerStates[chatJid] != "idle" { store.runnerStates[chatJid] = "idle" }
            let (finishedWsJid, finishedSid) = SessionAddress.split(chatJid)
            if let finishedSid { store.markSessionIdleLocally(workspaceJid: finishedWsJid, sessionId: finishedSid) }
            // Server often emits `run_finished` slightly before `new_message` / `agent_reply`.
            // Promote any un-committed streamed text/steps/workflows into a synthetic reply instead
            // of blanking the screen, then reconcile with the persisted DB record on fetch.
            let savedFrozen = store.sharedData.frozenInterruptWorkflowRunsBySessionKey.removeValue(forKey: chatJid)
            if var reducer = store.reducerBySessionKey[chatJid] {
                let wasInterrupted = reducer.isInterrupted
                reducer.finish(at: store.now().timeIntervalSince1970 * 1000)
                let resolvedRuns = !reducer.workflowRuns.isEmpty ? reducer.workflowRuns : (savedFrozen?.runs ?? [])
                let pendingText = reducer.partialText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !pendingText.isEmpty || !resolvedRuns.isEmpty {
                    reconcileAgentReply(
                        chatJid: chatJid,
                        text: reducer.partialText,
                        runId: effectiveRunId ?? savedFrozen?.runId,
                        steps: reducer.steps.isEmpty ? nil : reducer.steps,
                        workflowRuns: resolvedRuns.isEmpty ? nil : resolvedRuns
                    )
                    reducer.reset()
                } else if wasInterrupted {
                    reducer.reset()
                }
                store.reducerBySessionKey[chatJid] = reducer
            } else if let savedFrozen, !savedFrozen.runs.isEmpty {
                reconcileAgentReply(
                    chatJid: chatJid,
                    text: "",
                    runId: effectiveRunId ?? savedFrozen.runId,
                    steps: nil,
                    workflowRuns: savedFrozen.runs
                )
            }
            if store.sharedData.systemRunFailures[chatJid] != true {
                store.sharedData.systemRunFailureAt.removeValue(forKey: chatJid)
                let isCurrentlyViewing = (store.activeSessionKey == chatJid && store.selectedTab == .chat)
                    || (store.sharedData.resume.sceneRegistry?.visibleSessionKeys.contains(chatJid) == true)
                if !isCurrentlyViewing {
                    store.sharedData.systemUnreadCompletedAt[chatJid] = store.now()
                }
            }
            schedulePostCompletionSync(for: chatJid, scope: scope)
        case let .agentError(chatJid, message):
            store.sharedData.systemRunFailures[chatJid] = true
            store.sharedData.systemRunFailureAt[chatJid] = store.now()
            store.sharedData.systemAcknowledgedFailureAt.removeValue(forKey: chatJid)
            store.sharedData.systemUnreadCompletedAt.removeValue(forKey: chatJid)
            store.stoppingSessionKeys.remove(chatJid)
            let savedFrozen = store.sharedData.frozenInterruptWorkflowRunsBySessionKey.removeValue(forKey: chatJid)
            invalidateInterruptFallback(for: chatJid)
            store.runnerStates[chatJid] = "idle"
            store.flushPendingStreamDeltas(for: chatJid)
            let runId = store.activeRunIdBySessionKey.removeValue(forKey: chatJid)
                ?? store.sharedData.reducerOwnerRunIdBySessionKey.removeValue(forKey: chatJid)
            store.sharedData.reducerOwnerRunIdBySessionKey.removeValue(forKey: chatJid)
            var reducer = store.reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            reducer.fail(at: store.now().timeIntervalSince1970 * 1000)
            let errorWorkflowRuns: [WorkflowRunSnapshot]?
            if !reducer.workflowRuns.isEmpty {
                errorWorkflowRuns = reducer.workflowRuns
            } else if let savedFrozen, !savedFrozen.runs.isEmpty,
                      savedFrozen.runId == nil || runId == nil || savedFrozen.runId == runId {
                errorWorkflowRuns = savedFrozen.runs
            } else {
                errorWorkflowRuns = nil
            }
            let id = runId.flatMap { $0.isEmpty ? nil : "reply-\($0)" } ?? "reply-\(UUID().uuidString)"
            let failed = ChatMessage(id: id, chatJid: chatJid, sender: "assistant", senderName: "HappyClaw",
                content: reducer.partialText, timestamp: ChatMessageReconciler.monotonicTimestamp(after: store.messagesBySessionKey[chatJid]?.map(\.displayTimestamp).filter { !$0.isEmpty }.max()),
                isFromMe: true, turnId: runId, deliveryRunId: runId, steps: reducer.steps,
                workflowRuns: errorWorkflowRuns)
            appendMessageIfNeeded(failed, to: chatJid)
            store.interruptedReplyErrors[id] = message
            reducer.reset()
            store.reducerBySessionKey[chatJid] = reducer
            if chatJid == store.activeSessionKey {
                store.chatError = message
            }
        }
    }

    func scheduleSocketSyncTask(_ operation: @escaping @MainActor () async -> Void) {
        let scope = store.taskScope
        let taskId = UUID()
        store.socketSyncTasks[taskId] = store.taskScope.spawn { [weak store = self.store] in
            defer { store?.socketSyncTasks.removeValue(forKey: taskId) }
            guard store != nil, scope.isActive else { return }
            await operation()
        }
    }

    /// REST acknowledgements and WebSocket starts can arrive in either order.
    func startRun(chatJid: String, runId: String?) {
        let previous = effectiveActiveRunId(for: chatJid)
        if let runId, !runId.isEmpty, store.startedRunIdsBySessionKey[chatJid]?.contains(runId) == true {
            // Re-attach activeRunId idempotently after a queued-only snapshot when the same
            // actively streaming owner resumes emitting frames, without mutating run history or
            // restarting a frozen interrupted reducer.
            if previous == runId,
               store.activeRunIdBySessionKey[chatJid] == nil,
               store.reducerBySessionKey[chatJid]?.isStreaming == true {
                store.activeRunIdBySessionKey[chatJid] = runId
            }
            return
        }
        store.flushPendingStreamDeltas(for: chatJid)
        var reducer = store.reducerBySessionKey[chatJid] ?? StreamTurnReducer()
        if let runId, !runId.isEmpty {
            store.activeRunIdBySessionKey[chatJid] = runId
            store.sharedData.reducerOwnerRunIdBySessionKey[chatJid] = runId
            store.unmatchedAssistantMessageIdBySessionKey[chatJid] = nil
            var recent = store.startedRunIdsBySessionKey[chatJid, default: []]
            recent.append(runId)
            store.startedRunIdsBySessionKey[chatJid] = Array(recent.suffix(8))
            if let previous, !previous.isEmpty, previous != runId {
                // Back-to-back queued run started before `run_finished`/`new_message` of the
                // previous run arrived: preserve the previous run's streamed text instead of
                // discarding it on reset (unless it was already frozen for interrupt).
                if !reducer.isInterrupted {
                    let previousText = reducer.partialText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !previousText.isEmpty || !reducer.workflowRuns.isEmpty {
                        var settledPrevious = reducer
                        settledPrevious.finish(at: store.now().timeIntervalSince1970 * 1000)
                        reconcileAgentReply(
                            chatJid: chatJid,
                            text: reducer.partialText,
                            runId: previous,
                            steps: reducer.steps.isEmpty ? nil : reducer.steps,
                            workflowRuns: settledPrevious.workflowRuns.isEmpty ? nil : settledPrevious.workflowRuns
                        )
                    }
                } else {
                    let savedFrozen = store.sharedData.frozenInterruptWorkflowRunsBySessionKey.removeValue(forKey: chatJid)
                    let frozenRuns = !reducer.workflowRuns.isEmpty ? reducer.workflowRuns : (savedFrozen?.runs ?? [])
                    let previousText = reducer.partialText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !previousText.isEmpty || !frozenRuns.isEmpty {
                        reconcileAgentReply(
                            chatJid: chatJid,
                            text: reducer.partialText,
                            runId: previous,
                            steps: reducer.steps.isEmpty ? nil : reducer.steps,
                            workflowRuns: frozenRuns.isEmpty ? nil : frozenRuns
                        )
                    }
                }
                reducer.reset()
                store.unmatchedAssistantMessageIdBySessionKey[chatJid] = nil
            }
        }
        if !reducer.isStreaming {
            store.unmatchedAssistantMessageIdBySessionKey[chatJid] = nil
            store.stoppingSessionKeys.remove(chatJid)
            if runId?.isEmpty ?? true {
                // Starting a distinct untagged turn must clear any previous tagged run ownership.
                store.activeRunIdBySessionKey[chatJid] = nil
                store.sharedData.reducerOwnerRunIdBySessionKey.removeValue(forKey: chatJid)
            }
            if let saved = store.sharedData.frozenInterruptWorkflowRunsBySessionKey.removeValue(forKey: chatJid),
               !saved.runs.isEmpty,
               (saved.runId == nil || runId == nil || saved.runId != runId) {
                let preservedText = reducer.isInterrupted ? reducer.partialText : ""
                let preservedSteps = (reducer.isInterrupted && !reducer.steps.isEmpty) ? reducer.steps : nil
                let preservedRuns = (reducer.isInterrupted && !reducer.workflowRuns.isEmpty) ? reducer.workflowRuns : saved.runs
                reconcileAgentReply(
                    chatJid: chatJid,
                    text: preservedText,
                    runId: saved.runId,
                    steps: preservedSteps,
                    workflowRuns: preservedRuns
                )
            }
            invalidateInterruptFallback(for: chatJid)
            store.sharedData.systemLastRunIDs[chatJid] = runId ?? UUID().uuidString
            store.sharedData.systemRunFailures[chatJid] = false
            store.sharedData.systemRunFailureAt.removeValue(forKey: chatJid)
            store.sharedData.systemAcknowledgedFailureAt.removeValue(forKey: chatJid)
            store.sharedData.systemUnreadCompletedAt.removeValue(forKey: chatJid)
            reducer.reset()
            reducer.start()
        } else if let runId { store.sharedData.systemLastRunIDs[chatJid] = runId }
        store.reducerBySessionKey[chatJid] = reducer
    }

    func appendMessageIfNeeded(_ message: ChatMessage, to key: String) {
        let result = ChatMessageReconciler.appendMessageIfNeeded(message, to: store.messagesBySessionKey[key] ?? [])
        if result.shouldClearAssistantTracking {
            store.syntheticReplyIdBySessionKey[key] = nil
            store.unmatchedAssistantMessageIdBySessionKey[key] = nil
        }
        if result.appended {
            store.messagesBySessionKey[key] = result.messages
            store.recordLiveMessageArrival(id: message.id, sendKey: message.sendKey, for: key)
        }
    }

    func applyFollowUpTransitionToMessages(chatJid: String, transition: FollowUpTransition) {
        guard let messages = store.messagesBySessionKey[chatJid],
              let updated = ChatMessageReconciler.applyFollowUpTransition(transition, to: messages) else { return }
        store.messagesBySessionKey[chatJid] = updated
        let sendKey = updated.first(where: { $0.id == transition.id })?.sendKey
        store.recordLiveMessageArrival(id: transition.id, sendKey: sendKey, for: chatJid)
    }

    private func noteAuthoritativeFollowUpMutation(for chatJid: String, deletedMessageId: String? = nil) {
        store.sharedData.threadLedger.bumpFollowUpRevision(for: chatJid, deletedMessageId: deletedMessageId)
        store.apiClient?.invalidateResponseCacheSoon(forMutationPath: "/follow-ups")
    }

    func applyFetchedFollowUps(_ items: [QueuedFollowUp], ticket: UInt64, for chatJid: String) {
        guard store.sharedData.threadLedger.commitFollowUpFetch(ticket, for: chatJid) else { return }
        let kept = store.keepingAcceptedPromotions(items, chatJid: chatJid)
        if store.followUpsBySessionKey[chatJid] != kept {
            store.followUpsBySessionKey[chatJid] = kept
        }
        syncFollowUpContentIntoMessages(chatJid: chatJid, items: kept)
    }

    func syncFollowUpContentIntoMessages(chatJid: String, items: [QueuedFollowUp], recordAsLiveWrite: Bool = false) {
        guard let messages = store.messagesBySessionKey[chatJid],
              let updated = ChatMessageReconciler.syncFollowUpContent(items, into: messages) else { return }
        store.messagesBySessionKey[chatJid] = updated
        if recordAsLiveWrite {
            let itemIds = Set(items.map(\.id))
            for message in updated where itemIds.contains(message.id) {
                store.recordLiveMessageArrival(id: message.id, sendKey: message.sendKey, for: chatJid)
            }
        }
    }

    func recordRecentWebSocketMessage(id: String, for chatJid: String) {
        let recent = store.recentWebSocketMessageIdsBySessionKey[chatJid] ?? []
        store.recentWebSocketMessageIdsBySessionKey[chatJid] = ChatMessageReconciler.recordRecentWebSocketMessage(id: id, in: recent)
    }

    func latestPersistedTerminalAssistantMessageId(for chatJid: String) -> String? {
        ChatMessageReconciler.latestPersistedTerminalAssistantMessageId(in: store.messagesBySessionKey[chatJid] ?? [])
    }

    func mergeMessage(incoming: ChatMessage, existing: ChatMessage) -> ChatMessage {
        applyErrorIDReplacements([.init(from: existing.id, to: incoming.id)])
        return ChatMessageReconciler.mergeMessage(incoming: incoming, existing: existing)
    }

    func applyErrorIDReplacements(_ replacements: [ChatMessageReconciler.IDReplacement]) {
        for replacement in replacements {
            guard replacement.from != replacement.to else { continue }
            if let error = store.interruptedReplyErrors.removeValue(forKey: replacement.from) {
                store.interruptedReplyErrors[replacement.to] = error
            }
        }
    }
}
