import HappyClawKit

extension ThreadStateLedger {
    public struct PreRunPersistedBaseline: Sendable, Equatable {
        public let persistedIds: Set<String>
        public let wasServerConfirmed: Bool
        public let startedExplicitly: Bool

        public init(persistedIds: Set<String>, wasServerConfirmed: Bool, startedExplicitly: Bool = true) {
            self.persistedIds = persistedIds
            self.wasServerConfirmed = wasServerConfirmed
            self.startedExplicitly = startedExplicitly
        }
    }

    /// Each retained row goes before its first surviving successor in the previous
    /// timeline. When several identities match that successor, the leftmost wins.
    static func mergeHeld(_ held: Set<Int>, from previous: [ChatMessage], into base: [ChatMessage]) -> [ChatMessage] {
        guard !held.isEmpty else { return base }
        var ids = [String: Int]()
        var sends = [String: Int]()
        var echoes = [String: Int]()
        for index in base.indices.reversed() {
            let row = base[index]
            ids[row.id] = index
            sends[row.sendKey] = index
            if row.isEligibleForOutgoingEchoMatch, let clientId = row.clientMessageId {
                echoes[clientId] = index
            }
        }

        var slots = Array(repeating: [Int](), count: base.count + 1)
        var slot = base.count
        for index in previous.indices.reversed() {
            if held.contains(index) { slots[slot].append(index) }
            let row = previous[index]
            var anchor = min(ids[row.id] ?? base.count, sends[row.sendKey] ?? base.count)
            if row.isEligibleForOutgoingEchoMatch && row.isOptimistic {
                anchor = min(anchor, echoes[row.clientMessageId ?? row.id] ?? base.count)
            }
            if anchor < base.count { slot = anchor }
        }

        var merged = [ChatMessage]()
        merged.reserveCapacity(base.count + held.count)
        for index in slots.indices {
            for old in slots[index].reversed() { merged.append(previous[old]) }
            if index < base.count { merged.append(base[index]) }
        }
        return merged
    }

    struct SyntheticTurnUserAnchor: Sendable, Equatable {
        let id: String
        let sendKey: String
        let clientMessageId: String?
        let timestamp: String

        init(_ user: ChatMessage) {
            self.id = user.id
            self.sendKey = user.sendKey
            self.clientMessageId = user.clientMessageId
            self.timestamp = user.displayTimestamp
        }

        func matches(_ message: ChatMessage) -> Bool {
            if id == message.id || sendKey == message.sendKey { return true }
            if let lc = clientMessageId, !lc.isEmpty, message.clientMessageId == lc || message.id == lc { return true }
            if let rc = message.clientMessageId, !rc.isEmpty, id == rc { return true }
            return false
        }
    }

    static func recordSyntheticOriginUsers(
        from existing: [ChatMessage],
        into anchors: inout [String: SyntheticTurnUserAnchor]
    ) {
        var latestUser: SyntheticTurnUserAnchor?
        for msg in existing {
            if !msg.isFromMe {
                latestUser = SyntheticTurnUserAnchor(msg)
            } else if msg.id.hasPrefix("reply-"), anchors[msg.id] == nil, let latestUser {
                anchors[msg.id] = latestUser
            }
        }
    }

    /// True when `snapshot`'s user turn immediately preceding `snapIndex` matches `synthetic`'s
    /// recorded (or local) preceding user turn. Matching against each snapshot row's own preceding
    /// user anchor allows legitimate non-trailing-turn merges (e.g. `[u1, persistedA, u2]`
    /// reconciling `[u1, replyA]`) while preserving cross-turn rejection.
    static func syntheticMatchesSnapshotTurn(
        _ synthetic: ChatMessage,
        atSyntheticIndex syntheticIndex: Int?,
        forSnapshotIndex snapIndex: Int,
        snapshot: [ChatMessage],
        existing: [ChatMessage],
        originAnchors: [String: SyntheticTurnUserAnchor]
    ) -> Bool {
        let anchor: SyntheticTurnUserAnchor? = originAnchors[synthetic.id]
            ?? syntheticIndex.flatMap { idx in
                existing[..<idx].last(where: { !$0.isFromMe }).map(SyntheticTurnUserAnchor.init)
            }
        guard let anchor else { return true }
        if let snapUserIdx = snapshot[..<snapIndex].lastIndex(where: { !$0.isFromMe }) {
            return anchor.matches(snapshot[snapUserIdx])
        }
        // Snapshot contains no user messages before `snapIndex` (e.g. assistant-only tail page):
        // allow matching only when `anchor` predates the snapshot's oldest row, never when
        // `anchor` is a newer local user turn the snapshot has not caught up to.
        if let oldestSnapTs = snapshot.map(\.displayTimestamp).filter({ !$0.isEmpty }).min(),
           !anchor.timestamp.isEmpty,
           anchor.timestamp < oldestSnapTs {
            return true
        }
        return false
    }

