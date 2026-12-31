import Testing
@testable import HappyClawCore

struct LaTeXMathFormatterTests {
    @Test func formulaAtUTF8LimitIsFormattedAndCached() {
        let memo = TextMemo<String>()
        let tail = String(repeating: "中", count: 1_363)
        let source = #"\alpha "# + tail
        #expect(source.utf8.count == 4_096)
        #expect(HCLaTeXMathFormatter.canFormat(source))
        #expect(HCLaTeXMathFormatter.format(source, using: memo) == "α " + tail)
        #expect(memo.cachedValue(for: source) == "α " + tail)
    }

    @Test func oversizedFormulaKeepsSourceWithoutFormattingOrCaching() {
        let memo = TextMemo<String>()
        let tail = String(repeating: "中", count: 1_363) + "x"
        let source = #"\alpha "# + tail
        #expect(source.count < 4_096)
        #expect(source.utf8.count == 4_097)
        #expect(!HCLaTeXMathFormatter.canFormat(source))
        #expect(HCLaTeXMathFormatter.format(source, using: memo) == source)
        #expect(!memo.contains(source))
    }

    @Test func inlineSegmentsFormatDollarAndParenMathWhileIgnoringCodeAndCurrency() {
        let segments = HCLaTeXMathFormatter.inlineSegments(in: #"能量 $E = mc^2$ 与 \(\alpha + \beta\) 成立"#)
        #expect(segments == [
            .text("能量 "),
            .math(raw: "$E = mc^2$", formatted: "E = mc²"),
            .text(" 与 "),
            .math(raw: #"\(\alpha + \beta\)"#, formatted: "α + β"),
            .text(" 成立"),
        ])

        // Currency amounts never trigger math segmentation
        let currency = HCLaTeXMathFormatter.inlineSegments(in: "预算从 $100 到 $200 美元")
        #expect(currency == [.text("预算从 $100 到 $200 美元")])

        // Inline code spans protect shell variables while allowing adjacent real math
        let mixed = HCLaTeXMathFormatter.inlineSegments(in: "执行 `echo $HOME` 且满足 $x^2 > 0$")
        #expect(mixed == [
            .text("执行 `echo $HOME` 且满足 "),
            .math(raw: "$x^2 > 0$", formatted: "x² > 0"),
        ])
    }

    @Test func inlineSegmentsEnforceParagraphCountAndByteBudgets() {
        // Repeated short formulas cap at maximumInlineFormulaCount and keep the tail as literal text
        let countLimit = HCLaTeXMathFormatter.maximumInlineFormulaCount
        let many = String(repeating: "$x^2$ ", count: countLimit + 200)
        let manySegments = HCLaTeXMathFormatter.inlineSegments(in: many)
        let mathCount = manySegments.reduce(into: 0) { acc, seg in
            if case .math = seg { acc += 1 }
        }
        #expect(mathCount == countLimit)
        if case let .text(tail) = manySegments.last {
            #expect(tail.contains("$x^2$"))
        } else {
            Issue.record("Expected remaining formulas past count budget to stay literal text")
        }

        // Paragraphs exceeding maximumInlineInputBytes bypass inline math segmentation completely
        let oversizedParagraph = String(repeating: "a", count: HCLaTeXMathFormatter.maximumInlineInputBytes) + " $x^2$"
        #expect(oversizedParagraph.utf8.count > HCLaTeXMathFormatter.maximumInlineInputBytes)
        #expect(HCLaTeXMathFormatter.inlineSegments(in: oversizedParagraph) == [.text(oversizedParagraph)])

        // Cumulative formula source bytes across a paragraph cap at maximumInlineFormulaTotalBytes
        let chunkBody = String(repeating: "a", count: 3_000)
        let formula = "$\(chunkBody)$ "
        let multiLarge = String(repeating: formula, count: 8)
        #expect(multiLarge.utf8.count <= HCLaTeXMathFormatter.maximumInlineInputBytes)
        let largeSegments = HCLaTeXMathFormatter.inlineSegments(in: multiLarge)
        let largeMathCount = largeSegments.reduce(into: 0) { acc, seg in
            if case .math = seg { acc += 1 }
        }
        #expect(largeMathCount == HCLaTeXMathFormatter.maximumInlineFormulaTotalBytes / chunkBody.utf8.count)
        if case let .text(tail) = largeSegments.last {
            #expect(tail.contains(formula.trimmingCharacters(in: .whitespaces)))
        } else {
            Issue.record("Expected formulas past cumulative byte budget to stay literal text")
        }
    }

    @Test func inlineSegmentsProtectEscapedDollarsAndUnclosedLinkMarkers() {
        // Escaped `\$` inside a formula must NOT prematurely close the formula
        let escapedSegments = HCLaTeXMathFormatter.inlineSegments(in: #"价格 $a + \$5$ 元"#)
        #expect(escapedSegments.count == 3)
        if case let .math(raw, _) = escapedSegments[1] {
            #expect(raw == #"$a + \$5$"#)
        } else {
            Issue.record("Expected full formula containing escaped dollar to stay intact")
        }

        // Unclosed `$a \$` must not treat the escaped `\$` as a closing delimiter
        let unclosed = HCLaTeXMathFormatter.inlineSegments(in: #"未闭合 $a \$"#)
        #expect(unclosed == [.text(#"未闭合 $a \$"#)])

        // Thousands of unclosed `](` markers must finish linearly and still parse trailing math
        let adversarialLinks = String(repeating: "](", count: 4_000) + " $x^2$"
        let linkSegments = HCLaTeXMathFormatter.inlineSegments(in: adversarialLinks)
        #expect(linkSegments.contains(.math(raw: "$x^2$", formatted: "x²")))
    }
}
