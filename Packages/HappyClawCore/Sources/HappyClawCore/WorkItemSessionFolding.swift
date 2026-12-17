import Foundation
import HappyClawKit

/// Folds background-task worker sessions (`source_kind == "work_item"`) under the conversation that
/// delegated them, like persona's child sessions (`ChildSessions.Rollup`).
///
/// The session list payload carries no parent field, so the link comes from the work item:
/// `agentId` is the worker session and `originAgentId` the session that delegated it. A worker row
/// folds only when that parent is a listed conversation row of the same workspace; otherwise it
/// stays a row of its own (deleted or unloaded parent, team-mode items from an IM group, a worker
/// that delegated again, or a worker whose work item is not known yet).
public enum WorkItemSessionFolding {
    /// Work items by workspace and worker session id. The newest copy of an item wins.
    public struct Index: Equatable, Sendable {
        private var byKey: [String: WorkItem] = [:]

        public init(_ items: [WorkItem] = []) {
            for item in items {
                guard let jid = item.workspaceJid?.trimmingCharacters(in: .whitespacesAndNewlines), !jid.isEmpty,
                      let worker = item.agentId?.trimmingCharacters(in: .whitespacesAndNewlines), !worker.isEmpty
                else { continue }
                let key = Self.key(jid, worker)
                if let existing = byKey[key], !WorkItemPolicy.isStrictlyNewer(item, than: existing) { continue }
                byKey[key] = item
            }
        }

        public var isEmpty: Bool { byKey.isEmpty }

        public func item(workspaceJid: String, sessionId: String) -> WorkItem? {
            byKey[Self.key(workspaceJid, sessionId)]
        }

        private static func key(_ jid: String, _ session: String) -> String { "\(jid)::\(session)" }
    }

    /// Where a child sits in its group: waiting on you, still going, or finished.
    public enum Phase: Int, Comparable, Sendable {
        case needsYou = 0
        case active = 1
        case ended = 2

        public init(_ item: WorkItem) {
            if WorkItemPolicy.needsPerson(item) {
                self = .needsYou
            } else if WorkItemPolicy.isEnded(item) {
                self = .ended
            } else {
                self = .active
            }
        }

        public static func < (lhs: Phase, rhs: Phase) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public struct Child: Identifiable, Equatable, Sendable {
        public let row: SessionFeed.Row
        public let item: WorkItem
        public let phase: Phase

        public init(row: SessionFeed.Row, item: WorkItem) {
            self.row = row
            self.item = item
            self.phase = Phase(item)
        }

        /// The worker session itself waits on an answer (a question it asked) although its work
        /// item does not say so yet; it counts as waiting on you.
        public func waitingOnYou() -> Child {
            guard phase == .active else { return self }
            return Child(row: row, item: item, phase: .needsYou)
        }

        private init(row: SessionFeed.Row, item: WorkItem, phase: Phase) {
            self.row = row
            self.item = item
            self.phase = phase
        }

        public var id: String { row.id }
    }

    /// What the parent's fold line says. Waiting children win over running ones; a group whose
    /// children all ended stays quiet (persona: "ended subagents stay quiet").
    public struct Rollup: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case needsYou(Int)
            case running(Int)
            case quiet
        }

        public let total: Int
        public let needsYouCount: Int
        public let activeCount: Int
        public let endedCount: Int

        public init(_ children: [Child]) {
            total = children.count
            needsYouCount = children.count(where: { $0.phase == .needsYou })
            activeCount = children.count(where: { $0.phase == .active })
            endedCount = children.count(where: { $0.phase == .ended })
        }

