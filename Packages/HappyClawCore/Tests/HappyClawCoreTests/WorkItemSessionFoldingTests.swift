import Foundation
import Testing
import HappyClawKit
@testable import HappyClawCore

@Suite("Work-item session folding")
struct WorkItemSessionFoldingTests {
    private static let jid = "web:ws"

    private static func stamp(_ minute: Int) -> String {
        String(format: "2026-12-08T10:%02d:00Z", minute)
    }

    private static func row(
        _ id: String, minute: Int, source: String? = nil, pinned: Bool = false, jid: String = jid
    ) -> SessionFeed.Row {
        let time = stamp(minute)
        let session = SessionInfo(id: id, name: "会话 \(id)", createdAt: time, lastActiveAt: time,
                                  pinnedAt: pinned ? time : nil, sourceKind: source)
        return SessionFeed.Row(workspace: WorkspaceGroup(jid: jid, name: jid, folder: jid), session: session)
    }

    private static func worker(_ id: String, minute: Int, jid: String = jid) -> SessionFeed.Row {
        row(id, minute: minute, source: "work_item", jid: jid)
    }

    private static func item(
        _ id: String, worker: String, origin: String?, stage: String, status: String = "open",
        seq: Int = 1, minute: Int = 0, jid: String? = jid, originKind: String = "delegated"
    ) -> WorkItem {
        WorkItem(id: id, title: "任务 \(id)", status: status, updatedAt: stamp(minute), workspaceJid: jid,
                 agentId: worker, stage: stage, origin: originKind, originAgentId: origin, seq: seq)
    }

    // MARK: - Index

    @Test("The index keeps the newest copy of an item and skips items without a worker or workspace")
    func indexNewestWins() {
        let older = Self.item("a", worker: "w1", origin: "p", stage: "working", minute: 1)
        let newer = Self.item("a", worker: "w1", origin: "p", stage: "answer", minute: 5)
        let noWorker = WorkItem(id: "b", title: "b", status: "open", workspaceJid: Self.jid)
        let noWorkspace = Self.item("c", worker: "w3", origin: "p", stage: "working", jid: nil)
        let blank = Self.item("d", worker: "  ", origin: "p", stage: "working")
        let index = WorkItemSessionFolding.Index([newer, older, noWorker, noWorkspace, blank])
        #expect(index.item(workspaceJid: Self.jid, sessionId: "w1")?.stage == "answer")
        #expect(index.item(workspaceJid: Self.jid, sessionId: "w3") == nil)
        #expect(index.item(workspaceJid: "web:other", sessionId: "w1") == nil)
        #expect(WorkItemSessionFolding.Index([noWorker, blank]).isEmpty)
        // Same timestamp: the first copy stays (no flip-flop on duplicate payloads).
        let twin = Self.item("a", worker: "w1", origin: "p", stage: "blocked", minute: 5)
        #expect(WorkItemSessionFolding.Index([newer, twin]).item(workspaceJid: Self.jid, sessionId: "w1")?.stage == "answer")
    }

    // MARK: - Fold

    @Test("Workers fold under their parent and the remaining rows keep their order")
    func foldsUnderParent() {
        let rows = [
            Self.worker("w-run", minute: 30),
            Self.row("parent", minute: 20),
            Self.worker("w-ask", minute: 15),
            Self.row("other", minute: 10),
        ]
        let index = WorkItemSessionFolding.Index([
            Self.item("i1", worker: "w-run", origin: "parent", stage: "working", seq: 2, minute: 30),
            Self.item("i2", worker: "w-ask", origin: "parent", stage: "answer", seq: 3, minute: 15),
        ])
        let result = WorkItemSessionFolding.fold(rows, index: index)
        #expect(result.rows.map(\.session.id) == ["parent", "other"])
        let children = result.children[rows[1].id] ?? []
        // Waiting first even though it is older.
        #expect(children.map(\.row.session.id) == ["w-ask", "w-run"])
        #expect(children.map(\.phase) == [.needsYou, .active])
        #expect(result.standalone.isEmpty)
        #expect(result.hasFolds)
    }

