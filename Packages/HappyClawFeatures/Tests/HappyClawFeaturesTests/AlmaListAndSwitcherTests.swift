#if DEBUG
import Foundation
import HappyClawCore
import HappyClawDesignSystem
@testable import HappyClawFeatures
import HappyClawKit
import SwiftUI
import Testing

@Suite("RFC-0007 会话列表与工作区切换器")
@MainActor
struct AlmaListAndSwitcherTests {
    private typealias Line = WorkItemFoldEntryViewState
    private typealias Cap = WorkItemEndedInlineCapPolicy
    private let workspace = WorkspaceGroup(jid: "web:a", name: "项目", folder: "a")
    private let now = Date(timeIntervalSince1970: 1_796_774_400)
    private let calendar = Calendar(identifier: .gregorian)

    private func row(_ id: String) -> SessionFeed.Row {
        SessionFeed.Row(
            workspace: workspace,
            session: SessionInfo(id: id, name: id, status: "idle", createdAt: "2026-12-08T00:00:00Z")
        )
    }

    private func state(_ id: String, live: SessionRowLiveInput = .init()) -> SessionRowViewState {
        live.makeRowViewState(
            for: row(id), showWorkspaceTag: true, boundaries: .init(now: now, calendar: calendar),
            calendar: calendar, hasWorkItemFold: id == "parent"
        )
    }

    private func key(_ id: String) -> String {
        SessionAddress.runtimeJid(workspaceJid: workspace.jid, sessionId: id)
    }

    /// Supply oldest first so the assertions also exercise production ordering.
    private func fold(
        ended: Int, active: Int = 0, selected: String? = nil, showHistory: Bool = true
    ) -> [Line] {
        let parent = row("parent")
        let formatter = ISO8601DateFormatter()
        var children: [WorkItemSessionFolding.Child] = []
        for index in (0..<(active + ended)).reversed() {
            let done = index >= active
            let id = done ? "done\(index - active)" : "live\(index)"
            let item = WorkItem(
                id: id, title: id, status: done ? "ended" : "open",
                updatedAt: formatter.string(from: now.addingTimeInterval(-60 * Double(index))),
                workspaceJid: workspace.jid, agentId: id, stage: done ? "ended" : "working",
                origin: "delegated", originAgentId: "parent", seq: index + 1
            )
            children.append(.init(row: row(id), item: item))
        }
        var live = SessionRowLiveInput()
        if active > 0 { live.waitingAnswerKeys = [key("live0")] }
        if let selected { live.selectedKey = key(selected) }
        var expansion = WorkItemFoldExpansion(keys: [parent.id])
        expansion.setExpanded(WorkItemFoldExpansion.endedKey(parent.id), showHistory)
        return live.makeWorkItemFoldEntries(
            parentRowId: parent.id, parentTitle: "项目", children: children, expansion: expansion,
            busyItemIds: [], boundaries: .init(now: now, calendar: calendar), calendar: calendar
        )
    }

    private func children(_ lines: [Line]) -> [WorkItemChildRowViewState] {
        lines.compactMap {
            if case .child(let child) = $0 { return child }
            return nil
        }
    }

    private func checkQueue(_ lines: [Line], total: Int) {
        guard case .endedToggle(let queue)? = lines.last else {
            Issue.record("缺少查看全部后台任务入口")
            return
        }
        #expect(Cap.isOverflowToggle(queue))
        #expect(queue.count == total)
        #expect(queue.parentRowId == Cap.overflowParentRowId(for: row("parent").id))
        #expect(queue.parentRowId != Cap.overflowParentRowId(for: row("other").id))
        #expect(queue.isLastInGroup)
        #expect(lines.dropLast().allSatisfy { !$0.isLastInGroup })
        #expect(Set(lines.map(\.id)).count == lines.count)
    }

    @Test(arguments: [0, 1, 2, 3])
    func smallHistoryIsUnchanged(count: Int) {
        let lines = fold(ended: count, active: 1)
        #expect(Cap.apply(lines) == lines)
        #expect(children(lines).filter(\.isEnded).count == count)
    }

    @Test func allEnded() {
        let lines = Cap.apply(fold(ended: 36))
        #expect(lines.count == 5)
        #expect(children(lines).map(\.sessionId) == ["done0", "done1", "done2"])
        checkQueue(lines, total: 36)
    }

