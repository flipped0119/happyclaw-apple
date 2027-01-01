import CoreGraphics
import Foundation
import Testing
@testable import HappyClawCore

@Suite("FLP-484 Rich Markdown Extras & Image Display Policy")
struct HCMarkdownExtrasAndImagePolicyTests {
    // MARK: - Inline HTML Rewriting

    @Test("Rewrites supported inline HTML tags and strips comments outside code spans")
    func inlineHTMLTagRewriting() {
        #expect(HCMarkdownInlineHTML.rewrite("hello <!-- hidden comment -->world") == "hello world")
        #expect(HCMarkdownInlineHTML.rewrite("line1<br>line2<br/>line3<br />line4") == "line1\nline2\nline3\nline4")
        #expect(HCMarkdownInlineHTML.rewrite("line1<br>\nline2") == "line1\nline2")
        #expect(HCMarkdownInlineHTML.rewrite("cell1<br>cell2<br/>cell3", inTable: true) == "cell1 cell2 cell3")

        #expect(HCMarkdownInlineHTML.rewrite("Press <kbd>⌘K</kbd> or <code>foo</code> and <tt>bar</tt> <samp>baz</samp>")
                == "Press `⌘K` or `foo` and `bar` `baz`")
        #expect(HCMarkdownInlineHTML.rewrite("<code><b>literal</b></code>") == "`<b>literal</b>`")
        #expect(HCMarkdownInlineHTML.rewrite("<code>a`b</code>") == "``a`b``")

