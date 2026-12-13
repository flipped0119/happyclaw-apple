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
        let parts = HCAnswerParts.split(text).map(\.markdown)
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
        let parts = HCAnswerParts.split(text).map(\.markdown)
        #expect(parts.count >= 3)
        #expect(parts.joined(separator: "\n\n") == text)
        #expect(parts.allSatisfy { $0.count <= 900 })
    }

    @Test("Lists, and fences up to the chunking size with blank lines inside, are never cut")
    func neverCutsInsideBlocks() {
        let code = "```swift\n" + (0..<HCCodeChunking.minimumLines - 3).map { "let v\($0) = \($0)" + ($0 % 20 == 0 ? "\n" : "") }.joined(separator: "\n") + "\n```"
        let list = (0..<40).map { "- 列表项 \($0) " + String(repeating: "长", count: 40) }.joined(separator: "\n\n")
        let text = [paragraph(1), code, paragraph(2), list, paragraph(3)].joined(separator: "\n\n")
        let split = HCAnswerParts.split(text)
        #expect(split.allSatisfy { $0.code == nil })
        let parts = split.map(\.markdown)
        #expect(parts.joined(separator: "\n\n") == text)
        for part in parts {
            let fences = part.components(separatedBy: "\n").filter { $0.hasPrefix("```") }.count
            #expect(fences.isMultiple(of: 2))
        }
        // The loose list is one block: no part starts in its middle.
        #expect(!parts.dropFirst().contains { $0.hasPrefix("- 列表项") && !$0.hasPrefix("- 列表项 0 ") })
    }

    /// `MarkdownReader` never resolves `[x][1]`: definitions copied into every part only added a
    /// stray paragraph to each part.
    @Test("Link definitions are not copied into every part")
    func definitionsAreNotRepeated() {
        let body = (0..<60).map(paragraph).joined(separator: "\n\n")
        let text = body + "\n\n[ref]: https://example.com"
        let parts = HCAnswerParts.split(text).map(\.markdown)
        #expect(parts.count > 1)
        #expect(parts.joined(separator: "\n\n") == text)
        #expect(parts.filter { $0.contains("[ref]: https://example.com") }.count == 1)
        #expect(parts.last?.hasSuffix("[ref]: https://example.com") == true)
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

    /// Jumping to a search hit inside a long split reply landed on its first part.
    @Test("A search hit maps to the part that holds it")
    func searchHitPart() {
        let blocks = (0..<60).map { $0 == 47 ? "第 47 段 UniqueNeedle 在这里。" + String(repeating: "内容", count: 60) : paragraph($0) }
        let text = blocks.joined(separator: "\n\n")
        let parts = HCAnswerParts.split(text).map(\.markdown)
        let expected = parts.firstIndex { $0.contains("UniqueNeedle") }
        #expect(expected != nil && expected != 0)
        #expect(HCAnswerParts.partIndex(ofMatch: "uniqueneedle", in: text) == expected)
        #expect(HCAnswerParts.partIndex(ofMatch: "第 0 段", in: text) == 0)
        #expect(HCAnswerParts.partIndex(ofMatch: "没有这个词", in: text) == 0)
        #expect(HCAnswerParts.partIndex(ofMatch: "", in: text) == 0)
        #expect(HCAnswerParts.partIndex(ofMatch: "一段话", in: "# 标题\n\n一段话。") == 0)
        // The last part, and a match on the last line.
        #expect(HCAnswerParts.partIndex(ofMatch: "第 59 段", in: text) == parts.count - 1)
    }

    @Test("The parts memo is bounded by bytes as well as by count, keeping the newest entry")
    func memoByteBudget() {
        let text = (0..<60).map(paragraph).joined(separator: "\n\n")
        let entryBytes = text.utf8.count * 2
        let memo = HCAnswerParts.PartsMemo(capacity: 256, byteCapacity: entryBytes * 3)
        for n in 0..<10 { _ = memo.parts(id: "m\(n)", content: text) }
        #expect(memo.usage.count <= 3)
        #expect(memo.usage.bytes <= entryBytes * 3)
        #expect(memo.usage.bytes > 0)
        // Re-adding the same id does not count it twice.
        _ = memo.parts(id: "m9", content: text + "\n\n尾巴")
        #expect(memo.usage.count <= 3)
        let tiny = HCAnswerParts.PartsMemo(capacity: 2, byteCapacity: 1)
        #expect(tiny.parts(id: "a", content: text).count > 1)
        #expect(tiny.usage.count == 1)
        let counted = HCAnswerParts.PartsMemo(capacity: 2, byteCapacity: .max)
        for n in 0..<5 { _ = counted.parts(id: "c\(n)", content: text) }
        #expect(counted.usage.count == 2)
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