    @Test(arguments: [2, 6])
    func expandedMixedGroup(active: Int) {
        let lines = Cap.apply(fold(ended: 10, active: active))
        let expected = (0..<active).map { "live\($0)" } + ["done0", "done1", "done2"]
        #expect(children(lines).map(\.sessionId) == expected)
        #expect(lines.count == expected.count + 3)
        guard case .endedToggle(let toggle)? = lines.dropFirst(active + 1).first else {
            Issue.record("缺少已结束折叠开关")
            return
        }
        #expect(!Cap.isOverflowToggle(toggle))
        #expect(toggle.isExpanded && toggle.count == 10)
        #expect(toggle.id != lines.last?.id)
        checkQueue(lines, total: active + 10)
    }

    @Test func selectedLastWorkerKeepsItsPlaceBeforeQueue() {
        let lines = Cap.apply(fold(ended: 10, selected: "done9"))
        #expect(children(lines).map(\.sessionId) == ["done0", "done1", "done2", "done9"])
        #expect(children(lines).last?.isSelected == true)
        checkQueue(lines, total: 10)
        let closed = fold(ended: 10, active: 2, selected: "done9", showHistory: false)
        #expect(Cap.apply(closed) == closed)
    }

    @Test func waitingChildLiftsWholeFold() {
        let lines = Cap.apply(fold(ended: 10, active: 2))
        checkQueue(lines, total: 12)
        let group: [SessionFeedRenderedEntry] = [.row(state("parent"))] + lines.map(SessionFeedRenderedEntry.workItem)
        let other = SessionFeedRenderedEntry.row(state("other"))
        let lifted = SessionFeedRenderedSection.liftingWaiting([.init(bucket: .today, entries: group + [other])])
        #expect(lifted.map(\.bucket) == [.needsYou, .today])
        #expect(lifted.first?.entries == group)
        #expect(lifted.last?.entries == [other])
        #expect(SessionFeedListRowStyle.duplicateEntryIDs(in: lifted).isEmpty)
    }

    @Test func leadingDotOnlyForSignals() {
        let id = key("chat")
        let cases: [(SessionRowLiveInput, SessionStatusDot.Kind)] = [
            (.init(), .idle), (.init(streamingKeys: [id]), .running),
            (.init(waitingAnswerKeys: [id]), .waiting), (.init(failedKeys: [id]), .failed),
            (.init(unreadKeys: [id]), .unreadDone), (.init(stoppingKeys: [id]), .running),
            (.init(usageLimitKeys: [id]), .waiting)
        ]
        for (input, expected) in cases {
            let kind = SessionStatusDot.Kind(state: state("chat", live: input))
            #expect(kind == expected)
            #expect(kind.isVisible == (expected != .idle))
        }
    }

    @Test(arguments: [false, true])
    func iconStyles(dark: Bool) {
        let palette = HappyClawPalette(scheme: .orange, isDark: dark, useAnthropicSerif: false)
        let automatic = WorkspaceScopeIconStyle.resolve(.automatic(.multi), jid: workspace.jid, palette: palette)
        #expect(automatic == .badge(
            symbol: "square.stack.3d.up", tint: palette.textSecondary,
            opacity: dark ? 0.14 : 0.08
        ))
        // FLP-533: monochrome workspace icon badges stay neutral across different JIDs (no rainbow hash tints).
        #expect(automatic == WorkspaceScopeIconStyle.resolve(.automatic(.multi), jid: "web:b", palette: palette))
        let homeBadge = WorkspaceScopeIconStyle.resolve(.automatic(.multi), jid: workspace.jid, isHome: true, palette: palette)
        #expect(homeBadge == .badge(symbol: "house.fill", tint: palette.textPrimary.opacity(0.84), opacity: dark ? 0.14 : 0.08))
        #expect(WorkspaceSidebarIcon.glyphColumnWidth == 26)
        for value in ["🚀", "★"] {
            let icon = HCWorkspaceIconResolver.resolve(workspace.withIconEmoji(value), customIcon: nil, showsAgentAvatar: false)
            #expect(WorkspaceScopeIconStyle.resolve(icon, jid: workspace.jid, palette: palette) == .emoji(value))
        }
    }
}
#endif
