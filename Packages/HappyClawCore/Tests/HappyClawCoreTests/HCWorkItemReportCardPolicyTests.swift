import Foundation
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
}
