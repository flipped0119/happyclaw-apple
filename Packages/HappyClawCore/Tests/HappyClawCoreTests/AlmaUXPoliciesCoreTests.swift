import Foundation
import HappyClawKit
import Testing
@testable import HappyClawCore

@Suite("Alma UX Core Policies (Streaming Links, Draft Recovery, Approval Banner)")
struct AlmaUXPoliciesCoreTests {
    // MARK: - Streaming Unclosed Links (Alma 2096c1d2)

    @Test("Streaming tail repair holds back unfinished Markdown links and autolinks as plain text")
    func streamingUnclosedLinksHeldBack() {
        // Half-typed URL after `](`
        #expect(MarkdownStreamingTailRepair.repair("点击 [标题](https://exam") == "点击 标题")
        #expect(MarkdownStreamingTailRepair.repair("参见 [Swift](https://en.wikipedia.org/wiki/Swift_(prog") == "参见 Swift")
        #expect(MarkdownStreamingTailRepair.repair(#"参考 [文档](https://example.com "未完标"#) == "参考 文档")

        // Unclosed opening bracket `[未完` and trailing `[标题]` waiting for `(url)`
        #expect(MarkdownStreamingTailRepair.repair("请看 [未完") == "请看 未完")
        #expect(MarkdownStreamingTailRepair.repair("请看 [标题]") == "请看 标题")
        #expect(MarkdownStreamingTailRepair.repair("[未完") == "未完")
        #expect(MarkdownStreamingTailRepair.repair("前缀 [") == "前缀 ")

        // Bold/strikethrough wrapping an unfinished link balances cleanly
        #expect(MarkdownStreamingTailRepair.repair("这是 **[标题](https://exam") == "这是 **标题**")
        #expect(MarkdownStreamingTailRepair.repair("这是 **[未完") == "这是 **未完**")

        // Unclosed angle-bracket autolink held back until `>` arrives
        #expect(MarkdownStreamingTailRepair.repair("链接 <https://exam") == "链接 ")
        #expect(MarkdownStreamingTailRepair.repair("链接 <http") == "链接 ")
        #expect(MarkdownStreamingTailRepair.repair("链接 <https://example.com>") == "链接 <https://example.com>")
    }

