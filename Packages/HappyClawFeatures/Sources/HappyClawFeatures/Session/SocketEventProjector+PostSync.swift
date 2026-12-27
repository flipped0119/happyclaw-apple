import Foundation
import HappyClawCore
import HappyClawDiagnostics
import HappyClawKit
import HappyClawSession

@MainActor
extension SocketEventProjector {
    /// Low-latency post-completion sync:
    /// 1. Pass 0 runs in an independent `socketSyncTasks` entry (never cancelled by a racing WS
    ///    `new_message`) and fires `/messages`, `/follow-ups`, and `/context-usage` concurrently,
    ///    applying `/messages` first for minimal latency while still completing `/follow-ups` and
    ///    `/context-usage` updates.
    /// 2. Only the delayed retry loop lives in `postCompletionRetryTasksBySessionKey[chatJid]`, so
    ///    an incoming terminal WS `new_message` cancels redundant retry polling without aborting
    ///    Pass 0's `/follow-ups` or `/context-usage` refresh.
    func schedulePostCompletionSync(for chatJid: String, scope: AccountTaskScope? = nil) {
        let scope = scope ?? store.taskScope
        guard let client = store.apiClient else { return }
        let (wsJid, sid) = SessionAddress.split(chatJid)
        guard let sid else { return }

        let startingReplyGen = store.completedReplyGenerationBySessionKey[chatJid, default: 0]
        let startingPersistedAssistantId = latestPersistedTerminalAssistantMessageId(for: chatJid)

        // Keep only the fetch fences across suspension, so the task cannot keep its store alive.
        @MainActor
        func beginFetch(_ store: AppStore?) -> (UInt64, ThreadStateLedger.FetchTicket, UInt64)? {
            guard let store, scope.isActive, store.apiClient === client else { return nil }
            let generation = store.currentLiveMessageGen(for: chatJid)
            let ticket = store.sharedData.threadLedger.beginFetch(for: chatJid, at: store.now())
            let followUpTicket = store.sharedData.threadLedger.beginFollowUpFetch(for: chatJid)
            return (generation, ticket, followUpTicket)
        }

        @MainActor
        func applyMessagesPage(
            _ page: (messages: [ChatMessage], hasMore: Bool)?, to store: AppStore?,
            startedAtLiveGen: UInt64,
            ticket: ThreadStateLedger.FetchTicket
        ) {
            guard let store, let page, scope.isActive, store.apiClient === client else { return }
            _ = SocketEventProjector(store: store).reconcileLatestMessagesPage(
                fresh: page.messages, hasMore: page.hasMore, for: chatJid,
                startedAtLiveGen: startedAtLiveGen, ticket: ticket
            )
        }

        @MainActor
        func applyFollowUps(_ rawItems: [QueuedFollowUp]?, to store: AppStore?, followUpTicket: UInt64) {
            guard let store, let rawItems, scope.isActive, store.apiClient === client,
                  store.sharedData.threadLedger.commitFollowUpFetch(followUpTicket, for: chatJid) else { return }
            store.followUpsBySessionKey[chatJid] = store.keepingAcceptedPromotions(rawItems, chatJid: chatJid)
            SocketEventProjector(store: store).syncFollowUpContentIntoMessages(chatJid: chatJid, items: store.followUpsBySessionKey[chatJid] ?? [])
        }

        @MainActor
        func isSettled(_ store: AppStore?) -> Bool {
            guard let store else { return true }
            if store.completedReplyGenerationBySessionKey[chatJid, default: 0] != startingReplyGen {
                return true
            }
            if store.syntheticReplyIdBySessionKey[chatJid] != nil {
                return false
            }
            return SocketEventProjector(store: store).latestPersistedTerminalAssistantMessageId(for: chatJid) != startingPersistedAssistantId
        }

        // Pass 0: tracked under `store.taskScope` & `store.socketSyncTasks` so only session close cancels it.
        let pass0TaskId = UUID()
        let pass0Task = store.taskScope.spawn { [weak store = self.store] in
            defer { store?.socketSyncTasks.removeValue(forKey: pass0TaskId) }
            guard let (pass0LiveGen, pass0Ticket, pass0FollowUpRev) = beginFetch(store) else { return }

            async let pageTask = try? client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid)
            async let followUpsTask = try? client.fetchFollowUps(chatJid: chatJid)
            async let contextTask = try? client.fetchContextUsage(workspaceJid: wsJid, sessionId: sid)

            applyMessagesPage(await pageTask, to: store, startedAtLiveGen: pass0LiveGen, ticket: pass0Ticket)
            applyFollowUps(await followUpsTask, to: store, followUpTicket: pass0FollowUpRev)
            if let ctx = await contextTask, let store, scope.isActive, store.apiClient === client {
                store.contextUsageBySessionKey[chatJid] = ctx
            }
        }
        store.socketSyncTasks[pass0TaskId] = pass0Task

