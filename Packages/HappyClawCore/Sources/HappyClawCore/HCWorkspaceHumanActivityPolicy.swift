import Foundation
import HappyClawKit

/// Bounded, account-scoped map of local human interaction timestamps (milliseconds since 1970)
/// for workspaces and sessions (FLP-516).
public struct HCHumanInteractionTimestamps: Codable, Equatable, Sendable {
    public static let defaultMaxEntries = 200

    public var workspaces: [String: Int64]
    public var sessions: [String: Int64]

    enum CodingKeys: String, CodingKey {
        case workspaces
        case sessions
    }

    public init(workspaces: [String: Int64] = [:], sessions: [String: Int64] = [:]) {
        self.workspaces = workspaces
        self.sessions = sessions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        workspaces = try container.decodeIfPresent([String: Int64].self, forKey: .workspaces) ?? [:]
        sessions = try container.decodeIfPresent([String: Int64].self, forKey: .sessions) ?? [:]
    }

    public var isEmpty: Bool {
        workspaces.isEmpty && sessions.isEmpty
    }

    /// Monotonically records a human interaction timestamp and enforces the bounded LRU-by-time cap.
    /// Returns `true` only when the stored values actually changed.
    @discardableResult
    public mutating func record(
        workspaceJid: String,
        sessionRuntimeKey: String?,
        timestampMs: Int64,
        maxEntries: Int = defaultMaxEntries
    ) -> Bool {
        let trimmedWs = workspaceJid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedWs.isEmpty, timestampMs > 0 else { return false }

        let cap = max(1, maxEntries)
        var changed = false

        let existingWs = workspaces[trimmedWs] ?? 0
        if timestampMs > existingWs {
            workspaces[trimmedWs] = timestampMs
            changed = true
        }
        if workspaces.count > cap {
            Self.prune(&workspaces, maxCount: cap)
            changed = true
        }

        if let rawKey = sessionRuntimeKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawKey.isEmpty {
            let existingSession = sessions[rawKey] ?? 0
            if timestampMs > existingSession {
                sessions[rawKey] = timestampMs
                changed = true
            }
            if sessions.count > cap {
                Self.prune(&sessions, maxCount: cap)
                changed = true
            }
        }

        return changed
    }

    /// Prunes both maps to `maxEntries` (useful after decoding an oversized legacy payload).
    public mutating func enforceCap(_ maxEntries: Int = defaultMaxEntries) {
        let cap = max(1, maxEntries)
        if workspaces.count > cap {
            Self.prune(&workspaces, maxCount: cap)
        }
        if sessions.count > cap {
            Self.prune(&sessions, maxCount: cap)
        }
    }

    public static func decode(from data: Data, maxEntries: Int = defaultMaxEntries) -> Self? {
        guard var decoded = try? JSONDecoder().decode(Self.self, from: data) else {
            return nil
        }
        decoded.workspaces = decoded.workspaces.filter { !$0.key.isEmpty && $0.value > 0 }
        decoded.sessions = decoded.sessions.filter { !$0.key.isEmpty && $0.value > 0 }
        decoded.enforceCap(maxEntries)
        return decoded
    }

    public func encoded() -> Data? {
        try? JSONEncoder().encode(self)
    }

    private static func prune(_ dict: inout [String: Int64], maxCount: Int) {
        guard dict.count > maxCount else { return }
        let kept = dict.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }.prefix(maxCount)
        var next: [String: Int64] = [:]
        next.reserveCapacity(maxCount)
        for (key, value) in kept {
            next[key] = value
        }
        dict = next
    }
}

