import Foundation
import HappyClawCore
import Testing

@Suite("FLP-491 Core Markdown Incremental Parse, Tail Repair & Chunk Precomputation")
struct FLP491CoreParityTests {
    @Test("Regex [^a-z] and bracket colons inside fenced or inline code never disable incremental streaming parse")
    func codeBracketPatternsKeepIncrementalParsing() {
        let parser = MarkdownStreamingParser()
        var doc = ""
        for idx in 0 ..< 20 {
            doc += "段落 \(idx)：匹配 `[^a-z]` 与 `map[key]: val`。\n\n"
        }
        doc += """
        ```regex
        [^a-zA-Z0-9_]+
        [section]: value
        ```

        """
        _ = parser.blocks(for: doc)
        doc += "结尾新增段落正在流式输出"
        let blocks = parser.blocks(for: doc)
        #expect(parser.lastReusedBlockCount >= 20)
        #expect(blocks == MarkdownReader.parse(doc, cacheResult: false))

        // Real footnote definition outside code still triggers whole-document resolution.
        let withFootnote = doc + "\n\n引用正文[^1]。\n\n[^1]: 脚注说明"
        let resolved = parser.blocks(for: withFootnote)
        #expect(resolved == MarkdownReader.parse(withFootnote, cacheResult: false))
        #expect(resolved.contains(where: { if case .numbered(_, "1", "脚注说明") = $0 { return true }; return false }))
    }

    @Test("Streaming tail repair handles single-star italic, unclosed inline/block math, and partial GFM table separator")
    func streamingTailRepairItalicMathAndTable() {
        // Single `*` italic balances cleanly without touching bullet lists or multiplication.
        #expect(MarkdownStreamingTailRepair.repair("这是 *斜体文本") == "这是 *斜体文本*")
        #expect(MarkdownStreamingTailRepair.repair("这是 **加粗 *斜体") == "这是 **加粗 *斜体***")
        #expect(MarkdownStreamingTailRepair.repair("* 列表项") == "* 列表项")
        #expect(MarkdownStreamingTailRepair.repair("计算 2 * 3") == "计算 2 * 3")
        #expect(MarkdownStreamingTailRepair.repair("标识符 foo*bar") == "标识符 foo*bar")

        // Half-written inline/block math closes cleanly while preserving currency and escaped prose.
        #expect(MarkdownStreamingTailRepair.repair("公式 $x^2 + y") == "公式 $x^2 + y$")
        #expect(MarkdownStreamingTailRepair.repair(#"行内 \(a + b"#) == #"行内 \(a + b\)"#)
        #expect(MarkdownStreamingTailRepair.repair("$$E = mc^2") == "$$E = mc^2$$")
        #expect(MarkdownStreamingTailRepair.repair(#"\[x^2 + 1"#) == #"\[x^2 + 1\]"#)
        #expect(MarkdownStreamingTailRepair.repair("预算 $100") == "预算 $100")
        #expect(MarkdownStreamingTailRepair.repair(#"转义 \[未完"#) == #"转义 \[未完"#)

        // Half-written GFM table separator line is held back until complete.
        #expect(MarkdownStreamingTailRepair.repair("| Col A | Col B |\n| --- | -") == "| Col A | Col B |")
        #expect(MarkdownStreamingTailRepair.repair("A | B\n--- | :-") == "A | B")
    }

    @Test("HCAnswerParts precomputes HTML/SVG preview eligibility at chunking time without rejoining chunks")
    func answerPartsPrecomputesHTMLPreviewFlag() {
        let htmlLines = (0 ..< 160).map { "  <p>Line \($0) of a large HTML preview document for chunking</p>" }
        let fullHTML = "```html\n<!DOCTYPE html>\n<html><body>\n" + htmlLines.joined(separator: "\n") + "\n</body></html>\n```"
        let parts = HCAnswerParts.split(fullHTML)
        #expect(parts.count > 1)
        let firstChunk = parts.first?.code
        #expect(firstChunk?.isHTMLPreviewable == true)

        let snippetLines = (0 ..< 160).map { "  <div>Snippet line \($0) without full document root tags</div>" }
        let snippetHTML = "```html\n" + snippetLines.joined(separator: "\n") + "\n```"
        let snippetParts = HCAnswerParts.split(snippetHTML)
        #expect(snippetParts.count > 1)
        #expect(snippetParts.first?.code?.isHTMLPreviewable == false)
    }
}
