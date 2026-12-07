import Foundation
import Testing
@testable import HappyClawCore

@Suite("Streaming Markdown parsing")
struct MarkdownStreamingParserTests {
    static let documents: [String] = [
        """
        # 标题

        第一段，**加粗** 和 `code`。
        第一段第二行。

        - 列表一
        - [x] 已完成
        1. 编号
        > 引用一
        > 引用二

        | 列 A | 列 B |
        | --- | :---: |
        | 1 | 2 |
        | 3 |

        ---

        ```swift
        let x = 1
        ```

        $$
        E = mc^2
        $$

        $$a+b$$

        \\[
        x^2
        \\]

        结尾段落 $x$。
        """,
        "段落一\n\n```\n未闭合的代码块\n还在写",
        "$$\n未闭合公式\n第二行\n\n后面的段落",
        "Windows 换行\r\n第二行\r\n\r\n- 项\r\n",
        "e\u{301}组合字符与 emoji 👩‍👩‍👧 在流里被切开\n\nnext",
        "a | b\n--- | ---\n1 | 2\n\npara",
        "~~~\ncode\n~~~ \n# h\n## h2\n#### h4 text\n####### not heading",
    ]

    /// Every prefix a stream can show, cut at Unicode scalar boundaries.
    static func prefixes(of text: String, step: Int) -> [String] {
        let scalars = Array(text.unicodeScalars)
        var result: [String] = []
        var end = 0
        while end < scalars.count {
            end = min(scalars.count, end + step)
            var view = String.UnicodeScalarView()
            view.append(contentsOf: scalars[0..<end])
            result.append(String(view))
        }
        return result
    }

    @Test("Incremental parsing equals a full parse at every streamed prefix", arguments: [1, 3, 17])
    func matchesFullParse(step: Int) {
        for document in Self.documents {
            let parser = MarkdownStreamingParser()
            for prefix in Self.prefixes(of: document, step: step) {
                #expect(parser.blocks(for: prefix) == MarkdownReader.parse(prefix, cacheResult: false), "prefix: \(prefix.debugDescription)")
            }
        }
    }

    @Test("Finished blocks are kept; only the block still being written is re-parsed")
    func reusesClosedBlocks() {
        let parser = MarkdownStreamingParser()
        var text = ""
        for index in 0..<50 { text += "段落 \(index)\n\n" }
        _ = parser.blocks(for: text)
        text += "新的一段正在写"
        let blocks = parser.blocks(for: text)
        #expect(blocks.count == 51)
        #expect(parser.lastReusedBlockCount == 50)
        #expect(parser.lastResumeLine == 99)
        text += "，继续写"
        _ = parser.blocks(for: text)
        // The open last paragraph is the only block re-parsed.
        #expect(parser.lastReusedBlockCount == 50)
        #expect(parser.blocks(for: text) == MarkdownReader.parse(text, cacheResult: false))
    }

    @Test("An open code fence is re-parsed until it closes, then kept")
    func openFenceIsNotReused() {
        let parser = MarkdownStreamingParser()
        _ = parser.blocks(for: "intro\n\n```\nline 1")
        _ = parser.blocks(for: "intro\n\n```\nline 1\nline 2")
        #expect(parser.lastReusedBlockCount == 1)
        _ = parser.blocks(for: "intro\n\n```\nline 1\nline 2\n```\n")
        _ = parser.blocks(for: "intro\n\n```\nline 1\nline 2\n```\nafter")
        #expect(parser.lastReusedBlockCount == 2)
    }

    @Test("Text that does not extend the previous one is parsed from the top")
    func rewrittenTextStartsOver() {
        let parser = MarkdownStreamingParser()
        _ = parser.blocks(for: "# a\n\nbody\n\nmore")
        let rewritten = "# b\n\nbody"
        #expect(parser.blocks(for: rewritten) == MarkdownReader.parse(rewritten, cacheResult: false))
        #expect(parser.lastResumeLine == 0)
        #expect(parser.lastReusedBlockCount == 0)
        #expect(parser.blocks(for: "") == [])
    }

    @Test("A canonically equivalent but differently encoded text is parsed again")
    func canonicallyEquivalentTextIsReparsed() {
        let parser = MarkdownStreamingParser()
        let composed = "caf\u{E9}"
        let decomposed = "cafe\u{301}"
        #expect(composed == decomposed)
        _ = parser.blocks(for: composed)
        #expect(parser.blocks(for: decomposed) == MarkdownReader.parse(decomposed, cacheResult: false))
        #expect(parser.lastResumeLine == 0)
    }

    @Test("Streaming prefixes never enter the global parse cache")
    func streamingDoesNotPolluteGlobalCache() {
        let marker = UUID().uuidString
        let document = "# \(marker)\n\n正文 \(marker)\n\n- 项"
        let parser = MarkdownStreamingParser()
        let streamed = Self.prefixes(of: document, step: 5)
        for prefix in streamed { _ = parser.blocks(for: prefix) }
        _ = MarkdownReader.parse(document, cacheResult: false)
        for prefix in streamed {
            #expect(!MarkdownReader.parsed.contains(prefix), "cached: \(prefix.debugDescription)")
        }
    }
}