/// Pure, UI-free policy for ordering workspaces and sessions by human activity (FLP-516):
/// - Automated pipelines, delegated work-item workers, and `/sw` spawns never displace
///   human conversations or human-operated workspaces.
/// - Local human interaction timestamps (opening/switching sessions, sending messages)
///   merge monotonically with server conversation activity so newly touched workspaces/sessions
///   rise immediately even before a server refresh lands.
/// - Server paging frontiers (`SessionOrdering` / `SessionListPaging`) remain untouched;
///   all rules apply strictly in the display ordering layer.
public enum HCWorkspaceHumanActivityPolicy {
    /// Human-vs-automated activity evaluation for a single workspace.
    public struct WorkspaceActivity: Equatable, Sendable {
        /// `true` when the workspace has human activity (loaded ordinary conversations,
        /// a local human interaction timestamp, or cold-start metadata before sessions load).
        /// `false` when loaded sessions are exclusively automated/pipeline runs with no local
        /// human interaction, or an unloaded workspace with zero activity metadata.
        public let hasHumanActivity: Bool
        /// Human activity timestamp in milliseconds (`0` when `hasHumanActivity == false`).
        public let humanTimestampMs: Int64
        /// Secondary timestamp in milliseconds used to stably order automation-only / untouched
        /// workspaces behind human-active workspaces.
        public let fallbackTimestampMs: Int64

        public init(hasHumanActivity: Bool, humanTimestampMs: Int64, fallbackTimestampMs: Int64) {
            self.hasHumanActivity = hasHumanActivity
            self.humanTimestampMs = humanTimestampMs
            self.fallbackTimestampMs = fallbackTimestampMs
        }
    }

    /// Returns `true` when `session` was created by an automated pipeline, scheduled automation,
    /// delegated background work-item worker, or `/sw` spawn rather than an ordinary human chat.
    /// Pin promotion is handled separately by the sorting layer.
    public static func isAutomatedOrPipeline(_ session: SessionInfo) -> Bool {
        if session.sourceKind == "automation" || session.sourceKind == "work_item" {
            return true
        }
        if session.kind == "spawn" {
            return true
        }
        if let automationId = session.automationId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !automationId.isEmpty {
            return true
        }
        return false
    }

    /// Returns `true` for the current user's Home workspace, respecting multi-user servers where
    /// another user's home has `isHome == true && isMyHome == false`.
    public static func isUserHome(_ workspace: WorkspaceGroup) -> Bool {
        if workspace.isMyHome == true { return true }
        return workspace.isHome == true && workspace.isMyHome != false
    }

    /// Activity timestamp of a session in milliseconds (`createdAt` for spawn sessions,
    /// `lastActiveAt ?? createdAt` for conversations; falls back to `createdAt` if `lastActiveAt`
    /// is empty or unparsable).
    public static func sessionActivityMs(_ session: SessionInfo) -> Int64 {
        let seconds: TimeInterval
        if session.kind == "spawn" {
            seconds = SessionTimestampCache.shared.parse(session.createdAt)
        } else if let lastActive = session.lastActiveAt, !lastActive.isEmpty {
            let parsed = SessionTimestampCache.shared.parse(lastActive)
            seconds = parsed > 0 ? parsed : SessionTimestampCache.shared.parse(session.createdAt)
        } else {
            seconds = SessionTimestampCache.shared.parse(session.createdAt)
        }
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return Int64((seconds * 1_000).rounded())
    }

