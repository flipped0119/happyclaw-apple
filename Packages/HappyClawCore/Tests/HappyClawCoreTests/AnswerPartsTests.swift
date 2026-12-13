import Foundation
import Testing
@testable import HappyClawCore

@Suite("HCAnswerParts")
struct AnswerPartsTests {
    private func paragraph(_ n: Int) -> String {
        "第 \(n) 段：长回复里的普通段落，包含中文与 English words，用来撑大消息体积。" + String(repeating: "内容", count: 60)
    }

    @Test("Short answers stay one row")
    func shortStaysWhole() {
        #expect(HCAnswerParts.split("# 标题\n\n一段话。\n\n另一段。").isEmpty)
    }

    @Test("A long answer is cut between top-level blocks and loses no text")
    func longAnswerSplitsLosslessly() {
        let blocks = (0..<60).map { $0 % 10 == 0 ? "## 小节 \($0)" : paragraph($0) }
        let text = blocks.joined(separator: "\n\n")
        let parts = HCAnswerParts.split(text)
        #expect(parts.count > 2)
        #expect(parts.joined(separator: "\n\n") == text)
        #expect(parts.allSatisfy { $0.utf8.count < HCAnswerParts.targetBytes * 2 })
    }

    /// 3,000 bytes of Chinese are 1,000 characters, more than a phone screen: build 229's list
    /// measured five or six such parts to fill the screen it opened on.
    @Test("A Chinese answer is cut into parts of about a screen")
    func chinesePartsStayAboutAScreen() {
        let text = (0..<12).map { paragraph($0) }.joined(separator: "\n\n")
        #expect(text.utf8.count > HCAnswerParts.minimumBytes)
        #expect(text.count < 6_000 / 3 * 2) // under the old 6,000-byte floor: one tall row before
        let parts = HCAnswerParts.split(text)
        #expect(parts.count >= 3)
        #expect(parts.joined(separator: "\n\n") == text)
        #expect(parts.allSatisfy { $0.count <= 900 })
    }

    @Test("Code fences, lists and blank lines inside a fence are never cut")
    func neverCutsInsideBlocks() {
        let code = "```swift\n" + (0..<400).map { "let v\($0) = \($0)\n" + ($0 % 50 == 0 ? "\n" : "") }.joined() + "```"
        let list = (0..<40).map { "- 列表项 \($0) " + String(repeating: "长", count: 40) }.joined(separator: "\n\n")
        let text = [paragraph(1), code, paragraph(2), list, paragraph(3)].joined(separator: "\n\n")
        let parts = HCAnswerParts.split(text)
        #expect(parts.joined(separator: "\n\n") == text)
        for part in parts {
            let fences = part.components(separatedBy: "\n").filter { $0.hasPrefix("```") }.count
            #expect(fences.isMultiple(of: 2))
        }
        // The loose list is one block: no part starts in its middle.
        #expect(!parts.dropFirst().contains { $0.hasPrefix("- 列表项") && !$0.hasPrefix("- 列表项 0 ") })
    }

    @Test("Link definitions go with every part")
    func definitionsAreRepeated() {
        let body = (0..<60).map(paragraph).joined(separator: "\n\n")
        let text = body + "\n\n[ref]: https://example.com"
        let parts = HCAnswerParts.split(text)
        #expect(parts.count > 1)
        #expect(parts.allSatisfy { $0.hasSuffix("[ref]: https://example.com") })
    }

    @Test("The cache answers by message id and notices changed content")
    func cacheFollowsContent() {
        let text = (0..<60).map(paragraph).joined(separator: "\n\n")
        let id = "answer-parts-\(UUID().uuidString)"
        let first = HCAnswerParts.cached(id: id, content: text)
        #expect(first.count > 1)
        #expect(HCAnswerParts.cached(id: id, content: text) == first)
        #expect(HCAnswerParts.cached(id: id, content: "改短了").isEmpty)
    }
}

/// Regression (found by the hang watchdog's stack sample): the inline-math pre-check ran
/// Foundation's `range(of:)` over every paragraph in `body`.
@Suite("MarkdownReader inline-math pre-check")
struct InlineMathMarkerTests {
    @Test("The byte scan finds the same markers the regex needs")
    func markers() {
        #expect(MarkdownReader.hasInlineMathMarker("价格 $5"))
        #expect(MarkdownReader.hasInlineMathMarker(#"公式 \(x\)"#))
        #expect(!MarkdownReader.hasInlineMathMarker("纯中文段落，没有公式。" + String(repeating: "长", count: 5_000)))
        #expect(!MarkdownReader.hasInlineMathMarker(#"路径 C:\Users 与 (括号)"#))
        #expect(!MarkdownReader.hasInlineMathMarker(""))
        #expect(MarkdownReader.containsInlineMath("公式 $x^2$"))
        #expect(!MarkdownReader.containsInlineMath(#"转义 \$x\$"#))
        #expect(!MarkdownReader.containsInlineMath("没有标记的长段落" + String(repeating: "文", count: 3_000)))
    }
}
