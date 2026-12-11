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
}
