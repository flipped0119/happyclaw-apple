import Foundation
import Testing
@testable import HappyClawCore

struct MarkdownImageTests {
    @Test func standaloneImageLineBecomesImageBlock() {
        let blocks = MarkdownReader.parse("前文\n![图表](outputs/chart.png)\n后文", cacheResult: false)
        #expect(blocks == [
            .paragraph(id: 0, text: "前文"),
            .image(id: 1, alt: "图表", source: .workspace("outputs/chart.png")),
            .paragraph(id: 2, text: "后文"),
        ])
    }

    @Test func remoteAndTitledImages() {
        let ref = MarkdownReader.imageReference(#"![logo](https://example.com/a.png "Logo")"#)
        #expect(ref?.alt == "logo")
        #expect(ref?.source == .remote(URL(string: "https://example.com/a.png")!))
        #expect(MarkdownReader.imageReference("![](<docs/my image.png>)")?.source == .workspace("docs/my image.png"))
        #expect(MarkdownReader.imageReference("![w](https://example.org/File_(1).png)")?.source
                == .remote(URL(string: "https://example.org/File_(1).png")!), "balanced parentheses stay in the URL")
    }

    @Test func workspacePathsAreNormalized() {
        #expect(MarkdownImageSource.resolve("./a/./b.png") == .workspace("a/b.png"))
        #expect(MarkdownImageSource.resolve("/outputs/x.jpg") == .workspace("outputs/x.jpg"))
        #expect(MarkdownImageSource.resolve("img%20one.png?v=2") == .workspace("img one.png"))
    }

    @Test func unsafeOrUnsupportedSourcesAreRejected() {
        #expect(MarkdownImageSource.resolve("../secret.png") == nil)
        #expect(MarkdownImageSource.resolve("a/../../b.png") == nil)
        #expect(MarkdownImageSource.resolve("data:image/png;base64,AAAA") == nil)
        #expect(MarkdownImageSource.resolve("file:///etc/passwd") == nil)
        #expect(MarkdownImageSource.resolve("") == nil)
        #expect(MarkdownImageSource.resolve("a\\..\\b.png") == nil)
        #expect(MarkdownImageSource.resolve("a%00.png") == nil)
    }

    @Test func inlineListMultiAndContainerPathImagesAreExtracted() {
        let blocks = MarkdownReader.parse("看这张 ![x](a.png) 图", cacheResult: false)
        #expect(blocks == [
            .paragraph(id: 0, text: "看这张  图"),
            .image(id: 1, alt: "x", source: .workspace("a.png")),
        ])
        #expect(MarkdownReader.imageReference("[not image](a.png)") == nil)

        // Inline code must NOT extract image syntax
        let inCode = MarkdownReader.parse("写法 `![x](a.png)` 示例", cacheResult: false)
        #expect(inCode == [.paragraph(id: 0, text: "写法 `![x](a.png)` 示例")])

        // Multi-image line, list-item image, unescaped space path, and container `/workspace/group/` prefix
        let multi = MarkdownReader.parse("![A](/workspace/group/out/a.png) ![B](docs/my chart.png)", cacheResult: false)
        #expect(multi == [
            .image(id: 0, alt: "A", source: .workspace("out/a.png")),
            .image(id: 1, alt: "B", source: .workspace("docs/my chart.png")),
        ])

        let listImg = MarkdownReader.parse("- 预览：![图](uxshots/1.png)", cacheResult: false)
        #expect(listImg == [
            .bullet(id: 0, text: "预览："),
            .image(id: 1, alt: "图", source: .workspace("uxshots/1.png")),
        ])
    }

    @Test func richTextEdgeCasesTablesMathFencesAndLists() {
        // Short-dash GFM table + double-backtick pipe cell
        let table = MarkdownReader.parse("| 列1 | 列2 |\n| - | :-: |\n| 1 | ``a | b`` |", cacheResult: false)
        #expect(table == [.table(id: 0, headers: ["列1", "列2"], rows: [["1", "``a | b``"]], alignments: [.leading, .center])])

        // Currency must NOT trigger inline math, real math still does
        #expect(MarkdownReader.containsInlineMath("预算从 $100 提高到 $200") == false)
        #expect(MarkdownReader.containsInlineMath("公式 $E=mc^2$ 和 $x$") == true)

        // Single-line \[ ... \] math + delimiter stripping
        let mathBlocks = MarkdownReader.parse(#"\[ x^2 + y^2 = z^2 \]"#, cacheResult: false)
        #expect(mathBlocks == [.math(id: 0, source: #"\[ x^2 + y^2 = z^2 \]"#)])
        #expect(!HCLaTeXMathFormatter.format(#"\[ \frac{a}{b} \]"#).contains(#"\["#))

        // Nested code fence & line-start inline triple backtick
        let nestedFence = MarkdownReader.parse("````markdown\n```swift\nlet x = 1\n```\n````", cacheResult: false)
        #expect(nestedFence == [.codeBlock(id: 0, language: "markdown", code: "```swift\nlet x = 1\n```")])

        let inlineTriple = MarkdownReader.parse("```foo``` 是行内代码\n\n后面正常正文", cacheResult: false)
        #expect(inlineTriple == [
            .paragraph(id: 0, text: "```foo``` 是行内代码"),
            .paragraph(id: 1, text: "后面正常正文"),
        ])

        // Hashtag does not break paragraph, `1)` ordered list works
        let hashAndParen = MarkdownReader.parse("修复问题\n#123 详情\n\n1) 第一项", cacheResult: false)
        #expect(hashAndParen == [
            .paragraph(id: 0, text: "修复问题\n#123 详情"),
            .numbered(id: 1, index: "1", text: "第一项"),
        ])
    }
}

