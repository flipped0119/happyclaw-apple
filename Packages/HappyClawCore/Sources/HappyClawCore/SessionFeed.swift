import Foundation
import HappyClawKit

/// Which loaded sessions the conversation list shows and how they count.
public enum SessionFeedVisibility {
    /// Worker session of a delegated background task (team or multi-task mode). The feed lists it;
    /// the list folds it under the conversation that delegated it (`WorkItemSessionFolding`).
    public static func isWorkItem(_ session: SessionInfo) -> Bool {
        session.sourceKind == "work_item"
    }

    /// Runs of an automation. They are listed but the list folds them (`SessionFeedGrouping`).
    public static func isAutomationRun(_ session: SessionInfo) -> Bool {
        session.sourceKind == "automation"
    }

    /// A conversation the user talks in: not a spawn session, an automation run or a work-item worker.
    /// "共 N 个对话" and the workspace menu counts count only these.
    public static func isConversation(_ session: SessionInfo) -> Bool {
        session.kind != "spawn" && !isWorkItem(session) && !isAutomationRun(session)
    }

    /// Loaded conversations (see `isConversation`).
    public static func conversationCount(_ sessions: [SessionInfo]) -> Int {
        sessions.count(where: isConversation)
    }

    /// Rows that take a line of their own in the list. Unpinned automation runs fold into one line
    /// per time section (`SessionFeedGrouping`), so paging does not count them toward a screenful.
    public static func takesOwnLine(_ session: SessionInfo) -> Bool {
        !isAutomationRun(session) || (session.isPinned && session.kind != "spawn")
    }

    /// Rows paging counts toward a screenful. Work-item workers do not: most fold under the
    /// conversation that delegated them, and the few shown on their own only lengthen a screen.
    public static func countsTowardScreenful(_ session: SessionInfo) -> Bool {
        takesOwnLine(session) && !isWorkItem(session)
    }
}

/// Result of asking for one more server page of a workspace's sessions.
public enum SessionPageLoadOutcome: Equatable, Sendable {
    /// The request finished and its rows were merged (possibly none were new).
    case loaded
    /// The request failed; the message is safe to show under the list.
    case failed(String)
    /// Nothing was requested: the list is complete, the request is stale, or paging does not apply.
    case skipped
}

/// Loading state shown at the bottom of the list.
public enum SessionFeedLoadState: Equatable, Sendable {
    case idle
    case loading
    /// The last page request failed; `SessionFeedModel.retry()` continues from the same place.
    case failed(String)
    /// Every row in scope is loaded and shown.
    case exhausted
}

/// The conversation list across workspaces, cut where unloaded server pages could still insert rows.
///
/// Each workspace pages its own list in the server order (`SessionOrdering`). A merged feed can only
/// show rows that no unloaded row of any partially loaded workspace could precede; `snapshot` cuts
/// there and names the workspace whose next page moves the cut furthest. `fill` keeps loading that
/// workspace's pages until a screenful of rows is visible, so pages of folded rows (work-item
/// workers, automation runs) do not stall the list.
public enum SessionFeed {
    /// The first `lines` lines of `rows`: every row before the (`lines` + 1)-th row that counts
    /// toward a screenful. Folded automation runs and work-item workers in that span are kept, so a
    /// complete list never hides trailing rows.
    public static func prefix(_ rows: [Row], lines: Int) -> [Row] {
        var seen = 0
        for (index, row) in rows.enumerated() where row.countsTowardScreenful {
            if seen == lines { return Array(rows[..<index]) }
            seen += 1
        }
        return rows
    }

    public enum Scope: Hashable, Sendable {
        /// Every workspace.
        case all
        /// One workspace, in the server's own order (pinned first).
        case workspace(String)
        /// Pinned conversations of every workspace, most recently active first.
        case pinned
    }

    public struct Row: Identifiable, Hashable, Sendable {
        public let workspace: WorkspaceGroup
        public let session: SessionInfo
        /// Cached activity timestamp (`> 0` when pre-parsed during `snapshot`), avoiding
        /// repeated ISO-8601 parsing when grouping and formatting rows.
        public let activityTimestamp: TimeInterval

        public init(workspace: WorkspaceGroup, session: SessionInfo, activityTimestamp: TimeInterval = 0) {
            self.workspace = workspace
            self.session = session
            self.activityTimestamp = activityTimestamp
        }

        public static func == (lhs: Row, rhs: Row) -> Bool {
            lhs.workspace == rhs.workspace && lhs.session == rhs.session
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(workspace)
            hasher.combine(session)
        }