        public var kind: Kind {
            if needsYouCount > 0 { return .needsYou(needsYouCount) }
            if activeCount > 0 { return .running(activeCount) }
            return .quiet
        }
    }

    public struct Result: Equatable, Sendable {
        /// Rows drawn with a place of their own, in the input order: conversations and the
        /// workers shown on their own. Folded children are not in it.
        public var rows: [SessionFeed.Row] = []
        /// Folded children by parent row id, ordered by `orderedChildren`.
        public var children: [String: [Child]] = [:]
        /// Worker rows drawn on their own, with their work item when it is known.
        public var standalone: [String: WorkItem?] = [:]

        public init() {}

        /// Some parent carries folded children.
        public var hasFolds: Bool { !children.isEmpty }
    }

    /// Splits `rows` (display order) into drawn top-level rows and folded children.
    ///
    /// A parent must take a line of its own and must not be a worker itself (one level, like
    /// persona's flattened nesting): a run folded into an automation group, or a worker that
    /// delegated again, would hide its children.
    ///
    /// - `drawn`: the rows the list draws (the paged cut); `nil` draws every row. A worker whose
    ///   parent is loaded but not drawn yet waits to fold under it, so it does not jump from a row
    ///   of its own into the fold while the list pages; only a worker waiting on you is drawn on
    ///   its own meanwhile, because a question must not hide; so is a row `alwaysDrawn` names (the
    ///   worker session itself waiting on an answer, or the selected one).
    /// - `hidingUnknownWorkers`: a worker whose work item is unknown stays out of the list (as it
    ///   did before folding): its task cannot be shown or stopped, and it folds once the item
    ///   arrives. Search lists it, and so does `alwaysDrawn` (the selected worker, or one asking
    ///   you a question), as a row of its own that offers no stop. In the same mode a worker with
    ///   no loaded parent whose task ended stays out too, unless pinned or `alwaysDrawn`.
    public static func fold(
        _ rows: [SessionFeed.Row],
        index: Index,
        drawn: Set<String>? = nil,
        hidingUnknownWorkers: Bool = false,
        alwaysDrawn: (SessionFeed.Row) -> Bool = { _ in false }
    ) -> Result {
        func isDrawn(_ row: SessionFeed.Row) -> Bool { drawn.map { $0.contains(row.id) } ?? true }
        var result = Result()
        var parentRowIdByKey: [String: String] = [:]
        for row in rows where row.takesOwnLine && !SessionFeedVisibility.isWorkItem(row.session) {
            parentRowIdByKey["\(row.workspaceJid)::\(row.session.id)"] = row.id
        }
        let drawnParents = Set(rows.lazy.filter(isDrawn).map(\.id))
        var collected: [String: [Child]] = [:]
        for row in rows {
            guard SessionFeedVisibility.isWorkItem(row.session) else {
                if isDrawn(row) { result.rows.append(row) }
                continue
            }
            let item = index.item(workspaceJid: row.workspaceJid, sessionId: row.session.id)
            guard let item else {
                if !hidingUnknownWorkers || alwaysDrawn(row), isDrawn(row) {
                    result.rows.append(row)
                    result.standalone[row.id] = .some(nil)
                }
                continue
            }
            if let origin = item.originAgentId?.trimmingCharacters(in: .whitespacesAndNewlines), !origin.isEmpty,
               origin != row.session.id,
               let parentId = parentRowIdByKey["\(row.workspaceJid)::\(origin)"] {
                let child = Child(row: row, item: item)
                if drawnParents.contains(parentId) {
                    collected[parentId, default: []].append(child)
                } else if child.phase == .needsYou || alwaysDrawn(row), isDrawn(row) {
                    result.rows.append(row)
                    result.standalone[row.id] = .some(item)
                }
                continue
            }
            // No loaded parent: a finished task's worker leaves the plain list (it would pile up
            // with no way to remove it once its conversation is deleted); search still finds it.
            let hidesEnded = hidingUnknownWorkers && WorkItemPolicy.isEnded(item)
                && !row.session.isPinned && !alwaysDrawn(row)
            if isDrawn(row), !hidesEnded {
                result.rows.append(row)
                result.standalone[row.id] = .some(item)
            }
        }
        result.children = collected.mapValues(orderedChildren)
        return result
    }

    /// Waiting first, then running, then ended; newest update first inside a phase, then the
    /// higher `#N`, then the row id so the order is total.
    public static func orderedChildren(_ children: [Child]) -> [Child] {
        children.sorted { lhs, rhs in
            if lhs.phase != rhs.phase { return lhs.phase < rhs.phase }
            let lt = updatedTime(lhs.item), rt = updatedTime(rhs.item)
            if lt != rt { return lt > rt }
            if lhs.item.seq != rhs.item.seq { return lhs.item.seq > rhs.item.seq }
            return lhs.id < rhs.id
        }
    }

    /// When the item last changed (its update, else its end); `0` when neither parses. Children
    /// are ordered and labelled by this time.
    public static func updatedTime(_ item: WorkItem) -> TimeInterval {
        let raw = item.updatedAt ?? item.endedAt
        return WorkItemPolicy.parseTimestamp(raw)?.timeIntervalSince1970 ?? 0
    }

    // MARK: - Lines under a parent

    public enum Line: Equatable, Sendable {
        /// The fold line under the parent row ("后台任务 3 · 1 个待你处理").
        case disclosure(Rollup, expanded: Bool)
        case child(Child)
        /// "已结束 N": only in an expanded group that also has unfinished children.
        case endedToggle(count: Int, expanded: Bool)
    }

    /// Lines drawn under a parent row.
    ///
    /// - Collapsed: the fold line, then the children waiting on you and any child in
    ///   `alwaysVisible` (the selected one), so nothing that needs you or that you are looking at
    ///   hides in a fold (persona pulls such subtasks out of the fold).
    /// - Expanded: unfinished children, then the ended ones. With unfinished children present the
    ///   ended ones sit behind "已结束 N" (collapsed unless `endedExpanded`); a group with only
    ///   ended children shows them directly instead of asking for a second tap.
    public static func lines(
        for children: [Child],
        expanded: Bool,
        endedExpanded: Bool,
        alwaysVisible: Set<String> = []
    ) -> [Line] {
        guard !children.isEmpty else { return [] }
        var lines: [Line] = [.disclosure(Rollup(children), expanded: expanded)]
        guard expanded else {
            lines += children.filter { $0.phase == .needsYou || alwaysVisible.contains($0.id) }.map(Line.child)
            return lines
        }
        let open = children.filter { $0.phase != .ended }
        let ended = children.filter { $0.phase == .ended }
        lines += open.map(Line.child)
        guard !ended.isEmpty else { return lines }
        if open.isEmpty {
            lines += ended.map(Line.child)
            return lines
        }
        lines.append(.endedToggle(count: ended.count, expanded: endedExpanded))
        lines += (endedExpanded ? ended : ended.filter { alwaysVisible.contains($0.id) }).map(Line.child)
        return lines
    }

    /// Tag on a worker row shown outside a fold: "#12 后台任务" (team items: "#12 工作项").
    public static func standaloneTag(for item: WorkItem?) -> String {
        let noun = item?.origin == "team" ? "工作项" : "后台任务"
        guard let item, item.seq > 0 else { return noun }
        return "#\(item.seq) \(noun)"
    }
}

