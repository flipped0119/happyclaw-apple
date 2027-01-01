import Foundation
import HappyClawKit

extension ThreadStateLedger {
    /// Monotonic per-session boundary captured when `/clear` is dispatched, so a delayed
    /// `cleared == true` HTTP receipt only removes pre-clear state and preserves messages,
    /// queued follow-ups, and streaming turns that arrived after the clear took effect.
    public struct ClearWatermark: Sendable, Equatable {
        public let liveWriteSeq: UInt64
        public let followUpMutationSeq: UInt64
        public let runActivitySeq: UInt64
        public let preClearMessageIds: Set<String>
        public let preClearFollowUpIds: Set<String>
        public let initiatedAt: Date

        public init(
            liveWriteSeq: UInt64,
            followUpMutationSeq: UInt64,
            runActivitySeq: UInt64,
            preClearMessageIds: Set<String> = [],
            preClearFollowUpIds: Set<String> = [],
            initiatedAt: Date
        ) {
            self.liveWriteSeq = liveWriteSeq
            self.followUpMutationSeq = followUpMutationSeq
            self.runActivitySeq = runActivitySeq
            self.preClearMessageIds = preClearMessageIds
            self.preClearFollowUpIds = preClearFollowUpIds
            self.initiatedAt = initiatedAt
        }
    }

    /// Result of applying a watermarked `/clear` receipt to a session's local state.
    public struct ClearSessionOutcome: Sendable, Equatable {
        public let preservedMessages: [ChatMessage]
        public let shouldClearFollowUps: Bool
        public let shouldClearActiveRun: Bool

        public init(
            preservedMessages: [ChatMessage],
            shouldClearFollowUps: Bool,
            shouldClearActiveRun: Bool
        ) {
            self.preservedMessages = preservedMessages
            self.shouldClearFollowUps = shouldClearFollowUps
            self.shouldClearActiveRun = shouldClearActiveRun
        }
    }

    public func captureClearWatermark(
        for sessionKey: String,
        existingMessages: [ChatMessage] = [],
        existingFollowUpIds: [String] = [],
        at now: Date = Date()
    ) -> ClearWatermark {
        let state = sessions[sessionKey]
        return ClearWatermark(
            liveWriteSeq: state?.liveWriteSeq ?? 0,
            followUpMutationSeq: state?.followUpMutationSeq ?? 0,
            runActivitySeq: state?.runActivitySeq ?? 0,
            preClearMessageIds: Set(existingMessages.map(\.id)),
            preClearFollowUpIds: Set(existingFollowUpIds),
            initiatedAt: now
        )
    }

    /// Captures and pins a clear watermark for `clientMessageId` on its first send attempt,
    /// reusing the original boundary across transient retries so post-clear messages arriving
    /// between attempt 1 and attempt 2 are never folded into `preClearMessageIds`.
    public mutating func captureOrReuseClearWatermark(
        for sessionKey: String,
        clientMessageId: String,
        existingMessages: [ChatMessage] = [],
        existingFollowUpIds: [String] = [],
        at now: Date = Date()
    ) -> ClearWatermark {
        if let existing = clearWatermarksByClientMessageId[clientMessageId] {
            return existing
        }
        let watermark = captureClearWatermark(
            for: sessionKey,
            existingMessages: existingMessages,
            existingFollowUpIds: existingFollowUpIds,
            at: now
        )
        if clearWatermarksByClientMessageId.count >= 256 {
            let oldest = clearWatermarksByClientMessageId
                .sorted { $0.value.initiatedAt < $1.value.initiatedAt }
                .prefix(clearWatermarksByClientMessageId.count - 255)
            for (k, _) in oldest { clearWatermarksByClientMessageId.removeValue(forKey: k) }
        }
        clearWatermarksByClientMessageId[clientMessageId] = watermark
        return watermark
    }

    public mutating func discardClearWatermark(for clientMessageId: String) {
        clearWatermarksByClientMessageId.removeValue(forKey: clientMessageId)
    }

    /// Records live run-start activity on `sessionKey` so a delayed `/clear` receipt
    /// initiated earlier cannot reset a genuinely newer streaming turn.
    public mutating func markRunActivity(for sessionKey: String) {
        var state = sessions[sessionKey] ?? SessionState()
        state.runActivitySeq &+= 1
        sessions[sessionKey] = state
    }

    /// Records an authoritative queued HTTP send receipt for `sessionKey` so a delayed `/clear`
    /// preserves the newly queued item without invalidating in-flight optimistic actions on other
    /// unrelated follow-up rows.
    public mutating func recordQueuedFollowUpReceipt(for sessionKey: String) {
        var state = sessions[sessionKey] ?? SessionState()
        state.followUpFetchSeq &+= 1
        state.followUpAppliedSeq = state.followUpFetchSeq
        state.followUpMutationSeq &+= 1
        sessions[sessionKey] = state
    }

