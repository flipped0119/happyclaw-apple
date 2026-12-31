import Foundation
import HappyClawCore
import HappyClawKit

@MainActor
extension SocketEventProjector {
    private static let untaggedPriorRunSentinel = "__untagged__"

    private func hasPersistedTerminalMessage(forRunId runId: String, in key: String) -> Bool {
        guard let messages = store.messagesBySessionKey[key] else { return false }
        return messages.contains { msg in
            msg.isFromMe
                && !msg.isSystemMessage
                && !msg.id.hasPrefix("reply-")
                && ChatMessageReconciler.isTerminalAssistantSourceKind(msg.sourceKind)
                && msg.sourceKind != "scheduled_task_result"
                && Self.normalizedRunId(msg.deliveryRunId) == runId
        }
    }

    func recordUnsettledPriorRun(_ runId: String?, for key: String) {
        let normalized = Self.normalizedRunId(runId)
        if let normalized, hasPersistedTerminalMessage(forRunId: normalized, in: key) {
            return
        }
        let token = normalized ?? Self.untaggedPriorRunSentinel
        var pending = store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] ?? []
        if token != Self.untaggedPriorRunSentinel, pending.contains(token) { return }
        pending.append(token)
        store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] = Array(pending.suffix(8))
    }

    func removeUnsettledPriorRun(_ runId: String?, for key: String) {
        guard let runId = Self.normalizedRunId(runId),
              var pending = store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] else { return }
        pending.removeAll { $0 == runId }
        updateUnsettledPriorRuns(pending, for: key)
    }

    private func removeUntaggedPriorRun(for key: String) {
        guard var pending = store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key],
              let idx = pending.firstIndex(of: Self.untaggedPriorRunSentinel) else { return }
        pending.remove(at: idx)
        updateUnsettledPriorRuns(pending, for: key)
    }

    private func updateUnsettledPriorRuns(_ pending: [String], for key: String) {
        if pending.isEmpty {
            store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] = nil
            store.sharedData.threadLedger.restFirstUnresolvedTerminalIdsBySessionKey[key] = nil
        } else {
            store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] = pending
        }
    }

    func recordRestFirstUnresolvedTerminalId(_ messageId: String, for key: String) {
        guard !(store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key]?.isEmpty ?? true) else { return }
        var tracked = store.sharedData.threadLedger.restFirstUnresolvedTerminalIdsBySessionKey[key] ?? []
        tracked.removeAll { $0 == messageId }
        tracked.append(messageId)
        store.sharedData.threadLedger.restFirstUnresolvedTerminalIdsBySessionKey[key] = Array(tracked.suffix(32))
    }

    func consumeRestFirstUnresolvedTerminalId(_ messageId: String, for key: String) -> Bool {
        guard var tracked = store.sharedData.threadLedger.restFirstUnresolvedTerminalIdsBySessionKey[key],
              let idx = tracked.firstIndex(of: messageId) else { return false }
        tracked.remove(at: idx)
        store.sharedData.threadLedger.restFirstUnresolvedTerminalIdsBySessionKey[key] = tracked.isEmpty ? nil : tracked
        return true
    }

    func removeRestFirstUnresolvedTerminalId(_ messageId: String, for key: String) {
        _ = consumeRestFirstUnresolvedTerminalId(messageId, for: key)
    }

    func hasUnsettledPriorRun(
        for key: String, existingList: [ChatMessage], activeRunId: String?, isActiveStreaming: Bool
    ) -> Bool {
        if !(store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key]?.isEmpty ?? true) {
            return true
        }
        return Self.hasPendingForeignSynthetic(
            in: existingList, activeRunId: activeRunId, isActiveStreaming: isActiveStreaming
        )
    }

    func settlePriorRunOnPersistedMessage(
        _ message: ChatMessage, replacedSynthetic: ChatMessage?, for key: String
    ) {
        if let incomingRunId = Self.normalizedRunId(message.deliveryRunId) {
            removeUnsettledPriorRun(incomingRunId, for: key)
            return
        }
        if let replacedRunId = Self.normalizedRunId(replacedSynthetic?.deliveryRunId) {
            removeUnsettledPriorRun(replacedRunId, for: key)
            return
        }
        consumeOldestSyntheticlessPriorRun(for: key)
    }

    private func consumeOldestSyntheticlessPriorRun(for key: String) {
        guard var pending = store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key], !pending.isEmpty else { return }
        let currentMessages = store.messagesBySessionKey[key] ?? []
        let lastUserIndex = currentMessages.lastIndex(where: { !$0.isFromMe }) ?? -1
        let activeSyntheticRunIds = Set(
            currentMessages.enumerated()
                .filter { $0.offset > lastUserIndex && $0.element.isFromMe && $0.element.id.hasPrefix("reply-") }
                .compactMap { Self.normalizedRunId($0.element.deliveryRunId) }
        )
        if let idx = pending.firstIndex(where: { $0 == Self.untaggedPriorRunSentinel || !activeSyntheticRunIds.contains($0) }) {
            pending.remove(at: idx)
            updateUnsettledPriorRuns(pending, for: key)
        }
    }

    private static func hasReliableReplacementEvidence(
        synthetic: ChatMessage,
        incoming: ChatMessage,
        isSessionIdle: Bool,
        wasServerConfirmed: Bool,
        isNewAfterTail: Bool
    ) -> Bool {
        guard incoming.isFromMe, !incoming.isSystemMessage,
              ChatMessageReconciler.isTerminalAssistantSourceKind(incoming.sourceKind),
              incoming.sourceKind != "scheduled_task_result" else {
            return false
        }
        if let sRun = normalizedRunId(synthetic.deliveryRunId),
           let iRun = normalizedRunId(incoming.deliveryRunId) {
            return sRun == iRun
        }
        if let sTurn = synthetic.turnId, !sTurn.isEmpty, sTurn == incoming.turnId {
            return true
        }
        if let sRuns = synthetic.workflowRuns, !sRuns.isEmpty,
           let iRuns = incoming.workflowRuns, !iRuns.isEmpty,
           HCWorkflowProjection.hasCompatibleWorkflowMatch(sRuns, iRuns) {
            return true
        }
        if !HCWorkflowProjection.hasConflictingWorkflowIdentities(synthetic.workflowRuns, incoming.workflowRuns) {
            let sText = synthetic.content.trimmingCharacters(in: .whitespacesAndNewlines)
            let iText = incoming.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if ChatMessageReconciler.isPartialStreamMatch(sText, of: iText) {
                return true
            }
            return isSessionIdle && wasServerConfirmed && isNewAfterTail
        }
        return false
    }

    func capturePreRunPersistedBaseline(for key: String, startedExplicitly: Bool = true) {
        let persistedIds = Set(
            (store.messagesBySessionKey[key] ?? [])
                .lazy
                .filter { !$0.id.hasPrefix("reply-") }
                .map(\.id)
        )
        store.sharedData.threadLedger.preRunPersistedBaselineBySessionKey[key] = .init(
            persistedIds: persistedIds,
            wasServerConfirmed: store.serverConfirmedSessions.contains(key),
            startedExplicitly: startedExplicitly
        )
    }

    func clearPreRunPersistedBaseline(for key: String) {
        store.sharedData.threadLedger.preRunPersistedBaselineBySessionKey.removeValue(forKey: key)
    }

    /// Returns the index in `store.messagesBySessionKey[key]` of a persisted terminal assistant
    /// message in the current turn's tail whose content strictly covers `partialText`
    /// (`persisted.count >= partial.count`), preferring deterministic `deliveryRunId` matches first
    /// and requiring fresh-turn provenance (tracked `unmatchedAssistantMessageId` or arrival after
    /// the current run started) before falling back to untagged text coverage.
    private func persistedCoverIndexForPartialStream(
        _ partialText: String,
        runId: String?,
        runStartedAt: Date?,
        allowPreExistingPersisted: Bool = false,
        in key: String
    ) -> Int? {
        let trimmed = partialText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let messages = store.messagesBySessionKey[key], !messages.isEmpty else {
            return nil
        }
        let normalizedRun = Self.normalizedRunId(runId)
        let lastUserIndex = messages.lastIndex(where: { !$0.isFromMe }) ?? -1
        let tailPersisted: [(idx: Int, msg: ChatMessage, trimmedContent: String)] = messages.indices.compactMap { idx in
            guard idx > lastUserIndex else { return nil }
            let msg = messages[idx]
            guard msg.isFromMe, !msg.isSystemMessage, !msg.id.hasPrefix("reply-"),
                  ChatMessageReconciler.isTerminalAssistantSourceKind(msg.sourceKind),
                  msg.sourceKind != "scheduled_task_result" else { return nil }
            let pTrimmed = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
            return (idx, msg, pTrimmed)
        }
        guard !tailPersisted.isEmpty else { return nil }

        // 1. Deterministic `deliveryRunId` match always takes precedence over untagged text fallback,
        //    even when server finalization revised or shortened the final persisted text.
        if let normalizedRun,
           let exactRunMatch = tailPersisted.last(where: { candidate in
               Self.normalizedRunId(candidate.msg.deliveryRunId) == normalizedRun
           }) {
            return exactRunMatch.idx
        }

        let tailCandidates = tailPersisted.filter { $0.trimmedContent.count >= trimmed.count }
        guard !tailCandidates.isEmpty else { return nil }

        let baseline = store.sharedData.threadLedger.preRunPersistedBaselineBySessionKey[key]
        let activeRunId = effectiveActiveRunId(for: key)
        let validUnmatchedId: String? = store.unmatchedAssistantMessageIdBySessionKey[key].flatMap { id in
            if let baseline, baseline.persistedIds.contains(id) { return nil }
            return id
        }

        func hasCompatibleRunIdentity(_ msg: ChatMessage) -> Bool {
            let msgRun = Self.normalizedRunId(msg.deliveryRunId)
            if let normalizedRun, let msgRun, msgRun != normalizedRun { return false }
            if normalizedRun == nil, let msgRun, msgRun != activeRunId, hasStarted(msgRun, in: key) {
                return false
            }
            return true
        }

        // 2. Explicitly tracked unmatched assistant message for the current turn.
        if let validUnmatchedId,
           let unmatchedCandidate = tailCandidates.first(where: { $0.msg.id == validUnmatchedId }),
           hasCompatibleRunIdentity(unmatchedCandidate.msg),
           ChatMessageReconciler.isPartialStreamMatch(trimmed, of: unmatchedCandidate.trimmedContent) {
            return unmatchedCandidate.idx
        }

        // 3. Unique untagged text coverage for a persisted row that arrived after this run started
        //    (or strict non-prefix tail residue cleanup for an idle untagged fragment with no tools).
        guard trimmed.count >= ChatMessageReconciler.partialSuffixMinimumLength else { return nil }
        let untaggedMatches = tailCandidates.filter { candidate in
            guard hasCompatibleRunIdentity(candidate.msg),
                  ChatMessageReconciler.isPartialStreamMatch(trimmed, of: candidate.trimmedContent) else {
                return false
            }
            let isPreExisting = baseline?.persistedIds.contains(candidate.msg.id) ?? true
            if isPreExisting {
                guard allowPreExistingPersisted else { return false }
                return ChatMessageReconciler.isStrictTailPartialStreamMatch(trimmed, of: candidate.trimmedContent)
            }
            guard let baseline else { return false }
            if let runStartedAt, let msgDate = HCISO8601.date(from: candidate.msg.displayTimestamp) {
                return msgDate.timeIntervalSince1970 >= runStartedAt.timeIntervalSince1970 - 1.0
            }
            return baseline.wasServerConfirmed
        }
        return untaggedMatches.count == 1 ? untaggedMatches[0].idx : nil
    }

    func hasPersistedCoverForPartialStream(
        _ partialText: String,
        runId: String?,
        runStartedAt: Date?,
        allowPreExistingPersisted: Bool = false,
        in key: String
    ) -> Bool {
        persistedCoverIndexForPartialStream(
            partialText,
            runId: runId,
            runStartedAt: runStartedAt,
            allowPreExistingPersisted: allowPreExistingPersisted,
            in: key
        ) != nil
    }

    /// When a persisted terminal assistant row already covers `partialText`, merges any missing
    /// local `steps` onto that row and returns `true` so callers skip minting an orphan `reply-*`.
    func mergePartialStreamIfAlreadyPersisted(
        _ partialText: String,
        steps: [StreamingStep],
        runId: String?,
        runStartedAt: Date?,
        allowPreExistingPersisted: Bool = false,
        in key: String
    ) -> Bool {
        guard let idx = persistedCoverIndexForPartialStream(
            partialText,
            runId: runId,
            runStartedAt: runStartedAt,
            allowPreExistingPersisted: allowPreExistingPersisted,
            in: key
        ) else {
            return false
        }
        if var messages = store.messagesBySessionKey[key], idx < messages.count {
            if store.unmatchedAssistantMessageIdBySessionKey[key] == messages[idx].id {
                store.unmatchedAssistantMessageIdBySessionKey[key] = nil
            }
            let needsSteps = !steps.isEmpty && (messages[idx].steps?.isEmpty ?? true)
            let resolvedRun = Self.normalizedRunId(runId)
            let needsRunId = !allowPreExistingPersisted
                && resolvedRun != nil
                && Self.normalizedRunId(messages[idx].deliveryRunId) == nil
            if needsSteps || needsRunId {
                messages[idx] = messages[idx].with {
                    if needsSteps { $0.steps = steps }
                    if needsRunId { $0.deliveryRunId = resolvedRun }
                }
                store.messagesBySessionKey[key] = messages
                store.schedulePersistCachedMessages(for: key)
            }
        }
        return true
    }

    /// Settles a superseded live or frozen reducer before resetting it for a fresh run.
    func settleSupersededReducer(
        _ reducer: inout StreamTurnReducer,
        previousRunId: String?,
        chatJid: String,
        allowPreExistingPersisted: Bool = false
    ) {
        var mergedPreviousIntoPersisted = false
        let previousText = reducer.partialText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !reducer.isInterrupted {
            if !previousText.isEmpty || !reducer.workflowRuns.isEmpty {
                if reducer.workflowRuns.isEmpty,
                   mergePartialStreamIfAlreadyPersisted(
                       reducer.partialText,
                       steps: reducer.steps,
                       runId: previousRunId,
                       runStartedAt: reducer.runStartedAt,
                       allowPreExistingPersisted: allowPreExistingPersisted,
                       in: chatJid
                   ) {
                    mergedPreviousIntoPersisted = true
                } else {
                    var settledPrevious = reducer
                    settledPrevious.finish(at: store.now().timeIntervalSince1970 * 1000)
                    let replyId = reconcileAgentReply(
                        chatJid: chatJid,
                        text: reducer.partialText,
                        runId: previousRunId,
                        steps: reducer.steps.isEmpty ? nil : reducer.steps,
                        workflowRuns: settledPrevious.workflowRuns.isEmpty ? nil : settledPrevious.workflowRuns
                    )
                    mergedPreviousIntoPersisted = !replyId.hasPrefix("reply-")
                }
            }
        } else {
            let savedFrozen = store.sharedData.frozenInterruptWorkflowRunsBySessionKey.removeValue(forKey: chatJid)
            let frozenRuns = !reducer.workflowRuns.isEmpty ? reducer.workflowRuns : (savedFrozen?.runs ?? [])
            if !previousText.isEmpty || !frozenRuns.isEmpty {
                if frozenRuns.isEmpty,
                   mergePartialStreamIfAlreadyPersisted(
                       reducer.partialText,
                       steps: reducer.steps,
                       runId: previousRunId,
                       runStartedAt: reducer.runStartedAt,
                       allowPreExistingPersisted: allowPreExistingPersisted,
                       in: chatJid
                   ) {
                    mergedPreviousIntoPersisted = true
                } else {
                    let replyId = reconcileAgentReply(
                        chatJid: chatJid,
                        text: reducer.partialText,
                        runId: previousRunId,
                        steps: reducer.steps.isEmpty ? nil : reducer.steps,
                        workflowRuns: frozenRuns.isEmpty ? nil : frozenRuns
                    )
                    mergedPreviousIntoPersisted = !replyId.hasPrefix("reply-")
                }
            }
        }
        if !mergedPreviousIntoPersisted {
            recordUnsettledPriorRun(previousRunId, for: chatJid)
        }
    }

    func settlePriorRunsOnMessagesPage(
        acceptedMessages: [ChatMessage], fresh: [ChatMessage], rawExisting: [ChatMessage],
        replacedErrorIds: [ChatMessageReconciler.IDReplacement],
        isSessionIdle: Bool, wasServerConfirmed: Bool, for key: String
    ) {
        guard !(store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key]?.isEmpty ?? true) else { return }
        let freshById = Dictionary(fresh.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let existingPersisted = rawExisting.filter { !$0.id.hasPrefix("reply-") }
        let existingPersistedIds = Set(existingPersisted.map(\.id))
        let maxExistingSequence = existingPersisted.compactMap(\.ingestSequence).max()
        let maxExistingTimestamp = existingPersisted.map(\.displayTimestamp).filter { !$0.isEmpty }.max()
        func isAfterExistingTail(_ msg: ChatMessage) -> Bool {
            if let maxSeq = maxExistingSequence, let seq = msg.ingestSequence {
                return seq > maxSeq
            }
            if let maxTs = maxExistingTimestamp {
                return !msg.displayTimestamp.isEmpty && msg.displayTimestamp >= maxTs
            }
            return true
        }

        var consumedFreshIds = Set<String>()
        for replacement in replacedErrorIds where replacement.from.hasPrefix("reply-") {
            guard let synthetic = rawExisting.first(where: { $0.id == replacement.from }),
                  let rawIncoming = freshById[replacement.to] else { continue }
            let isNewAfterTail = !existingPersistedIds.contains(rawIncoming.id) && isAfterExistingTail(rawIncoming)
            guard Self.hasReliableReplacementEvidence(
                synthetic: synthetic,
                incoming: rawIncoming,
                isSessionIdle: isSessionIdle,
                wasServerConfirmed: wasServerConfirmed,
                isNewAfterTail: isNewAfterTail
            ) else { continue }
            if let syntheticRunId = Self.normalizedRunId(synthetic.deliveryRunId) {
                removeUnsettledPriorRun(syntheticRunId, for: key)
            } else {
                removeUntaggedPriorRun(for: key)
            }
            consumedFreshIds.insert(rawIncoming.id)
        }

        for msg in acceptedMessages where msg.isFromMe && !msg.isSystemMessage
            && !msg.id.hasPrefix("reply-")
            && ChatMessageReconciler.isTerminalAssistantSourceKind(msg.sourceKind)
            && msg.sourceKind != "scheduled_task_result" {
            guard let rawFresh = freshById[msg.id] else { continue }
            if let runId = Self.normalizedRunId(rawFresh.deliveryRunId) {
                removeUnsettledPriorRun(runId, for: key)
                continue
            }
            guard !consumedFreshIds.contains(msg.id),
                  !existingPersistedIds.contains(msg.id),
                  wasServerConfirmed,
                  isAfterExistingTail(rawFresh) else { continue }
            if isSessionIdle {
                consumeOldestSyntheticlessPriorRun(for: key)
            } else {
                recordRestFirstUnresolvedTerminalId(msg.id, for: key)
            }
        }
    }
}