/// Which parent groups the user expanded, persisted per account.
///
/// Stored as a bounded list of keys (most recently expanded last), so deleted sessions cannot grow
/// it forever. A stored value of any other shape reads as "nothing expanded".
public struct WorkItemFoldExpansion: Equatable, Sendable {
    public static let capacity = 200

    public private(set) var keys: [String]

    public init(keys: [String] = []) {
        var seen = Set<String>()
        var unique: [String] = []
        for key in keys where !key.isEmpty && seen.insert(key).inserted { unique.append(key) }
        self.keys = Array(unique.suffix(Self.capacity))
    }

    /// Decodes what `storedValue` wrote; anything else is empty.
    public init(storedValue: Any?) {
        self.init(keys: (storedValue as? [String]) ?? [])
    }

    public var storedValue: [String] { keys }

    public static func endedKey(_ parentRowId: String) -> String { "\(parentRowId)#ended" }

    public func isExpanded(_ key: String) -> Bool { keys.contains(key) }

    public mutating func setExpanded(_ key: String, _ expanded: Bool) {
        keys.removeAll { $0 == key }
        guard expanded, !key.isEmpty else { return }
        keys.append(key)
        if keys.count > Self.capacity { keys.removeFirst(keys.count - Self.capacity) }
    }

    public mutating func toggle(_ key: String) {
        setExpanded(key, !isExpanded(key))
    }
}
