import Foundation
import HappyClawKit

/// Single reconciliation rulebook for per-session chat message lists (ported from Alma's
/// `shared/lib/threadStateLedger.ts` & `ios-native/Alma/Chat/ThreadLedger.swift`, MIT).
///
/// Enforces one invariant across WebSocket live writes, optimistic sends, SWR disk cache
/// hydration, and async REST refetches:
///
///   A snapshot may only remove a message it can prove is outdated —
///   either the id is tombstoned (explicit deletion/reset), or the snapshot comes
///   from a server fetch REQUESTED AFTER the message's last live write.
///
/// Everything else is merge-only. Out-of-order fetches (older `FetchTicket.seq` landing
/// after a newer applied fetch) and SWR cache pre-warms may never overwrite live state.
public struct ThreadStateLedger: Sendable {
    /// Ticket minted when a server fetch starts; carries monotonic sequence and recency fence.
    public struct FetchTicket: Sendable, Equatable {
        public let seq: UInt64
        public let requestedAt: Date

        public init(seq: UInt64, requestedAt: Date) {
            self.seq = seq
            self.requestedAt = requestedAt
        }
    }

    /// Renderer decision for folding an incoming snapshot/cache object into live state.
    public enum SnapshotApplication: Sendable, Equatable {
        /// Genuine server fetch newer than the session entry fence: reconcile with recency fence.
        case reconcile
        /// No live state yet and snapshot is stale cache: keep loading instead of seeding stale rows.
        case block
        /// Cache-originated update while live state already exists: never replace message list.
        case cacheMetadataOnly
    }

    /// Outcome of `reconcileSnapshot`.
    public struct ReconcileResult: Sendable, Equatable {
        public let messages: [ChatMessage]
        /// Message ids authoritatively removed by the snapshot (predated `requestedAt`).
        public let dropped: [String]
        /// True when `ticket.seq <= appliedSeq` caused an out-of-order snapshot to be ignored.
        public let isStale: Bool

        public init(messages: [ChatMessage], dropped: [String], isStale: Bool = false) {
            self.messages = messages
            self.dropped = dropped
            self.isStale = isStale
        }
    }

    struct SessionState: Sendable {
        var liveWrites: [String: Date] = [:]
        var liveWriteSeqById: [String: UInt64] = [:]
        var tombstones: [String: Date] = [:]
        var pathDropped: [String: Date] = [:]
        var syntheticOriginUserById: [String: SyntheticTurnUserAnchor] = [:]
        var syntheticPreRunPersistedIdsById: [String: Set<String>] = [:]
        var fetchSeq: UInt64 = 0, appliedSeq: UInt64 = 0, liveWriteSeq: UInt64 = 0
        var followUpFetchSeq: UInt64 = 0, followUpAppliedSeq: UInt64 = 0, followUpMutationSeq: UInt64 = 0
        var contextUsageFetchSeq: UInt64 = 0, contextUsageAppliedSeq: UInt64 = 0, runActivitySeq: UInt64 = 0
        var activeFollowUpActions: [UUID: (messageId: String, invalidated: Bool)] = [:]
        var entryFence: Date?
        var hasAuthoritativeFetch: Bool = false, wasCleared: Bool = false, evictedIncompleteHistory: Bool = false
    }

    /// Shared by session selection and resume. Only accepted full pages restart the delta window.
    public var lastFullPageAtBySessionKey: [String: Date] = [:]
    var sessions: [String: SessionState] = [:]
    var clearWatermarksByClientMessageId: [String: ClearWatermark] = [:]
    /// Prior run IDs (or untagged sentinel) superseded or finished before a persisted terminal
    /// reply arrived. While non-empty, an untagged `new_message` cannot terminate a newer active run.
    public var unsettledPriorRunIdsBySessionKey: [String: [String]] = [:]
    /// IDs of untagged terminal assistant rows inserted by REST while an unsettled prior run was
    /// pending and not yet settled by REST. Their first WS confirmation can settle the prior token
    /// without treating arbitrary historical replays as new confirmations.
    public var restFirstUnresolvedTerminalIdsBySessionKey: [String: [String]] = [:]
    public var preRunPersistedBaselineBySessionKey: [String: PreRunPersistedBaseline] = [:]
    static let maxEntriesPerMap = 1000
    public static let vanishGuardWindow: TimeInterval = 10 * 60

    public init() {}

    // MARK: - Fetch Tickets & Session Entry Fence

