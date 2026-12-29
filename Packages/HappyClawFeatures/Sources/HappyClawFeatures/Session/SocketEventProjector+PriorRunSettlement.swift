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
            if !sText.isEmpty, !iText.isEmpty,
               iText == sText || iText.hasPrefix(sText) || sText.hasPrefix(iText) {
                return true
            }
            return isSessionIdle && wasServerConfirmed && isNewAfterTail
        }
        return false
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