        public var workspaceJid: String { workspace.jid }
        public var id: String { "\(workspace.jid)::\(session.id)" }
        /// Workspace name, shown as a small tag in the cross-workspace list.
        public var workspaceName: String { workspace.name }
        /// Status the server reports for the session (the row's trailing state).
        public var serverStatus: ServerStatus? { ServerStatus(session.status) }
        /// Takes a line of its own (`SessionFeedVisibility.takesOwnLine`).
        public var takesOwnLine: Bool { SessionFeedVisibility.takesOwnLine(session) }
        /// Counts toward a screenful when paging (`SessionFeedVisibility.countsTowardScreenful`).
        public var countsTowardScreenful: Bool { SessionFeedVisibility.countsTowardScreenful(session) }
    }

    /// Server-side session status shown at the trailing edge of a row; `nil` for idle or unknown.
    /// States derived from WebSocket events (waiting for an answer, usage-limit wait, unread) are not
    /// part of the session list payload.
    public enum ServerStatus: String, Hashable, Sendable {
        case running
        case error

        public init?(_ raw: String?) {
            switch raw {
            case "running": self = .running
            case "error": self = .error
            default: return nil
            }
        }
    }

    /// Loaded rows in scope by kind. Rows not loaded yet have an unknown kind, so the list should
    /// show the conversation count as a lower bound ("N+") while `hasUnloaded` is true.
    public struct Counts: Equatable, Sendable {
        /// Conversations (`SessionFeedVisibility.isConversation`): the "共 N 个对话" number.
        public var conversations = 0
        public var automationRuns = 0
        public var spawns = 0
        /// Work-item worker rows (listed, folded under their parent; not part of `listed`).
        public var workItems = 0
        /// Some workspace in scope still has server pages.
        public var hasUnloaded = false

        public init() {}

        /// Rows the list shows when nothing is held back by paging.
        public var listed: Int { conversations + automationRuns + spawns }
    }

    public struct Snapshot: Equatable, Sendable {
        /// Listed rows in display order, cut at the paging frontier.
        public var rows: [Row]
        /// Rows of `rows` that count toward a screenful (folded automation runs and workers do not).
        public var lineCount: Int { rows.count(where: \.countsTowardScreenful) }
        /// Listed loaded rows after the frontier (shown once more pages arrive).
        public var heldBackCount: Int
        /// Eligible parents beyond the frontier, so workers can wait for them without changing paging.
        public var heldBackParentIDs: Set<String> = []
        /// Workspace whose next page moves the frontier furthest; `nil` when the scope is complete.
        public var nextPageWorkspaceJid: String?
        public var counts: Counts
        /// Changes whenever a page adds rows or completes a workspace; used to detect stalled paging.
        public var progressToken: Int

        public var isComplete: Bool { nextPageWorkspaceJid == nil }
    }

    public enum Step: Equatable, Sendable {
        case satisfied
        case fetch(String)
        case exhausted
    }

