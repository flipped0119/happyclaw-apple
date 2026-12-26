import Foundation
@testable import HappyClawCore
import HappyClawKit
import Testing

@Suite("HCPlainMarkdownFormatter & Inbox/WorkItem preview cleaning")
struct PlainMarkdownFormatterTests {
    @Test("Strips bold, italic, strikethrough, inline code, fences, links, headings, quotes, lists, and tables")
    func stripsMarkdownSyntaxPreservingCodeAndLiteralTokens() {
        #expect(HCPlainMarkdownFormatter.plainText("## Summary\nCheck **release** notes") == "Summary Check release notes")
        #expect(HCPlainMarkdownFormatter.plainText("> Quote ~~drop~~ *em* _too_\n- [x] Done\n1. Next") == "Quote drop em too Done Next")
        #expect(HCPlainMarkdownFormatter.plainText("Run `a_b_c` and `**kw`") == "Run a_b_c and **kw")
        #expect(HCPlainMarkdownFormatter.plainText("```swift\nlet x = 1\n```") == "let x = 1")
        #expect(
            HCPlainMarkdownFormatter.plainText("foo__bar__baz ~/my__dir/a~~b __init__.py ~14~16 ms")
                == "foo__bar__baz ~/my__dir/a~~b __init__.py ~14~16 ms"
        )
        #expect(
            HCPlainMarkdownFormatter.plainText("See [PR](https://example.com/1) and <https://example.com>")
                == "See PR and https://example.com"
        )
        #expect(
            HCPlainMarkdownFormatter.plainText("| a | b |\n| - | - |\n| 1 | 2 |\n\n---\nEnd")
                == "a · b 1 · 2 End"
        )
        #expect(HCPlainMarkdownFormatter.plainText("普通中文问句，是否继续发布？") == "普通中文问句，是否继续发布？")
    }

    @Test("Handles wrapped paths/filenames, code generics, stray backticks, fenced code, and quoted rules cleanly")
    func edgeCasesWrappedPathsGenericsStrayTicksAndQuotedRules() {
        // Emphasis/strikethrough wrapping paths and dotted filenames must unwrap symmetrically.
        #expect(HCPlainMarkdownFormatter.plainText("Edit __README.md__") == "Edit README.md")
        #expect(HCPlainMarkdownFormatter.plainText("Edit _README.md_") == "Edit README.md")
        #expect(HCPlainMarkdownFormatter.plainText("Remove ~~old/path~~") == "Remove old/path")
        #expect(HCPlainMarkdownFormatter.plainText("Edit __src/app.swift__") == "Edit src/app.swift")

        // Swift/TS generics stay intact while genuine HTML tags are stripped and <br/> becomes a space.
        #expect(
            HCPlainMarkdownFormatter.plainText("Refactor Result<String, Error> and Array<WorkItem>?")
                == "Refactor Result<String, Error> and Array<WorkItem>?"
        )
        #expect(HCPlainMarkdownFormatter.plainText("Line <b>bold</b><br/>next") == "Line bold next")

        // Non-heading trailing `#` stays intact; headings inside list items unwrap cleanly.
        #expect(HCPlainMarkdownFormatter.plainText("Choose an issue #") == "Choose an issue #")
        #expect(HCPlainMarkdownFormatter.plainText("Priority ###") == "Priority ###")
        #expect(HCPlainMarkdownFormatter.plainText("- ## Release summary ##") == "Release summary")

        // Backslash-escaped Markdown punctuation stays literal instead of stripping or leaking `\`.
        #expect(HCPlainMarkdownFormatter.plainText(#"Use \`foo\` and \*literal\* and \*\*bold\*\*"#) == "Use `foo` and *literal* and **bold**")

        // Autolink containing backslash-escaped characters never leaks sentinels; code-span autolink stays intact.
        #expect(HCPlainMarkdownFormatter.plainText(#"<https://example.com/a\_b>"#) == #"https://example.com/a\_b"#)
        #expect(HCPlainMarkdownFormatter.plainText("`<https://example.com>`") == "<https://example.com>")

        // Table rows respect inline code-span pipes and escaped pipes without splitting cells mid-token.
        #expect(
            HCPlainMarkdownFormatter.plainText("| Expr | Out |\n| --- | --- |\n| `a | b` | c\\|d |")
                == "Expr · Out a | b · c|d"
        )
        #expect(HCPlainMarkdownFormatter.plainText("| a | b\\|") == "a · b|")

        // Nested emphasis unwraps both orders cleanly.
        #expect(HCPlainMarkdownFormatter.plainText("_*nested*_ and *_both_*") == "nested and both")

        // Terminal/Nerd Font PUA characters (U+E000/U+E001) never collide with internal sentinels.
        #expect(HCPlainMarkdownFormatter.plainText("Run `cmd` \u{E000}0\u{E001}") == "Run cmd \u{E000}0\u{E001}")

        // Stray single backtick does not disable formatting on the rest of the line.
        #expect(
            HCPlainMarkdownFormatter.plainText("Don`t forget **release** [notes](https://example.com)")
                == "Dont forget release notes"
        )

        // Fenced code blocks keep `# comment` and `- flag` intact.
        #expect(
            HCPlainMarkdownFormatter.plainText("```bash\n# keep comment\n- flag\n```")
                == "# keep comment - flag"
        )

        // Quoted horizontal rules and table delimiters are dropped cleanly.
        #expect(HCPlainMarkdownFormatter.plainText("> ---\n> | a | b |\n> | --- | --- |\n> | 1 | 2 |") == "a · b 1 · 2")

        // ParsedTextCaches.removeAll() clears displayMemo so sign-out/account-switch leaves zero residue.
        _ = HCPlainMarkdownFormatter.displayText("**Secret** prompt \(UUID().uuidString)")
        #expect(HCPlainMarkdownFormatter.displayMemo.count > 0)
        ParsedTextCaches.removeAll()
        #expect(HCPlainMarkdownFormatter.displayMemo.count == 0)
    }

    @Test("PendingInbox.build falls back when attention, approval title, or failure is whitespace-only")
    func pendingInboxFallsBackOnWhitespaceOnlyAttentionOrFailure() {
        let work = WorkItem(
            id: "w-blank-att",
            title: "**请确认发布分支**",
            status: "open",
            workspaceName: "主工作区",
            workspaceJid: "web:w",
            agentId: "s1",
            stage: "answer",
            attention: "   \n  "
        )
        let blankApproval = WorkItem(
            id: "w-blank-app",
            title: "   ",
            status: "open",
            workspaceName: "主工作区",
            workspaceJid: "web:w",
            stage: "approval"
        )
        let automation = AutomationItem(id: "auto-blank", name: "巡检")
        var run = AutomationRunRecord(id: "r-blank", status: "failed", summary: "详见 `deploy.log`")
        run.failure = "   "

        let items = PendingInbox.build(
            workspaces: [WorkspaceGroup(jid: "web:w", name: "主工作区", folder: "w")],
            sessions: [:],
            reducers: [:],
            runnerStates: [:],
            workItems: [work, blankApproval],
            automations: [automation],
            runs: ["auto-blank": [run]],
            settledQuestions: ["web:w#agent:s2": "   "]
        )

        #expect(items.first { $0.id == "work-question-w-blank-att" }?.title == "请确认发布分支")
        #expect(items.first { $0.id == "approval-w-blank-app" }?.title == "待批准工作项")
        #expect(items.first { $0.id == "failure-auto-blank-r-blank" }?.subtitle == "详见 deploy.log")
        #expect(items.first { $0.id == "question-web:w#agent:s2" }?.title == "智能体等待你回答")
    }

    @Test("Marks-only Markdown returns empty from plainText and falls back to trimmed original in displayText")
    func marksOnlyFallsBackToTrimmedOriginal() {
        #expect(HCPlainMarkdownFormatter.plainText("---") == "")
        #expect(HCPlainMarkdownFormatter.plainText("***") == "")
        #expect(HCPlainMarkdownFormatter.plainText("**") == "")
        #expect(HCPlainMarkdownFormatter.displayText("  ---  ") == "---")
        #expect(HCPlainMarkdownFormatter.displayText("***") == "***")
        #expect(HCPlainMarkdownFormatter.displayText("**") == "**")
        #expect(HCPlainMarkdownFormatter.displayText("   \n  ") == "")
        #expect(HCPlainMarkdownFormatter.displayText(nil as String?) == nil)
        #expect(HCPlainMarkdownFormatter.displayText("   " as String?) == nil)
    }

    @Test("PendingInbox.build cleans Markdown in AskUserQuestion, WorkItem, and failure previews")
    func pendingInboxCleansMarkdownPreviews() {
        let key1 = "web:w#agent:s1"
        let key2 = "web:w#agent:s2"
        var reducer = StreamTurnReducer()
        reducer.start()
        reducer.apply(StreamEventPayload(
            eventType: "tool_use_start",
            toolUseId: "ask-1",
            toolName: "AskUserQuestion",
            questions: [StepQuestion(question: "**发布 2.4 版本？**\n\n已更新 `CHANGELOG.md`，见 [说明](https://example.com/doc)", options: ["发布"])]
        ))

        let work = WorkItem(
            id: "w-1",
            title: "## 审批 **部署**",
            status: "open",
            workspaceName: "主工作区",
            workspaceJid: "web:w",
            agentId: "s3",
            stage: "answer",
            attention: "> 请确认是否执行 `deploy.sh`？"
        )
        let approval = WorkItem(
            id: "w-2",
            title: "批准 **数据库迁移** (`v12`)",
            status: "open",
            workspaceName: "主工作区",
            workspaceJid: "web:w",
            stage: "approval"
        )
        let automation = AutomationItem(id: "auto-1", name: "夜间巡检")
        var failedRun = AutomationRunRecord(id: "r-1", status: "failed", summary: "fallback")
        failedRun.failure = "**超时**：`curl` 失败"

        let items = PendingInbox.build(
            workspaces: [WorkspaceGroup(jid: "web:w", name: "主工作区", folder: "w")],
            sessions: ["web:w": [
                SessionInfo(id: "s1", name: "发布", status: "running", createdAt: ""),
                SessionInfo(id: "s2", name: "回滚", status: "idle", createdAt: ""),
            ]],
            reducers: [key1: reducer],
            runnerStates: [key1: "running"],
            workItems: [work, approval],
            automations: [automation],
            runs: ["auto-1": [failedRun]],
            settledQuestions: [key2: "  ---  "]
        )

        let streamingQ = items.first { $0.id == "question-\(key1)" }
        #expect(streamingQ?.title == "发布 2.4 版本？ 已更新 CHANGELOG.md，见 说明")

        // Marks-only settled question falls back to trimmed raw text instead of going blank.
        let marksOnlyQ = items.first { $0.id == "question-\(key2)" }
        #expect(marksOnlyQ?.title == "---")

        let workQ = items.first { $0.id == "work-question-w-1" }
        #expect(workQ?.title == "请确认是否执行 deploy.sh？")

        let approvalItem = items.first { $0.id == "approval-w-2" }
        #expect(approvalItem?.title == "批准 数据库迁移 (v12)")

        let failureItem = items.first { $0.id == "failure-auto-1-r-1" }
        #expect(failureItem?.subtitle == "超时：curl 失败")
    }

    @Test("WorkItemPolicy.presentation cleans Markdown in attention and summary previewText")
    func workItemPresentationCleansMarkdownSummaryAndAttention() {
        let withMarkdownSummary = WorkItem(
            id: "wi-1",
            title: "构建发布",
            status: "open",
            summary: "## 结果\n- [x] 已通过 `swift test`\n- 查看 [构建日志](https://example.com/log)",
            stage: "working"
        )
        #expect(
            WorkItemPolicy.presentation(for: withMarkdownSummary).previewText
                == "结果 已通过 swift test 查看 构建日志"
        )

        let withMarkdownAttention = WorkItem(
            id: "wi-2",
            title: "确认发布",
            status: "open",
            summary: "旧摘要",
            stage: "answer",
            attention: "**需要确认**：是否合并 *PR #42*？"
        )
        #expect(WorkItemPolicy.presentation(for: withMarkdownAttention).previewText == "需要确认：是否合并 PR #42？")

        let marksOnlyAttention = WorkItem(
            id: "wi-3",
            title: "符号回退",
            status: "open",
            stage: "answer",
            attention: "---"
        )
        #expect(WorkItemPolicy.presentation(for: marksOnlyAttention).previewText == "---")
    }
}