    /// Computes both whether `workspace` has human activity and its human vs. fallback timestamps.
    public static func workspaceActivity(
        workspace: WorkspaceGroup,
        sessions: [SessionInfo],
        localHumanInteractionMs: Int64? = nil
    ) -> WorkspaceActivity {
        let localMs = max(Int64(0), localHumanInteractionMs ?? 0)
        let defaultWsMs = HCWorkspaceTopNFolding.defaultActivityMs(workspace)

        if sessions.isEmpty {
            if localMs > 0 {
                return WorkspaceActivity(
                    hasHumanActivity: true,
                    humanTimestampMs: localMs,
                    fallbackTimestampMs: max(defaultWsMs, localMs)
                )
            }
            if defaultWsMs > 0 {
                return WorkspaceActivity(
                    hasHumanActivity: true,
                    humanTimestampMs: defaultWsMs,
                    fallbackTimestampMs: defaultWsMs
                )
            }
            return WorkspaceActivity(hasHumanActivity: false, humanTimestampMs: 0, fallbackTimestampMs: 0)
        }

        var hasOrdinarySession = false
        var maxHumanSessionMs: Int64 = 0
        var maxAnySessionMs: Int64 = 0
        for session in sessions {
            let ms = sessionActivityMs(session)
            if ms > maxAnySessionMs { maxAnySessionMs = ms }
            if !isAutomatedOrPipeline(session) {
                hasOrdinarySession = true
                if ms > maxHumanSessionMs { maxHumanSessionMs = ms }
            }
        }
        let fallbackMs = max(defaultWsMs, maxAnySessionMs)

        if hasOrdinarySession {
            let humanMs = max(maxHumanSessionMs, localMs)
            return WorkspaceActivity(
                hasHumanActivity: true,
                humanTimestampMs: humanMs,
                fallbackTimestampMs: max(fallbackMs, humanMs)
            )
        }

        if localMs > 0 {
            return WorkspaceActivity(
                hasHumanActivity: true,
                humanTimestampMs: localMs,
                fallbackTimestampMs: max(fallbackMs, localMs)
            )
        }

        return WorkspaceActivity(
            hasHumanActivity: false,
            humanTimestampMs: 0,
            fallbackTimestampMs: fallbackMs
        )
    }

    /// Computes a workspace's human activity timestamp in milliseconds (`0` when the workspace has
    /// only automated/pipeline sessions and no local human interaction).
    public static func humanActivityTimestampMs(
        workspace: WorkspaceGroup,
        sessions: [SessionInfo],
        localHumanInteractionMs: Int64? = nil
    ) -> Int64 {
        workspaceActivity(
            workspace: workspace,
            sessions: sessions,
            localHumanInteractionMs: localHumanInteractionMs
        ).humanTimestampMs
    }

    /// Sorts workspaces by human activity:
    /// - If `customOrder` is non-empty, strictly preserves the user's saved drag order for recorded
    ///   workspaces and appends any newly added unrecorded workspaces in default human-activity order.
    /// - Default order:
    ///   - Tier 0: Current user's Home workspace, then explicitly pinned workspaces (`pinnedAt` desc).
    ///   - Tier 1: Workspaces with human activity (`hasHumanActivity == true`), sorted by
    ///     `humanTimestampMs` descending.
    ///   - Tier 2: Automation-only / untouched workspaces (`hasHumanActivity == false`), sorted stably
    ///     by secondary timestamp descending then name / JID.
    public static func sortWorkspacesByHumanActivity(
        workspaces: [WorkspaceGroup],
        sessionsByWorkspace: [String: [SessionInfo]],
        localHumanInteractionMs: [String: Int64] = [:],
        customOrder: [String] = []
    ) -> [WorkspaceGroup] {
        guard workspaces.count > 1 else { return workspaces }

        struct SortKey {
            let workspace: WorkspaceGroup
            let tier: Int
            let pinnedAtMs: Int64
            let pinnedAtRaw: String
            let activity: WorkspaceActivity
        }

        let keyed: [SortKey] = workspaces.map { workspace in
            let activity = workspaceActivity(
                workspace: workspace,
                sessions: sessionsByWorkspace[workspace.jid] ?? [],
                localHumanInteractionMs: localHumanInteractionMs[workspace.jid]
            )
            let tier: Int
            if isUserHome(workspace) {
                tier = 0
            } else if workspace.isPinned {
                tier = 1
            } else if activity.hasHumanActivity {
                tier = 2
            } else {
                tier = 3
            }
            let pinnedRaw = workspace.pinnedAt ?? ""
            let pinnedSeconds = pinnedRaw.isEmpty ? 0 : SessionTimestampCache.shared.parse(pinnedRaw)
            let pinnedMs: Int64 = (pinnedSeconds.isFinite && pinnedSeconds > 0)
                ? Int64((pinnedSeconds * 1_000).rounded())
                : 0
            return SortKey(
                workspace: workspace,
                tier: tier,
                pinnedAtMs: pinnedMs,
                pinnedAtRaw: pinnedRaw,
                activity: activity
            )
        }

        let defaultSorted = keyed.sorted { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            if lhs.tier == 1 {
                if lhs.pinnedAtMs != rhs.pinnedAtMs { return lhs.pinnedAtMs > rhs.pinnedAtMs }
                if lhs.pinnedAtRaw != rhs.pinnedAtRaw { return lhs.pinnedAtRaw > rhs.pinnedAtRaw }
            }
            if lhs.tier <= 2, lhs.activity.humanTimestampMs != rhs.activity.humanTimestampMs {
                return lhs.activity.humanTimestampMs > rhs.activity.humanTimestampMs
            }
            if lhs.activity.fallbackTimestampMs != rhs.activity.fallbackTimestampMs {
                return lhs.activity.fallbackTimestampMs > rhs.activity.fallbackTimestampMs
            }
            let nameOrder = lhs.workspace.name.localizedCaseInsensitiveCompare(rhs.workspace.name)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return lhs.workspace.jid < rhs.workspace.jid
        }.map(\.workspace)

        guard !customOrder.isEmpty else { return defaultSorted }
        return HCWorkspaceCustomOrderStore.ordering(defaultSorted, by: \.jid, savedOrder: customOrder)
    }