        // Delayed retry loop: cancelled immediately when WS `new_message` settles the reply.
        store.postCompletionRetryTasksBySessionKey.removeValue(forKey: chatJid)?.cancel()
        store.postCompletionRetryTasksBySessionKey[chatJid] = store.taskScope.spawnKeyed("post-completion:\(chatJid)") { [weak store = self.store] in
            defer {
                if !Task.isCancelled {
                    store?.postCompletionRetryTasksBySessionKey[chatJid] = nil
                }
            }

            await pass0Task.value
            guard scope.isActive, store?.apiClient === client, !isSettled(store),
                  let delays = store?.completionSyncDelays else { return }

            // Bounded follow-up passes when `run_finished` raced ahead of DB write / WS `new_message`.
            for delay in delays {
                try? await Task.sleep(for: delay)
                guard scope.isActive, store?.apiClient === client, !isSettled(store),
                      let (retryLiveGen, retryTicket, retryFollowUpRev) = beginFetch(store) else { return }

                async let retryPage = try? client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid)
                async let retryFollowUps = try? client.fetchFollowUps(chatJid: chatJid)
                applyMessagesPage(await retryPage, to: store, startedAtLiveGen: retryLiveGen, ticket: retryTicket)
                applyFollowUps(await retryFollowUps, to: store, followUpTicket: retryFollowUpRev)
                if isSettled(store) { return }
            }
        }
    }

    func reconcileIncomingMessage(
        _ message: ChatMessage,
        in key: String,
        allowSingletonSyntheticFallback: Bool = true
    ) {
        // A tagged echo can advance the outbox only when its routing key matches its embedded session.
        if message.chatJid == key {
            store.reconcilePendingEcho(message)
        }
        let result = ChatMessageReconciler.reconcileIncomingMessage(
            message, into: store.messagesBySessionKey[key] ?? [],
            currentSyntheticReplyId: store.syntheticReplyIdBySessionKey[key],
            pendingOutgoing: store.pendingOutgoing, sessionKey: key, currentUserId: store.currentUser?.id,
            allowSingletonSyntheticFallback: allowSingletonSyntheticFallback
        )
        if let replacement = result.replacedErrorId { applyErrorIDReplacements([replacement]) }
        applyTracking(result.syntheticReplyIdUpdate, result.unmatchedAssistantMessageIdUpdate, for: key)
        switch result.outboxAction {
        case .none: break
        case let .acknowledge(id): store.acknowledgePendingMessage(id)
        case let .hideUntaggedEcho(id): store.pendingOutgoing[id]?.hiddenByTextEcho = true
        }
        store.messagesBySessionKey[key] = result.messages
        store.schedulePersistCachedMessages(for: key)
    }

    static func preSettledWorkflowRunKey(chatJid: String, runId: String) -> String {
        "run|\(chatJid)|\(runId)"
    }

    static func preSettledWorkflowMessageKey(chatJid: String, messageId: String) -> String {
        "msg|\(chatJid)|\(messageId)"
    }

    private static let maxPreSettledWorkflowEntries = 32

    private func storePreSettledWorkflowProvenance(
        _ provenance: HCSharedAppData.PreSettledWorkflowProvenance,
        under key: String
    ) {
        guard !provenance.unresolvedRawRuns.isEmpty else { return }
        store.sharedData.preSettledSyntheticWorkflowRunsOrder.removeAll { $0 == key }
        store.sharedData.preSettledSyntheticWorkflowRunsOrder.append(key)
        store.sharedData.preSettledSyntheticWorkflowRunsByKey[key] = provenance
        while store.sharedData.preSettledSyntheticWorkflowRunsOrder.count > Self.maxPreSettledWorkflowEntries {
            let evicted = store.sharedData.preSettledSyntheticWorkflowRunsOrder.removeFirst()
            store.sharedData.preSettledSyntheticWorkflowRunsByKey.removeValue(forKey: evicted)
        }
    }

    func recordPreSettledWorkflowRuns(
        _ runs: [WorkflowRunSnapshot],
        chatJid: String,
        runId: String?,
        messageId: String? = nil,
        fallbackSettledAtMs: TimeInterval? = nil
    ) {
        guard !runs.isEmpty else { return }
        let provenance = HCSharedAppData.PreSettledWorkflowProvenance(
            unresolvedRawRuns: runs,
            fallbackSettledAtMs: fallbackSettledAtMs ?? (store.now().timeIntervalSince1970 * 1000)
        )
        if let runId, !runId.isEmpty {
            storePreSettledWorkflowProvenance(provenance, under: Self.preSettledWorkflowRunKey(chatJid: chatJid, runId: runId))
        } else if let messageId, !messageId.isEmpty {
            storePreSettledWorkflowProvenance(provenance, under: Self.preSettledWorkflowMessageKey(chatJid: chatJid, messageId: messageId))
        }
    }

    private func takePreSettledWorkflowProvenance(forKey key: String) -> HCSharedAppData.PreSettledWorkflowProvenance? {
        guard let provenance = store.sharedData.preSettledSyntheticWorkflowRunsByKey.removeValue(forKey: key) else {
            return nil
        }
        store.sharedData.preSettledSyntheticWorkflowRunsOrder.removeAll { $0 == key }
        return provenance
    }

    /// Reconciles per-workflow pre-settlement provenance against an incoming server workflow list
    /// while preserving sibling workflows that already received authoritative terminal outcomes and
    /// freezing the original fallback completion timestamp for still-unresolved workflows.
    private static func reconcileProvenanceWorkflowRuns(
        provenance: HCSharedAppData.PreSettledWorkflowProvenance,
        existingMergedRuns: [WorkflowRunSnapshot],
        settledFromServer: [WorkflowRunSnapshot],
        isInterruptedPartial: Bool
    ) -> (mergedRuns: [WorkflowRunSnapshot], remainingUnresolved: [WorkflowRunSnapshot]) {
        // Keep already-authoritative sibling workflows from `existingMergedRuns` that are no longer
        // in `provenance.unresolvedRawRuns`, so sparse updates for workflow B never overwrite A.
        let preservedAuthoritativeSiblings = existingMergedRuns.filter { existingRun in
            WorkflowSubagentRunsView.matchingRun(for: existingRun, in: provenance.unresolvedRawRuns) == nil
        }
        let combinedServerBaseline = HCWorkflowProjection.mergeWorkflowRuns(
            existing: preservedAuthoritativeSiblings.isEmpty ? nil : preservedAuthoritativeSiblings,
            incoming: settledFromServer.isEmpty ? nil : settledFromServer
        ) ?? settledFromServer

        let merged = mergeAuthoritativeWorkflowRuns(
            sourceLiveRuns: provenance.unresolvedRawRuns,
            settledFromServer: combinedServerBaseline,
            isInterruptedPartial: isInterruptedPartial,
            nowMs: provenance.fallbackSettledAtMs
        )
        let remainingUnresolved = provenance.unresolvedRawRuns.filter { rawLive in
            guard let matched = WorkflowSubagentRunsView.matchingRun(for: rawLive, in: settledFromServer) else {
                return true
            }
            return !HCWorkflowProjection.hasAuthoritativeTerminalStatus(matched.status)
        }
        return (merged, remainingUnresolved)
    }

    /// Merges raw live workflow runs with server-supplied runs using a single consistent policy:
    /// - Only bypass default terminal settlement when the matching server run carries an explicit
    ///   authoritative terminal status (`failed`/`stopped`/`completed`/`stalled`), so a stale
    ///   `running`/`unknown` server snapshot never reopens a settled card.
    /// - Any omitted workflow run defaults to clean terminal settlement (`stopped` on interrupt,
    ///   `completed` otherwise).
    static func mergeAuthoritativeWorkflowRuns(
        sourceLiveRuns: [WorkflowRunSnapshot],
        settledFromServer: [WorkflowRunSnapshot],
        isInterruptedPartial: Bool,
        nowMs: TimeInterval
    ) -> [WorkflowRunSnapshot] {
        guard !sourceLiveRuns.isEmpty else { return settledFromServer }
        var fallbackReducer = StreamTurnReducer()
        fallbackReducer.workflowRuns = sourceLiveRuns
        if isInterruptedPartial {
            fallbackReducer.freezeForInterrupt(at: nowMs)
        } else {
            fallbackReducer.finish(at: nowMs)
        }
        let preparedLiveRuns: [WorkflowRunSnapshot] = zip(sourceLiveRuns, fallbackReducer.workflowRuns).map { rawLive, defaultSettled in
            if let matched = WorkflowSubagentRunsView.matchingRun(for: rawLive, in: settledFromServer),
               HCWorkflowProjection.hasAuthoritativeTerminalStatus(matched.status) {
                return rawLive
            }
            return defaultSettled
        }
        return HCWorkflowProjection.merge(live: preparedLiveRuns, settled: settledFromServer)
    }

    private func candidatePreSettledKeys(
        for message: ChatMessage,
        matchedSynthetic: ChatMessage?,
        chatJid: String,
        activeRunId: String?
    ) -> [String] {
        var keys: [String] = []
        var seen: Set<String> = []
        func appendKey(_ key: String) {
            if seen.insert(key).inserted { keys.append(key) }
        }
        appendKey(Self.preSettledWorkflowMessageKey(chatJid: chatJid, messageId: message.id))
        if let synthetic = matchedSynthetic {
            appendKey(Self.preSettledWorkflowMessageKey(chatJid: chatJid, messageId: synthetic.id))
            if let syntheticRunId = synthetic.deliveryRunId, !syntheticRunId.isEmpty {
                appendKey(Self.preSettledWorkflowRunKey(chatJid: chatJid, runId: syntheticRunId))
            }
            if let syntheticTurnId = synthetic.turnId, !syntheticTurnId.isEmpty {
                appendKey(Self.preSettledWorkflowRunKey(chatJid: chatJid, runId: syntheticTurnId))
            }
        }
        if let deliveryRunId = message.deliveryRunId, !deliveryRunId.isEmpty {
            appendKey(Self.preSettledWorkflowRunKey(chatJid: chatJid, runId: deliveryRunId))
        }
        if let turnId = message.turnId, !turnId.isEmpty {
            appendKey(Self.preSettledWorkflowRunKey(chatJid: chatJid, runId: turnId))
        }
        if let activeRunId, !activeRunId.isEmpty {
            appendKey(Self.preSettledWorkflowRunKey(chatJid: chatJid, runId: activeRunId))
        }
        return keys
    }

    func enrichIncomingAssistantWorkflowRuns(
        _ message: ChatMessage,
        in chatJid: String,
        settlement: ChatMessageReconciler.ActiveRunSettlement,
        reducer: StreamTurnReducer,
        isHistoricalExactReplay: Bool = false,
        allowSingletonSyntheticFallback: Bool = true
    ) -> ChatMessage {
        var enriched = message
        let isEligibleTerminal = !message.isSystemMessage
            && ChatMessageReconciler.isTerminalAssistantSourceKind(message.sourceKind)
            && !settlement.isScheduledResult
        let existingList = store.messagesBySessionKey[chatJid] ?? []
        let existingExactIdx = existingList.firstIndex(where: { $0.id == message.id })
        let syntheticIdx: Int? = (isEligibleTerminal && existingExactIdx == nil)
            ? ChatMessageReconciler.matchingSyntheticReplyIndex(
                for: message,
                in: existingList,
                allowSingletonFallback: allowSingletonSyntheticFallback
            )
            : nil
        let matchedSynthetic = syntheticIdx.map { existingList[$0] }

        var provenance: HCSharedAppData.PreSettledWorkflowProvenance?
        if isEligibleTerminal {
            let candidateKeys: [String]
            if isHistoricalExactReplay {
                candidateKeys = [Self.preSettledWorkflowMessageKey(chatJid: chatJid, messageId: message.id)]
            } else {
                candidateKeys = candidatePreSettledKeys(
                    for: message,
                    matchedSynthetic: matchedSynthetic,
                    chatJid: chatJid,
                    activeRunId: settlement.settlesActiveRun ? store.activeRunIdBySessionKey[chatJid] : nil
                )
            }
            for key in candidateKeys {
                if let cached = takePreSettledWorkflowProvenance(forKey: key) {
                    provenance = cached
                    break
                }
            }
        }

        let effectiveRunId = message.deliveryRunId ?? matchedSynthetic?.deliveryRunId ?? store.activeRunIdBySessionKey[chatJid]
        let savedFrozen: (runId: String?, runs: [WorkflowRunSnapshot])? = {
            guard settlement.settlesActiveRun,
                  !isHistoricalExactReplay,
                  let candidate = store.sharedData.frozenInterruptWorkflowRunsBySessionKey[chatJid] else {
                return nil
            }
            if candidate.runId == nil || effectiveRunId == nil || candidate.runId == effectiveRunId {
                return store.sharedData.frozenInterruptWorkflowRunsBySessionKey.removeValue(forKey: chatJid)
            }
            return nil
        }()

        if settlement.settlesActiveRun, !isHistoricalExactReplay, enriched.steps == nil, !reducer.steps.isEmpty {
            enriched = enriched.with { $0.steps = reducer.steps }
        }

        let activeProvenance: HCSharedAppData.PreSettledWorkflowProvenance?
        if let provenance, !provenance.unresolvedRawRuns.isEmpty {
            activeProvenance = provenance
        } else if settlement.settlesActiveRun, !isHistoricalExactReplay, !reducer.workflowRuns.isEmpty {
            activeProvenance = HCSharedAppData.PreSettledWorkflowProvenance(
                unresolvedRawRuns: reducer.workflowRuns,
                fallbackSettledAtMs: store.now().timeIntervalSince1970 * 1000
            )
        } else if let savedFrozen, !savedFrozen.runs.isEmpty {
            activeProvenance = HCSharedAppData.PreSettledWorkflowProvenance(
                unresolvedRawRuns: savedFrozen.runs,
                fallbackSettledAtMs: store.now().timeIntervalSince1970 * 1000
            )
        } else {
            activeProvenance = nil
        }

        if isEligibleTerminal, let activeProvenance {
            let serverRuns = enriched.workflowRuns ?? []
            let existingMergedRuns = existingExactIdx.flatMap { existingList[$0].workflowRuns } ?? []
            let reconciled = Self.reconcileProvenanceWorkflowRuns(
                provenance: activeProvenance,
                existingMergedRuns: existingMergedRuns,
                settledFromServer: serverRuns,
                isInterruptedPartial: message.isInterruptedPartial
            )
            if !reconciled.mergedRuns.isEmpty {
                enriched = enriched.with { $0.workflowRuns = reconciled.mergedRuns }
            }
            if !reconciled.remainingUnresolved.isEmpty {
                storePreSettledWorkflowProvenance(
                    HCSharedAppData.PreSettledWorkflowProvenance(
                        unresolvedRawRuns: reconciled.remainingUnresolved,
                        fallbackSettledAtMs: activeProvenance.fallbackSettledAtMs
                    ),
                    under: Self.preSettledWorkflowMessageKey(chatJid: chatJid, messageId: message.id)
                )
            }
            if let syntheticIdx, provenance != nil, var list = store.messagesBySessionKey[chatJid],
               list.indices.contains(syntheticIdx) {
                list[syntheticIdx] = list[syntheticIdx].with { $0.workflowRuns = nil }
                store.messagesBySessionKey[chatJid] = list
            } else if let existingExactIdx, provenance != nil, var list = store.messagesBySessionKey[chatJid],
                      list.indices.contains(existingExactIdx) {
                list[existingExactIdx] = list[existingExactIdx].with { $0.workflowRuns = nil }
                store.messagesBySessionKey[chatJid] = list
            }
        }
        return enriched
    }

    func invalidateInterruptFallback(for key: String) {
        store.sharedData.interruptFallbackGenerationBySessionKey[key, default: 0] &+= 1
        store.cancelInterruptFallback(for: key)
    }

    func scheduleInterruptFallback(
        for key: String,
        scope: AccountTaskScope,
        delay: Duration = .seconds(10)
    ) {
        store.sharedData.interruptFallbackGenerationBySessionKey[key, default: 0] &+= 1
        let expectedGeneration = store.sharedData.interruptFallbackGenerationBySessionKey[key] ?? 0
        // Schedule on an independent taskScope key (`workflow-interrupt-fallback:*`) so a later
        // REST interrupt acknowledgement calling frozen `AppStore.scheduleInterruptFallback` (which
        // replaces `store.interruptFallbackTasks[key]`) cannot cancel workflow-card preservation,
        // while `expectedGeneration` fences this task strictly to the interrupted execution.
        _ = store.taskScope.spawnKeyed("workflow-interrupt-fallback:\(key)") { [weak store = self.store] in
            try? await Task.sleep(for: delay)
            guard let store, scope.isActive else { return }
            await SocketEventProjector(store: store).runInterruptFallbackCleanup(
                for: key,
                scope: scope,
                expectedGeneration: expectedGeneration
            )
        }
    }

    func runInterruptFallbackCleanup(
        for key: String,
        scope: AccountTaskScope,
        expectedGeneration: UInt64? = nil
    ) async {
        if let expectedGeneration,
           store.sharedData.interruptFallbackGenerationBySessionKey[key] != expectedGeneration {
            return
        }
        invalidateInterruptFallback(for: key)
        let wasStopping = store.stoppingSessionKeys.remove(key) != nil
        let isFrozen = store.reducerBySessionKey[key]?.isInterrupted == true
        let savedFrozenWorkflows = store.sharedData.frozenInterruptWorkflowRunsBySessionKey.removeValue(forKey: key)
        if isFrozen {
            var reducer = store.reducerBySessionKey[key] ?? StreamTurnReducer()
            let pendingText = reducer.partialText.trimmingCharacters(in: .whitespacesAndNewlines)
            let workflowRuns = !reducer.workflowRuns.isEmpty ? reducer.workflowRuns : (savedFrozenWorkflows?.runs ?? [])
            if !pendingText.isEmpty || !workflowRuns.isEmpty {
                reconcileAgentReply(
                    chatJid: key,
                    text: reducer.partialText,
                    runId: store.activeRunIdBySessionKey[key] ?? savedFrozenWorkflows?.runId,
                    steps: reducer.steps.isEmpty ? nil : reducer.steps,
                    workflowRuns: workflowRuns.isEmpty ? nil : workflowRuns
                )
            }
            reducer.reset()
            store.reducerBySessionKey[key] = reducer
        } else if let savedFrozenWorkflows, !savedFrozenWorkflows.runs.isEmpty {
            // Even if frozen `AppStore.scheduleInterruptFallback` already reset the reducer on a
            // workflow-only turn, promote the captured frozen workflow cards onto a synthetic reply.
            reconcileAgentReply(
                chatJid: key,
                text: "",
                runId: savedFrozenWorkflows.runId,
                steps: nil,
                workflowRuns: savedFrozenWorkflows.runs
            )
        }
        if wasStopping || isFrozen || savedFrozenWorkflows != nil {
            let (wsJid, sid) = SessionAddress.split(key)
            if let sid, let client = store.apiClient {
                let fallbackStartLiveGen = store.currentLiveMessageGen(for: key)
                let fallbackTicket = store.sharedData.threadLedger.beginFetch(for: key, at: store.now())
                if let page = try? await client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid), scope.isActive {
                    _ = store.reconcileLatestMessagesPage(
                        fresh: page.messages, hasMore: page.hasMore, for: key,
                        startedAtLiveGen: fallbackStartLiveGen, ticket: fallbackTicket
                    )
                }
            }
        }
    }

    @discardableResult
    func reconcileAgentReply(
        chatJid key: String,
        text: String,
        runId: String?,
        steps: [StreamingStep]?,
        workflowRuns: [WorkflowRunSnapshot]? = nil
    ) -> String {
        let resolvedWorkflowRuns: [WorkflowRunSnapshot]?
        if let workflowRuns, !workflowRuns.isEmpty {
            store.sharedData.frozenInterruptWorkflowRunsBySessionKey.removeValue(forKey: key)
            resolvedWorkflowRuns = workflowRuns
        } else if let saved = store.sharedData.frozenInterruptWorkflowRunsBySessionKey[key],
                  !saved.runs.isEmpty,
                  saved.runId == nil || runId == nil || saved.runId == runId {
            store.sharedData.frozenInterruptWorkflowRunsBySessionKey.removeValue(forKey: key)
            resolvedWorkflowRuns = saved.runs
        } else {
            resolvedWorkflowRuns = workflowRuns
        }
        let result = ChatMessageReconciler.reconcileAgentReply(
            chatJid: key, text: text, runId: runId, steps: steps, workflowRuns: resolvedWorkflowRuns,
            into: store.messagesBySessionKey[key] ?? [],
            unmatchedAssistantMessageId: store.unmatchedAssistantMessageIdBySessionKey[key]
        )
        if let replacement = result.replacedErrorId { applyErrorIDReplacements([replacement]) }
        store.messagesBySessionKey[key] = result.messages
        applyTracking(result.syntheticReplyIdUpdate, result.unmatchedAssistantMessageIdUpdate, for: key)
        if result.shouldPersistCache { store.schedulePersistCachedMessages(for: key) }
        if result.shouldRecordLiveArrival {
            let message = result.syntheticMessage
            store.recordLiveMessageArrival(id: message.id, sendKey: message.sendKey, for: key)
        }
        return result.syntheticMessage.id
    }

    private func applyTracking(
        _ synthetic: ChatMessageReconciler.FieldUpdate<String>,
        _ unmatched: ChatMessageReconciler.FieldUpdate<String>, for key: String
    ) {
        switch synthetic {
        case .unchanged: break
        case .set(let id): store.syntheticReplyIdBySessionKey[key] = id
        case .clear: store.syntheticReplyIdBySessionKey[key] = nil
        }
        switch unmatched {
        case .unchanged: break
        case .set(let id): store.unmatchedAssistantMessageIdBySessionKey[key] = id
        case .clear: store.unmatchedAssistantMessageIdBySessionKey[key] = nil
        }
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
        let rawExisting = store.messagesBySessionKey[key] ?? []
        let inFlightLiveIds: Set<String>
        if let startedAtLiveGen {
            let arrivals = store.sharedData.liveMessageArrivalGenBySessionKey[key] ?? [:]
            inFlightLiveIds = Set(arrivals.compactMap { $0.value > startedAtLiveGen ? $0.key : nil })
        } else {
            inFlightLiveIds = Set(store.recentWebSocketMessageIdsBySessionKey[key] ?? [])
        }
        let now = store.now()
        let result = ChatMessageReconciler.reconcileLatestMessagesPage(
            fresh: fresh, hasMore: hasMore, existing: rawExisting, sessionKey: key,
            ledger: &store.sharedData.threadLedger, requestedAt: ticket?.requestedAt ?? now, now: now,
            ticket: ticket, placeholderIds: store.cachePlaceholderIdsBySessionKey[key] ?? [],
            activeSyntheticId: store.syntheticReplyIdBySessionKey[key],
            unmatchedAssistantMessageId: store.unmatchedAssistantMessageIdBySessionKey[key],
            recentWebSocketMessageIds: store.recentWebSocketMessageIdsBySessionKey[key] ?? [],
            inFlightLiveIds: inFlightLiveIds, previousHasMore: store.hasMoreMessagesBySessionKey[key]
        )
        guard !result.isStale else { return rawExisting }
        var reconciledMessages = result.messages
        // Apply authoritative workflow settlement strictly to the 1-to-1 synthetic replacements
        // decided by `ThreadStateLedger` AND to exact persisted message IDs that retained pending
        // pre-settlement provenance from an earlier sparse/stale REST or WS pass.
        if !store.sharedData.preSettledSyntheticWorkflowRunsByKey.isEmpty {
            let existingById = Dictionary(rawExisting.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            let freshById = Dictionary(fresh.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            var processedTargetIds: Set<String> = []
            for replacement in result.replacedErrorIds where replacement.from.hasPrefix("reply-") {
                guard let synthetic = existingById[replacement.from],
                      let serverMsg = freshById[replacement.to],
                      serverMsg.isFromMe,
                      !serverMsg.isSystemMessage,
                      ChatMessageReconciler.isTerminalAssistantSourceKind(serverMsg.sourceKind),
                      serverMsg.sourceKind != "scheduled_task_result",
                      let targetIdx = reconciledMessages.firstIndex(where: { $0.id == replacement.to }) else {
                    continue
                }
                processedTargetIds.insert(replacement.to)
                let candidateKeys = candidatePreSettledKeys(
                    for: serverMsg,
                    matchedSynthetic: synthetic,
                    chatJid: key,
                    activeRunId: nil
                )
                for cacheKey in candidateKeys {
                    if let provenance = takePreSettledWorkflowProvenance(forKey: cacheKey),
                       !provenance.unresolvedRawRuns.isEmpty {
                        let serverRuns = serverMsg.workflowRuns ?? []
                        let reconciled = Self.reconcileProvenanceWorkflowRuns(
                            provenance: provenance,
                            existingMergedRuns: [],
                            settledFromServer: serverRuns,
                            isInterruptedPartial: serverMsg.isInterruptedPartial
                        )
                        if !reconciled.mergedRuns.isEmpty {
                            reconciledMessages[targetIdx] = reconciledMessages[targetIdx].with { $0.workflowRuns = reconciled.mergedRuns }
                        }
                        if !reconciled.remainingUnresolved.isEmpty {
                            storePreSettledWorkflowProvenance(
                                HCSharedAppData.PreSettledWorkflowProvenance(
                                    unresolvedRawRuns: reconciled.remainingUnresolved,
                                    fallbackSettledAtMs: provenance.fallbackSettledAtMs
                                ),
                                under: Self.preSettledWorkflowMessageKey(chatJid: key, messageId: serverMsg.id)
                            )
                        }
                        break
                    }
                }
            }
            for serverMsg in fresh where serverMsg.isFromMe && !serverMsg.isSystemMessage && !processedTargetIds.contains(serverMsg.id) {
                let msgKey = Self.preSettledWorkflowMessageKey(chatJid: key, messageId: serverMsg.id)
                guard let provenance = takePreSettledWorkflowProvenance(forKey: msgKey),
                      !provenance.unresolvedRawRuns.isEmpty,
                      let targetIdx = reconciledMessages.firstIndex(where: { $0.id == serverMsg.id }) else {
                    continue
                }
                let serverRuns = serverMsg.workflowRuns ?? []
                let existingMergedRuns = existingById[serverMsg.id]?.workflowRuns ?? []
                let reconciled = Self.reconcileProvenanceWorkflowRuns(
                    provenance: provenance,
                    existingMergedRuns: existingMergedRuns,
                    settledFromServer: serverRuns,
                    isInterruptedPartial: serverMsg.isInterruptedPartial
                )
                if !reconciled.mergedRuns.isEmpty {
                    reconciledMessages[targetIdx] = reconciledMessages[targetIdx].with { $0.workflowRuns = reconciled.mergedRuns }
                }
                if !reconciled.remainingUnresolved.isEmpty {
                    storePreSettledWorkflowProvenance(
                        HCSharedAppData.PreSettledWorkflowProvenance(
                            unresolvedRawRuns: reconciled.remainingUnresolved,
                            fallbackSettledAtMs: provenance.fallbackSettledAtMs
                        ),
                        under: msgKey
                    )
                }
            }
        }
        applyErrorIDReplacements(result.replacedErrorIds)
        for message in fresh where message.chatJid == key { store.reconcilePendingEcho(message) }
        let lost = result.lostMessages
        if !lost.isEmpty {
            HCDiagnosticSink.record(category: .websocket, level: .warning, title: "ThreadStateLedger VanishGuard triggered",
                                    detail: "session=\(key) lost=\(lost.map(\.id).joined(separator: ","))")
        }

        store.markAuthoritativeMessageReconcile(for: key)
        store.cachePlaceholderIdsBySessionKey.removeValue(forKey: key)
        store.serverConfirmedSessions.insert(key)
        store.recentWebSocketMessageIdsBySessionKey[key] = result.nextRecentWebSocketMessageIds
        if result.shouldClearSyntheticReplyId { store.syntheticReplyIdBySessionKey[key] = nil }
        if result.shouldClearUnmatchedAssistantMessageId { store.unmatchedAssistantMessageIdBySessionKey[key] = nil }
        store.messagesBySessionKey[key] = reconciledMessages
        if result.shouldEnqueuePageCommit && !fresh.isEmpty {
            store.activeEventRouter.enqueueMessagesPageCommit(sessionKey: key, messages: fresh)
        }
        store.hasMoreMessagesBySessionKey[key] = result.nextHasMore
        switch result.cacheDirective {
        case .persist:
            store.persistCachedMessages(for: key)
        case .evictAndReplaceAll:
            store.evictCachedMessages(for: key)
            store.activeEventRouter.enqueueMessagesPageCommit(sessionKey: key, messages: [], replaceAll: true)
        }
        return reconciledMessages
    }

    func mergeMessageLists(
        fresh: [ChatMessage],
        existing: [ChatMessage],
        hasMore: Bool? = nil,
        sessionKey: String? = nil,
        inFlightLiveIds: Set<String> = [],
        hasAuthoritativeLiveGen: Bool = false
    ) -> [ChatMessage] {
        for message in fresh where sessionKey == nil || message.chatJid == sessionKey {
            store.reconcilePendingEcho(message)
        }
        let result = ChatMessageReconciler.mergeMessageLists(
            fresh: fresh, existing: existing, hasMore: hasMore, sessionKey: sessionKey,
            inFlightLiveIds: inFlightLiveIds, hasAuthoritativeLiveGen: hasAuthoritativeLiveGen,
            ledger: store.sharedData.threadLedger, now: store.now(),
            recentWebSocketMessageIds: sessionKey.flatMap { store.recentWebSocketMessageIdsBySessionKey[$0] } ?? [],
            syntheticReplyIdBySessionKey: store.syntheticReplyIdBySessionKey
        )
        applyErrorIDReplacements(result.replacedErrorIds)
        for key in result.clearedSyntheticSessionKeys { store.syntheticReplyIdBySessionKey[key] = nil }
        return result.messages
    }
}
