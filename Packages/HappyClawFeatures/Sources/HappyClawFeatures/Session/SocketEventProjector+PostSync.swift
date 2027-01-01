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
        func beginFetch(_ store: AppStore?) -> (UInt64, ThreadStateLedger.FetchTicket, UInt64, UInt64)? {
            guard let store, scope.isActive, store.apiClient === client else { return nil }
            let generation = store.currentLiveMessageGen(for: chatJid)
            let ticket = store.sharedData.threadLedger.beginFetch(for: chatJid, at: store.now())
            let followUpTicket = store.sharedData.threadLedger.beginFollowUpFetch(for: chatJid)
            let contextTicket = store.sharedData.threadLedger.beginContextUsageFetch(for: chatJid)
            return (generation, ticket, followUpTicket, contextTicket)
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
            guard let (pass0LiveGen, pass0Ticket, pass0FollowUpRev, pass0ContextTicket) = beginFetch(store) else { return }

            async let pageTask = try? client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid)
            async let followUpsTask = try? client.fetchFollowUps(chatJid: chatJid)
            async let contextTask = try? client.fetchContextUsage(workspaceJid: wsJid, sessionId: sid)

            applyMessagesPage(await pageTask, to: store, startedAtLiveGen: pass0LiveGen, ticket: pass0Ticket)
            applyFollowUps(await followUpsTask, to: store, followUpTicket: pass0FollowUpRev)
            if let ctx = await contextTask, let store, scope.isActive, store.apiClient === client,
               store.sharedData.threadLedger.commitContextUsageFetch(pass0ContextTicket, for: chatJid) {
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
                      let (retryLiveGen, retryTicket, retryFollowUpRev, _) = beginFetch(store) else { return }

                async let retryPage = try? client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid)
                async let retryFollowUps = try? client.fetchFollowUps(chatJid: chatJid)
                applyMessagesPage(await retryPage, to: store, startedAtLiveGen: retryLiveGen, ticket: retryTicket)
                applyFollowUps(await retryFollowUps, to: store, followUpTicket: retryFollowUpRev)
                if isSettled(store) { return }
            }
        }
    }

    @discardableResult
    func reconcileIncomingMessage(
        _ message: ChatMessage,
        in key: String,
        allowSingletonSyntheticFallback: Bool = true,
        activeLiveRunId: String? = nil,
        activeLiveWorkflowRuns: [WorkflowRunSnapshot] = []
    ) -> ChatMessage? {
        // A tagged echo can advance the outbox only when its routing key matches its embedded session.
        if message.chatJid == key {
            store.reconcilePendingEcho(message)
        }
        let existingBefore = store.messagesBySessionKey[key] ?? []
        let result = ChatMessageReconciler.reconcileIncomingMessage(
            message, into: existingBefore,
            currentSyntheticReplyId: store.syntheticReplyIdBySessionKey[key],
            pendingOutgoing: store.pendingOutgoing, sessionKey: key, currentUserId: store.currentUser?.id,
            allowSingletonSyntheticFallback: allowSingletonSyntheticFallback,
            activeLiveRunId: activeLiveRunId,
            activeLiveWorkflowRuns: activeLiveWorkflowRuns
        )
        let replacedSynthetic: ChatMessage? = result.replacedErrorId.flatMap { replacement in
            guard replacement.from.hasPrefix("reply-") else { return nil }
            return existingBefore.first(where: { $0.id == replacement.from })
        }
        if let replacement = result.replacedErrorId { applyErrorIDReplacements([replacement]) }
        applyTracking(result.syntheticReplyIdUpdate, result.unmatchedAssistantMessageIdUpdate, for: key)
        switch result.outboxAction {
        case .none: break
        case let .acknowledge(id): store.acknowledgePendingMessage(id)
        case let .hideUntaggedEcho(id): store.pendingOutgoing[id]?.hiddenByTextEcho = true
        }
        store.messagesBySessionKey[key] = result.messages
        store.schedulePersistCachedMessages(for: key)
        return replacedSynthetic
    }

    /// True when an active turn is in flight alongside a pending synthetic reply belonging to a
    /// different (or untagged) execution, so blind singleton synthetic replacement must be disabled.
    static func hasPendingForeignSynthetic(
        in messages: [ChatMessage],
        activeRunId: String?,
        isActiveStreaming: Bool
    ) -> Bool {
        guard isActiveStreaming || (activeRunId?.isEmpty == false) else { return false }
        let lastUserIndex = messages.lastIndex(where: { !$0.isFromMe }) ?? -1
        return messages.enumerated().contains { idx, msg in
            guard idx > lastUserIndex, msg.isFromMe, msg.id.hasPrefix("reply-") else { return false }
            if let activeRunId, !activeRunId.isEmpty {
                return normalizedRunId(msg.deliveryRunId) != normalizedRunId(activeRunId)
            }
            return true
        }
    }

    nonisolated static func normalizedRunId(_ raw: String?) -> String? {
        ChatMessageReconciler.normalizedRunId(raw)
    }

    static func compatibleRunIds(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs = normalizedRunId(lhs), let rhs = normalizedRunId(rhs) else { return true }
        return lhs == rhs
    }

    static func normalizedEntry(_ entry: ActiveRunEntry) -> ActiveRunEntry {
        let id = normalizedRunId(entry.runId) ?? ""
        guard id != entry.runId else { return entry }
        return ActiveRunEntry(chatJid: entry.chatJid, runId: id, startedAt: entry.startedAt, phase: entry.phase)
    }

    func hasStarted(_ id: String, in key: String) -> Bool {
        store.startedRunIdsBySessionKey[key]?.contains { Self.normalizedRunId($0) == id } == true
    }

    /// Applies a coalesced high-frequency stream batch without clobbering intra-batch mutations
    /// on repeated same-run deltas and flushing prior-run deltas before mid-batch run transitions.
    func applyStreamBatch(_ batch: LiveTurnStreamBatch) {
        let chatJid = batch.sessionKey
        guard !batch.events.isEmpty else { return }
        let perf = HCPerf.begin(.streamDelta)
        defer { HCPerf.end(perf) }
        var reducer = store.reducerBySessionKey[chatJid] ?? StreamTurnReducer()
        let wasStreamingInitially = reducer.isStreaming
        var mutated = false
        var startedNewStreamInBatch = false
        for payload in batch.events {
            let isNestedEvent = (payload.isNested == true) || !(payload.parentToolUseId?.isEmpty ?? true)
            if let runId = Self.normalizedRunId(payload.runId) {
                let activeRunId = effectiveActiveRunId(for: chatJid)
                let alreadyStarted = hasStarted(runId, in: chatJid)
                if activeRunId != runId, alreadyStarted { continue }
                if !isNestedEvent {
                    if !alreadyStarted {
                        if mutated {
                            store.reducerBySessionKey[chatJid] = reducer
                            mutated = false
                        }
                        startRun(chatJid: chatJid, runId: runId)
                        reducer = store.reducerBySessionKey[chatJid] ?? StreamTurnReducer()
                    } else if activeRunId == runId,
                              store.activeRunIdBySessionKey[chatJid] == nil,
                              reducer.isStreaming {
                        store.activeRunIdBySessionKey[chatJid] = runId
                    }
                }
            }
            store.accountSession?.handleSubagentStreamEvent(sessionKey: chatJid, payload: payload)
            if isNestedEvent { continue }
            if isInterruptedOrHoldingFrozenBackup(for: chatJid) { continue }
            if !reducer.isStreaming, store.sharedData.threadLedger.preRunPersistedBaselineBySessionKey[chatJid] == nil {
                capturePreRunPersistedBaseline(for: chatJid, startedExplicitly: false)
            }
            let wasStreamingBeforeApply = reducer.isStreaming
            reducer.apply(payload, nowMs: store.now().timeIntervalSince1970 * 1000)
            if !wasStreamingBeforeApply && reducer.isStreaming && !wasStreamingInitially {
                startedNewStreamInBatch = true
            }
            mutated = true
        }
        if mutated {
            if startedNewStreamInBatch {
                store.sharedData.threadLedger.markRunActivity(for: chatJid)
            }
            store.reducerBySessionKey[chatJid] = reducer
        }
    }

    /// REST acknowledgements and WebSocket starts can arrive in either order.
    @discardableResult
    func startRun(chatJid: String, runId: String?, fromExplicitRunStarted: Bool = false) -> Bool {
        let runId = Self.normalizedRunId(runId)
        let previous = effectiveActiveRunId(for: chatJid)
        if let runId, hasStarted(runId, in: chatJid) {
            // Re-attach activeRunId idempotently after a queued-only snapshot or REST-first
            // `started` receipt when the same actively streaming owner receives matching WS frames,
            // without mutating run history, bumping post-clear run-start activity, or restarting
            // a frozen interrupted reducer.
            if previous == runId,
               store.reducerBySessionKey[chatJid]?.isStreaming == true {
                if store.activeRunIdBySessionKey[chatJid] == nil {
                    store.activeRunIdBySessionKey[chatJid] = runId
                }
                return true
            }
            return false
        }
        store.sharedData.threadLedger.markRunActivity(for: chatJid)
        if let runId { store.activeEventRouter.noteKnownRunId(runId, for: chatJid) }
        store.flushPendingStreamDeltas(for: chatJid)
        var reducer = store.reducerBySessionKey[chatJid] ?? StreamTurnReducer()
        let hasPriorStreamContent = !reducer.partialText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !reducer.steps.isEmpty
            || !reducer.workflowRuns.isEmpty
        // When a new run starts (or adopts a runId) while an existing streaming buffer holds text
        // already covered by a persisted terminal reply in the current turn's tail (e.g. a late
        // untagged tail delta from the previous turn), settle/reset the reducer cleanly so prior
        // reply residue cannot concatenate onto the new streaming turn—while still preserving
        // genuine early unpersisted deltas arriving ahead of `run_started` or REST acknowledgement.
        let allowPreExistingResidue = previous == nil
            && reducer.steps.isEmpty
            && store.sharedData.threadLedger.preRunPersistedBaselineBySessionKey[chatJid]?.startedExplicitly == false
        let hasPersistedTailResidue = reducer.isStreaming
            && hasPriorStreamContent
            && reducer.workflowRuns.isEmpty
            && hasPersistedCoverForPartialStream(
                reducer.partialText,
                runId: previous,
                runStartedAt: reducer.runStartedAt,
                allowPreExistingPersisted: allowPreExistingResidue,
                in: chatJid
            )
        let shouldResetUntaggedPriorStream = previous == nil && hasPersistedTailResidue
        let shouldResetPreviousForExplicitUntaggedStart = fromExplicitRunStarted
            && runId == nil
            && hasPersistedTailResidue

        var settledPrevious = false
        if let runId {
            store.activeRunIdBySessionKey[chatJid] = runId
            store.sharedData.reducerOwnerRunIdBySessionKey[chatJid] = runId
            store.unmatchedAssistantMessageIdBySessionKey[chatJid] = nil
            var recent = store.startedRunIdsBySessionKey[chatJid, default: []]
            recent.append(runId)
            store.startedRunIdsBySessionKey[chatJid] = Array(recent.suffix(8))
            if let previous, !previous.isEmpty, previous != runId {
                settleSupersededReducer(&reducer, previousRunId: previous, chatJid: chatJid)
                settledPrevious = true
                reducer.reset()
                clearPreRunPersistedBaseline(for: chatJid)
                store.unmatchedAssistantMessageIdBySessionKey[chatJid] = nil
            } else if shouldResetUntaggedPriorStream {
                settleSupersededReducer(
                    &reducer,
                    previousRunId: nil,
                    chatJid: chatJid,
                    allowPreExistingPersisted: allowPreExistingResidue
                )
                settledPrevious = true
                reducer.reset()
                clearPreRunPersistedBaseline(for: chatJid)
                store.unmatchedAssistantMessageIdBySessionKey[chatJid] = nil
            } else if previous == nil, reducer.isInterrupted {
                recordUnsettledPriorRun(nil, for: chatJid)
            }
            removeUnsettledPriorRun(runId, for: chatJid)
        } else if shouldResetPreviousForExplicitUntaggedStart {
            settleSupersededReducer(
                &reducer,
                previousRunId: previous,
                chatJid: chatJid,
                allowPreExistingPersisted: allowPreExistingResidue
            )
            settledPrevious = true
            reducer.reset()
            clearPreRunPersistedBaseline(for: chatJid)
            store.unmatchedAssistantMessageIdBySessionKey[chatJid] = nil
        }
        if !reducer.isStreaming {
            store.unmatchedAssistantMessageIdBySessionKey[chatJid] = nil
            store.stoppingSessionKeys.remove(chatJid)
            if runId == nil {
                // Starting a distinct untagged turn must clear any previous tagged run ownership.
                if !settledPrevious, let previous, !previous.isEmpty {
                    recordUnsettledPriorRun(previous, for: chatJid)
                }
                store.activeRunIdBySessionKey[chatJid] = nil
                store.sharedData.reducerOwnerRunIdBySessionKey.removeValue(forKey: chatJid)
            }
            if let saved = store.sharedData.frozenInterruptWorkflowRunsBySessionKey.removeValue(forKey: chatJid),
               !saved.runs.isEmpty,
               (runId == nil || Self.normalizedRunId(saved.runId) != runId) {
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
            capturePreRunPersistedBaseline(for: chatJid)
            reducer.start(startedAt: store.now())
        } else {
            if let runId { store.sharedData.systemLastRunIDs[chatJid] = runId }
            if fromExplicitRunStarted || runId != nil,
               let baseline = store.sharedData.threadLedger.preRunPersistedBaselineBySessionKey[chatJid],
               !baseline.startedExplicitly {
                store.sharedData.threadLedger.preRunPersistedBaselineBySessionKey[chatJid] = .init(
                    persistedIds: baseline.persistedIds,
                    wasServerConfirmed: baseline.wasServerConfirmed,
                    startedExplicitly: true
                )
            }
        }
        store.reducerBySessionKey[chatJid] = reducer
        return true
    }

    /// Active or frozen-backup workflow runs owned by the session's in-flight/interrupted turn
    /// (survives legacy `AppStore.scheduleInterruptFallback` reducer resets until the independent fallback settles).
    func activeOrFrozenWorkflowRuns(for chatJid: String) -> [WorkflowRunSnapshot] {
        if let reducer = store.reducerBySessionKey[chatJid],
           reducer.isStreaming || reducer.isInterrupted,
           !reducer.workflowRuns.isEmpty {
            return reducer.workflowRuns
        }
        return store.sharedData.frozenInterruptWorkflowRunsBySessionKey[chatJid]?.runs ?? []
    }

    static func normalizingDeliveryRunId(_ message: ChatMessage) -> ChatMessage {
        let id = normalizedRunId(message.deliveryRunId)
        guard id != message.deliveryRunId else { return message }
        return message.with { $0.deliveryRunId = id }
    }

    // A REST-first exact ID or matching owned workflow can identify a sparse terminal.
    // Neither text similarity nor a turn ID establishes delivery ownership.
    static func resolveTerminalOwner(_ message: ChatMessage, activeRunId: String?, ownsRun: Bool) -> ChatMessage {
        guard message.deliveryRunId == nil, ownsRun, let activeRunId, !activeRunId.isEmpty else { return message }
        return message.with { $0.deliveryRunId = activeRunId }
    }

    /// Active server-issued run ID owning the session's live or frozen-interrupted turn,
    /// falling back to the retained reducer owner across queued-only `active_run_snapshot` frames.
    func effectiveActiveRunId(for chatJid: String) -> String? {
        if let active = Self.normalizedRunId(store.activeRunIdBySessionKey[chatJid]) { return active }
        if let reducer = store.reducerBySessionKey[chatJid], reducer.isStreaming || reducer.isInterrupted {
            return Self.normalizedRunId(store.sharedData.reducerOwnerRunIdBySessionKey[chatJid])
        }
        return Self.normalizedRunId(store.sharedData.frozenInterruptWorkflowRunsBySessionKey[chatJid]?.runId)
    }

    /// True when `runId` belongs to a different/earlier execution than the session's current live turn
    /// (including when the live turn is untagged or only its frozen workflow backup remains).
    func isStaleRunIdForCurrentTurn(_ runId: String?, chatJid: String) -> Bool {
        guard let runId = Self.normalizedRunId(runId) else { return false }
        if let activeOwner = effectiveActiveRunId(for: chatJid), !activeOwner.isEmpty {
            return runId != activeOwner
        }
        let reducer = store.reducerBySessionKey[chatJid]
        let frozenBackup = store.sharedData.frozenInterruptWorkflowRunsBySessionKey[chatJid]
        let ownsActiveOrFrozenTurn = (reducer?.isStreaming == true)
            || (reducer?.isInterrupted == true)
            || (frozenBackup != nil)
        guard ownsActiveOrFrozenTurn else { return false }
        if let frozenRunId = Self.normalizedRunId(frozenBackup?.runId) {
            return runId != frozenRunId
        }
        let liveWorkflows = (reducer?.workflowRuns.isEmpty == false) ? (reducer?.workflowRuns ?? []) : (frozenBackup?.runs ?? [])
        let matchingRunMessages = (store.messagesBySessionKey[chatJid] ?? []).filter { Self.normalizedRunId($0.deliveryRunId) == runId }
        // Positive workflow identity match on a REST-first persisted row proves `runId` belongs to
        // the current untagged live turn rather than an older execution.
        if !liveWorkflows.isEmpty,
           matchingRunMessages.contains(where: { msg in
               guard let runs = msg.workflowRuns, !runs.isEmpty else { return false }
               return HCWorkflowProjection.hasCompatibleWorkflowMatch(liveWorkflows, runs)
           }) {
            return false
        }
        // Reject previously started foreign run IDs BEFORE weaker text-only matching so an older
        // completed run with generic text (e.g. "Done") cannot consume a newly started untagged run.
        if hasStarted(runId, in: chatJid) {
            return true
        }
        let activeText = (reducer?.partialText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !activeText.isEmpty,
           matchingRunMessages.contains(where: { msg in
               guard !msg.id.hasPrefix("reply-"),
                     !HCWorkflowProjection.hasConflictingWorkflowIdentities(liveWorkflows, msg.workflowRuns) else {
                   return false
               }
               if let runStart = reducer?.runStartedAt,
                  let msgDate = HCISO8601.date(from: msg.displayTimestamp),
                  msgDate.timeIntervalSince1970 < runStart.timeIntervalSince1970 - 1.0 {
                   return false
               }
               let msgText = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
               return !msgText.isEmpty && (msgText.hasPrefix(activeText) || activeText.hasPrefix(msgText))
           }) {
            return false
        }
        return !matchingRunMessages.isEmpty
    }

    /// True while a turn is frozen for interruption or holding a frozen workflow backup after a
    /// legacy `AppStore.scheduleInterruptFallback` reducer reset (blocking late deltas from resurrecting it).
    func isInterruptedOrHoldingFrozenBackup(for chatJid: String) -> Bool {
        if store.reducerBySessionKey[chatJid]?.isInterrupted == true { return true }
        guard let backup = store.sharedData.frozenInterruptWorkflowRunsBySessionKey[chatJid],
              !backup.runs.isEmpty else { return false }
        return store.reducerBySessionKey[chatJid]?.isStreaming != true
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
                    runId: effectiveActiveRunId(for: key) ?? savedFrozenWorkflows?.runId,
                    steps: reducer.steps.isEmpty ? nil : reducer.steps,
                    workflowRuns: workflowRuns.isEmpty ? nil : workflowRuns
                )
            }
            reducer.reset()
            clearPreRunPersistedBaseline(for: key)
            store.sharedData.reducerOwnerRunIdBySessionKey.removeValue(forKey: key)
            store.reducerBySessionKey[key] = reducer
        } else if !(store.reducerBySessionKey[key]?.isStreaming == true),
                  let savedFrozenWorkflows, !savedFrozenWorkflows.runs.isEmpty {
            // Even if frozen `AppStore.scheduleInterruptFallback` already reset the reducer on a
            // workflow-only turn, promote the captured frozen workflow cards onto a synthetic reply
            // (never while the reducer has resumed live streaming).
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
        workflowRuns: [WorkflowRunSnapshot]? = nil,
        allowFrozenFallback: Bool = true,
        inheritCurrentRunBaseline: Bool = true
    ) -> String {
        let runId = Self.normalizedRunId(runId)
        let resolvedWorkflowRuns: [WorkflowRunSnapshot]?
        let resolvedRunId: String?
        if let workflowRuns, !workflowRuns.isEmpty {
            store.sharedData.frozenInterruptWorkflowRunsBySessionKey.removeValue(forKey: key)
            resolvedWorkflowRuns = workflowRuns
            resolvedRunId = runId
        } else if allowFrozenFallback,
                  let saved = store.sharedData.frozenInterruptWorkflowRunsBySessionKey[key],
                  !saved.runs.isEmpty,
                  Self.compatibleRunIds(saved.runId, runId) {
            store.sharedData.frozenInterruptWorkflowRunsBySessionKey.removeValue(forKey: key)
            resolvedWorkflowRuns = saved.runs
            resolvedRunId = runId ?? Self.normalizedRunId(saved.runId)
        } else {
            resolvedWorkflowRuns = workflowRuns
            resolvedRunId = runId
        }
        let existingBefore = store.messagesBySessionKey[key] ?? []
        let result = ChatMessageReconciler.reconcileAgentReply(
            chatJid: key, text: text, runId: resolvedRunId, steps: steps, workflowRuns: resolvedWorkflowRuns,
            into: existingBefore,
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
        switch result.outcome {
        case let .mergedIntoUnmatched(existingId):
            return existingId
        case let .updatedExistingSynthetic(id), let .appendedSynthetic(id):
            if inheritCurrentRunBaseline,
               let baseline = store.sharedData.threadLedger.preRunPersistedBaselineBySessionKey[key] {
                var excludedIds = baseline.persistedIds
                if !baseline.wasServerConfirmed,
                   let runStartedAt = store.reducerBySessionKey[key]?.runStartedAt {
                    for msg in existingBefore where !msg.id.hasPrefix("reply-") {
                        if let msgDate = HCISO8601.date(from: msg.displayTimestamp),
                           msgDate.timeIntervalSince1970 < runStartedAt.timeIntervalSince1970 - 1.0 {
                            excludedIds.insert(msg.id)
                        }
                    }
                }
                if !excludedIds.isEmpty {
                    store.sharedData.threadLedger.recordSyntheticPreRunPersistedIds(excludedIds, for: id, in: key)
                }
            }
            return id
        }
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
        ticket: ThreadStateLedger.FetchTicket? = nil,
        delta: MessageDeltaPage? = nil
    ) -> [ChatMessage] {
        applyMessagesPage(fresh: fresh, hasMore: hasMore, for: key, startedAtLiveGen: startedAtLiveGen, ticket: ticket, delta: delta).messages
    }

    func applyMessagesPage(
        fresh: [ChatMessage], hasMore: Bool, for key: String,
        startedAtLiveGen: UInt64?, ticket: ThreadStateLedger.FetchTicket?,
        delta: MessageDeltaPage? = nil
    ) -> (messages: [ChatMessage], applied: Bool) {
        let fresh = fresh.map { Self.normalizingDeliveryRunId($0) }
        let rawExisting = store.messagesBySessionKey[key] ?? []
        let inFlightLiveIds: Set<String>
        if let startedAtLiveGen {
            let arrivals = store.sharedData.liveMessageArrivalGenBySessionKey[key] ?? [:]
            inFlightLiveIds = Set(arrivals.compactMap { $0.value > startedAtLiveGen ? $0.key : nil })
        } else {
            inFlightLiveIds = Set(store.recentWebSocketMessageIdsBySessionKey[key] ?? [])
        }
        let now = store.now()
        let activeReducer = store.reducerBySessionKey[key]
        let allowSingletonSyntheticFallback = !Self.hasPendingForeignSynthetic(
            in: rawExisting,
            activeRunId: effectiveActiveRunId(for: key),
            isActiveStreaming: activeReducer?.isStreaming == true || activeReducer?.isInterrupted == true
        )
        let activeWorkflowRunsForOwnership = activeOrFrozenWorkflowRuns(for: key)
        let activeRunIdForOwnership = effectiveActiveRunId(for: key)
        let result = ChatMessageReconciler.reconcileLatestMessagesPage(
            fresh: fresh, hasMore: hasMore, existing: rawExisting, sessionKey: key,
            ledger: &store.sharedData.threadLedger, requestedAt: ticket?.requestedAt ?? now, now: now,
            ticket: ticket, placeholderIds: store.cachePlaceholderIdsBySessionKey[key] ?? [],
            activeSyntheticId: store.syntheticReplyIdBySessionKey[key],
            unmatchedAssistantMessageId: store.unmatchedAssistantMessageIdBySessionKey[key],
            recentWebSocketMessageIds: store.recentWebSocketMessageIdsBySessionKey[key] ?? [],
            inFlightLiveIds: inFlightLiveIds, previousHasMore: store.hasMoreMessagesBySessionKey[key],
            allowSingletonSyntheticFallback: allowSingletonSyntheticFallback,
            activeLiveRunId: activeRunIdForOwnership,
            activeLiveWorkflowRuns: activeWorkflowRunsForOwnership
        )
        guard !result.isStale else { return (rawExisting, false) }
        if delta == nil { store.sharedData.threadLedger.lastFullPageAtBySessionKey[key] = now }
        let reconciledMessages = result.messages
        applyErrorIDReplacements(result.replacedErrorIds)
        for message in fresh where message.chatJid == key { store.reconcilePendingEcho(message) }
        let lost = result.lostMessages
        if !lost.isEmpty {
            HCDiagnosticSink.record(category: .websocket, level: .warning, title: "ThreadStateLedger VanishGuard triggered",
                                    detail: "session=\(key) lost=\(lost.map(\.id).joined(separator: ","))")
        }

        let wasServerConfirmed = store.serverConfirmedSessions.contains(key)
        store.markAuthoritativeMessageReconcile(for: key)
        store.cachePlaceholderIdsBySessionKey.removeValue(forKey: key)
        store.serverConfirmedSessions.insert(key)
        store.recentWebSocketMessageIdsBySessionKey[key] = result.nextRecentWebSocketMessageIds
        if result.shouldClearSyntheticReplyId { store.syntheticReplyIdBySessionKey[key] = nil }
        if result.shouldClearUnmatchedAssistantMessageId { store.unmatchedAssistantMessageIdBySessionKey[key] = nil }
        store.messagesBySessionKey[key] = reconciledMessages
        let isSessionIdle = activeRunIdForOwnership == nil
            && activeReducer?.isStreaming != true
            && activeReducer?.isInterrupted != true
        settlePriorRunsOnMessagesPage(
            acceptedMessages: reconciledMessages, fresh: fresh, rawExisting: rawExisting,
            replacedErrorIds: result.replacedErrorIds,
            isSessionIdle: isSessionIdle, wasServerConfirmed: wasServerConfirmed, for: key
        )
        // The merged base may span holes. Only the actual REST rows prove sequence coverage.
        let fetched = delta?.messages ?? fresh
        if result.shouldEnqueuePageCommit && !fetched.isEmpty {
            let persisted = fetched.filter { !store.sharedData.threadLedger.isTombstoned($0.id, for: key) }
            if !persisted.isEmpty {
                store.activeEventRouter.enqueueMessagesPageCommit(sessionKey: key, messages: persisted)
            }
        }
        store.hasMoreMessagesBySessionKey[key] = result.nextHasMore
        switch result.cacheDirective {
        case .persist:
            store.persistCachedMessages(for: key)
        case .evictAndReplaceAll:
            store.evictCachedMessages(for: key)
            store.activeEventRouter.enqueueMessagesPageCommit(sessionKey: key, messages: [], replaceAll: true)
        }
        return (reconciledMessages, true)
    }

    func mergeMessageLists(
        fresh: [ChatMessage],
        existing: [ChatMessage],
        hasMore: Bool? = nil,
        sessionKey: String? = nil,
        inFlightLiveIds: Set<String> = [],
        hasAuthoritativeLiveGen: Bool = false
    ) -> [ChatMessage] {
        let fresh = fresh.map { Self.normalizingDeliveryRunId($0) }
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