    @Test("Streaming tail repair preserves closed links, escapes, inline code, task checkboxes, and indexing")
    func streamingUnclosedLinksPreservesNonLinkSyntax() {
        // Complete Markdown links (including balanced nested parentheses, apostrophes in URLs,
        // angle-bracket destinations, and closed titles) stay completely intact
        #expect(
            MarkdownStreamingTailRepair.repair("参见 [Swift](https://en.wikipedia.org/wiki/Swift_(programming_language)) 详情")
            == "参见 [Swift](https://en.wikipedia.org/wiki/Swift_(programming_language)) 详情"
        )
        #expect(
            MarkdownStreamingTailRepair.repair("Read [O'Reilly](https://en.wikipedia.org/wiki/O'Reilly_Media) for Swift details")
            == "Read [O'Reilly](https://en.wikipedia.org/wiki/O'Reilly_Media) for Swift details"
        )
        #expect(
            MarkdownStreamingTailRepair.repair("![chart](docs/user's_report.png) shows the trend")
            == "![chart](docs/user's_report.png) shows the trend"
        )
        #expect(
            MarkdownStreamingTailRepair.repair("看 [文档](<docs/my (file).md>) 后续内容")
            == "看 [文档](<docs/my (file).md>) 后续内容"
        )
        #expect(
            MarkdownStreamingTailRepair.repair(#"参考 [文档](https://example.com "标题") 后续"#)
            == #"参考 [文档](https://example.com "标题") 后续"#
        )
        #expect(
            MarkdownStreamingTailRepair.repair("参考 [文档](https://example.com '未完单引")
            == "参考 文档"
        )
        #expect(
            MarkdownStreamingTailRepair.repair("先看 [A](https://a.com) 再看 [B](https://b")
            == "先看 [A](https://a.com) 再看 B"
        )

        // Escaped brackets and inline code are never stripped
        #expect(MarkdownStreamingTailRepair.repair(#"转义 \[未完"#) == #"转义 \[未完"#)
        #expect(MarkdownStreamingTailRepair.repair("代码 `[未完` 保留") == "代码 `[未完` 保留")
        #expect(MarkdownStreamingTailRepair.repair("代码 `[标题](https://exam` 保留") == "代码 `[标题](https://exam` 保留")

        // Task list checkboxes, identifier array indexing, and generics stay intact while trailing links still repair
        #expect(MarkdownStreamingTailRepair.repair("- [ ") == "- [ ")
        #expect(MarkdownStreamingTailRepair.repair("- [x]") == "- [x]")
        #expect(MarkdownStreamingTailRepair.repair("检查 arr[0") == "检查 arr[0")
        #expect(MarkdownStreamingTailRepair.repair("读取 dict[key]") == "读取 dict[key]")
        #expect(MarkdownStreamingTailRepair.repair("类型 List<H") == "类型 List<H")
        #expect(MarkdownStreamingTailRepair.repair("比较 x<h") == "比较 x<h")
        #expect(MarkdownStreamingTailRepair.repair("检查 arr[0 <https://exam") == "检查 arr[0 ")
        #expect(MarkdownStreamingTailRepair.repair("参考 [see [1]](https://exam") == "参考 see [1]")

        // Settled rendering does not invoke tail repair; MarkdownReader parses closed links normally
        let settled = "查看 [标题](https://example.com) 完整链接"
        #expect(MarkdownReader.parse(settled, cacheResult: false) == [.paragraph(id: 0, text: settled)])
    }

    // MARK: - Composer Draft Recovery Policy (Alma 5b210d40 / PM-560)

    @Test("Prepending recovered text places failed message before new draft and stays idempotent")
    func draftRecoveryPrependAndIdempotency() {
        // Empty target draft receives recovered text verbatim
        #expect(HCComposerDraftRecoveryPolicy.prependRecoveredText("第一条失败消息", toExistingDraft: "") == "第一条失败消息")
        #expect(HCComposerDraftRecoveryPolicy.prependRecoveredText("第一条失败消息", toExistingDraft: "   \n") == "第一条失败消息")

        // Existing new draft stays after the prepended failed message
        let merged = HCComposerDraftRecoveryPolicy.prependRecoveredText("第一条失败消息", toExistingDraft: "第二条新草稿")
        #expect(merged == "第一条失败消息\n\n第二条新草稿")

        // Repeated recovery of the same failed message is idempotent (no double stacking)
        #expect(HCComposerDraftRecoveryPolicy.prependRecoveredText("第一条失败消息", toExistingDraft: merged) == merged)
        #expect(HCComposerDraftRecoveryPolicy.prependRecoveredText("第一条失败消息", toExistingDraft: "第一条失败消息") == "第一条失败消息")
        #expect(HCComposerDraftRecoveryPolicy.prependRecoveredText("第一条失败消息", toExistingDraft: "第一条失败消息\n单换行新草稿") == "第一条失败消息\n单换行新草稿")

        // Empty recovered text leaves existing draft untouched
        #expect(HCComposerDraftRecoveryPolicy.prependRecoveredText("  ", toExistingDraft: "新草稿") == "新草稿")
    }

    @Test("Draft recovery merges quotes and attachments without dropping metadata")
    func draftRecoveryMetadataMerge() {
        let q1 = ChatMessage(
            id: "q1", chatJid: "web:w#agent:s1", sender: "a", senderName: "AI",
            content: "旧引用内容", timestamp: "2026-12-26T00:00:00Z", isFromMe: true
        )
        let q2 = ChatMessage(
            id: "q2", chatJid: "web:w#agent:s1", sender: "u", senderName: "我",
            content: "新引用内容", timestamp: "2026-12-26T00:01:00Z", isFromMe: false
        )

        // Empty existing quote restores recovered quote directly
        let restored = HCComposerDraftRecoveryPolicy.mergeQuote(recovered: q1, existing: nil)
        #expect(restored.activeQuote?.id == "q1")
        #expect(restored.inlineRecoveredQuote == nil)

        // Conflicting new quote preserves both: keeps new active quote and folds old quote inline
        let conflict = HCComposerDraftRecoveryPolicy.mergeQuote(recovered: q1, existing: q2)
        #expect(conflict.activeQuote?.id == "q2")
        #expect(conflict.inlineRecoveredQuote?.id == "q1")
        let folded = HCComposerDraftRecoveryPolicy.recoverableText(
            draftText: "继续排查",
            content: "ignored",
            inlineQuote: conflict.inlineRecoveredQuote
        )
        #expect(folded == "> **助手**：旧引用内容\n\n继续排查")
        // Folding again is idempotent
        #expect(HCComposerDraftRecoveryPolicy.formatQuotedText(folded, quote: q1) == folded)

        // Attachment merge preserves existing order, appends missing recovered items, and deduplicates
        let mergedAtts = HCComposerDraftRecoveryPolicy.mergeAttachments(
            existing: ["new-1", "shared"],
            recovered: ["shared", "old-1", "old-2"],
            id: { $0 },
            maxCount: 10
        )
        #expect(mergedAtts == ["new-1", "shared", "old-1", "old-2"])
    }

    // MARK: - Work Item Approval Banner Policy & Route (Alma 6d726b29)

    @Test("Approval banner prioritizes current session items over workspace items and ignores non-approval/ended items")
    func approvalBannerSelectionAndPriority() {
        let otherWorkspace = WorkItem(
            id: "wi-other-ws", title: "其他工作区审批", status: "open",
            updatedAt: "2026-12-26T10:05:00Z", workspaceJid: "web:other", agentId: "s1", stage: "approval"
        )
        let workspaceApproval = WorkItem(
            id: "wi-ws", title: "工作区委派审批", status: "open",
            updatedAt: "2026-12-26T10:04:00Z", workspaceJid: "web:main", agentId: "worker-2", stage: "approval", origin: "delegated"
        )
        let sessionApprovalOlder = WorkItem(
            id: "wi-sess-old", title: "本会话较早审批", status: "open",
            updatedAt: "2026-12-26T10:01:00Z", workspaceJid: "web:main", agentId: "s1", stage: "approval"
        )
        let sessionOriginApprovalNewer = WorkItem(
            id: "wi-sess-origin", title: "本会话发起的审批", status: "open",
            updatedAt: "2026-12-26T10:02:00Z", workspaceJid: "web:main", agentId: "worker-1", stage: "approval", origin: "delegated", originAgentId: "s1"
        )
        let endedApproval = WorkItem(
            id: "wi-ended", title: "已结束", status: "ended",
            updatedAt: "2026-12-26T10:06:00Z", workspaceJid: "web:main", agentId: "s1", stage: "approval"
        )
        let workingItem = WorkItem(
            id: "wi-working", title: "运行中", status: "open",
            updatedAt: "2026-12-26T10:06:00Z", workspaceJid: "web:main", agentId: "s1", stage: "working"
        )
        let staleCopy = WorkItem(
            id: "wi-ws", title: "旧标题", status: "open",
            updatedAt: "2026-12-26T10:00:00Z", workspaceJid: "web:main", agentId: "worker-2", stage: "approval"
        )

        let candidates = WorkItemApprovalBannerPolicy.candidates(
            needsMeItems: [otherWorkspace, workspaceApproval, sessionApprovalOlder, endedApproval, workingItem],
            workspaceItems: [staleCopy, sessionOriginApprovalNewer],
            activeWorkspaceJid: "web:main",
            activeSessionId: "s1"
        )

        #expect(candidates.map(\.item.id) == ["wi-sess-origin", "wi-sess-old", "wi-ws"])
        #expect(candidates.map(\.scope) == [.currentSession, .currentSession, .currentWorkspace])
        #expect(candidates.last?.item.title == "工作区委派审批")
        #expect(WorkItemApprovalBannerPolicy.originLabel(for: sessionOriginApprovalNewer, scope: .currentSession) == "当前会话")
        #expect(WorkItemApprovalBannerPolicy.originLabel(for: workspaceApproval, scope: .currentWorkspace) == "委派任务")
    }

    @Test("System route parses and round-trips work-item deep links")
    func workItemSystemRouteRoundTrip() throws {
        let route = HCSystemRoute.workItem(id: "wi-approval-42")
        let url = route.url
        #expect(url.absoluteString == "happyclaw://work-item?id=wi-approval-42")
        #expect(HCSystemRoute.parse(url) == route)
        #expect(HCSystemRoute.parse(try #require(URL(string: "happyclaw://workitem?id=wi-99"))) == .workItem(id: "wi-99"))
        #expect(HCSystemRoute.parse(try #require(URL(string: "happyclaw://work-item?id="))) == nil)
    }
}
