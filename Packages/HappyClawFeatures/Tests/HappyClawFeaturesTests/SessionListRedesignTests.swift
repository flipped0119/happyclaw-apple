#if DEBUG
@testable import HappyClawFeatures
import Testing
import HappyClawCore
import HappyClawKit
import SwiftUI

@Suite("Conversation list round-3 redesign: chips, preview, badge")
struct SessionListRedesignTests {
    private func counts(_ pairs: [(SessionStatusFilter?, Int)]) -> SessionStatusCounts {
        var c = SessionStatusCounts()
        for (category, n) in pairs { for _ in 0..<n { c.add(category) } }
        return c
    }

    @Test func chipsHideZeroCounts() {
        let c = counts([(nil, 50), (.running, 1), (.failed, 2)])
        #expect(SessionStatusFilter.visibleChips(counts: c, selected: .all) == [.all, .running, .failed])
    }

    @Test func chipBarHiddenWhenAllIdle() {
        let c = counts([(nil, 12)])
        #expect(SessionStatusFilter.visibleChips(counts: c, selected: .all).isEmpty)
    }

    @Test func selectedChipStaysAtZero() {
        let c = counts([(nil, 3)])
        #expect(SessionStatusFilter.visibleChips(counts: c, selected: .waiting) == [.all, .waiting])
    }

    @Test func previewStripsInlineMarkdown() {
        #expect(SessionPreviewText.plain("**完成** 了 `make check`，见 [PR](https://x.test/1)") == "完成 了 make check，见 PR")
        #expect(SessionPreviewText.plain("_斜体_ 和 *强调* 与 snake_case_name") == "斜体 和 强调 与 snake_case_name")
        #expect(SessionPreviewText.plain("~~旧~~新 ![图](a.png)") == "旧新 图")
    }

    @Test func previewStripsBlockMarkdown() {
        #expect(SessionPreviewText.plain("\n\n## 结论\n正文") == "结论")
        #expect(SessionPreviewText.plain("> - [x] 已部署") == "已部署")
        #expect(SessionPreviewText.plain("12. 第一步") == "第一步")
        #expect(SessionPreviewText.plain("```swift\nlet a = 1\n```") == "let a = 1")
        #expect(SessionPreviewText.plain("| 名称 | 状态 |\n|---|---|") == "名称 · 状态")
        #expect(SessionPreviewText.plain("#话题 不是标题") == "#话题 不是标题")
        #expect(SessionPreviewText.plain("**") == nil)
        #expect(SessionPreviewText.plain(nil) == nil)
    }

    @Test func secondLineCombinesTagAndPreview() {
        #expect(SessionRowSecondLine.plainText(tag: "研发运维群", preview: "已完成") == "研发运维群 · 已完成")
        #expect(SessionRowSecondLine.plainText(tag: "HappyClaw Home Workspace", preview: nil) == "HappyClaw…")
        #expect(SessionRowSecondLine.plainText(tag: nil, preview: "仅预览") == "仅预览")
        #expect(SessionRowSecondLine.plainText(tag: "", preview: "") == "")
    }

    @Test func toolbarBadgeText() {
        #expect(HCToolbarBadge.text(for: 0) == nil)
        #expect(HCToolbarBadge.text(for: 72) == "72")
        #expect(HCToolbarBadge.text(for: 140) == "99+")
    }

