import Foundation
import HappyClawKit
import Testing
@testable import HappyClawCore

struct HCWorkItemReportCardPolicyTests {
    private typealias Policy = HCWorkItemReportCardPolicy

    @Test func characterLimits() {
        let limit = String(repeating: "字", count: 600)
        for text in ["", "## Done\n\n**ok**  ", limit] {
            #expect(!Policy.shouldFold(content: text))
            #expect(Policy.foldedPreview(for: text) == text)
        }
        #expect(Policy.shouldFold(content: limit + "字"))
        #expect(Policy.foldedPreview(for: limit + "字") == limit)
    }

    @Test(arguments: ["\n", "\r\n", "\r"])
    func lineLimits(_ separator: String) {
        let ten = (1...10).map { String($0) }.joined(separator: separator)
        #expect(!Policy.shouldFold(content: ten))
        #expect(Policy.shouldFold(content: ten + separator))
        let eleven = ten + "  " + separator + "11"
        #expect(Policy.shouldFold(content: eleven))
        #expect(Policy.foldedPreview(for: eleven) == ten)
        let parsed = Policy.parse("<work_report/>" + separator + separator + eleven)
        #expect(parsed.body == eleven)
        #expect(parsed.isFoldable)
        #expect(parsed.foldedPreview == ten)
    }

    @Test func extractsHeaderBeforeApplyingLimits() {
        let tag = "<work_report item=\"#28\" id=\"uuid-1\" title=\"修复测试 &amp; 验收\" state=\"ready\"/>"
        let body = "    " + String(repeating: "测", count: 596)
        let report = Policy.parse(" \t\r\n" + tag + " \t\r\n\n" + body)
        #expect(report.metadata == Policy.Metadata(itemLabel: "#28", title: "修复测试 & 验收", state: .ready))
        #expect(report.body == body)
        #expect(!report.isFoldable)
        #expect(report.foldedPreview == body)
    }

    @Test func quotedDelimitersAndEntities() {
        let tag = "<work_report item = ' #7 ' title='  A /> B &lt;&quot;X&quot;&gt; &apos; &amp;lt;  ' state='Blocked'>"
        let report = Policy.parse(tag + "\n# Results")
        #expect(report.metadata?.itemLabel == "#7")
        #expect(report.metadata?.title == "A /> B <\"X\"> ' &lt;")
        #expect(report.metadata?.state == .blocked)
        #expect(report.body == "# Results")
        #expect(Policy.parse("<work_report state='FAILED'/>").metadata?.state == .failed)
        #expect(Policy.parse("<work_report state='other' item=' ' title=' '/>").metadata == Policy.Metadata())
        #expect(Policy.ReportState.allCases.map(\.badgeText) == ["已完成", "阻塞", "失败"])
    }

    @Test func preservesNonHeadersAndMalformedInput() {
        for text in [
            "  # Title\n\n  Markdown  \n", "intro\n<work_report item='#1'/>\nbody",
            "<work_reporting item='#1'/>", "<work_report", "<work_report item=\"#1\"",
            "<work_report title='unterminated />\nbody", "<work_report item=noQuotes/>",
            "<work_report item='x'state='ready'/>", "<work_report / >",
            "<work_report item='1' item='2'/>", "\t<work_report/> garbage\nbody"
        ] {
            let result = Policy.extractMetadataAndBody(from: text)
            #expect(result.metadata == nil)
            #expect(result.body == text)
        }
    }

    @Test func graphemesAndWordBoundary() {
        let prefix = String(repeating: "界", count: 599)
        let emoji = "👩🏽‍💻"
        #expect(Policy.foldedPreview(for: prefix + emoji + "尾") == prefix + emoji)
        let word = String(repeating: "a", count: 590)
        #expect(Policy.foldedPreview(for: word + "  incompleteWord") == word)
    }

    @Test(arguments: ["```", "~~~~"])
    func closesOnlyOpenFences(_ marker: String) {
        let opening = "   " + marker + "swift\n"
        let lines = String(repeating: "let x = 1\n", count: 12)
        let preview = Policy.foldedPreview(for: opening + lines)
        #expect(preview == opening + String(repeating: "let x = 1\n", count: 9) + marker)
        let closed = opening + "code\n" + marker + marker + "\n" + lines
        #expect(Policy.foldedPreview(for: closed).hasSuffix("let x = 1"))
        #expect(!Policy.foldedPreview(for: " " + opening + lines).hasSuffix(marker))
    }

    @Test func shorterAndMismatchedFencesDoNotClose() {
        let text = "````\n```\n~~~\n" + String(repeating: "界", count: 700)
        #expect(Policy.foldedPreview(for: text).hasSuffix("\n````"))
    }

    @Test func quoteAuthorAndFormattingDistinguishReportsFromUserAndAssistant() {
        let report = ChatMessage(
            id: "r1", chatJid: "web:w#agent:s", sender: "worker", senderName: "代码研发",
            content: "<work_report item=\"#40\" state=\"ready\"/>\n验证全部通过",
            timestamp: "2026-12-28T00:00:00Z", isFromMe: false, sourceKind: "work_item_input"
        )
        #expect(Policy.quoteAuthorLabel(for: report) == "代码研发")
        #expect(Policy.quoteBannerTitle(for: report) == "引用代码研发回报")
        #expect(Policy.formatQuotedMessage(report, replyText: "收到") == "> **代码研发**：验证全部通过\n\n收到")

        let unnamedReport = ChatMessage(
            id: "r2", chatJid: "web:w#agent:s", sender: "worker", senderName: "  ",
            content: "<work_report state=\"blocked\"/>\n需要确认",
            timestamp: "2026-12-28T00:00:00Z", isFromMe: false, sourceKind: "work_item_input"
        )
        #expect(Policy.quoteAuthorLabel(for: unnamedReport) == "后台任务")
        #expect(Policy.quoteBannerTitle(for: unnamedReport) == "引用后台任务回报")
        #expect(Policy.formatQuotedMessage(unnamedReport, replyText: "") == "> **后台任务**：需要确认")

        let assistant = ChatMessage(
            id: "a1", chatJid: "web:w#agent:s", sender: "bot", senderName: "HappyClaw",
            content: "好的", timestamp: "2026-12-28T00:00:00Z", isFromMe: true
        )
        #expect(Policy.formatQuotedMessage(assistant, replyText: "谢谢") == "> **助手**：好的\n\n谢谢")
        #expect(Policy.quoteBannerTitle(for: assistant) == "引用助手回复")

        let user = ChatMessage(
            id: "u1", chatJid: "web:w#agent:s", sender: "u", senderName: "Me",
            content: "请检查", timestamp: "2026-12-28T00:00:00Z", isFromMe: false
        )
        #expect(Policy.formatQuotedMessage(user, replyText: "补充") == "> **我**：请检查\n\n补充")
        #expect(Policy.quoteBannerTitle(for: user) == "引用我的消息")
    }
}