        #expect(HCMarkdownInlineHTML.rewrite("<b>bold</b> and <strong>strong</strong>") == "**bold** and **strong**")
        #expect(HCMarkdownInlineHTML.rewrite("<i>i</i> <em>em</em> <cite>c</cite> <dfn>d</dfn> <var>v</var>")
                == "*i* *em* *c* *d* *v*")
        #expect(HCMarkdownInlineHTML.rewrite("<s>s</s> <del>del</del> <strike>strike</strike>")
                == "~~s~~ ~~del~~ ~~strike~~")
        #expect(HCMarkdownInlineHTML.rewrite("<b><i>nested</i></b>") == "***nested***")

        #expect(HCMarkdownInlineHTML.rewrite("x<sup>2</sup> + H<sub>2</sub>O") == "x² + H₂O")
        #expect(HCMarkdownInlineHTML.rewrite("注<sup>中文不支持</sup> 与 <sub>中文</sub>") == "注中文不支持 与 中文")

        #expect(
            HCMarkdownInlineHTML.rewrite(
                "<mark>hl</mark> <u>u</u> <ins>ins</ins> <abbr title=\"HyperText\">HTML</abbr> <span class=\"x\">sp</span> <small>sm</small> <div>d</div> <p>p</p>"
            ) == "hl u ins HTML sp sm d p"
        )
    }

    @Test("Anchor tags allow only http/https/mailto and reject dangerous schemes")
    func inlineHTMLAnchorSchemeValidation() {
        #expect(
            HCMarkdownInlineHTML.rewrite(#"<a href="https://example.com/docs">Docs</a>"#)
            == "[Docs](https://example.com/docs)"
        )
        #expect(
            HCMarkdownInlineHTML.rewrite(#"<a target="_blank" href='http://example.org'>HTTP</a>"#)
            == "[HTTP](http://example.org)"
        )
        #expect(
            HCMarkdownInlineHTML.rewrite(#"<a href="mailto:user@example.com">Mail</a>"#)
            == "[Mail](mailto:user@example.com)"
        )
        #expect(
            HCMarkdownInlineHTML.rewrite(#"<a href="javascript:alert(1)">Click</a>"#)
            == "Click"
        )
        #expect(
            HCMarkdownInlineHTML.rewrite(#"<a href="  JaVaScRiPt:alert(1)">Click</a>"#)
            == "Click"
        )
        #expect(
            HCMarkdownInlineHTML.rewrite("<a href=\"java\tscript:alert(1)\">Click</a>")
            == "Click"
        )
        #expect(
            HCMarkdownInlineHTML.rewrite(#"<a href="data:text/html,<script>alert(1)</script>">XSS</a>"#)
            == "XSS"
        )
        #expect(
            HCMarkdownInlineHTML.rewrite(#"<a href="file:///etc/passwd">Local</a>"#)
            == "Local"
        )
    }

    @Test("Inline HTML rewriting is immune inside code spans, escaped angle brackets, and generics")
    func inlineHTMLCodeSpanAndGenericImmunity() {
        let input = #"代码 `<b>raw</b> <br> <a href="javascript:x">y</a>` 与 ``<kbd>x`y</kbd>`` 以及 \<br> 和 Result<String, Error>"#
        let output = HCMarkdownInlineHTML.rewrite(input)
        #expect(output == input)
    }

    // MARK: - GitHub Alerts & Collapsible Details

    @Test("Parses all five GitHub Alert block types and keeps regular quotes as blockquotes")
    func githubAlertsParsing() {
        let markdown = """
        > [!NOTE]
        > Note line 1
        > Note line 2

        > [!tip] Quick tip

        > [!IMPORTANT]
        > Crucial detail

        > [!WARNING]
        > Watch out

        > [!CAUTION]
        > Dangerous action

        > Regular quote
        """
        let blocks = MarkdownReader.parse(markdown, cacheResult: false)
        #expect(blocks == [
            .alert(id: 0, kind: .note, text: "Note line 1\nNote line 2"),
            .alert(id: 1, kind: .tip, text: "Quick tip"),
            .alert(id: 2, kind: .important, text: "Crucial detail"),
            .alert(id: 3, kind: .warning, text: "Watch out"),
            .alert(id: 4, kind: .caution, text: "Dangerous action"),
            .blockquote(id: 5, text: "Regular quote"),
        ])
    }

    @Test("Parses details blocks across blank lines, inner fences, and unclosed streaming tails")
    func detailsBlockParsingAndStreaming() {
        let closed = """
        Intro

        <details>
        <summary><b>Click to expand</b></summary>

        First paragraph

        ```html
        </details>
        ```

        Second paragraph
        </details>

        Outro
        """
        let blocks = MarkdownReader.parse(closed, cacheResult: false)
        #expect(blocks.count == 3)
        #expect(blocks[0] == .paragraph(id: 0, text: "Intro"))
        if case let .details(id, summary, body) = blocks[1] {
            #expect(id == 1)
            #expect(summary == "**Click to expand**")
            #expect(body.contains("First paragraph"))
            #expect(body.contains("```html\n</details>\n```"))
            #expect(body.contains("Second paragraph"))
        } else {
            Issue.record("Expected .details block at index 1, got \(blocks[1])")
        }
        #expect(blocks[2] == .paragraph(id: 2, text: "Outro"))

        // Unclosed streaming fallback
        let unclosed = "<details>\n<summary>Logs</summary>\n\nLine 1\nLine 2"
        let unclosedBlocks = MarkdownReader.parse(unclosed, cacheResult: false)
        #expect(unclosedBlocks == [
            .details(id: 0, summary: "Logs", body: "Line 1\nLine 2"),
        ])

        // Streaming parser parity across prefixes
        let parser = MarkdownStreamingParser()
        let scalars = Array(closed.unicodeScalars)
        for end in stride(from: 5, through: scalars.count, by: 11) {
            let prefix = String(String.UnicodeScalarView(scalars[0 ..< end]))
            #expect(parser.blocks(for: prefix) == MarkdownReader.parse(prefix, cacheResult: false))
        }
    }

    // MARK: - Footnotes & Reference Link Definitions

    @Test("Extracts footnotes outside fences with continuation lines and preserves undefined refs")
    func footnotesExtractionAndTailRendering() {
        let markdown = """
        正文引用[^b]与第二个[^a]，流式未定义[^pending]保持原样，代码 `[^a]` 不变。

        ```
        [^a]: inside fence should stay
        ```

        [^a]: 第一条定义
          续行内容
        [^b]: 第二条定义
        """
        let extracted = HCMarkdownFootnotes.extract(markdown)
        #expect(extracted.text.contains("正文引用¹与第二个²，流式未定义[^pending]保持原样，代码 `[^a]` 不变。"))
        #expect(extracted.text.contains("[^a]: inside fence should stay"))
        #expect(extracted.footnotes == [
            HCMarkdownFootnotes.Footnote(id: "b", number: 1, body: "第二条定义"),
            HCMarkdownFootnotes.Footnote(id: "a", number: 2, body: "第一条定义 续行内容"),
        ])

        // End-to-end MarkdownReader renders lightweight divider + ordered list at the tail
        let blocks = MarkdownReader.parse(markdown, cacheResult: false)
        let tail = Array(blocks.suffix(3))
        #expect(tail.count == 3)
        if case .divider = tail[0] {} else { Issue.record("Expected divider before footnotes") }
        if case let .numbered(_, idx1, body1) = tail[1] {
            #expect(idx1 == "1")
            #expect(body1 == "第二条定义")
        } else {
            Issue.record("Expected first footnote numbered item")
        }
        if case let .numbered(_, idx2, body2) = tail[2] {
            #expect(idx2 == "2")
            #expect(body2 == "第一条定义 续行内容")
        } else {
            Issue.record("Expected second footnote numbered item")
        }

        let streaming = MarkdownStreamingParser()
        #expect(streaming.blocks(for: markdown) == blocks)
    }

    @Test("Resolves reference link definitions outside fences and blocks dangerous schemes")
    func linkDefinitionsResolution() {
        let markdown = """
        Read [Apple Docs][apple] or [Swift][] and `keep [code][apple]` untouched, plus [Bad][xss].

        ```
        [apple]: https://ignored.example
        ```

        [APPLE]: https://developer.apple.com "Apple"
        [swift]: https://swift.org
        [xss]: javascript:alert(1)
        """
        let resolved = HCMarkdownLinkDefinitions.resolve(markdown)
        #expect(resolved.contains("[Apple Docs](https://developer.apple.com)"))
        #expect(resolved.contains("[Swift](https://swift.org)"))
        #expect(resolved.contains("`keep [code][apple]`"))
        #expect(resolved.contains("[apple]: https://ignored.example"))
        // Dangerous javascript: definition is rejected and never expanded into a clickable link
        #expect(!resolved.contains("(javascript:"))
        #expect(resolved.contains("[Bad][xss]"))

        let blocks = MarkdownReader.parse(markdown, cacheResult: false)
        let streaming = MarkdownStreamingParser()
        #expect(streaming.blocks(for: markdown) == blocks)
    }

    @Test("Preserves unreferenced bracket-colon lines in standalone and mixed documents")
    func preservesUnreferencedBracketedLines() {
        // Standalone bracketed status/log text must never disappear
        let singleStatus = "[状态]: 完成"
        #expect(HCMarkdownLinkDefinitions.resolve(singleStatus) == singleStatus)
        #expect(MarkdownReader.parse(singleStatus, cacheResult: false) == [
            .paragraph(id: 0, text: singleStatus),
        ])
        #expect(MarkdownStreamingParser().blocks(for: singleStatus) == [
            .paragraph(id: 0, text: singleStatus),
        ])

        let logs = """
        [INFO]: started
        [INFO]: completed
        [结果]: 成功
        """
        #expect(HCMarkdownLinkDefinitions.resolve(logs) == logs)
        #expect(MarkdownReader.parse(logs, cacheResult: false) == [
            .paragraph(id: 0, text: logs),
        ])

        // Mixed document: only definitions participating in resolved references are removed
        let mixed = """
        [状态]: 完成
        Read [Apple Docs][apple] and [Swift][].

        [APPLE]: https://developer.apple.com
        [apple]: https://duplicate.example.com
        [swift]: https://swift.org
        [备注]: 保留原文
        """
        let resolved = HCMarkdownLinkDefinitions.resolve(mixed)
        #expect(resolved.contains("[状态]: 完成"))
        #expect(resolved.contains("[备注]: 保留原文"))
        #expect(resolved.contains("[Apple Docs](https://developer.apple.com)"))
        #expect(resolved.contains("[Swift](https://swift.org)"))
        #expect(!resolved.contains("[APPLE]: https://developer.apple.com"))
        #expect(!resolved.contains("[apple]: https://duplicate.example.com"))
        #expect(!resolved.contains("[swift]: https://swift.org"))

        let mixedBlocks = MarkdownReader.parse(mixed, cacheResult: false)
        #expect(MarkdownStreamingParser().blocks(for: mixed) == mixedBlocks)
        #expect(mixedBlocks.contains { block in
            if case let .paragraph(_, text) = block { return text.contains("[状态]: 完成") }
            return false
        })
        #expect(mixedBlocks.contains { block in
            if case let .paragraph(_, text) = block { return text.contains("[备注]: 保留原文") }
            return false
        })

        // If growth budget blocks every expansion for a label, keep its definition intact
        let unexpandedByBudget = """
        See [x][big].

        [big]: https://example.com/very-long-destination-url
        """
        #expect(HCMarkdownLinkDefinitions.resolve(unexpandedByBudget, maxGrowthBytes: 0) == unexpandedByBudget)
    }

    // MARK: - TeX Prose Guard

    @Test("Distinguishes escaped natural-language prose from real LaTeX math")
    func texProseGuardPreventsFalsePositives() {
        // Natural-language prose inside escaped brackets/parens must NOT be treated as math
        #expect(HCTeXProseGuard.isProse("Storage constraints"))
        #expect(HCTeXProseGuard.isProse("Storage and delivery constraints"))
        #expect(HCTeXProseGuard.isProse("中文说明"))
        #expect(HCTeXProseGuard.isProse("the cat"))
        #expect(!HCTeXProseGuard.opensBracketMath(#"\[Storage constraints\]"#))
        #expect(!MarkdownReader.containsInlineMath(#"参数 \(Storage constraints\) 说明"#))
        #expect(!MarkdownReader.containsInlineMath(#"中文 \(注意事项\) 说明"#))

        let proseBlock = MarkdownReader.parse(#"\[Storage constraints\]"#, cacheResult: false)
        #expect(proseBlock == [.paragraph(id: 0, text: #"\[Storage constraints\]"#)])

        let inlineSegments = HCLaTeXMathFormatter.inlineSegments(in: #"note=\(Storage constraints\)"#)
        #expect(inlineSegments == [.text(#"note=\(Storage constraints\)"#)])

        // Genuine LaTeX expressions MUST stay math
        #expect(!HCTeXProseGuard.isProse("x"))
        #expect(!HCTeXProseGuard.isProse("dx dy"))
        #expect(!HCTeXProseGuard.isProse("sin x"))
        #expect(!HCTeXProseGuard.isProse(#"\frac{a}{b}"#))
        #expect(!HCTeXProseGuard.isProse("E = mc^2"))
        #expect(HCTeXProseGuard.opensBracketMath(#"\[x^2 + y^2 = z^2\]"#))
        #expect(MarkdownReader.containsInlineMath(#"公式 \(x^2 + 1\) 结果"#))
        #expect(MarkdownReader.containsInlineMath(#"混排 \(注意事项\) 与 $x^2$"#))
    }

    // MARK: - Ultra-Tall Image Top-Crop Policy

    @Test("Clamps ultra-tall screenshots below 0.4 aspect ratio and enables top-crop")
    func tallImageTopCropPolicy() {
        #expect(HCImageDisplayPolicy.isTallTopCropped(pixelWidth: 300, pixelHeight: 3000))
        #expect(HCImageDisplayPolicy.isTallTopCropped(pixelWidth: 399, pixelHeight: 1000))
        #expect(!HCImageDisplayPolicy.isTallTopCropped(pixelWidth: 400, pixelHeight: 1000))
        #expect(!HCImageDisplayPolicy.isTallTopCropped(pixelWidth: 1600, pixelHeight: 900))
        #expect(!HCImageDisplayPolicy.isTallTopCropped(pixelWidth: 0, pixelHeight: 1000))

        // Ultra-tall screenshot at maxHeight 260 must be >= 104pt wide and top-cropped
        let tall = HCImageDisplayPolicy.chatThumbnailLayout(
            pixelWidth: 300,
            pixelHeight: 3000,
            maxWidth: 240,
            maxHeight: 260
        )
        #expect(tall.cropsToTop == true)
        #expect(tall.size.width >= 104)
        #expect(tall.size.height == 260)

        // Normal portrait (240x420 -> aspect 0.57 >= 0.4) stays uncropped
        let portrait = HCImageDisplayPolicy.chatThumbnailLayout(
            pixelWidth: 240,
            pixelHeight: 420,
            maxWidth: 240,
            maxHeight: 260
        )
        #expect(portrait.cropsToTop == false)
        #expect(portrait.size == CGSize(width: 149, height: 260))

        // Invalid dimensions fall back safely without cropping
        let invalid = HCImageDisplayPolicy.chatThumbnailLayout(
            pixelWidth: .nan,
            pixelHeight: 0,
            maxWidth: 240,
            maxHeight: 260
        )
        #expect(invalid.cropsToTop == false)
        #expect(invalid.size == CGSize(width: 160, height: 110))
    }

    @Test("Bounds reference-link expansion growth to prevent memory amplification bombs")
    func referenceLinkExpansionRespectsGrowthBudget() {
        let longURL = "https://example.com/" + String(repeating: "a", count: 1_000)
        let refs = Array(repeating: "[x][big]", count: 500).joined(separator: " ")
        let input = "\(refs)\n\n[big]: \(longURL)"

        let resolved = HCMarkdownLinkDefinitions.resolve(input, maxGrowthBytes: 4_096)
        // Must stay strictly bounded near original input + budget instead of expanding to ~500 KiB.
        #expect(resolved.utf8.count <= input.utf8.count + 4_096)
        // First references expand while later references remain preserved verbatim once budget is exhausted.
        #expect(resolved.contains("[x](\(longURL))"))
        #expect(resolved.contains("[x][big]"))

        // Overly long URL definitions (> 8 KiB) are ignored safely.
        let hugeURL = "https://example.com/" + String(repeating: "z", count: HCMarkdownLinkDefinitions.maxDefinitionURLBytes + 1)
        #expect(HCMarkdownLinkDefinitions.parseDefinition("[huge]: \(hugeURL)") == nil)
    }

    @Test("Preserves generic type arguments colliding with short HTML tag names like Array<U> and Container<P>")
    func preservesCollidingGenericTypeArguments() {
        let prose = "Use Array<U>, Container<P>, Box<Q>, and Wrapper<A> with <u>underlined</u> and <span class=\"x\">kept</span>."
        let rewritten = HCMarkdownInlineHTML.rewrite(prose)
        #expect(rewritten.contains("Array<U>"))
        #expect(rewritten.contains("Container<P>"))
        #expect(rewritten.contains("Box<Q>"))
        #expect(rewritten.contains("Wrapper<A>"))
        #expect(rewritten.contains("underlined"))
        #expect(rewritten.contains("kept"))
        #expect(!rewritten.contains("<u>"))
        #expect(!rewritten.contains("<span"))
    }

    @Test("Resolves reference links whose display labels contain inline code spans")
    func referenceLinkWithInlineCodeInDisplayLabel() {
        let input = """
        Call [use `foo()`][api] and keep `[api]` literal inside code.

        [api]: https://example.com/api
        """
        let resolved = HCMarkdownLinkDefinitions.resolve(input)
        #expect(resolved.contains("[use `foo()`](https://example.com/api)"))
        #expect(resolved.contains("`[api]`"))
        #expect(!resolved.contains("[api]: https://example.com/api"))
    }

    @Test("HCAnswerParts resolves cross-part reference links/footnotes and keeps long <details> intact")
    func answerPartsPreservesCrossPartReferencesAndDetailsBlocks() {
        let filler = (1 ... 40).map { "第 \($0) 段正文内容用于把消息拉长超过分段阈值，确保会拆分为多个部分。" }.joined(separator: "\n\n")
        let refAndFootnoteDoc = """
        开头引用 [文档入口][docs] 以及脚注[^1]。

        \(filler)

        [^1]: 文末脚注说明。
        [docs]: https://example.com/docs
        """
        let refParts = HCAnswerParts.split(refAndFootnoteDoc)
        #expect(refParts.count >= 2)
        #expect(refParts.first?.markdown.contains("[文档入口](https://example.com/docs)") == true)
        #expect(refParts.first?.markdown.contains("¹") == true)
        #expect(refParts.last?.markdown.contains("文末脚注说明") == true)

        let longDetailsBody = (1 ... 30).map { "折叠内部第 \($0) 段较长详细说明，中间有空行隔开，绝不能被切分到两个不同行里。" }.joined(separator: "\n\n")
        let detailsDoc = """
        前置导语段落。

        <details>
        <summary>长详情块</summary>

        \(longDetailsBody)

        </details>

        \(filler)
        """
        let detailsParts = HCAnswerParts.split(detailsDoc)
        #expect(detailsParts.count >= 2)
        let partWithOpen = detailsParts.first { $0.markdown.contains("<details>") }
        #expect(partWithOpen?.markdown.contains("</details>") == true)

        // partIndex(ofMatch:in:) uses the exact same preprocessed coordinates as split()
        let matchPart = HCAnswerParts.partIndex(ofMatch: "文末脚注说明", in: refAndFootnoteDoc)
        #expect(matchPart == refParts.count - 1)
    }

    @Test("HCMarkdownDetails ignores literal </details> tags inside inline code and fenced code blocks")
    func detailsIgnoresCodeSpanAndFencedDetailsTags() {
        #expect(HCMarkdownDetails.depthDelta(in: "Use `</details>` or `<details>` as an example.") == 0)
        #expect(HCMarkdownDetails.depthDelta(in: "Close `</details>` then </details>") == -1)

        let raw = """
        <details>
        <summary>HTML 示例</summary>
        在行内写 `</details>` 不会提前结束：
        ```html
        <details><summary>Demo</summary></details>
        ```
        尾部正文仍在折叠内。
        </details>
        """
        let extracted = HCMarkdownDetails.extract(from: raw)
        #expect(extracted.summary == "HTML 示例")
        #expect(extracted.body.contains("`</details>`"))
        #expect(extracted.body.contains("<details><summary>Demo</summary></details>"))
        #expect(extracted.body.contains("尾部正文仍在折叠内。"))
    }
}