    /// Sorts sessions within a single workspace for display:
    /// 1. Pinned ordinary human conversations (by `max(sessionActivityMs, localHumanInteractionMs)` desc)
    /// 2. Ordinary human conversations (by `max(sessionActivityMs, localHumanInteractionMs)` desc)
    /// 3. Automated pipelines / background work-item workers / `/sw` spawns (pinned non-spawn first,
    ///    then by `sessionActivityMs` desc)
    /// Preserves original relative order on equal tier and timestamp so callers stay stable.
    public static func sortSessionsHumanFirst(
        _ sessions: [SessionInfo],
        localHumanInteractionMs: (SessionInfo) -> Int64
    ) -> [SessionInfo] {
        guard sessions.count > 1 else { return sessions }

        struct Key {
            let session: SessionInfo
            let tier: Int
            let sortMs: Int64
            let index: Int
        }

        let keyed: [Key] = sessions.enumerated().map { index, session in
            let automated = isAutomatedOrPipeline(session)
            let serverMs = sessionActivityMs(session)
            let tier: Int
            let sortMs: Int64
            if !automated {
                tier = session.isPinned ? 0 : 1
                let localMs = max(Int64(0), localHumanInteractionMs(session))
                sortMs = max(serverMs, localMs)
            } else {
                tier = (session.isPinned && session.kind != "spawn") ? 2 : 3
                sortMs = serverMs
            }
            return Key(session: session, tier: tier, sortMs: sortMs, index: index)
        }

        return keyed.sorted { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            if lhs.sortMs != rhs.sortMs { return lhs.sortMs > rhs.sortMs }
            return lhs.index < rhs.index
        }.map(\.session)
    }

