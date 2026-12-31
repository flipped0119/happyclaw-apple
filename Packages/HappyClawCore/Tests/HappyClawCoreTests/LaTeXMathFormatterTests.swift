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
}