    @Test("A worker whose parent is loaded but not drawn waits to fold; a waiting one shows on its own")
    func parentNotDrawn() {
        let rows = [Self.worker("ask", minute: 40), Self.worker("run", minute: 30),
                    Self.row("visible", minute: 20), Self.row("cut", minute: 10)]
        let index = WorkItemSessionFolding.Index([
            Self.item("ask", worker: "ask", origin: "cut", stage: "answer", seq: 6),
            Self.item("run", worker: "run", origin: "cut", stage: "working", seq: 5),
        ])
        let drawn: Set<String> = [rows[0].id, rows[1].id, rows[2].id]
        let limited = WorkItemSessionFolding.fold(rows, index: index, drawn: drawn)
        #expect(limited.children.isEmpty)
        #expect(limited.rows.map(\.session.id) == ["ask", "visible"])
        #expect(limited.standalone[rows[0].id]??.seq == 6)
        // A row the caller always draws (a session waiting on an answer) shows on its own too.
        let pinned = WorkItemSessionFolding.fold(rows, index: index, drawn: drawn, alwaysDrawn: { $0.session.id == "run" })
        #expect(pinned.rows.map(\.session.id) == ["ask", "run", "visible"])
        // Once the parent is drawn, both fold under it.
        let all = WorkItemSessionFolding.fold(rows, index: index, drawn: Set(rows.map(\.id)))
        #expect(all.rows.map(\.session.id) == ["visible", "cut"])
        #expect(all.children[rows[3].id]?.map(\.item.id) == ["ask", "run"])
    }

    @Test("Workers with an unknown work item stay hidden when asked to")
    func hidesUnknownWorkers() {
        let rows = [Self.worker("unknown", minute: 30), Self.row("p", minute: 20), Self.worker("gone", minute: 10)]
        let index = WorkItemSessionFolding.Index([Self.item("gone", worker: "gone", origin: "deleted", stage: "working", seq: 3)])
        let result = WorkItemSessionFolding.fold(rows, index: index, hidingUnknownWorkers: true)
        #expect(result.rows.map(\.session.id) == ["p", "gone"])
        #expect(result.standalone.keys.sorted() == [rows[2].id])
    }

    @Test("Workers stay on their own when the parent cannot hold them")
    func orphansStandalone() {
        let automation = Self.row("auto", minute: 50, source: "automation")
        let rows = [
            Self.worker("w-gone", minute: 40),
            Self.worker("w-unknown", minute: 39),
            Self.worker("w-team", minute: 38),
            Self.worker("w-auto", minute: 37),
            Self.worker("w-nested", minute: 36),
            Self.worker("w-self", minute: 35),
            Self.worker("w-cross", minute: 34),
            automation,
            Self.worker("w-parent", minute: 30),
            Self.row("p", minute: 20, jid: "web:other"),
        ]
        let index = WorkItemSessionFolding.Index([
            Self.item("gone", worker: "w-gone", origin: "deleted", stage: "working", seq: 4),
            Self.item("team", worker: "w-team", origin: nil, stage: "working", seq: 5, originKind: "team"),
            Self.item("auto", worker: "w-auto", origin: "auto", stage: "working"),
            Self.item("parent", worker: "w-parent", origin: "p", stage: "working"),
            Self.item("nested", worker: "w-nested", origin: "w-parent", stage: "working"),
            Self.item("self", worker: "w-self", origin: "w-self", stage: "working"),
            // Parent id exists, but only in another workspace.
            Self.item("cross", worker: "w-cross", origin: "p", stage: "working"),
        ])
        let result = WorkItemSessionFolding.fold(rows, index: index)
        #expect(result.children.isEmpty)
        #expect(result.rows.map(\.session.id) == rows.map(\.session.id))
        #expect(result.standalone.count == 8)
        #expect(result.standalone[rows[0].id]??.seq == 4)
        // A worker whose work item is not known yet still shows, without a number.
        #expect(result.standalone.keys.contains(rows[1].id))
        #expect(result.standalone[rows[1].id] == .some(nil))
        #expect(WorkItemSessionFolding.standaloneTag(for: result.standalone[rows[0].id] ?? nil) == "#4 后台任务")
        #expect(WorkItemSessionFolding.standaloneTag(for: result.standalone[rows[2].id] ?? nil) == "#5 工作项")
        #expect(WorkItemSessionFolding.standaloneTag(for: nil) == "后台任务")
    }

    @Test("A pinned automation run takes a line and can hold workers; unpinned runs cannot")
    func pinnedRunParent() {
        let pinnedRun = Self.row("run", minute: 30, source: "automation", pinned: true)
        let rows = [pinnedRun, Self.worker("w", minute: 20)]
        let index = WorkItemSessionFolding.Index([Self.item("i", worker: "w", origin: "run", stage: "working")])
        #expect(WorkItemSessionFolding.fold(rows, index: index).children[pinnedRun.id]?.count == 1)
    }

