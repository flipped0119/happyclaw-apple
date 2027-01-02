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
            store.sharedData.threadLedger.bumpContextUsageRevision(for: chatJid); store.contextUsageBySessionKey[chatJid] = usage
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
        case .channelAccountStatus, .backgroundTasksUpdated, .ignoredSequencedFrame:
            // 渠道状态只在 Web 查看；未识别带序号帧仅用于 EventRouter 推进游标。
            break
        case let .fleetSnapshot(frame): store.sharedData.pushController?.receive(frame)

        case let .connected(resuming):
            store.recentWebSocketMessageIdsBySessionKey = [:]
            store.sharedData.lastWebSocketConnectedAt = store.now()
            store.wsConnected = true
            HCDiagnosticsLog.shared.record(category: .websocket, level: .info, title: "WebSocket 已连接")
            // The handshake outcome decides any pull (SyncCoordinator); nothing is fetched here.
            store.accountSession?.handleWebSocketConnected(resuming: resuming)
            store.sharedData.pushController?.resume()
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
        case let .newMessage(chatJid, rawMessage):
            let message = Self.normalizingDeliveryRunId(rawMessage)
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
                       let existingDeliveryRunId = Self.normalizedRunId(existing.deliveryRunId),
                       existingDeliveryRunId != activeRunId {
                        return true
                    }
                    if let activeRunId, !activeRunId.isEmpty,
                       Self.normalizedRunId(existing.deliveryRunId) == activeRunId || message.deliveryRunId == activeRunId {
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
                    if let baseline = store.sharedData.threadLedger.preRunPersistedBaselineBySessionKey[chatJid],
                       baseline.persistedIds.contains(existing.id) {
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
                    return !ChatMessageReconciler.isPartialStreamMatch(activeText, of: existingText)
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
                        return Self.normalizedRunId(synthetic.deliveryRunId) != activeRunId
                    }
                    return true
                }()
                let ownsRun = matchesActiveLiveWorkflow
                    || (activeRunId != nil && Self.normalizedRunId(existingExactMessage?.deliveryRunId) == activeRunId)
                let resolved = Self.resolveTerminalOwner(message, activeRunId: activeRunId, ownsRun: ownsRun)
                let isActiveOrFrozenTurn = activeReducerSnapshot?.isStreaming == true
                    || activeReducerSnapshot?.isInterrupted == true
                    || !ownedLiveWorkflows.isEmpty
                    || activeRunId != nil
                let hasUnsettledPriorRun = hasUnsettledPriorRun(
                    for: chatJid,
                    existingList: existingList,
                    activeRunId: activeRunId,
                    isActiveStreaming: activeReducerSnapshot?.isStreaming == true
                        || activeReducerSnapshot?.isInterrupted == true
                        || !ownedLiveWorkflows.isEmpty
                )
                let rawSettlement = ChatMessageReconciler.activeRunSettlement(
                    for: resolved,
                    activeRunId: activeRunId,
                    hasActiveTurn: isActiveOrFrozenTurn,
                    allowUntaggedMatch: !hasUnsettledPriorRun || matchesActiveLiveWorkflow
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
                var enriched = settlesActiveRun ? resolved : message
                if settlesActiveRun {
                    let effectiveRunId = enriched.deliveryRunId ?? activeRunId
                    let savedFrozen: (runId: String?, runs: [WorkflowRunSnapshot])? = {
                        guard let candidate = store.sharedData.frozenInterruptWorkflowRunsBySessionKey[chatJid] else {
                            return nil
                        }
                        if Self.compatibleRunIds(candidate.runId, effectiveRunId) {
                            return store.sharedData.frozenInterruptWorkflowRunsBySessionKey.removeValue(forKey: chatJid)
                        }
                        return nil
                    }()
                    if enriched.steps == nil, !reducer.steps.isEmpty {
                        enriched = enriched.with { $0.steps = reducer.steps }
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
                let replacedSynthetic = reconcileIncomingMessage(
                    enriched,
                    in: chatJid,
                    allowSingletonSyntheticFallback: allowSingletonSyntheticFallback,
                    activeLiveRunId: settlesActiveRun ? activeRunId : nil,
                    activeLiveWorkflowRuns: settlesActiveRun ? ownedLiveWorkflows : []
                )
                if rawSettlement.finishesReply && !rawSettlement.isScheduledResult {
                    let wasRestFirstUnresolved = consumeRestFirstUnresolvedTerminalId(message.id, for: chatJid)
                    if let explicitRunId = message.deliveryRunId {
                        removeUnsettledPriorRun(explicitRunId, for: chatJid)
                    } else if (wasRestFirstUnresolved || (existingExactMessage == nil && !isHistoricalExactReplay))
                        && (!settlesActiveRun || !isActiveOrFrozenTurn) {
                        settlePriorRunOnPersistedMessage(message, replacedSynthetic: replacedSynthetic, for: chatJid)
                    }
                }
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
                    clearPreRunPersistedBaseline(for: chatJid)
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
            removeRestFirstUnresolvedTerminalId(messageId, for: chatJid)
            if var recent = store.recentWebSocketMessageIdsBySessionKey[chatJid] {
                recent.removeAll { $0 == messageId }
                store.recentWebSocketMessageIdsBySessionKey[chatJid] = recent
            }
            store.sharedData.liveMessageArrivalGenBySessionKey[chatJid]?.removeValue(forKey: messageId)
            if var list = store.messagesBySessionKey[chatJid] {
                if let removedClientId = list.first(where: { $0.id == messageId })?.clientMessageId, !removedClientId.isEmpty { store.sharedData.threadLedger.addTombstone(removedClientId, for: chatJid, at: store.now()) }
                list.removeAll { $0.id == messageId }
                store.messagesBySessionKey[chatJid] = list
                store.markAuthoritativeMessageReconcile(for: chatJid)
                store.serverConfirmedSessions.insert(chatJid)
                if store.sharedData.threadLedger.isAwaitingFullHistoryAfterEviction(for: chatJid) {
                    SessionMessageCacheCoordinator.removeCachedMessage(id: messageId, for: chatJid, store: store)
                } else {
                    store.persistCachedMessages(for: chatJid)
                }
            } else {
                SessionMessageCacheCoordinator.removeCachedMessage(id: messageId, for: chatJid, store: store)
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
            let runId = Self.normalizedRunId(payload.runId)
            let effectiveActiveRun = effectiveActiveRunId(for: chatJid)
            // Fence stale run frames before handling interruption so a delayed `status:interrupted`
            // from an older run never freezes a newly started queued run on the same session,
            // while still accepting frames from the retained reducer owner across queued-only snapshots.
            if let runId,
               effectiveActiveRun != runId,
               hasStarted(runId, in: chatJid) {
                return
            }
            // Isolate nested subagent events BEFORE main-turn interruption or run-ownership
            // changes so a child subagent's `status:interrupted` or runId never freezes or
            // hijacks the main session turn.
            let isNestedEvent = (payload.isNested == true) || !(payload.parentToolUseId?.isEmpty ?? true)
            if isNestedEvent {
                return
            }
            if payload.eventType == "status", payload.statusText == "interrupted" {
                // Reject any explicit runId that conflicts with the currently active run regardless of
                // whether the old runId is still within the bounded `startedRunIdsBySessionKey` window.
                if let runId,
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
                    let adoptedInterruptRunId = effectiveActiveRun ?? runId
                    if let adoptedInterruptRunId {
                        store.activeRunIdBySessionKey[chatJid] = adoptedInterruptRunId
                        store.sharedData.reducerOwnerRunIdBySessionKey[chatJid] = adoptedInterruptRunId
                        var recent = store.startedRunIdsBySessionKey[chatJid, default: []]
                        if !hasStarted(adoptedInterruptRunId, in: chatJid) {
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
                          Self.compatibleRunIds(saved.runId, runId) {
                    // Repeated `status:interrupted` after legacy reducer reset: keep the frozen
                    // workflow backup and independent fallback intact idempotently.
                } else {
                    store.sharedData.frozenInterruptWorkflowRunsBySessionKey.removeValue(forKey: chatJid)
                    invalidateInterruptFallback(for: chatJid)
                }
                return
            }
            if let runId {
                // The standard server labels deltas with the exact run ID. Adopt a
                // new run before applying its first delta, even if run_started is late.
                startRun(chatJid: chatJid, runId: runId)
            }
            // Keep a stopped card (or frozen backup after legacy reducer reset) frozen until its
            // terminal message arrives or a new run starts.
            if isInterruptedOrHoldingFrozenBackup(for: chatJid) {
                return
            }
            store.flushPendingStreamDeltas(for: chatJid)
            var reducer = store.reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            if !reducer.isStreaming, store.sharedData.threadLedger.preRunPersistedBaselineBySessionKey[chatJid] == nil {
                capturePreRunPersistedBaseline(for: chatJid, startedExplicitly: false)
            }
            let wasStreaming = reducer.isStreaming
            reducer.apply(payload, nowMs: store.now().timeIntervalSince1970 * 1000)
            if !wasStreaming && reducer.isStreaming { store.sharedData.threadLedger.markRunActivity(for: chatJid) }
            store.reducerBySessionKey[chatJid] = reducer
        case let .activeRunSnapshot(rawRuns, queuedChatJids, waits):
            let runs = rawRuns.map { Self.normalizedEntry($0) }
            // Flush before replacing run ids, or late deltas of a finished run are dropped.
            store.flushAllPendingStreamDeltas()
            store.usageLimitWaits = Dictionary(waits.filter { $0.resumeAt != nil }.map { ($0.sessionKey, $0) }, uniquingKeysWith: { _, latest in latest })
            let previouslyActiveRunIds = store.activeRunIdBySessionKey.compactMapValues { Self.normalizedRunId($0) }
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
                   Self.compatibleRunIds(saved.runId, run.runId) {
                    reducer.workflowRuns = saved.runs
                }
                reducer.start(startedAt: parsedStart)
                store.reducerBySessionKey[run.chatJid] = reducer
                invalidateInterruptFallback(for: run.chatJid)
            }
            store.activeRunIdBySessionKey = Dictionary(runs.filter { !$0.runId.isEmpty }.map { ($0.chatJid, $0.runId) }, uniquingKeysWith: { _, latest in latest })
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
                    let ownerRunId = previouslyActiveRunIds[key] ?? store.sharedData.reducerOwnerRunIdBySessionKey[key]
                    var mergedIntoPersisted = false
                    if var reducer = store.reducerBySessionKey[key] {
                        reducer.finish(at: store.now().timeIntervalSince1970 * 1000)
                        let pendingText = reducer.partialText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !pendingText.isEmpty || !reducer.workflowRuns.isEmpty {
                            if reducer.workflowRuns.isEmpty,
                               mergePartialStreamIfAlreadyPersisted(
                                   reducer.partialText, steps: reducer.steps, runId: ownerRunId,
                                   runStartedAt: reducer.runStartedAt, in: key
                               ) {
                                mergedIntoPersisted = true
                            } else {
                                let replyId = reconcileAgentReply(
                                    chatJid: key,
                                    text: reducer.partialText,
                                    runId: ownerRunId,
                                    steps: reducer.steps.isEmpty ? nil : reducer.steps,
                                    workflowRuns: reducer.workflowRuns.isEmpty ? nil : reducer.workflowRuns
                                )
                                mergedIntoPersisted = !replyId.hasPrefix("reply-")
                            }
                        }
                        reducer.reset()
                        clearPreRunPersistedBaseline(for: key)
                        store.sharedData.reducerOwnerRunIdBySessionKey.removeValue(forKey: key)
                        store.reducerBySessionKey[key] = reducer
                    }
                    if !mergedIntoPersisted {
                        recordUnsettledPriorRun(ownerRunId, for: key)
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
        case let .streamSnapshot(chatJid, rawRunId, snapshot):
            let runId = Self.normalizedRunId(rawRunId)
            guard ChatMessageReconciler.shouldRestoreStreamSnapshot(
                runId: runId,
                activeRunId: Self.normalizedRunId(store.activeRunIdBySessionKey[chatJid]),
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
                        runId: runId ?? effectiveActiveRunId(for: chatJid),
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
            guard startRun(chatJid: chatJid, runId: runId, fromExplicitRunStarted: true) else { return }
            store.usageLimitWaits[chatJid] = nil
            if store.runnerStates[chatJid] != "running" { store.runnerStates[chatJid] = "running" }
        case let .agentReply(chatJid, text, rawRunId):
            let runId = Self.normalizedRunId(rawRunId)
            let activeOwner = effectiveActiveRunId(for: chatJid)
            if isStaleRunIdForCurrentTurn(runId, chatJid: chatJid) {
                // Persist the older reply without finishing or consuming the active/frozen turn's workflows.
                if !text.isEmpty {
                    reconcileAgentReply(
                        chatJid: chatJid,
                        text: text,
                        runId: runId,
                        steps: nil,
                        allowFrozenFallback: false,
                        inheritCurrentRunBaseline: false
                    )
                }
                return
            }
            store.flushPendingStreamDeltas(for: chatJid)
            let effectiveRunId = runId ?? activeOwner
            var reducer = store.reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            reducer.finish(at: store.now().timeIntervalSince1970 * 1000)
            let finalText = text.isEmpty ? reducer.partialText : text
            if !finalText.isEmpty || !reducer.steps.isEmpty || !reducer.workflowRuns.isEmpty {
                if reducer.workflowRuns.isEmpty,
                   mergePartialStreamIfAlreadyPersisted(
                       finalText, steps: reducer.steps, runId: effectiveRunId,
                       runStartedAt: reducer.runStartedAt, in: chatJid
                   ) {
                    // Already persisted in live memory (with missing steps merged); skip minting an orphan `reply-*`.
                } else {
                    reconcileAgentReply(
                        chatJid: chatJid,
                        text: finalText,
                        runId: effectiveRunId,
                        steps: reducer.steps.isEmpty ? nil : reducer.steps,
                        workflowRuns: reducer.workflowRuns.isEmpty ? nil : reducer.workflowRuns
                    )
                }
            }
            reducer.reset()
            clearPreRunPersistedBaseline(for: chatJid)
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
            let activeOwnerBeforeFinish = effectiveActiveRunId(for: chatJid)
            let effectiveRunId = Self.normalizedRunId(runId) ?? activeOwnerBeforeFinish
            let savedFrozen = store.sharedData.frozenInterruptWorkflowRunsBySessionKey.removeValue(forKey: chatJid)
            let wasUnsettledBeforeFinish = activeOwnerBeforeFinish != nil
                || store.reducerBySessionKey[chatJid]?.isStreaming == true
                || store.reducerBySessionKey[chatJid]?.isInterrupted == true
                || savedFrozen != nil
            store.activeRunIdBySessionKey[chatJid] = nil
            store.sharedData.reducerOwnerRunIdBySessionKey.removeValue(forKey: chatJid)
            if store.runnerStates[chatJid] != "idle" { store.runnerStates[chatJid] = "idle" }
            let (finishedWsJid, finishedSid) = SessionAddress.split(chatJid)
            if let finishedSid { store.markSessionIdleLocally(workspaceJid: finishedWsJid, sessionId: finishedSid) }
            // Server often emits `run_finished` slightly before `new_message` / `agent_reply`.
            // Promote any un-committed streamed text/steps/workflows into a synthetic reply instead
            // of blanking the screen, then reconcile with the persisted DB record on fetch.
            var mergedIntoPersisted = false
            if var reducer = store.reducerBySessionKey[chatJid] {
                reducer.finish(at: store.now().timeIntervalSince1970 * 1000)
                let resolvedRuns = !reducer.workflowRuns.isEmpty ? reducer.workflowRuns : (savedFrozen?.runs ?? [])
                let pendingText = reducer.partialText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !pendingText.isEmpty || !resolvedRuns.isEmpty {
                    if resolvedRuns.isEmpty,
                       mergePartialStreamIfAlreadyPersisted(
                           reducer.partialText, steps: reducer.steps,
                           runId: effectiveRunId ?? savedFrozen?.runId,
                           runStartedAt: reducer.runStartedAt, in: chatJid
                       ) {
                        mergedIntoPersisted = true
                    } else {
                        let replyId = reconcileAgentReply(
                            chatJid: chatJid,
                            text: reducer.partialText,
                            runId: effectiveRunId ?? savedFrozen?.runId,
                            steps: reducer.steps.isEmpty ? nil : reducer.steps,
                            workflowRuns: resolvedRuns.isEmpty ? nil : resolvedRuns
                        )
                        mergedIntoPersisted = !replyId.hasPrefix("reply-")
                    }
                }
                reducer.reset()
                clearPreRunPersistedBaseline(for: chatJid)
                store.reducerBySessionKey[chatJid] = reducer
            } else if let savedFrozen, !savedFrozen.runs.isEmpty {
                let replyId = reconcileAgentReply(
                    chatJid: chatJid,
                    text: "",
                    runId: effectiveRunId ?? savedFrozen.runId,
                    steps: nil,
                    workflowRuns: savedFrozen.runs
                )
                mergedIntoPersisted = !replyId.hasPrefix("reply-")
            }
            if wasUnsettledBeforeFinish && !mergedIntoPersisted {
                recordUnsettledPriorRun(effectiveRunId ?? savedFrozen?.runId, for: chatJid)
            }
            if store.sharedData.systemRunFailures[chatJid] != true {
                store.sharedData.systemRunFailureAt.removeValue(forKey: chatJid)
                let isCurrentlyViewing = (store.sharedData.resume.sceneRegistry?.scenes.isEmpty == false)
                    ? (store.sharedData.resume.sceneRegistry?.visibleSessionKeys.contains(chatJid) == true)
                    : (store.activeSessionKey == chatJid && store.selectedTab == .chat)
                if !isCurrentlyViewing { store.sharedData.systemUnreadCompletedAt[chatJid] = store.now() }
            }
            schedulePostCompletionSync(for: chatJid, scope: scope)
        case let .agentError(chatJid, message, rawRunId):
            let incomingRunId = Self.normalizedRunId(rawRunId)
            if isStaleRunIdForCurrentTurn(incomingRunId, chatJid: chatJid) { return }
            store.sharedData.systemRunFailures[chatJid] = true
            store.sharedData.systemRunFailureAt[chatJid] = store.now()
            store.sharedData.systemAcknowledgedFailureAt.removeValue(forKey: chatJid)
            store.sharedData.systemUnreadCompletedAt.removeValue(forKey: chatJid)
            store.stoppingSessionKeys.remove(chatJid)
            let savedFrozen = store.sharedData.frozenInterruptWorkflowRunsBySessionKey.removeValue(forKey: chatJid)
            invalidateInterruptFallback(for: chatJid)
            store.runnerStates[chatJid] = "idle"
            store.flushPendingStreamDeltas(for: chatJid)
            let clearedActiveRunId = Self.normalizedRunId(store.activeRunIdBySessionKey.removeValue(forKey: chatJid))
            let runId = incomingRunId ?? clearedActiveRunId ?? Self.normalizedRunId(store.sharedData.reducerOwnerRunIdBySessionKey[chatJid])
            store.sharedData.reducerOwnerRunIdBySessionKey.removeValue(forKey: chatJid)
            var reducer = store.reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            reducer.fail(at: store.now().timeIntervalSince1970 * 1000)
            let errorWorkflowRuns: [WorkflowRunSnapshot]?
            if !reducer.workflowRuns.isEmpty {
                errorWorkflowRuns = reducer.workflowRuns
            } else if let savedFrozen, !savedFrozen.runs.isEmpty,
                      Self.compatibleRunIds(savedFrozen.runId, runId) {
                errorWorkflowRuns = savedFrozen.runs
            } else {
                errorWorkflowRuns = nil
            }
            let id = runId.flatMap { $0.isEmpty ? nil : "reply-\($0)" } ?? "reply-\(UUID().uuidString)"
            let failed = ChatMessage(id: id, chatJid: chatJid, sender: "assistant", senderName: "HappyClaw",
                content: reducer.partialText, timestamp: ChatMessageReconciler.monotonicTimestamp(after: store.messagesBySessionKey[chatJid]?.map(\.displayTimestamp).filter { !$0.isEmpty }.max()),
                isFromMe: true, deliveryRunId: runId, steps: reducer.steps,
                workflowRuns: errorWorkflowRuns)
            appendMessageIfNeeded(failed, to: chatJid)
            if let preRunIds = store.sharedData.threadLedger.preRunPersistedBaselineBySessionKey[chatJid]?.persistedIds,
               !preRunIds.isEmpty {
                store.sharedData.threadLedger.recordSyntheticPreRunPersistedIds(preRunIds, for: failed.id, in: chatJid)
            }
            store.interruptedReplyErrors[id] = message
            reducer.reset()
            clearPreRunPersistedBaseline(for: chatJid)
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

    func appendMessageIfNeeded(_ message: ChatMessage, to key: String) {
        let result = ChatMessageReconciler.appendMessageIfNeeded(message, to: store.messagesBySessionKey[key] ?? [], isTombstoned: { store.sharedData.threadLedger.isTombstoned($0, for: key) })
        if result.shouldClearAssistantTracking { store.syntheticReplyIdBySessionKey[key] = nil; store.unmatchedAssistantMessageIdBySessionKey[key] = nil }
        if result.appended { store.messagesBySessionKey[key] = result.messages; store.recordLiveMessageArrival(id: message.id, sendKey: message.sendKey, for: key) }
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