struct MarkdownImageSourceEdgeTests {
    @Test func leadingSchemeIsRejectedButColonInNameIsKept() {
        // A leading scheme is refused before and after decoding; a colon inside a name is fine.
        #expect(MarkdownImageSource.resolve("12:00.png") == .workspace("12:00.png"))
        #expect(MarkdownImageSource.resolve("shots/12:00.png") == .workspace("shots/12:00.png"))
        #expect(MarkdownImageSource.resolve("data:image/png;base64,AAAA") == nil)
        #expect(MarkdownImageSource.resolve("%6Aavascript:x") == nil)
        #expect(MarkdownImageSource.resolve("a%3Ab.png") == nil)
        #expect(MarkdownImageSource.resolve("a%3F.png?v=2") == .workspace("a?.png"), "encoded ? stays in the name")
    }

    @Test func encodedParentTraversalIsRejected() {
        #expect(MarkdownImageSource.resolve("%2e%2e/secret.png") == nil)
        #expect(MarkdownImageSource.resolve("outputs/%2E%2E/%2E%2E/etc.png") == nil)
        #expect(MarkdownImageSource.resolve("%252e%252e/secret.png") == nil)
        #expect(MarkdownImageSource.resolve("100%.png") == .workspace("100%.png"))
    }

    @Test func nonASCIIRemoteURLResolves() {
        guard case .remote(let url) = MarkdownImageSource.resolve("https://example.com/图 片.png") else {
            Issue.record("expected remote"); return
        }
        #expect(url.host == "example.com")
    }

    @Test func plainHTTPResolvesSoTheViewCanExplainTheRefusal() {
        #expect(MarkdownImageSource.resolve("http://example.com/a.png") == .remote(URL(string: "http://example.com/a.png")!))
    }