    @Test("Children order: phase, newest update, higher number, then row id")
    func childOrdering() {
        let rows = [Self.row("p", minute: 59)] + (1...5).map { Self.worker("w\($0)", minute: 50 - $0) }
        let index = WorkItemSessionFolding.Index([
            Self.item("e", worker: "w1", origin: "p", stage: "ended", status: "ended", seq: 9, minute: 40),
            Self.item("a1", worker: "w2", origin: "p", stage: "working", seq: 2, minute: 10),
            Self.item("a2", worker: "w3", origin: "p", stage: "idle", seq: 3, minute: 10),
            Self.item("a3", worker: "w4", origin: "p", stage: "working", seq: 1, minute: 20),
            Self.item("n", worker: "w5", origin: "p", stage: "blocked", seq: 4, minute: 1),
        ])
        let children = WorkItemSessionFolding.fold(rows, index: index).children[rows[0].id] ?? []
        #expect(children.map(\.item.id) == ["n", "a3", "a2", "a1", "e"])
    }

    // MARK: - Rollup and lines

    @Test("Rollup: waiting beats running; an all-ended group is quiet")
    func rollupPriority() {
        func children(_ stages: [String]) -> [WorkItemSessionFolding.Child] {
            stages.enumerated().map { index, stage in
                let ended = stage == "ended"
                return .init(row: Self.worker("w\(index)", minute: index),
                             item: Self.item("i\(index)", worker: "w\(index)", origin: "p", stage: stage,
                                             status: ended ? "ended" : "open"))
            }
        }
        let mixed = WorkItemSessionFolding.Rollup(children(["working", "answer", "ended", "approval", "idle"]))
        #expect(mixed.kind == .needsYou(2))
        #expect(mixed.total == 5 && mixed.activeCount == 2 && mixed.endedCount == 1)
        #expect(WorkItemSessionFolding.Rollup(children(["working", "ended", "idle"])).kind == .running(2))
        #expect(WorkItemSessionFolding.Rollup(children(["ended", "ended"])).kind == .quiet)
        // A failed report waits for a person; a legacy failed status ended the task.
        let failedOpen = WorkItemSessionFolding.Phase(Self.item("f", worker: "w", origin: "p", stage: "failed"))
        let failedLegacy = WorkItemSessionFolding.Phase(
            WorkItem(id: "g", title: "g", status: "failed", workspaceJid: Self.jid, agentId: "w")
        )
        #expect(failedOpen == .needsYou)
        #expect(failedLegacy == .ended)
    }

    private static func group() -> [WorkItemSessionFolding.Child] {
        let rows = [Self.row("p", minute: 59), Self.worker("ask", minute: 50), Self.worker("run", minute: 40),
                    Self.worker("done1", minute: 30), Self.worker("done2", minute: 20)]
        let index = WorkItemSessionFolding.Index([
            Self.item("ask", worker: "ask", origin: "p", stage: "answer", minute: 50),
            Self.item("run", worker: "run", origin: "p", stage: "working", minute: 40),
            Self.item("done1", worker: "done1", origin: "p", stage: "ended", status: "ended", minute: 30),
            Self.item("done2", worker: "done2", origin: "p", stage: "stopped", status: "ended", minute: 20),
        ])
        return WorkItemSessionFolding.fold(rows, index: index).children[rows[0].id] ?? []
    }

    private static func describe(_ lines: [WorkItemSessionFolding.Line]) -> [String] {
        lines.map { line in
            switch line {
            case .disclosure(_, let expanded): return expanded ? "▾" : "▸"
            case .child(let child): return child.item.id
            case .endedToggle(let count, let expanded): return "ended\(count)\(expanded ? "▾" : "▸")"
            }
        }
    }