    static func syntheticMatchesTrailingSnapshotTurn(
        _ synthetic: ChatMessage,
        snapshot: [ChatMessage],
        lastSnapUserIndex: Int,
        existing: [ChatMessage],
        lastExistingUserIndex: Int,
        originAnchors: [String: SyntheticTurnUserAnchor]
    ) -> Bool {
        let syntheticIdx = lastExistingUserIndex >= 0 ? lastExistingUserIndex + 1 : nil
        return syntheticMatchesSnapshotTurn(
            synthetic,
            atSyntheticIndex: syntheticIdx,
            forSnapshotIndex: lastSnapUserIndex >= 0 ? lastSnapUserIndex + 1 : 0,
            snapshot: snapshot,
            existing: existing,
            originAnchors: originAnchors
        )
    }

    static func uniquePrefixSyntheticMatch(
        for incoming: ChatMessage,
        atSnapshotIndex snapIndex: Int,
        in candidates: [(index: Int, message: ChatMessage)],
        replaced: Set<String>,
        snapshot: [ChatMessage],
        existing: [ChatMessage],
        originAnchors: [String: SyntheticTurnUserAnchor],
        canReplace: (ChatMessage, ChatMessage) -> Bool
    ) -> ChatMessage? {
        let incomingTrimmed = incoming.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !incomingTrimmed.isEmpty else { return nil }
        let matches = candidates.filter { candidate in
            guard !replaced.contains(candidate.message.id),
                  syntheticMatchesSnapshotTurn(
                      candidate.message,
                      atSyntheticIndex: candidate.index,
                      forSnapshotIndex: snapIndex,
                      snapshot: snapshot,
                      existing: existing,
                      originAnchors: originAnchors
                  ),
                  canReplace(candidate.message, incoming),
                  !HCWorkflowProjection.hasConflictingWorkflowIdentities(candidate.message.workflowRuns, incoming.workflowRuns) else {
                return false
            }
            return ChatMessageReconciler.isPartialStreamMatch(candidate.message.content, of: incomingTrimmed)
        }
        return matches.count == 1 ? matches[0].message : nil
    }

    /// Returns the index in `base` of the persisted terminal assistant message within `synthetic`'s
    /// exact original user turn that strictly covers an unmatched, non-in-flight partial stream
    /// fragment (`>= 16` chars, strictly shorter than the persisted reply), so callers can merge
    /// local steps and record the ID replacement instead of silently dropping the orphan.
    static func stalePartialOrphanTargetIndex(
        for synthetic: ChatMessage,
        at syntheticIndex: Int,
        inExisting existing: [ChatMessage],
        base: [ChatMessage],
        originAnchors: [String: SyntheticTurnUserAnchor],
        syntheticClaimingSnapIds: Set<String>,
        canReplace: (ChatMessage, ChatMessage) -> Bool
    ) -> Int? {
        guard synthetic.workflowRuns?.isEmpty ?? true else { return nil }
        let sTrimmed = synthetic.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard sTrimmed.count >= ChatMessageReconciler.partialSuffixMinimumLength else { return nil }

        let anchor: SyntheticTurnUserAnchor? = originAnchors[synthetic.id]
            ?? existing[..<syntheticIndex].last(where: { !$0.isFromMe }).map(SyntheticTurnUserAnchor.init)
        let baseTurnRange: Range<Int>
        if let anchor {
            guard let baseUserIdx = base.lastIndex(where: { !$0.isFromMe && anchor.matches($0) }) else {
                return nil
            }
            let nextUserIdx = base[(baseUserIdx + 1)...].firstIndex(where: { !$0.isFromMe }) ?? base.endIndex
            baseTurnRange = (baseUserIdx + 1)..<nextUserIdx
        } else {
            let firstUserIdx = base.firstIndex(where: { !$0.isFromMe }) ?? base.endIndex
            baseTurnRange = base.startIndex..<firstUserIdx
        }

        for idx in baseTurnRange {
            let seen = base[idx]
            guard seen.isFromMe, !seen.isSystemMessage, !seen.id.hasPrefix("reply-"),
                  !syntheticClaimingSnapIds.contains(seen.id),
                  canReplace(synthetic, seen) else { continue }
            let pTrimmed = seen.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if sTrimmed.count < pTrimmed.count,
               ChatMessageReconciler.isPartialStreamMatch(sTrimmed, of: pTrimmed) {
                return idx
            }
        }
        return nil
    }
}