    @Test func collapsedWorkspaceFoldsIdleSessions() {
        let ws = WorkspaceGroup(jid: "web:p", name: "项目", folder: "p", isHome: false, isMyHome: false)
        let sessions: [SessionInfo] = (1...4).map { i in
            SessionInfo(id: "s\(i)", name: "会话\(i)", status: i == 2 ? "running" : "idle",
                        createdAt: "2026-12-06T00:00:00Z")
        }
        let rows = HCWorkspaceDirectoryLayout.rows(
            workspaces: [ws], sessionsByWorkspace: [ws.jid: sessions], trimmedQuery: "",
            isLoadingSessions: false, isWorkspaceExpanded: { _ in false },
            visibleSessionLimit: { _ in 6 }, initialSessionsPerWorkspace: 6,
            foldsIdleWhenCollapsed: true
        )
        #expect(rows.map(\.id) == ["ws-header#web:p", "web:p#s2", "ws-idle#web:p"])
        if case .idleFold(_, let count, let unloaded)? = rows.last?.kind { #expect(count == 3); #expect(!unloaded) } else { Issue.record("no fold row") }
        // Every workspace starts with its header, so `groups` never drops leading rows.
        #expect(rows.first.map { if case .workspaceHeader = $0.kind { true } else { false } } == true)
        let groups = HCWorkspaceDirectoryLayout.groups(rows)
        #expect(groups.count == 1)
        #expect(groups.first?.rows.count == 2)
    }

    @Test func collapsedWorkspaceKeepsSelectedSession() {
        let ws = WorkspaceGroup(jid: "web:p", name: "项目", folder: "p", isHome: false, isMyHome: false)
        let sessions: [SessionInfo] = (1...3).map { i in
            SessionInfo(id: "s\(i)", name: "会话\(i)", status: "idle", createdAt: "2026-12-06T00:00:00Z")
        }
        let rows = HCWorkspaceDirectoryLayout.rows(
            workspaces: [ws], sessionsByWorkspace: [ws.jid: sessions], trimmedQuery: "",
            isLoadingSessions: false, isWorkspaceExpanded: { _ in false },
            visibleSessionLimit: { _ in 6 }, initialSessionsPerWorkspace: 6,
            unloadedSessionCount: { _ in 4 },
            foldsIdleWhenCollapsed: true,
            keepsVisibleWhenFolded: { _, s in s.id == "s3" }
        )
        #expect(rows.map(\.id) == ["ws-header#web:p", "web:p#s3", "ws-idle#web:p"])
        if case .idleFold(_, let count, let unloaded)? = rows.last?.kind {
            #expect(count == 6)
            #expect(unloaded)
        } else { Issue.record("no fold row") }
    }

    @Test func foldUsesLiveRunStateForHeaderAndRows() {
        let ws = WorkspaceGroup(jid: "web:p", name: "项目", folder: "p", isHome: false, isMyHome: false)
        let sessions: [SessionInfo] = (1...3).map { i in
            SessionInfo(id: "s\(i)", name: "会话\(i)", status: "idle", createdAt: "2026-12-06T00:00:00Z")
        }
        let rows = HCWorkspaceDirectoryLayout.rows(
            workspaces: [ws], sessionsByWorkspace: [ws.jid: sessions], trimmedQuery: "",
            isLoadingSessions: false, isWorkspaceExpanded: { _ in false },
            visibleSessionLimit: { _ in 6 }, initialSessionsPerWorkspace: 6,
            foldsIdleWhenCollapsed: true,
            isRunning: { _, s in s.id == "s2" }
        )
        #expect(rows.map(\.id) == ["ws-header#web:p", "web:p#s2", "ws-idle#web:p"])
        if case .workspaceHeader(_, _, _, let hasRunning, _, _)? = rows.first?.kind {
            #expect(hasRunning)
        } else { Issue.record("no header row") }
    }

    @Test func cardWidthIsCapped() {
        #expect(SessionCardMetrics.extraSideMargin(forListWidth: 390) == 0)
        #expect(SessionCardMetrics.sideMargin(forListWidth: 390) == SessionCardMetrics.outerInset)
        let wide: CGFloat = 1200
        let margin = SessionCardMetrics.extraSideMargin(forListWidth: wide)
        #expect(wide - 2 * (margin + SessionCardMetrics.outerInset) <= SessionCardMetrics.maxCardWidth)
    }

    @Test func filterChipDotColours() {
        #expect(SessionStatusFilterBar.dotStatus(.all) == nil)
        #expect(SessionStatusFilterBar.dotStatus(.running)?.rawValue == "running")
        #expect(SessionStatusFilterBar.dotStatus(.unreadDone)?.rawValue == "done")
    }

    @Test func searchPromptNamesSearchableFields() {
        #expect(SessionsListContentView.searchPrompt.contains("工作区"))
        #expect(SessionsListContentView.searchPrompt.contains("最近消息"))
    }
}
#endif