    /// Call immediately before sending a REST message fetch (`/hydrate` or `/messages`).
    public mutating func beginFetch(for sessionKey: String, at now: Date = Date()) -> FetchTicket {
        var state = sessions[sessionKey] ?? SessionState()
        state.fetchSeq &+= 1
        let ticket = FetchTicket(seq: state.fetchSeq, requestedAt: now)
        sessions[sessionKey] = state
        return ticket
    }

    /// Marks the start of navigating into / selecting a session so stale pre-entry snapshots
    /// can be distinguished from fresh entry fetches.
    public mutating func markSessionEntered(_ sessionKey: String, at now: Date = Date()) {
        var state = sessions[sessionKey] ?? SessionState()
        state.entryFence = now
        sessions[sessionKey] = state
    }

    public func entryFence(for sessionKey: String) -> Date? {
        sessions[sessionKey]?.entryFence
    }

    public func followUpRevision(for sessionKey: String) -> UInt64 {
        sessions[sessionKey]?.followUpAppliedSeq ?? 0
    }

    public mutating func beginFollowUpFetch(for sessionKey: String) -> UInt64 {
        var state = sessions[sessionKey] ?? SessionState()
        state.followUpFetchSeq &+= 1
        let ticket = state.followUpFetchSeq
        sessions[sessionKey] = state
        return ticket
    }

    public mutating func commitFollowUpFetch(_ ticket: UInt64, for sessionKey: String) -> Bool {
        var state = sessions[sessionKey] ?? SessionState()
        guard ticket > state.followUpAppliedSeq else { return false }
        state.followUpAppliedSeq = ticket
        for token in state.activeFollowUpActions.keys {
            state.activeFollowUpActions[token]?.invalidated = true
        }
        sessions[sessionKey] = state
        return true
    }

    public mutating func beginFollowUpAction(for sessionKey: String, messageId: String) -> UUID {
        var state = sessions[sessionKey] ?? SessionState()
        let token = UUID()
        state.activeFollowUpActions[token] = (messageId: messageId, invalidated: false)
        sessions[sessionKey] = state
        return token
    }

    /// Ends an active optimistic follow-up action and returns `true` if an authoritative WS
    /// broadcast, target-item deletion, authoritative REST queue commit, or session reset
    /// superseded the action while it was in flight.
    @discardableResult
    public mutating func endFollowUpAction(_ token: UUID, for sessionKey: String) -> Bool {
        guard var state = sessions[sessionKey],
              let entry = state.activeFollowUpActions.removeValue(forKey: token) else {
            return true
        }
        sessions[sessionKey] = state
        return entry.invalidated
    }

    public mutating func bumpFollowUpRevision(for sessionKey: String, deletedMessageId: String? = nil) {
        var state = sessions[sessionKey] ?? SessionState()
        state.followUpFetchSeq &+= 1
        state.followUpAppliedSeq = state.followUpFetchSeq; state.followUpMutationSeq &+= 1
        for (token, entry) in state.activeFollowUpActions {
            if deletedMessageId == nil || entry.messageId == deletedMessageId {
                state.activeFollowUpActions[token]?.invalidated = true
            }
        }
        sessions[sessionKey] = state
    }

    public func appliedFetchSeq(for sessionKey: String) -> UInt64 {
        sessions[sessionKey]?.appliedSeq ?? 0
    }

    public func liveWriteSeq(for sessionKey: String) -> UInt64 {
        sessions[sessionKey]?.liveWriteSeq ?? 0
    }

    /// Pure three-way precedence rule matching Alma's `decideSnapshotApplication`.
    public static func decideSnapshotApplication(
        isGenuineFetch: Bool,
        hasLiveState: Bool,
        allowsCacheSeed: Bool = false
    ) -> SnapshotApplication {
        if isGenuineFetch { return .reconcile }
        if !hasLiveState && !allowsCacheSeed { return .block }
        return .cacheMetadataOnly
    }

    // MARK: - Live Writes & Tombstones

    /// Records that a live event (WS `new_message`, streaming synthetic reply, or local send ack)
    /// wrote this message at `now`.
    public mutating func markLiveWrite(_ message: ChatMessage, for sessionKey: String, at now: Date = Date()) {
        markLiveWrite(id: message.id, sendKey: message.sendKey, for: sessionKey, at: now)
    }

    public mutating func markLiveWrite(id: String, sendKey: String? = nil, for sessionKey: String, at now: Date = Date()) {
        var state = sessions[sessionKey] ?? SessionState()
        state.liveWriteSeq &+= 1
        state.wasCleared = false
        state.liveWrites[id] = maxDate(state.liveWrites[id], now)
        state.liveWriteSeqById[id] = state.liveWriteSeq
        state.pathDropped[id] = nil
        if let sendKey, !sendKey.isEmpty, sendKey != id {
            state.liveWrites[sendKey] = maxDate(state.liveWrites[sendKey], now)
            state.liveWriteSeqById[sendKey] = state.liveWriteSeq
            state.pathDropped[sendKey] = nil
        }
        trimLiveWrites(&state)
        sessions[sessionKey] = state
    }