    @Test func streamingTailRepairStabilizesUnclosedInlineSyntax() {
        #expect(MarkdownStreamingTailRepair.repair("- **单图太大") == "- **单图太大**")
        #expect(MarkdownStreamingTailRepair.repair("- **单图太大*") == "- **单图太大**")
        #expect(MarkdownStreamingTailRepair.repair("这是 **") == "这是 ")
        #expect(MarkdownStreamingTailRepair.repair("这是 **~~") == "这是 ")
        #expect(MarkdownStreamingTailRepair.repair("删除 ~~旧文案") == "删除 ~~旧文案~~")
        #expect(MarkdownStreamingTailRepair.repair("点击 [查看记录](https://github.com/flip") == "点击 查看记录")
        #expect(MarkdownStreamingTailRepair.repair("如图：![测试](web/public/ic") == "如图：")
        // Unclosed inline code closes cleanly without triggering bold/strike inside code; fences stay untouched
        #expect(MarkdownStreamingTailRepair.repair("代码 `**未闭合") == "代码 `**未闭合`")
        #expect(MarkdownStreamingTailRepair.repair("代码 ``code`") == "代码 ``code``")
        #expect(MarkdownStreamingTailRepair.repair("代码 `") == "代码 ")
        #expect(MarkdownStreamingTailRepair.repair("```swift") == "```swift")
        #expect(MarkdownStreamingTailRepair.repair("代码 `**ok**` 正常") == "代码 `**ok**` 正常")
        // Cross-soft-newline spans stay intact and do not get spurious trailing markers
        #expect(MarkdownStreamingTailRepair.repair("第一行 **重点\n第二行** 正常") == "第一行 **重点\n第二行** 正常")
        #expect(MarkdownStreamingTailRepair.repair("第一行 `code\n第二行` 正常") == "第一行 `code\n第二行` 正常")
        // Operators / whitespace after opener must not be treated as emphasis
        #expect(MarkdownStreamingTailRepair.repair("计算 2 ** 3 等于 8") == "计算 2 ** 3 等于 8")
        #expect(MarkdownStreamingTailRepair.repair("** 标题") == "** 标题")
        // Nested delimiters close in LIFO order and preserve trailing spaces
        #expect(MarkdownStreamingTailRepair.repair("这是 **粗体里的 ~~删除线") == "这是 **粗体里的 ~~删除线~~**")
        #expect(MarkdownStreamingTailRepair.repair("这是 **粗体里的 ~~删除线~") == "这是 **粗体里的 ~~删除线~~**")
        #expect(MarkdownStreamingTailRepair.repair("**粗体   ") == "**粗体**   ")
        // Escaped openers and triple runs stay untouched
        #expect(MarkdownStreamingTailRepair.repair(#"转义 \**不算粗体"#) == #"转义 \**不算粗体"#)
        #expect(MarkdownStreamingTailRepair.repair(#"点击 \[链接](https://ex"#) == #"点击 \[链接](https://ex"#)
        #expect(MarkdownStreamingTailRepair.repair("***斜粗体") == "***斜粗体")
    }

    @Test func cjkFlankingHtmlBreaksInlineCodeMathAndMultilineLists() throws {
        // CJK flanking works for `~~` and `*` next to punctuation without breaking `foo_bar_baz`
        let strike = try #require(InlineMarkdown.attributed("~~「已废弃」~~后面 和 看~~（旧版）~~", cacheResult: false))
        #expect(String(strike.characters) == "「已废弃」后面 和 看（旧版）")
        #expect(strike.runs.contains { $0.inlinePresentationIntent?.contains(.strikethrough) == true })

        let cpp = try #require(InlineMarkdown.attributed("**C++**语言、**C#**教程、**100%**可用、a_b_c", cacheResult: false))
        #expect(String(cpp.characters) == "C++语言、C#教程、100%可用、a_b_c")
        #expect(cpp.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })

        // HTML `<br>` / `<br/>` converts to newline outside inline code; escaped `\<br>` and inline code stay literal
        let brText = try #require(InlineMarkdown.attributed(#"第一行<br/>第二行<br />第三行，代码 `<br>` 与 \<br> 保留"#, cacheResult: false))
        #expect(String(brText.characters) == "第一行\n第二行\n第三行，代码 <br> 与 <br> 保留")

        // Shell variables inside inline code spans must NEVER falsely trigger inline math fallback
        #expect(MarkdownReader.containsInlineMath("运行 `echo $HOME` 和 `rm -rf $TMPDIR` 清理") == false)
        #expect(MarkdownReader.containsInlineMath("说明 `echo $1` 和公式 $E=mc^2$ 同时出现") == true)

        // Multi-line list continuations stay inside the list item and keep nesting depths accurate
        let multiList = "- **第一项**\n  第二行续行\n  - 子项\n    子项续行\n1.\t编号项\n   编号续行\n## 标题 ##"
        let blocks = MarkdownReader.parse(multiList, cacheResult: false)
        #expect(blocks == [
            .bullet(id: 0, text: "**第一项**\n第二行续行"),
            .bullet(id: 1, text: "子项\n子项续行"),
            .numbered(id: 2, index: "1", text: "编号项\n编号续行"),
            .heading(id: 3, level: 2, text: "标题"),
        ])
        let depths = MarkdownReader.listDepths(multiList, cacheResult: false)
        #expect(depths[0] == 0)
        #expect(depths[1] == 1)
        #expect(depths[2] == 0)

        // Streaming parser matches full parse identically across CRLF and multi-line list items
        let crlf = "- 第一项\r\n  续行内容\r\n- 第二项"
        let streamParser = MarkdownStreamingParser()
        for end in stride(from: 1, through: crlf.count, by: 3) {
            let prefix = String(crlf.prefix(end))
            #expect(streamParser.blocks(for: prefix) == MarkdownReader.parse(prefix, cacheResult: false))
        }
        #expect(streamParser.blocks(for: crlf) == MarkdownReader.parse(crlf, cacheResult: false))
    }
}