    /// Builds the list for `scope`.
    ///
    /// - `promotePinned`: in `.all`, pinned conversations come first. `false` (the redesigned list)
    ///   orders `.all` by activity only. `.workspace` always puts pinned first, like the server.
    /// - `cutAtFrontier`: `false` shows every loaded row (a list without a load-more trigger).
    ///   Searching never cuts: results come from loaded rows.
    public static func snapshot(
        workspaces: [WorkspaceGroup],
        sessions: [String: [SessionInfo]],
        states: [String: SessionPageState],
        scope: Scope,
        query: String = "",
        promotePinned: Bool = true,
        cutAtFrontier: Bool = true,
        titleOnlySearch: Bool = false,
        order: SessionOrdering.Order? = nil
    ) -> Snapshot {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isSearching = !needle.isEmpty
        let mode = keyMode(scope: scope, promotePinned: promotePinned)
        let inScope = workspaces.filter { scope.includes($0.jid) }
        let timeOf: (SessionInfo) -> TimeInterval = { session in
            if let order { return order.time(of: session) }
            return SessionTimestampCache.shared.time(of: session)
        }

        var counts = Counts()
        var progress = 0
        var keyed: [(row: Row, key: Key)] = []
        var bound: Key?
        var nextJid: String?

        for workspace in inScope {
            let list = sessions[workspace.jid] ?? []
            progress += list.count
            let paging = states[workspace.jid]?.hasMore == true
            if paging {
                counts.hasUnloaded = true
                progress += 1_000_000
                if let workspaceBound = frontierBound(of: list, scope: scope, mode: mode, timeOf: timeOf),
                   bound.map({ workspaceBound < $0 }) ?? true {
                    bound = workspaceBound
                    nextJid = workspace.jid
                }
            }
            let isHome = workspace.isHome == true || workspace.isMyHome == true
            for session in list {
                if scope == .pinned, !(session.isPinned && session.kind != "spawn") { continue }
                if isSearching, !matches(session, workspace: workspace, needle: needle, titleOnly: titleOnlySearch) { continue }
                if SessionFeedVisibility.isWorkItem(session) {
                    counts.workItems += 1
                } else if SessionFeedVisibility.isAutomationRun(session) {
                    counts.automationRuns += 1
                } else if session.kind == "spawn" {
                    counts.spawns += 1
                } else {
                    counts.conversations += 1
                }
                let timestamp = timeOf(session)
                let key = Key(session, time: timestamp, mode: mode, isHome: isHome,
                              compositeId: "\(workspace.jid)::\(session.id)")
                keyed.append((Row(workspace: workspace, session: session, activityTimestamp: timestamp), key))
            }
        }

        keyed.sort { $0.key.sortsBefore($1.key) }
        var rows = keyed
        if cutAtFrontier, !isSearching, let bound {
            rows = keyed.filter { !(bound < $0.key) }
        }
        var heldBackParentIDs = Set<String>()
        if counts.workItems > 0, rows.count < keyed.count {
            // The frontier cuts a prefix of the sorted list. Keep only eligible parent IDs.
            for entry in keyed.dropFirst(rows.count) where entry.row.countsTowardScreenful {
                heldBackParentIDs.insert(entry.row.id)
            }
        }
        return Snapshot(
            rows: rows.map(\.row),
            heldBackCount: keyed.count - rows.count,
            heldBackParentIDs: heldBackParentIDs,
            nextPageWorkspaceJid: nextJid,
            counts: counts,
            progressToken: progress
        )
    }

    /// What to do to show `wanted` lines (rows that count toward a screenful).
    public static func nextStep(_ snapshot: Snapshot, wanted: Int) -> Step {
        if snapshot.lineCount >= wanted { return .satisfied }
        if let jid = snapshot.nextPageWorkspaceJid { return .fetch(jid) }
        return .exhausted
    }

    /// State to show after a fill stopped with `snapshot` at limit `wanted`.
    public static func settledState(_ snapshot: Snapshot, wanted: Int) -> SessionFeedLoadState {
        snapshot.isComplete && snapshot.lineCount <= wanted ? .exhausted : .idle
    }

    /// Loads pages until `wanted` lines are visible or the scope is complete.
    ///
    /// A page that adds no visible row (all hidden kinds, or still behind another workspace's
    /// frontier) does not stop the loop. It stops after `maxPages` requests (returns `.idle`; ask
    /// again for more), on a failed page (`.failed`), when a loaded page changes nothing (a server
    /// answering `hasMore` without rows cannot spin it), and when the task is cancelled (`.idle`).
    @MainActor
    public static func fill(
        wanted: Int,
        maxPages: Int = SessionListPaging.maxPagesPerLoad,
        snapshot: @MainActor () -> Snapshot,
        loadPage: @MainActor (String) async -> SessionPageLoadOutcome
    ) async -> SessionFeedLoadState {
        var pages = 0
        while !Task.isCancelled {
            let before = snapshot()
            switch nextStep(before, wanted: wanted) {
            case .satisfied, .exhausted:
                return settledState(before, wanted: wanted)
            case .fetch(let jid):
                guard pages < maxPages else { return .idle }
                pages += 1
                switch await loadPage(jid) {
                case .failed(let message):
                    return .failed(message)
                case .skipped:
                    return settledState(snapshot(), wanted: wanted)
                case .loaded:
                    let after = snapshot()
                    if after.progressToken == before.progressToken {
                        return .failed("服务器没有返回更多会话")
                    }
                }
            }
        }
        return .idle
    }

    // MARK: - Ordering

    /// Compares two rows of different workspaces the way the feed orders them (`snapshot`).
    public static func precedes(
        _ lhs: Row,
        _ rhs: Row,
        promotePinned: Bool = true,
        order: SessionOrdering.Order = SessionOrdering.Order()
    ) -> Bool {
        let mode: KeyMode = promotePinned ? .promotePinned : .activityOnly
        func key(_ row: Row) -> Key {
            Key(row.session, time: order.time(of: row.session), mode: mode,
                isHome: row.workspace.isHome == true || row.workspace.isMyHome == true,
                compositeId: row.id)
        }
        return key(lhs).sortsBefore(key(rhs))
    }