    /// Records an intentional deletion so neither delayed snapshots nor SWR caches resurrect `id`.
    public mutating func addTombstone(_ messageId: String, for sessionKey: String, at now: Date = Date()) {
        var state = sessions[sessionKey] ?? SessionState()
        state.tombstones[messageId] = maxDate(state.tombstones[messageId], now)
        state.liveWrites[messageId] = nil
        state.liveWriteSeqById[messageId] = nil
        trim(&state.tombstones)
        sessions[sessionKey] = state
    }

    public func isTombstoned(_ messageId: String, for sessionKey: String) -> Bool {
        sessions[sessionKey]?.tombstones[messageId] != nil
    }

    public func lastLiveWrite(for messageId: String, in sessionKey: String) -> Date? {
        sessions[sessionKey]?.liveWrites[messageId]
    }

    public func lastLiveWrite(for message: ChatMessage, in sessionKey: String) -> Date? {
        guard let state = sessions[sessionKey] else { return nil }
        let byId = state.liveWrites[message.id]
        let byKey = state.liveWrites[message.sendKey]
        switch (byId, byKey) {
        case let (a?, b?): return max(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }

    /// Whether a snapshot requested at `requestedAt` is at least as recent as `message`'s last live write.
    public func snapshotIsCurrent(for message: ChatMessage, requestedAt: Date, in sessionKey: String) -> Bool {
        guard let writeAt = lastLiveWrite(for: message, in: sessionKey) else { return true }
        // Compare scalar `timeIntervalSinceReferenceDate` to avoid Xcode 27.2 weak `Date.<=` imports.
        return writeAt.timeIntervalSinceReferenceDate <= requestedAt.timeIntervalSinceReferenceDate
    }

    /// Invalidates all in-flight fetches for `sessionKey` (used by `/clear`, session deletion,
    /// or fresh session creation) so slow pre-reset responses cannot repopulate old history.
    public mutating func clearSession(_ sessionKey: String, at now: Date = Date()) {
        var state = sessions[sessionKey] ?? SessionState()
        state.fetchSeq &+= 1
        lastFullPageAtBySessionKey[sessionKey] = nil
        state.appliedSeq = state.fetchSeq
        state.followUpFetchSeq &+= 1
        state.followUpAppliedSeq = state.followUpFetchSeq
        state.contextUsageFetchSeq &+= 1; state.contextUsageAppliedSeq = state.contextUsageFetchSeq
        state.activeFollowUpActions.removeAll()
        state.liveWrites.removeAll(); state.liveWriteSeqById.removeAll()
        state.pathDropped.removeAll()
        state.syntheticOriginUserById.removeAll()
        state.syntheticPreRunPersistedIdsById.removeAll()
        state.hasAuthoritativeFetch = true
        state.wasCleared = true
        state.evictedIncompleteHistory = false
        state.entryFence = now
        sessions[sessionKey] = state
        unsettledPriorRunIdsBySessionKey.removeValue(forKey: sessionKey)
        restFirstUnresolvedTerminalIdsBySessionKey.removeValue(forKey: sessionKey)
        preRunPersistedBaselineBySessionKey.removeValue(forKey: sessionKey)
    }

    /// Records persisted message IDs that already existed before `syntheticId`'s run began so
    /// subsequent REST snapshots never let those historical rows swallow `syntheticId` via text,
    /// prefix/suffix, or singleton fallback (explicit run/turn identity still matches).
    public mutating func recordSyntheticPreRunPersistedIds(
        _ persistedIds: Set<String>,
        for syntheticId: String,
        in sessionKey: String
    ) {
        guard syntheticId.hasPrefix("reply-"), !persistedIds.isEmpty else { return }
        var state = sessions[sessionKey] ?? SessionState()
        if let existing = state.syntheticPreRunPersistedIdsById[syntheticId] {
            state.syntheticPreRunPersistedIdsById[syntheticId] = existing.union(persistedIds)
        } else {
            state.syntheticPreRunPersistedIdsById[syntheticId] = persistedIds
        }
        sessions[sessionKey] = state
    }

    /// Invalidates delta baseline and live-write flags on LRU/memory-warning eviction while keeping
    /// tombstones, path-dropped deletions, and cleared-session protection intact.
    public mutating func markMemoryEvicted(_ sessionKey: String) {
        lastFullPageAtBySessionKey[sessionKey] = nil
        var state = sessions[sessionKey] ?? SessionState()
        state.fetchSeq &+= 1; state.appliedSeq = state.fetchSeq; state.liveWriteSeq &+= 1
        state.liveWrites.removeAll(); state.liveWriteSeqById.removeAll()
        if !state.wasCleared {
            state.hasAuthoritativeFetch = false
            state.evictedIncompleteHistory = true
        }
        sessions[sessionKey] = state
    }

    public mutating func markTailCacheHydrated(_ sessionKey: String) {
        var state = sessions[sessionKey] ?? SessionState()
        state.evictedIncompleteHistory = true
        sessions[sessionKey] = state
    }

    public mutating func markFullCacheHydrated(_ sessionKey: String) {
        guard var state = sessions[sessionKey] else { return }
        state.evictedIncompleteHistory = false
        sessions[sessionKey] = state
    }

    public func isAwaitingFullHistoryAfterEviction(for sessionKey: String) -> Bool {
        sessions[sessionKey]?.evictedIncompleteHistory == true
    }

    public mutating func reset() {
        sessions.removeAll()
        unsettledPriorRunIdsBySessionKey.removeAll()
        restFirstUnresolvedTerminalIdsBySessionKey.removeAll()
        preRunPersistedBaselineBySessionKey.removeAll()
        lastFullPageAtBySessionKey.removeAll(); clearWatermarksByClientMessageId.removeAll()
    }

    // MARK: - SWR Cache Guard

    /// Returns whether an SWR disk/SQLite cache snapshot is allowed to seed `sessionKey`.
    /// Cache snapshots may ONLY seed an empty session (`existing == nil`) that has neither
    /// landed an authoritative fetch (including `clearSession`) nor received any live writes.
    public func canHydrateCache(
        for sessionKey: String,
        existing: [ChatMessage]?,
        sinceAppliedSeq: UInt64? = nil,
        sinceLiveWriteSeq: UInt64? = nil
    ) -> Bool {
        guard existing == nil else { return false }
        guard let state = sessions[sessionKey] else { return true }
        guard !state.hasAuthoritativeFetch && state.liveWrites.isEmpty else { return false }
        if let sinceAppliedSeq, state.appliedSeq != sinceAppliedSeq { return false }
        if let sinceLiveWriteSeq, state.liveWriteSeq != sinceLiveWriteSeq { return false }
        return true
    }

    /// Applies an SWR cache snapshot strictly under the cache-only-seeds-empty invariant.
    /// Returns `nil` when the cache must be ignored (live writes or newer authoritative fetch present).
    public func applyCacheSnapshot(
        _ cached: [ChatMessage],
        for sessionKey: String,
        existing: [ChatMessage]?,
        sinceAppliedSeq: UInt64? = nil,
        sinceLiveWriteSeq: UInt64? = nil
    ) -> [ChatMessage]? {
        guard canHydrateCache(
            for: sessionKey,
            existing: existing,
            sinceAppliedSeq: sinceAppliedSeq,
            sinceLiveWriteSeq: sinceLiveWriteSeq
        ) else { return nil }
        let dropped = sessions[sessionKey]?.pathDropped
        let filtered = cached.filter { !isTombstoned($0.id, for: sessionKey) && dropped?[$0.id] == nil }
        return filtered.isEmpty ? nil : filtered
    }

    // MARK: - Snapshot Reconciliation

    /// Reconciles live state `prev` with a server snapshot requested at `requestedAt`.
    ///
    /// Rules:
    /// 1. Out-of-order `ticket` (`ticket.seq <= appliedSeq`) is rejected without mutating `prev`.
    /// 2. Tombstoned ids are always excluded from both `snapshot` and `prev`.
    /// 3. For rows present on both sides: if `lastLiveWrite > requestedAt`, the live copy wins
    ///    (with metadata merged) unless an optimistic/synthetic row is being claimed by its server row.
    /// 4. For rows in `prev` absent from `snapshot`:
    ///    - Optimistic/synthetic placeholders stay unless claimed by `clientMessageId`/`deliveryRunId`/`turnId`/content.
    ///    - Live rows written after `requestedAt` (`liveWrite > requestedAt`) are ALWAYS preserved in place.
    ///    - Previously paginated older rows are preserved when `hasMore == true` and `prev` overlaps `snapshot`.
    ///    - Remaining rows (predating `requestedAt`) are authoritatively dropped and recorded in `pathDropped`.
    public mutating func reconcileSnapshot(
        prev: [ChatMessage]?,
        snapshot: [ChatMessage],
        requestedAt: Date,
        for sessionKey: String,
        hasMore: Bool? = nil,
        placeholderIds: Set<String> = [],
        ticket: FetchTicket? = nil,
        activeSyntheticId: String? = nil,
        extraInFlightLiveIds: Set<String> = [],
        preserveNewerByTimestamp: Bool = false,
        allowSingletonSyntheticFallback: Bool = true,
        canReplaceSynthetic: (ChatMessage, ChatMessage) -> Bool = Self.defaultCanReplaceSynthetic,
        mergeMessage: (ChatMessage, ChatMessage) -> ChatMessage = Self.defaultMergeMessage
    ) -> ReconcileResult {
        var state = sessions[sessionKey] ?? SessionState()

        if let ticket {
            guard ticket.seq > state.appliedSeq else {
                return ReconcileResult(messages: prev ?? [], dropped: [], isStale: true)
            }
            state.appliedSeq = ticket.seq
        }
        state.hasAuthoritativeFetch = true
        state.evictedIncompleteHistory = false

        let dedupedSnapshot = Self.deduped(snapshot.filter { state.tombstones[$0.id] == nil })
        state.wasCleared = dedupedSnapshot.isEmpty

        guard let prev, !prev.isEmpty else {
            sessions[sessionKey] = state
            return ReconcileResult(messages: dedupedSnapshot, dropped: [], isStale: false)
        }

        // Empty authoritative snapshot (e.g. remote `/clear`): drop stale placeholders and old history,
        // while strictly preserving messages live-written after `requestedAt` and live optimistic rows.
        if dedupedSnapshot.isEmpty {
            var preserved: [ChatMessage] = []
            var dropped: [String] = []
            for msg in prev {
                if state.tombstones[msg.id] != nil { continue }
                let liveAfterFetch = Self.isLiveAfter(msg, requestedAt: requestedAt, state: state)
                    || extraInFlightLiveIds.contains(msg.id)
                if placeholderIds.contains(msg.id) && !liveAfterFetch {
                    dropped.append(msg.id)
                    continue
                }
                if msg.id.hasPrefix("reply-") {
                    if activeSyntheticId == msg.id || liveAfterFetch {
                        preserved.append(msg)
                    } else {
                        dropped.append(msg.id)
                    }
                    continue
                }
                if msg.isOptimistic || liveAfterFetch {
                    preserved.append(msg)
                } else {
                    dropped.append(msg.id)
                    state.pathDropped[msg.id] = requestedAt
                }
            }
            trim(&state.pathDropped)
            sessions[sessionKey] = state
            return ReconcileResult(messages: preserved, dropped: dropped, isStale: false)
        }

        // Filter out offline cache placeholders that are absent from `snapshot` and were not live-written.
        let snapshotIds = Set(dedupedSnapshot.map(\.id))
        let existing = prev.filter { msg in
            guard state.tombstones[msg.id] == nil else { return false }
            if placeholderIds.contains(msg.id), !snapshotIds.contains(msg.id) {
                return Self.isLiveAfter(msg, requestedAt: requestedAt, state: state)
                    || extraInFlightLiveIds.contains(msg.id)
            }
            return true
        }

        let prevById = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let byRunId: [String: ChatMessage] = Dictionary(
            existing.compactMap { msg in
                guard msg.isFromMe, let runId = ChatMessageReconciler.normalizedRunId(msg.deliveryRunId) else { return nil }
                return (runId, msg)
            },
            uniquingKeysWith: { _, latest in latest }
        )
        let byTurnId: [String: ChatMessage] = Dictionary(
            existing.compactMap { msg in
                guard msg.isFromMe, let turnId = msg.turnId, !turnId.isEmpty else { return nil }
                return (turnId, msg)
            },
            uniquingKeysWith: { _, latest in latest }
        )
        let bySyntheticContent: [String: ChatMessage] = Dictionary(
            existing.compactMap { msg in
                guard msg.isFromMe, msg.id.hasPrefix("reply-") else { return nil }
                let trimmed = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                return (trimmed, msg)
            },
            uniquingKeysWith: { _, latest in latest }
        )
        let byLocalClientId: [String: ChatMessage] = Dictionary(
            existing.compactMap { msg in
                guard msg.isEligibleForOutgoingEchoMatch, msg.isOptimistic,
                      let clientId = msg.clientMessageId, !clientId.isEmpty else { return nil }
                return (clientId, msg)
            },
            uniquingKeysWith: { _, latest in latest }
        )

        Self.recordSyntheticOriginUsers(from: existing, into: &state.syntheticOriginUserById)
        let lastExistingUserIndex = existing.lastIndex(where: { !$0.isFromMe }) ?? -1
        let allSynthetics: [(index: Int, message: ChatMessage)] = existing.enumerated().compactMap { idx, msg in
            guard msg.isFromMe, msg.id.hasPrefix("reply-") else { return nil }
            return (idx, msg)
        }
        let tailSynthetics: [ChatMessage] = allSynthetics.compactMap { $0.index > lastExistingUserIndex ? $0.message : nil }
        let singlePendingSynthetic: ChatMessage? = tailSynthetics.count == 1 ? tailSynthetics[0] : nil
        let lastSnapUserIndex = dedupedSnapshot.lastIndex(where: { !$0.isFromMe }) ?? -1

        let snapshotMatches = Self.resolveSnapshotAssistantMatches(
            dedupedSnapshot: dedupedSnapshot,
            existing: existing,
            prevById: prevById,
            byRunId: byRunId,
            byTurnId: byTurnId,
            bySyntheticContent: bySyntheticContent,
            allSynthetics: allSynthetics,
            tailSynthetics: tailSynthetics,
            singlePendingSynthetic: singlePendingSynthetic,
            lastExistingUserIndex: lastExistingUserIndex,
            lastSnapUserIndex: lastSnapUserIndex,
            originAnchors: state.syntheticOriginUserById,
            preRunPersistedIdsBySyntheticId: state.syntheticPreRunPersistedIdsById,
            allowSingletonSyntheticFallback: allowSingletonSyntheticFallback,
            canReplaceSynthetic: canReplaceSynthetic
        )

        var base: [ChatMessage] = []
        base.reserveCapacity(max(dedupedSnapshot.count, existing.count))
        var seenIds = Set<String>()
        var seenClientIds = Set<String>()
        var seenAssistantByRunId: [String: [ChatMessage]] = [:]
        var seenAssistantByTurnId: [String: [ChatMessage]] = [:]
        var seenAssistantByContent: [String: [ChatMessage]] = [:]
        var replacedSyntheticIds = snapshotMatches.replacedSyntheticIds
        let reservedSyntheticIds = snapshotMatches.reservedSyntheticIds
        var syntheticClaimingSnapIds = snapshotMatches.syntheticClaimingSnapIds

        for (snapIdx, snap) in dedupedSnapshot.enumerated() {
            let chosen: ChatMessage
            if let live = prevById[snap.id] {
                if Self.isLiveAfter(live, requestedAt: requestedAt, state: state)
                    || extraInFlightLiveIds.contains(live.id) {
                    // Live copy is newer than this fetch: keep live content while folding snapshot metadata.
                    chosen = mergeMessage(live, snap)
                } else {
                    chosen = mergeMessage(snap, live)
                }
            } else if let matched = snapshotMatches.matchedExistingBySnapIndex[snapIdx] {
                chosen = mergeMessage(snap, matched)
            } else if snap.isEligibleForOutgoingEchoMatch,
                      let clientId = snap.clientMessageId, !clientId.isEmpty,
                      let old = byLocalClientId[clientId] {
                chosen = mergeMessage(snap, old)
            } else {
                chosen = snap
            }

            if seenIds.insert(chosen.id).inserted {
                base.append(chosen)
                if chosen.isEligibleForOutgoingEchoMatch, let clientId = chosen.clientMessageId, !clientId.isEmpty {
                    seenClientIds.insert(clientId)
                }
                if chosen.isFromMe, !chosen.isSystemMessage {
                    if let runId = ChatMessageReconciler.normalizedRunId(chosen.deliveryRunId) {
                        seenAssistantByRunId[runId, default: []].append(chosen)
                    }
                    if let turnId = chosen.turnId, !turnId.isEmpty { seenAssistantByTurnId[turnId, default: []].append(chosen) }
                    let trimmed = chosen.content.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { seenAssistantByContent[trimmed, default: []].append(chosen) }
                }
            }
        }

        let nonEmptySnapTs = dedupedSnapshot.map(\.displayTimestamp).filter { !$0.isEmpty }
        let oldestSnapTs = nonEmptySnapTs.min()
        let newestSnapTs = nonEmptySnapTs.max()

        let existingOverlapsSnap = existing.contains { old in
            guard !old.isOptimistic else { return false }
            if seenIds.contains(old.id) { return true }
            if let oldestSnapTs, let newestSnapTs {
                return old.displayTimestamp >= oldestSnapTs && old.displayTimestamp <= newestSnapTs
            }
            // A sparse snapshot where every row omitted `timestamp` cannot prove disjointness.
            return oldestSnapTs == nil
        }
        let canPreserveOlderHistory: Bool
        switch hasMore {
        case .some(false): canPreserveOlderHistory = false
        case .some(true): canPreserveOlderHistory = existingOverlapsSnap
        case .none: canPreserveOlderHistory = true
        }

        var dropped: [String] = []
        var held = Set<Int>()
        for (index, old) in existing.enumerated() {
            guard !seenIds.contains(old.id) else { continue }
            guard state.tombstones[old.id] == nil else { continue }

            let liveAfterFetch = Self.isLiveAfter(old, requestedAt: requestedAt, state: state)
                || extraInFlightLiveIds.contains(old.id)

            if old.isFromMe && old.isEphemeralLocalPlaceholder && old.id.hasPrefix("reply-") {
                if replacedSyntheticIds.contains(old.id) { continue }
                if let runId = ChatMessageReconciler.normalizedRunId(old.deliveryRunId),
                   let matchingSeen = seenAssistantByRunId[runId],
                   matchingSeen.contains(where: { canReplaceSynthetic(old, $0) }) {
                    continue
                }
                if let turnId = old.turnId, !turnId.isEmpty,
                   let matchingSeen = seenAssistantByTurnId[turnId],
                   matchingSeen.contains(where: { canReplaceSynthetic(old, $0) }) {
                    continue
                }
                let excludedPreRunIds = state.syntheticPreRunPersistedIdsById[old.id] ?? []
                let trimmed = old.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty,
                   !reservedSyntheticIds.contains(old.id),
                   let matchingSeen = seenAssistantByContent[trimmed],
                   matchingSeen.contains(where: { seen in
                       guard canReplaceSynthetic(old, seen) else { return false }
                       // A persisted row that ALREADY coexisted alongside `old` in `existing`,
                       // pre-existed `old`'s run, OR already replaced another synthetic in this
                       // pass must not suppress an unrelated synthetic `old` solely by content.
                       if syntheticClaimingSnapIds.contains(seen.id) || excludedPreRunIds.contains(seen.id) {
                           return false
                       }
                       if prevById[seen.id] != nil,
                          ((seen.deliveryRunId?.isEmpty ?? true) || seen.deliveryRunId != old.deliveryRunId) {
                           return false
                       }
                       return true
                   }) {
                    continue
                }
                if !liveAfterFetch,
                   !reservedSyntheticIds.contains(old.id),
                   let targetIdx = Self.stalePartialOrphanTargetIndex(
                       for: old, at: index, inExisting: existing, base: base,
                       originAnchors: state.syntheticOriginUserById,
                       excludedPersistedIds: excludedPreRunIds,
                       syntheticClaimingSnapIds: syntheticClaimingSnapIds, canReplace: canReplaceSynthetic
                   ) {
                    base[targetIdx] = mergeMessage(base[targetIdx], old)
                    replacedSyntheticIds.insert(old.id)
                    syntheticClaimingSnapIds.insert(base[targetIdx].id)
                    continue
                }
                let isAfterTail = newestSnapTs.map { old.displayTimestamp >= $0 } ?? true
                if activeSyntheticId == old.id || liveAfterFetch || isAfterTail {
                    seenIds.insert(old.id)
                    held.insert(index)
                }
                continue
            }

            if old.isOptimistic {
                if let clientId = old.clientMessageId, !clientId.isEmpty, seenClientIds.contains(clientId) {
                    continue
                }
                if seenClientIds.contains(old.id) {
                    continue
                }
                let isAfterTail = newestSnapTs.map { old.displayTimestamp > $0 } ?? true
                let isPendingOutbox = old.id.hasPrefix("pending-")
                    || old.deliveryStatus == "sending"
                    || old.deliveryStatus == "failed"
                if liveAfterFetch || isAfterTail || isPendingOutbox {
                    seenIds.insert(old.id)
                    held.insert(index)
                }
                continue
            }

            // When a sparse snapshot carries zero non-empty timestamps, preserve older history
            // whenever pagination continuity allows it instead of dropping everything.
            let isOlderThanSnap = oldestSnapTs.map { old.displayTimestamp < $0 } ?? true
            let isNewerThanSnap = preserveNewerByTimestamp && (newestSnapTs.map { old.displayTimestamp > $0 } ?? true)
            if liveAfterFetch || isNewerThanSnap || (canPreserveOlderHistory && isOlderThanSnap) {
                seenIds.insert(old.id)
                held.insert(index)
            } else {
                dropped.append(old.id)
                state.pathDropped[old.id] = requestedAt
            }
        }

        // Sort chronologically while preserving relative order for equal timestamps.
        let sorted = Self.chronologicallyOrdered(Self.mergeHeld(held, from: existing, into: base))
        let survivingSyntheticIds = Set(sorted.lazy.filter { $0.id.hasPrefix("reply-") }.map(\.id))
        state.syntheticOriginUserById = state.syntheticOriginUserById.filter { survivingSyntheticIds.contains($0.key) }
        state.syntheticPreRunPersistedIdsById = state.syntheticPreRunPersistedIdsById.filter { survivingSyntheticIds.contains($0.key) }
        trim(&state.pathDropped)
        sessions[sessionKey] = state
        return ReconcileResult(messages: sorted, dropped: dropped, isStale: false)
    }

    // MARK: - Vanish Guard

    /// Detects recently live-written messages that disappeared between `prev` and `next` without
    /// a legitimate cause (tombstone, authoritative `pathDropped`, or same-`sendKey` replacement).
    public func findIllegitimatelyLostMessages(
        prev: [ChatMessage],
        next: [ChatMessage],
        for sessionKey: String,
        now: Date = Date()
    ) -> [ChatMessage] {
        guard let state = sessions[sessionKey] else { return [] }
        let nextIds = Set(next.map(\.id))
        let nextSendKeys = Set(next.map(\.sendKey))
        return prev.filter { message in
            if nextIds.contains(message.id) { return false }
            if message.isOptimistic { return false }
            if nextSendKeys.contains(message.sendKey) { return false }
            if state.tombstones[message.id] != nil { return false }
            if state.pathDropped[message.id] != nil { return false }
            guard let liveAt = lastLiveWrite(for: message, in: sessionKey) else { return false }
            return now.timeIntervalSince(liveAt) < Self.vanishGuardWindow
        }
    }

    // MARK: - Default Policies & Helpers

    public static func defaultCanReplaceSynthetic(_ synthetic: ChatMessage, _ incoming: ChatMessage) -> Bool {
        guard incoming.isFromMe, !incoming.isSystemMessage, incoming.sourceKind != "scheduled_task_result" else { return false }
        if let sRun = synthetic.deliveryRunId, !sRun.isEmpty,
           let iRun = incoming.deliveryRunId, !iRun.isEmpty,
           sRun != iRun {
            return false
        }
        if HCWorkflowProjection.hasConflictingWorkflowIdentities(synthetic.workflowRuns, incoming.workflowRuns) {
            return false
        }
        return true
    }

    public static func defaultMergeMessage(incoming: ChatMessage, existing: ChatMessage) -> ChatMessage {
        let resolvedSteps = (incoming.steps?.isEmpty == false) ? incoming.steps : existing.steps
        let resolvedAttachments = (incoming.attachments?.isEmpty == false) ? incoming.attachments : existing.attachments
        return ChatMessage(
            id: incoming.id,
            chatJid: incoming.chatJid,
            sender: incoming.sender,
            senderName: incoming.senderName,
            content: incoming.content.isEmpty ? existing.content : incoming.content,
            timestamp: incoming.timestamp.isEmpty ? existing.timestamp : incoming.timestamp,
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

    private static func isLiveAfter(_ message: ChatMessage, requestedAt: Date, state: SessionState) -> Bool {
        if let t = state.liveWrites[message.id], t > requestedAt { return true }
        if let t = state.liveWrites[message.sendKey], t > requestedAt { return true }
        return false
    }

    private static func deduped(_ messages: [ChatMessage]) -> [ChatMessage] {
        var out: [ChatMessage] = []
        out.reserveCapacity(messages.count)
        var indexById: [String: Int] = [:]
        for msg in messages {
            if let idx = indexById[msg.id] {
                out[idx] = msg
            } else {
                indexById[msg.id] = out.count
                out.append(msg)
            }
        }
        return out
    }

    private static func chronologicallyOrdered(_ messages: [ChatMessage]) -> [ChatMessage] {
        guard messages.count >= 2 else { return messages }
        return messages.enumerated().sorted { lhs, rhs in
            let lTs = lhs.element.displayTimestamp
            let rTs = rhs.element.displayTimestamp
            if lTs == rTs {
                return lhs.offset < rhs.offset
            }
            return lTs < rTs
        }.map(\.element)
    }

    private func maxDate(_ existing: Date?, _ candidate: Date) -> Date {
        if let existing, existing > candidate { return existing }
        return candidate
    }

    private func trim(_ dict: inout [String: Date]) {
        guard dict.count > Self.maxEntriesPerMap else { return }
        let oldest = dict.sorted { $0.value < $1.value }.prefix(dict.count - Self.maxEntriesPerMap)
        for (key, _) in oldest { dict[key] = nil }
    }
}
