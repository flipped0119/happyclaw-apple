import Foundation
import HappyClawKit

/// Value-only reconciliation decisions shared by live events and REST snapshots.
public enum ChatMessageReconciler: Sendable {
    public struct IDReplacement: Sendable, Equatable {
        public let from: String
        public let to: String

        public init(from: String, to: String) {
            self.from = from
            self.to = to
        }
    }

    public enum FieldUpdate<Value: Sendable & Equatable>: Sendable, Equatable {
        case unchanged
        case set(Value)
        case clear
    }

    public static func normalizedRunId(_ raw: String?) -> String? {
        guard let id = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return nil }
        return id
    }

    /// The server pushes `stream_snapshot` right after `active_run_snapshot` on every (re)connect, but its
    /// snapshot map can outlive the run (e.g. `run_finished` whose runId no longer matched the server's
    /// projection). Restoring such a snapshot revived a finished conversation as "正在思考与生成回复…"
    /// until the next reconnect or the 30-minute server-side expiry. Only restore a run the server has just
    /// reported live: its runId must be the active run; without a runId the runner must be running.
    public static func shouldRestoreStreamSnapshot(runId: String?, activeRunId: String?, runnerState: String?) -> Bool {
        if let runId = normalizedRunId(runId) {
            return normalizedRunId(activeRunId) == runId
        }
        return runnerState == "running"
    }

    /// Minimum character count required for suffix-only or multi-line tail partial-stream matching,
    /// so short generic closers ("Done.", single-identifier endings) never match unrelated turns.
    public static let partialSuffixMinimumLength = 16

    /// True when `streamed` is a plausible partial stream of `persisted` (exact, prefix, or
    /// substantial suffix/multi-line tail when leading or middle `text_delta` frames were lost
    /// across a reconnect or sequence gap). Short strings (< `partialSuffixMinimumLength` chars)
    /// only match by exact/prefix so generic closers never falsely claim an unrelated turn.
    public static func isPartialStreamMatch(_ streamed: String, of persisted: String) -> Bool {
        let s = streamed.trimmingCharacters(in: .whitespacesAndNewlines)
        let p = persisted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !p.isEmpty else { return false }
        if p == s || p.hasPrefix(s) || s.hasPrefix(p) { return true }
        return isTailPartialStreamMatch(trimmedStreamed: s, ofTrimmedPersisted: p)
    }

    /// True ONLY when `streamed` is a strict non-prefix tail/suffix fragment of `persisted`
    /// (`>= partialSuffixMinimumLength` chars, strictly shorter than `persisted`, and NOT a prefix
    /// of `persisted`). Used to recognize late trailing residue from an already-persisted turn
    /// without mistaking an early retry prefix for old-turn residue.
    public static func isStrictTailPartialStreamMatch(_ streamed: String, of persisted: String) -> Bool {
        let s = streamed.trimmingCharacters(in: .whitespacesAndNewlines)
        let p = persisted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !p.isEmpty, s.count < p.count, !p.hasPrefix(s) else { return false }
        return isTailPartialStreamMatch(trimmedStreamed: s, ofTrimmedPersisted: p)
    }

    private static func isTailPartialStreamMatch(trimmedStreamed s: String, ofTrimmedPersisted p: String) -> Bool {
        if s.count >= partialSuffixMinimumLength, s.count <= p.count, p.hasSuffix(s) { return true }
        if s.count >= 24, s.count <= p.count {
            let lines = s.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if lines.count >= 2,
               let firstLine = lines.first, let lastLine = lines.last,
               firstLine.count >= partialSuffixMinimumLength, lastLine.count >= partialSuffixMinimumLength,
               let firstRange = p.range(of: firstLine) {
                var searchStart = firstRange.upperBound
                var allMiddleOrdered = true
                if lines.count > 2 {
                    for middleLine in lines.dropFirst().dropLast() {
                        guard let midRange = p.range(of: middleLine, range: searchStart..<p.endIndex) else {
                            allMiddleOrdered = false
                            break
                        }
                        searchStart = midRange.upperBound
                    }
                }
                if allMiddleOrdered {
                    var pIdx = p.endIndex
                    var lIdx = lastLine.endIndex
                    var matchedCount = 0
                    while pIdx > searchStart, lIdx > lastLine.startIndex {
                        let prevP = p.index(before: pIdx)
                        let prevL = lastLine.index(before: lIdx)
                        if p[prevP] != lastLine[prevL] { break }
                        pIdx = prevP
                        lIdx = prevL
                        matchedCount += 1
                    }
                    if matchedCount >= partialSuffixMinimumLength {
                        if lIdx == lastLine.startIndex { return true }
                        let lastPrefix = lastLine[lastLine.startIndex..<lIdx]
                        if p.range(of: lastPrefix, range: searchStart..<pIdx) != nil {
                            return true
                        }
                    }
                }
            }
        }
        return false
    }

    public static func isTerminalAssistantSourceKind(_ sourceKind: String?) -> Bool {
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

    public static func canReplaceSyntheticReply(synthetic: ChatMessage, incoming: ChatMessage) -> Bool {
        guard incoming.isFromMe, !incoming.isSystemMessage, Self.isTerminalAssistantSourceKind(incoming.sourceKind) else {
            return false
        }
        // Scheduled task results are independent out-of-band messages and must never swallow a live turn's synthetic reply.
        if incoming.sourceKind == "scheduled_task_result" {
            return false
        }
        if let sRun = normalizedRunId(synthetic.deliveryRunId),
           let iRun = normalizedRunId(incoming.deliveryRunId),
           sRun != iRun {
            return false
        }
        if HCWorkflowProjection.hasConflictingWorkflowIdentities(synthetic.workflowRuns, incoming.workflowRuns) {
            return false
        }
        return true
    }

    /// Shared WS/REST synthetic replacement guard: rejects replacing older or untagged foreign
    /// synthetics when the incoming message positively identifies the active turn (by `deliveryRunId`
    /// or matching active workflow identity), while still allowing replacement of the active turn's
    /// own synthetic (e.g. `agent_reply` -> `new_message`).
    public static func canReplaceSynthetic(
        synthetic: ChatMessage,
        incoming: ChatMessage,
        activeLiveRunId: String?,
        activeLiveWorkflowRuns: [WorkflowRunSnapshot]
    ) -> Bool {
        guard Self.canReplaceSyntheticReply(synthetic: synthetic, incoming: incoming) else { return false }
        let activeLiveRunId = normalizedRunId(activeLiveRunId)
        let syntheticRunId = normalizedRunId(synthetic.deliveryRunId)
        if let activeLiveRunId, normalizedRunId(incoming.deliveryRunId) == activeLiveRunId {
            if syntheticRunId == activeLiveRunId { return true }
            if syntheticRunId == nil,
               let incomingRuns = incoming.workflowRuns, !incomingRuns.isEmpty,
               let syntheticRuns = synthetic.workflowRuns, !syntheticRuns.isEmpty,
               HCWorkflowProjection.hasCompatibleWorkflowMatch(syntheticRuns, incomingRuns) {
                return true
            }
            return false
        }
        if !activeLiveWorkflowRuns.isEmpty,
           let incomingRuns = incoming.workflowRuns, !incomingRuns.isEmpty,
           HCWorkflowProjection.hasCompatibleWorkflowMatch(activeLiveWorkflowRuns, incomingRuns) {
            let matchesActiveRun = activeLiveRunId != nil && syntheticRunId == activeLiveRunId
            let matchesWorkflow = synthetic.workflowRuns.map { HCWorkflowProjection.hasCompatibleWorkflowMatch($0, incomingRuns) } ?? false
            return matchesActiveRun || matchesWorkflow
        }
        return true
    }

    public static func matchingSyntheticReplyIndex(
        for incoming: ChatMessage,
        in list: [ChatMessage],
        allowSingletonFallback: Bool = true,
        activeLiveRunId: String? = nil,
        activeLiveWorkflowRuns: [WorkflowRunSnapshot] = []
    ) -> Int? {
        let canReplace: (ChatMessage, ChatMessage) -> Bool = { synthetic, candidate in
            Self.canReplaceSynthetic(
                synthetic: synthetic,
                incoming: candidate,
                activeLiveRunId: activeLiveRunId,
                activeLiveWorkflowRuns: activeLiveWorkflowRuns
            )
        }
        let lastUserIndex = list.lastIndex(where: { !$0.isFromMe }) ?? -1
        let candidateIndices = list.indices.filter { idx in
            idx > lastUserIndex && list[idx].isFromMe && list[idx].id.hasPrefix("reply-")
        }
        guard !candidateIndices.isEmpty else { return nil }

        // 1. Exact identity match by deliveryRunId or turnId.
        if let exactIdentityIdx = candidateIndices.last(where: { idx in
            guard canReplace(list[idx], incoming) else { return false }
            if let lhsRun = normalizedRunId(list[idx].deliveryRunId),
               let rhsRun = normalizedRunId(incoming.deliveryRunId),
               lhsRun == rhsRun {
                return true
            }
            if let lhsTurn = list[idx].turnId, !lhsTurn.isEmpty, lhsTurn == incoming.turnId {
                return true
            }
            return false
        }) {
            return exactIdentityIdx
        }

        // 2. Unique compatible workflow identity match (takes precedence over identical generic reply text
        //    such as "Done" and rejects ambiguous multi-candidate matches).
        if let incomingRuns = incoming.workflowRuns, !incomingRuns.isEmpty {
            let workflowMatches = candidateIndices.filter { idx in
                guard canReplace(list[idx], incoming),
                      let syntheticRuns = list[idx].workflowRuns, !syntheticRuns.isEmpty else {
                    return false
                }
                return HCWorkflowProjection.hasCompatibleWorkflowMatch(syntheticRuns, incomingRuns)
            }
            if workflowMatches.count == 1 {
                return workflowMatches[0]
            }
        }

        // 3. Exact trimmed content match (refuses matches whose workflow identities conflict).
        let incomingTrimmed = incoming.content.trimmingCharacters(in: .whitespacesAndNewlines)
        if !incomingTrimmed.isEmpty {
            if let exactContentIdx = candidateIndices.last(where: { idx in
                guard canReplace(list[idx], incoming),
                      !HCWorkflowProjection.hasConflictingWorkflowIdentities(list[idx].workflowRuns, incoming.workflowRuns) else {
                    return false
                }
                let syntheticTrimmed = list[idx].content.trimmingCharacters(in: .whitespacesAndNewlines)
                return !syntheticTrimmed.isEmpty && syntheticTrimmed == incomingTrimmed
            }) {
                return exactContentIdx
            }
        }

        // 4. Unique partial-stream match (prefix or substantial tail when leading deltas were lost).
        if !incomingTrimmed.isEmpty {
            let partialMatches = candidateIndices.filter { idx in
                guard canReplace(list[idx], incoming),
                      !HCWorkflowProjection.hasConflictingWorkflowIdentities(list[idx].workflowRuns, incoming.workflowRuns) else {
                    return false
                }
                return Self.isPartialStreamMatch(list[idx].content, of: incomingTrimmed)
            }
            if partialMatches.count == 1 {
                return partialMatches[0]
            }
        }

        // 5. Single-synthetic fallback: only safe when there is exactly ONE unreplaced synthetic
        //    after the last user message (refuses blind tail replacement across consecutive runs).
        if allowSingletonFallback,
           candidateIndices.count == 1,
           canReplace(list[candidateIndices[0]], incoming) {
            return candidateIndices[0]
        }

        return nil
    }

    public static func messagesRepresentSameAssistantReply(_ lhs: ChatMessage, _ rhs: ChatMessage) -> Bool {
        if let lhsRun = normalizedRunId(lhs.deliveryRunId),
           let rhsRun = normalizedRunId(rhs.deliveryRunId) {
            return lhsRun == rhsRun
        }
        if let lhsTurn = lhs.turnId, !lhsTurn.isEmpty, lhsTurn == rhs.turnId {
            return true
        }
        let lhsText = lhs.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhsText = rhs.content.trimmingCharacters(in: .whitespacesAndNewlines)
        return !lhsText.isEmpty && lhsText == rhsText
    }

    public static func mergeMessage(incoming: ChatMessage, existing: ChatMessage) -> ChatMessage {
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
            workflowRuns: HCWorkflowProjection.mergeWorkflowRuns(existing: existing.workflowRuns, incoming: incoming.workflowRuns),
            ingestSequence: incoming.ingestSequence ?? existing.ingestSequence
        )
    }

    /// Generates an ISO-8601 UTC timestamp guaranteed to sort strictly after `latestExisting`
    /// even when the device clock lags behind the server clock.
    public static func monotonicTimestamp(after latestExisting: String?, now: Date = Date()) -> String {
        let fractional = HCISO8601.fractional
        var target = now
        if let latestExisting, !latestExisting.isEmpty {
            if let parsed = HCISO8601.date(from: latestExisting) {
                let minNext = parsed.addingTimeInterval(0.001)
                if minNext.timeIntervalSinceReferenceDate > target.timeIntervalSinceReferenceDate {
                    target = minNext
                }
            }
        }
        return fractional.string(from: target)
    }

    public static func recordRecentWebSocketMessage(id: String, in recent: [String], maxCount: Int = 16) -> [String] {
        var recent = recent
        if let idx = recent.firstIndex(of: id) {
            recent.remove(at: idx)
        }
        recent.append(id)
        return Array(recent.suffix(max(0, maxCount)))
    }

    public static func latestPersistedTerminalAssistantMessageId(in messages: [ChatMessage]) -> String? {
        messages.last(where: { msg in
            msg.isFromMe
                && !msg.id.hasPrefix("reply-")
                && Self.isTerminalAssistantSourceKind(msg.sourceKind)
        })?.id
    }

    public struct ActiveRunSettlement: Sendable, Equatable {
        public let finishesReply: Bool
        public let isScheduledResult: Bool
        public let matchesCurrentRun: Bool
        public let settlesActiveRun: Bool
    }

    public static func activeRunSettlement(
        for message: ChatMessage,
        activeRunId: String?,
        hasActiveTurn: Bool? = nil,
        allowUntaggedMatch: Bool = true
    ) -> ActiveRunSettlement {
        let terminal = isTerminalAssistantSourceKind(message.sourceKind)
        let scheduled = message.sourceKind == "scheduled_task_result"
        let active = normalizedRunId(activeRunId)
        let incoming = normalizedRunId(message.deliveryRunId)
        let isLiveTurn = hasActiveTurn ?? (active != nil)
        let matches: Bool
        if let active {
            if let incoming {
                matches = incoming == active
            } else {
                matches = allowUntaggedMatch
            }
        } else if isLiveTurn {
            matches = incoming != nil || allowUntaggedMatch
        } else {
            matches = true
        }
        return ActiveRunSettlement(
            finishesReply: terminal, isScheduledResult: scheduled, matchesCurrentRun: matches,
            settlesActiveRun: terminal && !scheduled && matches
        )
    }

    public static func selectIdleTransitionSyncKeys(
        idleTransitionKeys: [String], activeSessionKey: String?, backgroundLimit: Int = 3
    ) -> [String] {
        var keys: [String] = []
        if let activeSessionKey, idleTransitionKeys.contains(activeSessionKey) {
            keys.append(activeSessionKey)
        }
        keys += idleTransitionKeys.filter { $0 != activeSessionKey }.sorted().prefix(max(0, backgroundLimit))
        return keys
    }

    public static func applyFollowUpTransition(_ transition: FollowUpTransition, to messages: [ChatMessage]) -> [ChatMessage]? {
        var list = messages
        guard let idx = list.firstIndex(where: { $0.id == transition.id }) else { return nil }
        list[idx] = list[idx].with {
            $0.deliveryStatus = transition.deliveryStatus
            $0.deliveryUpdatedAt = transition.deliveryUpdatedAt
            $0.deliveryRunId = transition.deliveryRunId ?? $0.deliveryRunId
        }
        return list
    }

    public static func syncFollowUpContent(_ items: [QueuedFollowUp], into messages: [ChatMessage]) -> [ChatMessage]? {
        guard !items.isEmpty, !messages.isEmpty else { return nil }
        var list = messages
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
        return changed ? list : nil
    }

    public struct AppendMessageResult: Sendable, Equatable {
        public let messages: [ChatMessage]
        public let appended: Bool
        public let shouldClearAssistantTracking: Bool
    }

    public static func appendMessageIfNeeded(
        _ message: ChatMessage,
        to messages: [ChatMessage],
        isTombstoned: (String) -> Bool = { _ in false }
    ) -> AppendMessageResult {
        guard !isTombstoned(message.id) else {
            return AppendMessageResult(messages: messages, appended: false, shouldClearAssistantTracking: false)
        }
        let append = !messages.contains { $0.id == message.id }
        return AppendMessageResult(
            messages: append ? messages + [message] : messages,
            appended: append, shouldClearAssistantTracking: !message.isFromMe
        )
    }

    public struct IncomingReconciliationResult: Sendable, Equatable {
        public enum OutboxAction: Sendable, Equatable {
            case none
            case acknowledge(clientMessageId: String)
            case hideUntaggedEcho(pendingId: String)
        }

        public let messages: [ChatMessage]
        public let replacedErrorId: IDReplacement?
        public let syntheticReplyIdUpdate: FieldUpdate<String>
        public let unmatchedAssistantMessageIdUpdate: FieldUpdate<String>
        public let outboxAction: OutboxAction
    }

    public static func reconcileIncomingMessage(
        _ message: ChatMessage, into existing: [ChatMessage], currentSyntheticReplyId: String?,
        pendingOutgoing: [String: PendingOutgoingMessage], sessionKey: String, currentUserId: String?,
        allowSingletonSyntheticFallback: Bool = true,
        activeLiveRunId: String? = nil,
        activeLiveWorkflowRuns: [WorkflowRunSnapshot] = []
    ) -> IncomingReconciliationResult {
        var list = existing
        var replacement: IDReplacement?
        var synthetic: FieldUpdate<String> = .unchanged
        var unmatched: FieldUpdate<String> = .unchanged
        var action: IncomingReconciliationResult.OutboxAction = .none
        if let index = list.firstIndex(where: { $0.id == message.id }) {
            list[index] = mergeMessage(incoming: message, existing: list[index])
        } else if message.isFromMe {
            let terminal = isTerminalAssistantSourceKind(message.sourceKind)
            if terminal, let index = matchingSyntheticReplyIndex(
                for: message,
                in: list,
                allowSingletonFallback: allowSingletonSyntheticFallback,
                activeLiveRunId: activeLiveRunId,
                activeLiveWorkflowRuns: activeLiveWorkflowRuns
            ) {
                let oldId = list[index].id
                replacement = IDReplacement(from: oldId, to: message.id)
                list[index] = mergeMessage(incoming: message, existing: list[index])
                if currentSyntheticReplyId == oldId {
                    let remaining = list.last { $0.isFromMe && $0.id.hasPrefix("reply-") }
                    synthetic = remaining.map { .set($0.id) } ?? .clear
                }
            } else {
                list.append(message)
                if terminal && message.sourceKind != "scheduled_task_result" {
                    unmatched = .set(message.id)
                }
            }
        } else {
            synthetic = .clear
            unmatched = .clear
            if message.isEligibleForOutgoingEchoMatch,
               let id = message.clientMessageId, !id.isEmpty,
               let index = list.firstIndex(where: { $0.isEligibleForOutgoingEchoMatch && $0.id.hasPrefix("local-") && $0.clientMessageId == id }) {
                replacement = IDReplacement(from: list[index].id, to: message.id)
                list[index] = mergeMessage(incoming: message, existing: list[index])
            } else {
                if message.isEligibleForOutgoingEchoMatch {
                    if let id = message.clientMessageId, !id.isEmpty {
                        if pendingOutgoing[id]?.sessionKey == sessionKey, message.chatJid == sessionKey {
                            action = .acknowledge(clientMessageId: id)
                        }
                    } else if let id = PendingOutgoingMessage.matchUntaggedEcho(
                        message, in: pendingOutgoing, sessionKey: sessionKey, currentUserId: currentUserId
                    ) {
                        action = .hideUntaggedEcho(pendingId: id)
                    }
                }
                list.append(message)
            }
        }
        return IncomingReconciliationResult(
            messages: list, replacedErrorId: replacement, syntheticReplyIdUpdate: synthetic,
            unmatchedAssistantMessageIdUpdate: unmatched, outboxAction: action
        )
    }

    public struct AgentReplyReconciliationResult: Sendable, Equatable {
        public enum Outcome: Sendable, Equatable {
            case mergedIntoUnmatched(existingId: String)
            case updatedExistingSynthetic(id: String)
            case appendedSynthetic(id: String)
        }

        public let messages: [ChatMessage]
        public let syntheticMessage: ChatMessage
        public let outcome: Outcome
        public let replacedErrorId: IDReplacement?
        public let syntheticReplyIdUpdate: FieldUpdate<String>
        public let unmatchedAssistantMessageIdUpdate: FieldUpdate<String>
        public let shouldPersistCache: Bool
        public let shouldRecordLiveArrival: Bool
    }

    public static func reconcileAgentReply(
        chatJid key: String, text: String, runId: String?, steps: [StreamingStep]?,
        workflowRuns: [WorkflowRunSnapshot]? = nil,
        into existing: [ChatMessage], unmatchedAssistantMessageId: String?,
        fallbackSyntheticId: String? = nil, now: Date = Date()
    ) -> AgentReplyReconciliationResult {
        var list = existing
        let runId = normalizedRunId(runId)
        let syntheticId = runId.map { "reply-\($0)" } ?? fallbackSyntheticId ?? "reply-\(UUID().uuidString)"
        let syntheticTimestamp = Self.monotonicTimestamp(after: list.map(\.displayTimestamp).filter { !$0.isEmpty }.max(), now: now)
        let synthetic = ChatMessage(
            id: syntheticId,
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: text,
            timestamp: syntheticTimestamp,
            isFromMe: true,
            deliveryRunId: runId,
            steps: steps,
            workflowRuns: workflowRuns
        )

        // A synthetic reply knows the execution ID only. A persisted turnId identifies
        // the input turn and cannot establish ownership, even if its value equals runId.
        let lastUserIndex = list.lastIndex(where: { !$0.isFromMe }) ?? -1
        var candidateIndices: [Int] = []
        var seenIndices: Set<Int> = []
        if let unmatchedId = unmatchedAssistantMessageId,
           let unmatchedIdx = list.lastIndex(where: { $0.id == unmatchedId }),
           !list[unmatchedIdx].id.hasPrefix("reply-"),
           Self.canReplaceSyntheticReply(synthetic: synthetic, incoming: list[unmatchedIdx]) {
            seenIndices.insert(unmatchedIdx)
            candidateIndices.append(unmatchedIdx)
        }
        for idx in list.indices where idx > lastUserIndex {
            guard !list[idx].id.hasPrefix("reply-"),
                  Self.canReplaceSyntheticReply(synthetic: synthetic, incoming: list[idx]),
                  seenIndices.insert(idx).inserted else { continue }
            candidateIndices.append(idx)
        }
        let matchedPersistedIndex: Int? = {
            if let runId, let idx = candidateIndices.last(where: { normalizedRunId(list[$0].deliveryRunId) == runId }) {
                return idx
            }
            if let sRuns = synthetic.workflowRuns, !sRuns.isEmpty {
                let wfMatches = candidateIndices.filter { idx in
                    guard let pRuns = list[idx].workflowRuns, !pRuns.isEmpty else { return false }
                    return HCWorkflowProjection.hasCompatibleWorkflowMatch(pRuns, sRuns)
                }
                if wfMatches.count == 1 { return wfMatches[0] }
            }
            // Content-only fallback applies strictly to the tracked `unmatchedAssistantMessageId`
            // so a repeated generic reply (e.g. "Done") never merges a new workflow into an older row.
            let sTrimmed = synthetic.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !sTrimmed.isEmpty, let unmatchedId = unmatchedAssistantMessageId,
               let unmatchedIdx = candidateIndices.first(where: { list[$0].id == unmatchedId }),
               !HCWorkflowProjection.hasConflictingWorkflowIdentities(list[unmatchedIdx].workflowRuns, synthetic.workflowRuns) {
                let pTrimmed = list[unmatchedIdx].content.trimmingCharacters(in: .whitespacesAndNewlines)
                // One-way coverage: persisted row must cover the synthetic length so a short
                // unmatched reply ("OK") never swallows a longer new reply ("OK, here is...").
                if pTrimmed.count >= sTrimmed.count,
                   Self.isPartialStreamMatch(sTrimmed, of: pTrimmed) {
                    return unmatchedIdx
                }
            }
            return nil
        }()
        if let persistedIndex = matchedPersistedIndex {
            let persistedId = list[persistedIndex].id
            list[persistedIndex] = mergeMessage(incoming: list[persistedIndex], existing: synthetic)
            let clearsUnmatched: FieldUpdate<String> = (persistedId == unmatchedAssistantMessageId) ? .clear : .unchanged
            return AgentReplyReconciliationResult(
                messages: list, syntheticMessage: synthetic, outcome: .mergedIntoUnmatched(existingId: persistedId),
                replacedErrorId: syntheticId == persistedId ? nil : IDReplacement(from: syntheticId, to: persistedId),
                syntheticReplyIdUpdate: .unchanged, unmatchedAssistantMessageIdUpdate: clearsUnmatched,
                shouldPersistCache: true, shouldRecordLiveArrival: false
            )
        }

        let outcome: AgentReplyReconciliationResult.Outcome
        if let existingIndex = list.firstIndex(where: { $0.id == synthetic.id }) {
            list[existingIndex] = mergeMessage(incoming: synthetic, existing: list[existingIndex])
            outcome = .updatedExistingSynthetic(id: syntheticId)
        } else {
            list.append(synthetic)
            outcome = .appendedSynthetic(id: syntheticId)
        }
        return AgentReplyReconciliationResult(
            messages: list, syntheticMessage: synthetic, outcome: outcome, replacedErrorId: nil,
            syntheticReplyIdUpdate: .set(syntheticId), unmatchedAssistantMessageIdUpdate: .unchanged,
            shouldPersistCache: false, shouldRecordLiveArrival: true
        )
    }

    public struct LatestPageReconciliationResult: Sendable, Equatable {
        public enum CacheDirective: Sendable, Equatable {
            case persist
            case evictAndReplaceAll
        }

        public let messages: [ChatMessage]
        public let isStale: Bool
        public let dropped: [String]
        public let lostMessages: [ChatMessage]
        public let replacedErrorIds: [IDReplacement]
        public let nextRecentWebSocketMessageIds: [String]?
        public let shouldClearSyntheticReplyId: Bool
        public let shouldClearUnmatchedAssistantMessageId: Bool
        public let nextHasMore: Bool
        public let cacheDirective: CacheDirective
        public let shouldEnqueuePageCommit: Bool
    }

    public static func reconcileLatestMessagesPage(
        fresh: [ChatMessage], hasMore: Bool, existing: [ChatMessage], sessionKey: String,
        ledger: inout ThreadStateLedger, requestedAt: Date, now: Date,
        ticket: ThreadStateLedger.FetchTicket? = nil, placeholderIds: Set<String> = [],
        activeSyntheticId: String? = nil, unmatchedAssistantMessageId: String? = nil,
        recentWebSocketMessageIds: [String] = [], inFlightLiveIds: Set<String> = [], previousHasMore: Bool? = nil,
        allowSingletonSyntheticFallback: Bool = true,
        activeLiveRunId: String? = nil,
        activeLiveWorkflowRuns: [WorkflowRunSnapshot] = []
    ) -> LatestPageReconciliationResult {
        let extraLiveIds = fresh.isEmpty ? inFlightLiveIds : inFlightLiveIds.union(recentWebSocketMessageIds)
        var replacements: [IDReplacement] = []
        let canReplace: (ChatMessage, ChatMessage) -> Bool = { synthetic, incoming in
            Self.canReplaceSynthetic(
                synthetic: synthetic,
                incoming: incoming,
                activeLiveRunId: activeLiveRunId,
                activeLiveWorkflowRuns: activeLiveWorkflowRuns
            )
        }
        let result = ledger.reconcileSnapshot(
            prev: existing, snapshot: fresh, requestedAt: requestedAt, for: sessionKey,
            hasMore: hasMore, placeholderIds: placeholderIds, ticket: ticket,
            activeSyntheticId: activeSyntheticId, extraInFlightLiveIds: extraLiveIds,
            allowSingletonSyntheticFallback: allowSingletonSyntheticFallback,
            canReplaceSynthetic: canReplace,
            mergeMessage: { mergeRecordingReplacement($0, $1, into: &replacements) }
        )
        if result.isStale {
            return LatestPageReconciliationResult(
                messages: existing, isStale: true, dropped: [], lostMessages: [], replacedErrorIds: [],
                nextRecentWebSocketMessageIds: recentWebSocketMessageIds.isEmpty ? nil : recentWebSocketMessageIds,
                shouldClearSyntheticReplyId: false, shouldClearUnmatchedAssistantMessageId: false,
                nextHasMore: previousHasMore ?? false, cacheDirective: .persist, shouldEnqueuePageCommit: false
            )
        }
        let lost = ledger.findIllegitimatelyLostMessages(prev: existing, next: result.messages, for: sessionKey, now: now)
        let merged = result.messages
        let mergedIds = Set(merged.map(\.id))
        let freshIds = Set(fresh.map(\.id))

        let recent = recentWebSocketMessageIds.filter { fresh.isEmpty ? mergedIds.contains($0) : !freshIds.contains($0) }
        let evict = fresh.isEmpty && !merged.contains { !SessionMessageDiskCachePolicy.isEphemeralMessage($0) }
        let nextHasMore = !fresh.isEmpty && hasMore && retainsPagination(
            fresh: fresh, freshIds: freshIds, existing: existing, placeholderIds: placeholderIds, previousHasMore: previousHasMore
        )
        return LatestPageReconciliationResult(
            messages: merged, isStale: false, dropped: result.dropped, lostMessages: lost, replacedErrorIds: replacements,
            nextRecentWebSocketMessageIds: recent.isEmpty ? nil : recent,
            shouldClearSyntheticReplyId: activeSyntheticId.map { !mergedIds.contains($0) } ?? false,
            shouldClearUnmatchedAssistantMessageId: unmatchedAssistantMessageId.map { !mergedIds.contains($0) } ?? false,
            nextHasMore: nextHasMore, cacheDirective: evict ? .evictAndReplaceAll : .persist,
            shouldEnqueuePageCommit: !fresh.isEmpty || evict
        )
    }

    private static func retainsPagination(
        fresh: [ChatMessage], freshIds: Set<String>, existing: [ChatMessage],
        placeholderIds: Set<String>, previousHasMore: Bool?
    ) -> Bool {
        let nonEmptyFreshTs = fresh.map(\.displayTimestamp).filter { !$0.isEmpty }
        let oldestFreshTs = nonEmptyFreshTs.min()
        let newestFreshTs = nonEmptyFreshTs.max()
        let existingNonPlaceholder = existing.filter { !(placeholderIds.contains($0.id) && !freshIds.contains($0.id)) }
        let existingHasOverlap = existingNonPlaceholder.contains { old in
            guard !SessionMessageDiskCachePolicy.isEphemeralMessage(old) else { return false }
            if freshIds.contains(old.id) { return true }
            if let oldestFreshTs, let newestFreshTs {
                return old.displayTimestamp >= oldestFreshTs && old.displayTimestamp <= newestFreshTs
            }
            return false
        }
        let existingHadOlderHistory = oldestFreshTs.map { oldest in
            existingNonPlaceholder.contains { !SessionMessageDiskCachePolicy.isEphemeralMessage($0) && $0.displayTimestamp < oldest }
        } ?? false
        return existingHasOverlap && existingHadOlderHistory ? (previousHasMore ?? true) : true
    }

    private static func mergeRecordingReplacement(
        _ incoming: ChatMessage, _ existing: ChatMessage, into replacements: inout [IDReplacement]
    ) -> ChatMessage {
        if existing.id != incoming.id {
            replacements.append(IDReplacement(from: existing.id, to: incoming.id))
        }
        return mergeMessage(incoming: incoming, existing: existing)
    }

    public struct MergeMessageListsResult: Sendable, Equatable {
        public let messages: [ChatMessage]
        public let replacedErrorIds: [IDReplacement]
        public let clearedSyntheticSessionKeys: [String]
    }

    public static func mergeMessageLists(
        fresh: [ChatMessage], existing: [ChatMessage], hasMore: Bool? = nil, sessionKey: String? = nil,
        inFlightLiveIds: Set<String> = [], hasAuthoritativeLiveGen: Bool = false, ledger: ThreadStateLedger,
        now: Date, recentWebSocketMessageIds: [String] = [], syntheticReplyIdBySessionKey: [String: String] = [:]
    ) -> MergeMessageListsResult {
        if fresh.isEmpty && hasMore == nil {
            return MergeMessageListsResult(messages: existing, replacedErrorIds: [], clearedSyntheticSessionKeys: [])
        }
        var replacements: [IDReplacement] = []
        let recentWsIds = sessionKey == nil ? [] : recentWebSocketMessageIds
        let targetKey = sessionKey ?? "__merge_ephemeral__"
        let activeSyntheticId = sessionKey.flatMap { syntheticReplyIdBySessionKey[$0] }
            ?? syntheticReplyIdBySessionKey.values.first
        var scratch = ledger
        let result = scratch.reconcileSnapshot(
            prev: existing,
            snapshot: fresh,
            requestedAt: now,
            for: targetKey,
            hasMore: hasMore,
            activeSyntheticId: activeSyntheticId,
            extraInFlightLiveIds: inFlightLiveIds.union(recentWsIds),
            preserveNewerByTimestamp: !hasAuthoritativeLiveGen,
            canReplaceSynthetic: canReplaceSyntheticReply,
            mergeMessage: { mergeRecordingReplacement($0, $1, into: &replacements) }
        )
        let seenIds = Set(result.messages.map(\.id))
        let cleared = syntheticReplyIdBySessionKey.compactMap { key, id -> String? in
            guard sessionKey == nil || sessionKey == key else { return nil }
            return seenIds.contains(id) ? nil : key
        }.sorted()
        let sorted = result.messages.sorted { lhs, rhs in
            if lhs.displayTimestamp == rhs.displayTimestamp {
                return lhs.id < rhs.id
            }
            return lhs.displayTimestamp < rhs.displayTimestamp
        }
        return MergeMessageListsResult(messages: sorted, replacedErrorIds: replacements, clearedSyntheticSessionKeys: cleared)
    }
}