    @Test("Collapsed: the fold line plus children waiting on you and the selected child")
    func collapsedLines() {
        let children = Self.group()
        #expect(Self.describe(WorkItemSessionFolding.lines(for: children, expanded: false, endedExpanded: true))
                == ["▸", "ask"])
        let selected = children.first { $0.item.id == "done2" }?.id ?? ""
        #expect(Self.describe(WorkItemSessionFolding.lines(for: children, expanded: false, endedExpanded: false,
                                                           alwaysVisible: [selected]))
                == ["▸", "ask", "done2"])
        #expect(WorkItemSessionFolding.lines(for: [], expanded: true, endedExpanded: true).isEmpty)
        if case .disclosure(let rollup, _)? = WorkItemSessionFolding.lines(for: children, expanded: false, endedExpanded: false).first {
            #expect(rollup.kind == .needsYou(1))
        } else {
            Issue.record("missing disclosure line")
        }
    }

    @Test("Expanded: unfinished children, then ended ones behind 已结束 N")
    func expandedLines() {
        let children = Self.group()
        #expect(Self.describe(WorkItemSessionFolding.lines(for: children, expanded: true, endedExpanded: false))
                == ["▾", "ask", "run", "ended2▸"])
        #expect(Self.describe(WorkItemSessionFolding.lines(for: children, expanded: true, endedExpanded: true))
                == ["▾", "ask", "run", "ended2▾", "done1", "done2"])
        let selected = children.first { $0.item.id == "done2" }?.id ?? ""
        #expect(Self.describe(WorkItemSessionFolding.lines(for: children, expanded: true, endedExpanded: false,
                                                           alwaysVisible: [selected]))
                == ["▾", "ask", "run", "ended2▸", "done2"])
        // Only ended children: no second toggle.
        let ended = children.filter { $0.phase == .ended }
        #expect(Self.describe(WorkItemSessionFolding.lines(for: ended, expanded: true, endedExpanded: false))
                == ["▾", "done1", "done2"])
    }

    // MARK: - Expansion persistence

    @Test("Expansion toggles, dedupes and keeps only the most recent keys")
    func expansionBounded() {
        var expansion = WorkItemFoldExpansion(keys: ["a", "a", "", "b"])
        #expect(expansion.keys == ["a", "b"])
        expansion.toggle("a")
        #expect(!expansion.isExpanded("a"))
        expansion.toggle("a")
        #expect(expansion.keys == ["b", "a"])
        expansion.setExpanded("", true)
        #expect(expansion.keys == ["b", "a"])
        for index in 0..<(WorkItemFoldExpansion.capacity + 5) { expansion.setExpanded("k\(index)", true) }
        #expect(expansion.keys.count == WorkItemFoldExpansion.capacity)
        #expect(!expansion.isExpanded("b"))
        #expect(expansion.isExpanded("k\(WorkItemFoldExpansion.capacity + 4)"))
        #expect(WorkItemFoldExpansion.endedKey("row") == "row#ended")
    }

    @Test("A stored value of another shape reads as nothing expanded")
    func expansionCorruptStore() {
        #expect(WorkItemFoldExpansion(storedValue: nil).keys.isEmpty)
        #expect(WorkItemFoldExpansion(storedValue: "a").keys.isEmpty)
        #expect(WorkItemFoldExpansion(storedValue: [1, 2]).keys.isEmpty)
        let restored = WorkItemFoldExpansion(storedValue: WorkItemFoldExpansion(keys: ["x", "y"]).storedValue)
        #expect(restored.keys == ["x", "y"])
        let oversized = WorkItemFoldExpansion(storedValue: (0..<500).map { "k\($0)" })
        #expect(oversized.keys.count == WorkItemFoldExpansion.capacity)
        #expect(oversized.keys.last == "k499")
    }

    // MARK: - Feed integration

    @Test("The feed lists workers, searches them flat, and never counts them as conversations or lines")
    func feedListsWorkers() {
        let workspace = WorkspaceGroup(jid: Self.jid, name: "主工作区", folder: "ws")
        let sessions = [Self.row("p", minute: 30).session, Self.worker("w", minute: 20).session]
        let snapshot = SessionFeed.snapshot(workspaces: [workspace], sessions: [Self.jid: sessions], states: [:], scope: .all)
        #expect(snapshot.rows.map(\.session.id) == ["p", "w"])
        #expect(snapshot.counts.conversations == 1)
        #expect(snapshot.counts.workItems == 1)
        #expect(snapshot.lineCount == 1)
        #expect(SessionFeedVisibility.conversationCount(sessions) == 1)
        let search = SessionFeed.snapshot(workspaces: [workspace], sessions: [Self.jid: sessions], states: [:],
                                          scope: .all, query: "会话 w")
        #expect(search.rows.map(\.session.id) == ["w"])
        // Prefix keeps trailing workers without counting them.
        #expect(SessionFeed.prefix(snapshot.rows, lines: 1).map(\.session.id) == ["p", "w"])
    }
}