    enum KeyMode {
        /// Server order: conversations (pinned first) before spawn sessions.
        case promotePinned
        /// Conversations by activity regardless of pins, then spawn sessions.
        case activityOnly
    }

    private static func keyMode(scope: Scope, promotePinned: Bool) -> KeyMode {
        switch scope {
        case .workspace: return .promotePinned
        case .pinned: return .activityOnly
        case .all: return promotePinned ? .promotePinned : .activityOnly
        }
    }

    /// Feed position. The `rank` triple orders rows; `isHome` and `compositeId` break exact ties.
    struct Key: Equatable {
        var spawnRank: Int
        var pinRank: Int
        /// Negated instant, so ascending order is newest first.
        var negTime: Double
        var isHome = false
        var compositeId = ""

        init(spawnRank: Int, pinRank: Int, negTime: Double) {
            self.spawnRank = spawnRank
            self.pinRank = pinRank
            self.negTime = negTime
        }

        init(_ session: SessionInfo, time: TimeInterval, mode: KeyMode, isHome: Bool, compositeId: String) {
            let spawn = session.kind == "spawn"
            spawnRank = spawn ? 1 : 0
            pinRank = (spawn || (mode == .promotePinned && !session.isPinned)) ? 1 : 0
            negTime = -time
            self.isHome = isHome
            self.compositeId = compositeId
        }

        /// Position order only (bounds carry no tie-breaker).
        static func < (lhs: Key, rhs: Key) -> Bool {
            if lhs.spawnRank != rhs.spawnRank { return lhs.spawnRank < rhs.spawnRank }
            if lhs.pinRank != rhs.pinRank { return lhs.pinRank < rhs.pinRank }
            return lhs.negTime < rhs.negTime
        }

        func sortsBefore(_ other: Key) -> Bool {
            if self < other { return true }
            if other < self { return false }
            if isHome != other.isHome { return isHome }
            return compositeId < other.compositeId
        }
    }

    /// Earliest feed position an unloaded row of a partially loaded workspace could take.
    /// `nil` when no unloaded row can enter the scope (e.g. only unpinned rows remain for `.pinned`).
    private static func frontierBound(
        of loaded: [SessionInfo],
        scope: Scope,
        mode: KeyMode,
        timeOf: (SessionInfo) -> TimeInterval
    ) -> Key? {
        // The last loaded row in server order; every unloaded row sorts after it on the server.
        guard var last = loaded.first else {
            // Nothing loaded yet: any row could come first.
            return Key(spawnRank: 0, pinRank: 0, negTime: -.infinity)
        }
        var lastTime = timeOf(last)
        for session in loaded.dropFirst() {
            let sessionTime = timeOf(session)
            if SessionOrdering.Order.precedes(last, lastTime, session, sessionTime) {
                last = session
                lastTime = sessionTime
            }
        }
        if last.kind == "spawn" {
            // Only older spawn sessions remain.
            return scope == .pinned ? nil : Key(spawnRank: 1, pinRank: 1, negTime: -lastTime)
        }
        if last.isPinned {
            // Older pinned rows remain, and unpinned rows of any age.
            switch (scope, mode) {
            case (.pinned, _), (_, .promotePinned):
                return Key(spawnRank: 0, pinRank: 0, negTime: -lastTime)
            case (_, .activityOnly):
                return Key(spawnRank: 0, pinRank: 0, negTime: -.infinity)
            }
        }
        // Older unpinned rows remain.
        if scope == .pinned { return nil }
        return Key(spawnRank: 0, pinRank: mode == .promotePinned ? 1 : 0, negTime: -lastTime)
    }

    private static func matches(_ session: SessionInfo, workspace: WorkspaceGroup, needle: String, titleOnly: Bool) -> Bool {
        if session.name.lowercased().contains(needle) { return true }
        if titleOnly { return false }
        return (session.lastMessagePreview?.lowercased().contains(needle) ?? false)
            || workspace.name.lowercased().contains(needle)
    }
}

extension SessionFeed.Scope {
    func includes(_ jid: String) -> Bool {
        if case .workspace(let only) = self { return only == jid }
        return true
    }
}
