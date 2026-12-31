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

    struct SnapshotSyntheticMatches {
        var matchedExistingBySnapIndex: [Int: ChatMessage] = [:]
        var replacedSyntheticIds: Set<String> = []
        var reservedSyntheticIds: Set<String> = []
        var syntheticClaimingSnapIds: Set<String> = []
    }

    static func uniqueWorkflowSyntheticMatch(
        for incoming: ChatMessage,
        in candidates: [ChatMessage],
        replaced: Set<String>,
        canReplace: (ChatMessage, ChatMessage) -> Bool
    ) -> ChatMessage? {
        guard let incomingRuns = incoming.workflowRuns, !incomingRuns.isEmpty else { return nil }
        let matches = candidates.filter { candidate in
            guard !replaced.contains(candidate.id), canReplace(candidate, incoming),
                  let candidateRuns = candidate.workflowRuns, !candidateRuns.isEmpty else { return false }
            return HCWorkflowProjection.hasCompatibleWorkflowMatch(candidateRuns, incomingRuns)
        }
        return matches.count == 1 ? matches[0] : nil
    }

    /// Assigns snapshot-to-existing assistant matches across the entire snapshot in strict
    /// precedence tiers (deterministic `deliveryRunId`/`turnId` → unique workflow → exact content
    /// → unique partial-stream → singleton fallback) so an earlier untagged snapshot row can never
    /// steal a synthetic reply that deterministically belongs to a later row in the same snapshot.
    static func resolveSnapshotAssistantMatches(
        dedupedSnapshot: [ChatMessage],
        existing: [ChatMessage],
        prevById: [String: ChatMessage],
        byRunId: [String: ChatMessage],
        byTurnId: [String: ChatMessage],
        bySyntheticContent: [String: ChatMessage],
        allSynthetics: [(index: Int, message: ChatMessage)],
        tailSynthetics: [ChatMessage],
        singlePendingSynthetic: ChatMessage?,
        lastExistingUserIndex: Int,
        lastSnapUserIndex: Int,
        originAnchors: [String: SyntheticTurnUserAnchor],
        preRunPersistedIdsBySyntheticId: [String: Set<String>],
        allowSingletonSyntheticFallback: Bool,
        canReplaceSynthetic: (ChatMessage, ChatMessage) -> Bool
    ) -> SnapshotSyntheticMatches {
        var result = SnapshotSyntheticMatches()

        // Pre-pass 0: reserve synthetics whose deterministic run/turn identity is already owned
        // by a `prevById` row in this snapshot so untagged rows cannot claim them via text fallback.
        if !allSynthetics.isEmpty {
            for snap in dedupedSnapshot where prevById[snap.id] != nil && snap.isFromMe {
                let snapRunId = ChatMessageReconciler.normalizedRunId(snap.deliveryRunId)
                let snapTurnId = (snap.turnId?.isEmpty == false) ? snap.turnId : nil
                guard snapRunId != nil || snapTurnId != nil else { continue }
                for candidate in allSynthetics {
                    let syn = candidate.message
                    guard canReplaceSynthetic(syn, snap) else { continue }
                    let matchesRun = snapRunId != nil && ChatMessageReconciler.normalizedRunId(syn.deliveryRunId) == snapRunId
                    let matchesTurn = snapTurnId != nil && syn.turnId == snapTurnId
                    if matchesRun || matchesTurn {
                        result.reservedSyntheticIds.insert(syn.id)
                    }
                }
            }
        }

        // Tier 1a: deterministic `deliveryRunId` across the whole snapshot.
        for (snapIdx, snap) in dedupedSnapshot.enumerated() where prevById[snap.id] == nil && snap.isFromMe {
            guard let runId = ChatMessageReconciler.normalizedRunId(snap.deliveryRunId),
                  let old = byRunId[runId] else { continue }
            if old.id.hasPrefix("reply-") {
                guard !result.replacedSyntheticIds.contains(old.id),
                      !result.reservedSyntheticIds.contains(old.id),
                      canReplaceSynthetic(old, snap) else { continue }
                result.replacedSyntheticIds.insert(old.id)
                result.syntheticClaimingSnapIds.insert(snap.id)
            }
            result.matchedExistingBySnapIndex[snapIdx] = old
        }

        // Tier 1b: deterministic `turnId` across remaining unmatched rows.
        for (snapIdx, snap) in dedupedSnapshot.enumerated()
        where prevById[snap.id] == nil && result.matchedExistingBySnapIndex[snapIdx] == nil && snap.isFromMe {
            guard let turnId = snap.turnId, !turnId.isEmpty,
                  let old = byTurnId[turnId] else { continue }
            if old.id.hasPrefix("reply-") {
                guard !result.replacedSyntheticIds.contains(old.id),
                      !result.reservedSyntheticIds.contains(old.id),
                      canReplaceSynthetic(old, snap) else { continue }
                result.replacedSyntheticIds.insert(old.id)
                result.syntheticClaimingSnapIds.insert(snap.id)
            }
            result.matchedExistingBySnapIndex[snapIdx] = old
        }

        // Tier 2: unique compatible workflow identity across remaining unmatched rows.
        if !tailSynthetics.isEmpty {
            for (snapIdx, snap) in dedupedSnapshot.enumerated()
            where prevById[snap.id] == nil && result.matchedExistingBySnapIndex[snapIdx] == nil && snap.isFromMe {
                let unavailable = result.replacedSyntheticIds.union(result.reservedSyntheticIds)
                if let workflowMatch = uniqueWorkflowSyntheticMatch(
                    for: snap,
                    in: tailSynthetics,
                    replaced: unavailable,
                    canReplace: canReplaceSynthetic
                ) {
                    result.matchedExistingBySnapIndex[snapIdx] = workflowMatch
                    result.replacedSyntheticIds.insert(workflowMatch.id)
                    result.syntheticClaimingSnapIds.insert(snap.id)
                }
            }
        }

        // Tier 3: exact trimmed content match across remaining unmatched rows.
        if !bySyntheticContent.isEmpty {
            for (snapIdx, snap) in dedupedSnapshot.enumerated()
            where prevById[snap.id] == nil && result.matchedExistingBySnapIndex[snapIdx] == nil && snap.isFromMe {
                let trimmed = snap.content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let old = bySyntheticContent[trimmed],
                      !result.replacedSyntheticIds.contains(old.id),
                      !result.reservedSyntheticIds.contains(old.id),
                      !(preRunPersistedIdsBySyntheticId[old.id]?.contains(snap.id) ?? false),
                      canReplaceSynthetic(old, snap),
                      !HCWorkflowProjection.hasConflictingWorkflowIdentities(old.workflowRuns, snap.workflowRuns) else {
                    continue
                }
                result.matchedExistingBySnapIndex[snapIdx] = old
                result.replacedSyntheticIds.insert(old.id)
                result.syntheticClaimingSnapIds.insert(snap.id)
            }
        }

        // Tier 4: unique partial-stream match (prefix or substantial tail) across remaining rows.
        if !allSynthetics.isEmpty {
            for (snapIdx, snap) in dedupedSnapshot.enumerated()
            where prevById[snap.id] == nil && result.matchedExistingBySnapIndex[snapIdx] == nil && snap.isFromMe {
                let unavailable = result.replacedSyntheticIds.union(result.reservedSyntheticIds)
                if let prefixMatch = uniquePrefixSyntheticMatch(
                    for: snap,
                    atSnapshotIndex: snapIdx,
                    in: allSynthetics,
                    replaced: unavailable,
                    snapshot: dedupedSnapshot,
                    existing: existing,
                    originAnchors: originAnchors,
                    preRunPersistedIdsBySyntheticId: preRunPersistedIdsBySyntheticId,
                    canReplace: canReplaceSynthetic
                ) {
                    result.matchedExistingBySnapIndex[snapIdx] = prefixMatch
                    result.replacedSyntheticIds.insert(prefixMatch.id)
                    result.syntheticClaimingSnapIds.insert(snap.id)
                }
            }
        }

        // Tier 5: single-synthetic trailing-turn fallback.
        if allowSingletonSyntheticFallback,
           let synthetic = singlePendingSynthetic,
           !result.replacedSyntheticIds.contains(synthetic.id),
           !result.reservedSyntheticIds.contains(synthetic.id),
           syntheticMatchesTrailingSnapshotTurn(
               synthetic,
               snapshot: dedupedSnapshot,
               lastSnapUserIndex: lastSnapUserIndex,
               existing: existing,
               lastExistingUserIndex: lastExistingUserIndex,
               originAnchors: originAnchors
           ) {
            let excludedIds = preRunPersistedIdsBySyntheticId[synthetic.id] ?? []
            for idx in stride(from: dedupedSnapshot.count - 1, through: lastSnapUserIndex + 1, by: -1) {
                let candidate = dedupedSnapshot[idx]
                if prevById[candidate.id] == nil,
                   result.matchedExistingBySnapIndex[idx] == nil,
                   !excludedIds.contains(candidate.id),
                   canReplaceSynthetic(synthetic, candidate) {
                    result.matchedExistingBySnapIndex[idx] = synthetic
                    result.replacedSyntheticIds.insert(synthetic.id)
                    result.syntheticClaimingSnapIds.insert(candidate.id)
                    break
                }
            }
        }

        return result
    }

    static func uniquePrefixSyntheticMatch(
        for incoming: ChatMessage,
        atSnapshotIndex snapIndex: Int,
        in candidates: [(index: Int, message: ChatMessage)],
        replaced: Set<String>,
        snapshot: [ChatMessage],
        existing: [ChatMessage],
        originAnchors: [String: SyntheticTurnUserAnchor],
        preRunPersistedIdsBySyntheticId: [String: Set<String>] = [:],
        canReplace: (ChatMessage, ChatMessage) -> Bool
    ) -> ChatMessage? {
        let incomingTrimmed = incoming.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !incomingTrimmed.isEmpty else { return nil }
        let matches = candidates.filter { candidate in
            guard !replaced.contains(candidate.message.id),
                  !(preRunPersistedIdsBySyntheticId[candidate.message.id]?.contains(incoming.id) ?? false),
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
    /// fragment (`>= 16` chars, strictly shorter than the persisted reply), excluding persisted
    /// rows recorded as pre-existing before `synthetic`'s run began so retries are never swallowed.
    static func stalePartialOrphanTargetIndex(
        for synthetic: ChatMessage,
        at syntheticIndex: Int,
        inExisting existing: [ChatMessage],
        base: [ChatMessage],
        originAnchors: [String: SyntheticTurnUserAnchor],
        excludedPersistedIds: Set<String> = [],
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
                  !excludedPersistedIds.contains(seen.id),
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