    /// Clears only pre-watermark state for `sessionKey`, returning messages and flags for post-clear
    /// live writes, follow-up mutations, and streaming runs that must survive a delayed `/clear` ack.
    public mutating func clearSession(
        _ sessionKey: String,
        watermark: ClearWatermark,
        existingMessages: [ChatMessage],
        at now: Date = Date()
    ) -> ClearSessionOutcome {
        var state = sessions[sessionKey] ?? SessionState()

        // Exclude messages that already existed before `/clear` was dispatched, even if a
        // duplicate WS replay bumped their liveWriteSeq while the clear request was in flight.
        let preservedMessages = existingMessages.filter { msg in
            guard !watermark.preClearMessageIds.contains(msg.id) else { return false }
            if let seq = state.liveWriteSeqById[msg.id], seq > watermark.liveWriteSeq { return true }
            if !msg.sendKey.isEmpty, let seq = state.liveWriteSeqById[msg.sendKey], seq > watermark.liveWriteSeq {
                return true
            }
            return false
        }
        let preservedIds = Set(preservedMessages.map(\.id))
        let shouldClearFollowUps = state.followUpMutationSeq <= watermark.followUpMutationSeq
        let shouldClearActiveRun = state.runActivitySeq <= watermark.runActivitySeq

        state.fetchSeq &+= 1
        state.appliedSeq = state.fetchSeq
        lastFullPageAtBySessionKey[sessionKey] = nil
        state.contextUsageFetchSeq &+= 1
        state.contextUsageAppliedSeq = state.contextUsageFetchSeq

        // Always invalidate pre-clear follow-up REST fetches regardless of whether post-clear
        // follow-up mutations survive, so a slow pre-clear GET /follow-ups cannot overwrite state.
        state.followUpFetchSeq &+= 1
        state.followUpAppliedSeq = state.followUpFetchSeq
        if shouldClearFollowUps {
            state.activeFollowUpActions.removeAll()
        } else if !watermark.preClearFollowUpIds.isEmpty {
            for (token, entry) in state.activeFollowUpActions where watermark.preClearFollowUpIds.contains(entry.messageId) {
                state.activeFollowUpActions[token]?.invalidated = true
            }
        }

        let survivingSeqs = state.liveWriteSeqById.filter { key, seq in
            seq > watermark.liveWriteSeq && !watermark.preClearMessageIds.contains(key)
        }
        state.liveWriteSeqById = survivingSeqs
        state.liveWrites = state.liveWrites.filter { survivingSeqs[$0.key] != nil }
        state.pathDropped = state.pathDropped.filter { preservedIds.contains($0.key) }
        state.syntheticOriginUserById = state.syntheticOriginUserById.filter { preservedIds.contains($0.key) }
        state.syntheticPreRunPersistedIdsById = state.syntheticPreRunPersistedIdsById.filter { preservedIds.contains($0.key) }
        state.hasAuthoritativeFetch = true
        state.wasCleared = preservedMessages.isEmpty
        state.evictedIncompleteHistory = false
        state.entryFence = preservedMessages.isEmpty ? now : watermark.initiatedAt
        sessions[sessionKey] = state

        if shouldClearActiveRun {
            unsettledPriorRunIdsBySessionKey.removeValue(forKey: sessionKey)
            restFirstUnresolvedTerminalIdsBySessionKey.removeValue(forKey: sessionKey)
            preRunPersistedBaselineBySessionKey.removeValue(forKey: sessionKey)
        }

        return ClearSessionOutcome(
            preservedMessages: preservedMessages,
            shouldClearFollowUps: shouldClearFollowUps,
            shouldClearActiveRun: shouldClearActiveRun
        )
    }

    // MARK: - Context Usage Monotonic Revision Fence (D4-08)

    public mutating func beginContextUsageFetch(for sessionKey: String) -> UInt64 {
        var state = sessions[sessionKey] ?? SessionState()
        state.contextUsageFetchSeq &+= 1
        let ticket = state.contextUsageFetchSeq
        sessions[sessionKey] = state
        return ticket
    }

    public mutating func commitContextUsageFetch(_ ticket: UInt64, for sessionKey: String) -> Bool {
        var state = sessions[sessionKey] ?? SessionState()
        guard ticket > state.contextUsageAppliedSeq else { return false }
        state.contextUsageAppliedSeq = ticket
        sessions[sessionKey] = state
        return true
    }

    public mutating func bumpContextUsageRevision(for sessionKey: String) {
        var state = sessions[sessionKey] ?? SessionState()
        state.contextUsageFetchSeq &+= 1
        state.contextUsageAppliedSeq = state.contextUsageFetchSeq
        sessions[sessionKey] = state
    }

    func trimLiveWrites(_ state: inout SessionState) {
        guard state.liveWrites.count > Self.maxEntriesPerMap else { return }
        let oldest = state.liveWrites.sorted { $0.value < $1.value }.prefix(state.liveWrites.count - Self.maxEntriesPerMap)
        for (key, _) in oldest {
            state.liveWrites[key] = nil
            state.liveWriteSeqById[key] = nil
        }
    }
}