    /// Convenience overload looking up local human interaction timestamps by `session.id`
    /// (and optionally by `runtimeKey` when `workspaceJid` is supplied).
    public static func sortSessionsHumanFirst(
        _ sessions: [SessionInfo],
        localHumanInteractionMs: [String: Int64] = [:],
        workspaceJid: String? = nil
    ) -> [SessionInfo] {
        sortSessionsHumanFirst(sessions) { session in
            if let workspaceJid, !workspaceJid.isEmpty {
                let runtimeKey = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: session.id)
                if let ms = localHumanInteractionMs[runtimeKey] {
                    return ms
                }
            }
            return localHumanInteractionMs[session.id] ?? 0
        }
    }

    /// Sorts cross-workspace feed rows in the display layer (after `SessionFeed.snapshot` has
    /// enforced the server paging frontier):
    /// - Ordinary human conversations ALWAYS precede automated/pipeline/work-item/spawn rows.
    /// - Ordinary human conversations incorporate `localHumanInteractionMs` monotonically so
    ///   recently opened/messaged conversations rise immediately.
    public static func sortFeedRowsHumanFirst(
        _ rows: [SessionFeed.Row],
        promotePinned: Bool,
        localHumanInteractionMs: [String: Int64] = [:]
    ) -> [SessionFeed.Row] {
        guard !rows.isEmpty else { return rows }

        struct Key {
            let row: SessionFeed.Row
            let tier: Int
            let effectiveTimestamp: TimeInterval
            let isHome: Bool
        }

        let keyed: [Key] = rows.map { row in
            let automated = isAutomatedOrPipeline(row.session)
            let baseTs = row.activityTimestamp > 0
                ? row.activityTimestamp
                : SessionTimestampCache.shared.time(of: row.session)
            let tier: Int
            let effectiveTs: TimeInterval
            if !automated {
                tier = (promotePinned && row.session.isPinned) ? 0 : 1
                let runtimeKey = SessionAddress.runtimeJid(workspaceJid: row.workspaceJid, sessionId: row.session.id)
                let localMs = max(Int64(0), localHumanInteractionMs[runtimeKey] ?? localHumanInteractionMs[row.id] ?? 0)
                effectiveTs = max(baseTs, Double(localMs) / 1_000.0)
            } else {
                tier = (promotePinned && row.session.isPinned && row.session.kind != "spawn") ? 2 : 3
                effectiveTs = baseTs
            }
            let adjustedRow: SessionFeed.Row = (effectiveTs == row.activityTimestamp)
                ? row
                : SessionFeed.Row(workspace: row.workspace, session: row.session, activityTimestamp: effectiveTs)
            return Key(
                row: adjustedRow,
                tier: tier,
                effectiveTimestamp: effectiveTs,
                isHome: isUserHome(row.workspace)
            )
        }

        guard keyed.count > 1 else { return keyed.map(\.row) }
        return keyed.sorted { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            if lhs.effectiveTimestamp != rhs.effectiveTimestamp {
                return lhs.effectiveTimestamp > rhs.effectiveTimestamp
            }
            if lhs.isHome != rhs.isHome { return lhs.isHome }
            return lhs.row.id < rhs.row.id
        }.map(\.row)
    }

    /// Reorders time-bucket sections (`today`, `yesterday`, `lastSevenDays`, `earlier`) so sections
    /// containing only automated/pipeline runs or folded automation groups sit after sections with
    /// ordinary human conversations. Leading `.needsYou`/`.pinned`/`.customGroup` and trailing
    /// `.archived` sections keep their fixed positions.
    public static func demoteAutomationOnlySections(
        _ sections: [SessionFeedGrouping.Section]
    ) -> [SessionFeedGrouping.Section] {
        guard sections.count > 1 else { return sections }

        var leading: [SessionFeedGrouping.Section] = []
        var humanTimeSections: [SessionFeedGrouping.Section] = []
        var automatedOnlyTimeSections: [SessionFeedGrouping.Section] = []
        var trailing: [SessionFeedGrouping.Section] = []

        for section in sections {
            switch section.bucket {
            case .needsYou, .pinned, .customGroup:
                leading.append(section)
            case .automated, .archived:
                trailing.append(section)
            case .today, .yesterday, .lastSevenDays, .earlier:
                let hasHumanRow = section.entries.contains { entry in
                    if case let .row(row) = entry {
                        return !isAutomatedOrPipeline(row.session)
                    }
                    return false
                }
                if hasHumanRow {
                    humanTimeSections.append(section)
                } else {
                    automatedOnlyTimeSections.append(section)
                }
            }
        }

        return leading + humanTimeSections + automatedOnlyTimeSections + trailing
    }
}
