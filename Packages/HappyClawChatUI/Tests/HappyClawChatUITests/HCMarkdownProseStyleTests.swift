import CoreGraphics
import Foundation
import HappyClawCore
import HappyClawDesignSystem
import SwiftUI
import Testing
@testable import HappyClawChatUI
#if canImport(UIKit)
import UIKit
#endif

@Suite("Markdown Prose Measure, Tracking & Formula Sizing")
struct HCMarkdownProseStyleTests {
    @Test("Wide-screen 680pt measure caps prose, headings, lists, quotes, math, while keeping code, tables, and images full width")
    func wideScreenMeasureClassification() {
        #expect(HCMarkdownProseStyle.readingMeasure == 680)
        #expect(HCMarkdownProseStyle.effectiveProseWidth(proposedWidth: 1024) == 680)
        #expect(HCMarkdownProseStyle.effectiveProseWidth(proposedWidth: 390) == 390)

        #expect(HCMarkdownProseStyle.capsMeasure(for: .paragraph(id: 0, text: "普通长段落阅读内容")))
        #expect(HCMarkdownProseStyle.capsMeasure(for: .paragraph(id: 1, text: "带公式的段落 $a^2 + b^2 = c^2$")))
        #expect(HCMarkdownProseStyle.capsMeasure(for: .paragraph(id: 2, text: "行内代码示例 `![diagram](x.png)` 和 `<img src=x>`")))
        #expect(HCMarkdownProseStyle.capsMeasure(for: .heading(id: 3, level: 1, text: "标题")))
        #expect(HCMarkdownProseStyle.capsMeasure(for: .bullet(id: 4, text: "列表项")))
        #expect(HCMarkdownProseStyle.capsMeasure(for: .numbered(id: 5, index: "1", text: "编号项")))
        #expect(HCMarkdownProseStyle.capsMeasure(for: .task(id: 6, checked: false, text: "待办项")))
        #expect(HCMarkdownProseStyle.capsMeasure(for: .blockquote(id: 7, text: "引用块")))
        #expect(HCMarkdownProseStyle.capsMeasure(for: .math(id: 8, source: "E = mc^2")))

        // Full-width blocks
        #expect(!HCMarkdownProseStyle.capsMeasure(for: .codeBlock(id: 9, language: "swift", code: "let x = 1")))
        #expect(!HCMarkdownProseStyle.capsMeasure(for: .table(id: 10, headers: ["A", "B"], rows: [["1", "2"]])))
        #expect(!HCMarkdownProseStyle.capsMeasure(for: .image(id: 11, alt: "图", source: .workspace("a.png"))))
        #expect(!HCMarkdownProseStyle.capsMeasure(for: .paragraph(id: 12, text: "内嵌内容图 ![pic](https://example.com/a.png)")))
        #expect(!HCMarkdownProseStyle.capsMeasure(for: .paragraph(id: 13, text: "HTML 图 <img src=\"a.png\" />")))
    }

    @Test("Size-tuned tracking tightens large headings, opens small captions, keeps code strictly zero, and headings keep top-heavy rhythm")
    func typographyTrackingAndHeadingRhythm() {
        let h1 = HCMarkdownProseStyle.Level.heading1.trackingPoints(textScale: 1)
        let h2 = HCMarkdownProseStyle.Level.heading2.trackingPoints(textScale: 1)
        let body = HCMarkdownProseStyle.Level.body.trackingPoints(textScale: 1)
        let caption = HCMarkdownProseStyle.Level.caption.trackingPoints(textScale: 1)
        let code = HCMarkdownProseStyle.Level.code.trackingPoints(textScale: 1.5)

        #expect(h1 < h2)
        #expect(h2 < body)
        #expect(body < 0)
        #expect(caption > 0)
        #expect(code == 0)

        // Tracking scales proportionally with text scale
        #expect(HCMarkdownProseStyle.Level.heading1.trackingPoints(textScale: 1.5) < h1)
        #expect(HCMarkdownProseStyle.Level.caption.trackingPoints(textScale: 1.5) > caption)

        // Top-heavy heading rhythm: top padding strictly exceeds bottom padding
        for level in 1 ... 4 {
            #expect(HCMarkdownProseStyle.headingTopPadding(level: level) > HCMarkdownProseStyle.headingBottomPadding(level: level))
        }
        #expect(HCMarkdownProseStyle.headingTopPadding(level: 1) > HCMarkdownProseStyle.headingTopPadding(level: 3))
    }

    @Test("Inline and block formula metrics recalculate size, baseline, and identity when DynamicTypeSize or in-app textSize changes")
    func formulaMetricsRespondToDynamicTypeAndInAppTextSize() {
        let standard = HCFormulaMetrics.resolve(basePointSize: 17, dynamicTypeSize: .large, textSize: .standard, isBlock: false)
        let dynamicLarge = HCFormulaMetrics.resolve(basePointSize: 17, dynamicTypeSize: .xxxLarge, textSize: .standard, isBlock: false)
        let appLarge = HCFormulaMetrics.resolve(basePointSize: 17, dynamicTypeSize: .large, textSize: .extraLarge, isBlock: false)
        let appCompact = HCFormulaMetrics.resolve(basePointSize: 17, dynamicTypeSize: .large, textSize: .compact, isBlock: false)
        let blockStandard = HCFormulaMetrics.resolve(basePointSize: 17, dynamicTypeSize: .large, textSize: .standard, isBlock: true)
        let blockA11y = HCFormulaMetrics.resolve(basePointSize: 17, dynamicTypeSize: .accessibility2, textSize: .standard, isBlock: true)

        #expect(dynamicLarge.pointSize > standard.pointSize)
        #expect(dynamicLarge.minLineHeight > standard.minLineHeight)
        #expect(dynamicLarge.identityKey != standard.identityKey)

        #expect(appLarge.pointSize > standard.pointSize)
        #expect(appCompact.pointSize < standard.pointSize)
        #expect(appLarge.identityKey != standard.identityKey)

        // Inline formulas carry non-zero optical baseline adjustment scaling with size
        #expect(standard.baselineOffset <= 0)
        #expect(dynamicLarge.baselineOffset <= standard.baselineOffset)

        // Block formulas also scale immediately on Dynamic Type changes
        #expect(blockStandard.pointSize > standard.pointSize)
        #expect(blockA11y.pointSize > blockStandard.pointSize)
        #expect(blockA11y.minLineHeight > blockStandard.minLineHeight)
        #expect(blockA11y.identityKey != blockStandard.identityKey)
    }

    @Test("Inline attributed text formats inline formulas, resets code tracking to zero, and updates on size changes")
    func inlineAttributedTextResizesFormulasAndResetsCodeTracking() {
        let standardPalette = HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false, textSize: .standard)
        let largePalette = HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false, textSize: .extraLarge)

        let raw = "设 `x` 满足 $x^2 + \\alpha = 1$"
        let standardAttr = HCFormulaMetrics.inlineAttributedText(
            raw,
            basePointSize: 17,
            dynamicTypeSize: .large,
            palette: standardPalette,
            cacheResult: false
        )
        let dynamicAttr = HCFormulaMetrics.inlineAttributedText(
            raw,
            basePointSize: 17,
            dynamicTypeSize: .xxxLarge,
            palette: standardPalette,
            cacheResult: false
        )
        let appLargeAttr = HCFormulaMetrics.inlineAttributedText(
            raw,
            basePointSize: 17,
            dynamicTypeSize: .large,
            palette: largePalette,
            cacheResult: false
        )

        #expect(String(standardAttr.characters).contains("x² + α = 1"))
        #expect(String(dynamicAttr.characters).contains("x² + α = 1"))
        #expect(standardAttr != dynamicAttr)
        #expect(standardAttr != appLargeAttr)

        // Inline code run explicitly resets tracking to 0
        var sawCodeRun = false
        for run in standardAttr.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                sawCodeRun = true
                #expect(run.tracking == 0)
            }
        }
        #expect(sawCodeRun)

        // Formula run carries explicit baseline offset and neutral tracking
        var sawMathRun = false
        for run in standardAttr.runs {
            let slice = String(standardAttr[run.range].characters)
            if slice.contains("x²") {
                sawMathRun = true
                #expect(run.tracking == 0)
                #expect(run.baselineOffset != nil)
            }
        }
        #expect(sawMathRun)
    }

    @Test("Inline math preserves spanning Markdown emphasis and links in SwiftUI AttributedString")
    func inlineMathPreservesSpanningEmphasisAndLinks() throws {
        let palette = HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false, textSize: .standard)
        let boldAttr = HCFormulaMetrics.inlineAttributedText(
            "**能量 $E = mc^2$ 守恒**",
            basePointSize: 17,
            dynamicTypeSize: .large,
            palette: palette,
            cacheResult: false
        )
        let boldPlain = String(boldAttr.characters)
        #expect(boldPlain == "能量 E = mc² 守恒")
        #expect(!boldPlain.contains("**"))
        for run in boldAttr.runs {
            #expect(run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
        }

        let linkAttr = HCFormulaMetrics.inlineAttributedText(
            "[公式 $x^2$](https://example.com)",
            basePointSize: 17,
            dynamicTypeSize: .large,
            palette: palette,
            cacheResult: false
        )
        let linkPlain = String(linkAttr.characters)
        #expect(linkPlain == "公式 x²")
        let expectedURL = try #require(URL(string: "https://example.com"))
        for run in linkAttr.runs {
            #expect(run.link == expectedURL)
        }

        // Dollars inside Markdown link destinations must never be masked or corrupted
        let urlWithDollars = "[文档](https://example.com/$foo$/index)"
        let urlAttr = HCFormulaMetrics.inlineAttributedText(
            urlWithDollars,
            basePointSize: 17,
            dynamicTypeSize: .large,
            palette: palette,
            cacheResult: false
        )
        #expect(String(urlAttr.characters) == "文档")
        let expectedDollarURL = try #require(URL(string: "https://example.com/$foo$/index"))
        #expect(urlAttr.runs.first?.link == expectedDollarURL)

        // Dollars inside bare URLs must preserve the full URL and still render neighboring math
        let bareURLAttr = HCFormulaMetrics.inlineAttributedText(
            "见 https://example.com/$foo$/index 和 $x^2$",
            basePointSize: 17,
            dynamicTypeSize: .large,
            palette: palette,
            cacheResult: false
        )
        #expect(String(bareURLAttr.characters) == "见 https://example.com/$foo$/index 和 x²")
        let bareURLLink = bareURLAttr.runs.compactMap(\.link).first
        #expect(bareURLLink == expectedDollarURL)

        // HTML character entities decoding to the default placeholder token must not collide
        let entityCollision = "&#xE000;HCMATH0&#xE002; 和 $x^2$"
        let entityAttr = HCFormulaMetrics.inlineAttributedText(
            entityCollision,
            basePointSize: 17,
            dynamicTypeSize: .large,
            palette: palette,
            cacheResult: false
        )
        let entityPlain = String(entityAttr.characters)
        #expect(entityPlain == "\u{E000}HCMATH0\u{E002} 和 x²")
    }

    @Test("Single-pass placeholder scan and rebuild stay linear, detect duplicates/missing tokens, and honor paragraph budgets")
    func inlineMathSinglePassPlaceholderLocationAndBudgetStayLinear() throws {
        let prefix = "\u{E000}HCMATH"
        let total = 2_000
        var synthetic = ""
        synthetic.reserveCapacity(total * 24)
        var replacements: [(placeholder: String, formatted: String)] = []
        replacements.reserveCapacity(total)
        for i in 0 ..< total {
            let token = "\(prefix)\(i)\u{E002}"
            synthetic.append("🚀中\(token) ")
            replacements.append((token, "x\(i)"))
        }

        // Single-pass UnicodeScalar & UTF-16 NSString range scanners locate all 2,000 placeholders accurately
        let scalarMatches = try #require(
            HCFormulaMetrics.locateUniquePlaceholders(in: synthetic.unicodeScalars, prefix: prefix, expectedCount: total)
        )
        #expect(scalarMatches.count == total)
        #expect(scalarMatches.first?.replacementIndex == 0)
        #expect(scalarMatches.last?.replacementIndex == total - 1)
        #expect(String(synthetic[scalarMatches[42].range]) == "\(prefix)42\u{E002}")

        let nsMatches = try #require(
            HCFormulaMetrics.locateUniquePlaceholderNSRanges(in: synthetic, prefix: prefix, expectedCount: total)
        )
        #expect(nsMatches.count == total)
        let nsSynthetic = synthetic as NSString
        #expect(nsSynthetic.substring(with: nsMatches[0].range) == "\(prefix)0\u{E002}")
        #expect(nsSynthetic.substring(with: nsMatches[total - 1].range) == "\(prefix)\(total - 1)\u{E002}")

        // Duplicate, missing, leading-zero, and out-of-range tokens are rejected cleanly
        #expect(HCFormulaMetrics.locateUniquePlaceholders(
            in: "\(prefix)0\u{E002} \(prefix)0\u{E002}".unicodeScalars,
            prefix: prefix,
            expectedCount: 1
        ) == nil)
        #expect(HCFormulaMetrics.locateUniquePlaceholders(
            in: "\(prefix)0\u{E002}".unicodeScalars,
            prefix: prefix,
            expectedCount: 2
        ) == nil)
        #expect(HCFormulaMetrics.locateUniquePlaceholders(
            in: "\(prefix)00\u{E002}".unicodeScalars,
            prefix: prefix,
            expectedCount: 1
        ) == nil)
        #expect(HCFormulaMetrics.locateUniquePlaceholders(
            in: "\(prefix)99\u{E002}".unicodeScalars,
            prefix: prefix,
            expectedCount: 1
        ) == nil)

        // Single-pass AttributedString rebuild replaces 2,000 tokens cleanly
        let palette = HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false, textSize: .standard)
        let metrics = HCFormulaMetrics.resolve(basePointSize: 17, dynamicTypeSize: .large, textSize: .standard)
        let attrSource = AttributedString(synthetic)
        let attrMatches = try #require(
            HCFormulaMetrics.locateUniquePlaceholders(in: attrSource.unicodeScalars, prefix: prefix, expectedCount: total)
        )
        let rebuilt = HCFormulaMetrics.replacingPlaceholders(
            in: attrSource,
            matches: attrMatches,
            replacements: replacements,
            metrics: metrics
        )
        let rebuiltText = String(rebuilt.characters)
        #expect(!rebuiltText.contains("\u{E000}"))
        #expect(rebuiltText.contains("🚀中x0 "))
        #expect(rebuiltText.contains("🚀中x\(total - 1) "))

        // End-to-end repeated `$x^2$ ` input honors paragraph budget without leaking placeholders
        let repeated = String(repeating: "$x^2$ ", count: 2_500)
        let attr = HCFormulaMetrics.inlineAttributedText(
            repeated,
            basePointSize: 17,
            dynamicTypeSize: .large,
            palette: palette,
            cacheResult: false
        )
        let plain = String(attr.characters)
        #expect(!plain.contains("\u{E000}"))
        #expect(plain.contains("x²"))
        #expect(plain.contains("$x^2$"))

        // Adversarial PUA prefix flooding still picks a bounded fixed-width prefix in O(n)
        let adversarialPUA = "\u{E000}HCMATH" + String(repeating: "\u{E001}", count: 4_000) + " $x^2$"
        let maskedPUA = try #require(HCFormulaMetrics.maskInlineMath(adversarialPUA))
        #expect(maskedPUA.prefix.utf8.count <= 32)
        #expect(!adversarialPUA.contains(maskedPUA.prefix))
    }

    #if canImport(UIKit)
    @Test("HCNativeProseText preserves spanning Markdown emphasis, link URLs with dollars, and avoids entity collisions")
    @MainActor
    func nativeProseInlineMathPreservesSpanningEmphasisAndLinks() throws {
        let palette = HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false, textSize: .standard)
        let style = HCNativeProseStyle(palette: palette, category: .large)

        let boldText = HCNativeProseText.build([
            .paragraph(id: 0, text: "**能量 $E = mc^2$ 守恒**"),
        ], style: style)
        #expect(boldText.string == "能量 E = mc² 守恒")
        let mathRange = (boldText.string as NSString).range(of: "E = mc²")
        #expect(mathRange.location != NSNotFound)
        let mathFont = boldText.attribute(.font, at: mathRange.location, effectiveRange: nil) as? UIFont
        #expect(mathFont?.fontDescriptor.symbolicTraits.contains(.traitBold) == true)

        let linkText = HCNativeProseText.build([
            .paragraph(id: 1, text: "[公式 $x^2$](https://example.com)"),
        ], style: style)
        #expect(linkText.string == "公式 x²")
        let expectedURL = try #require(URL(string: "https://example.com"))
        let linkMathRange = (linkText.string as NSString).range(of: "x²")
        #expect(linkMathRange.location != NSNotFound)
        let linkAttr = linkText.attribute(.hcLink, at: linkMathRange.location, effectiveRange: nil) as? URL
        #expect(linkAttr == expectedURL)

        let dollarURLText = HCNativeProseText.build([
            .paragraph(id: 2, text: "[文档](https://example.com/$foo$/index)"),
        ], style: style)
        #expect(dollarURLText.string == "文档")
        let expectedDollarURL = try #require(URL(string: "https://example.com/$foo$/index"))
        #expect(dollarURLText.attribute(.hcLink, at: 0, effectiveRange: nil) as? URL == expectedDollarURL)

        let bareDollarURLText = HCNativeProseText.build([
            .paragraph(id: 20, text: "见 https://example.com/$foo$/index 和 $x^2$"),
        ], style: style)
        #expect(bareDollarURLText.string == "见 https://example.com/$foo$/index 和 x²")
        let bareURLRange = (bareDollarURLText.string as NSString).range(of: "https://example.com/$foo$/index")
        #expect(bareURLRange.location != NSNotFound)
        #expect(bareDollarURLText.attribute(.hcLink, at: bareURLRange.location, effectiveRange: nil) as? URL == expectedDollarURL)

        let entityText = HCNativeProseText.build([
            .paragraph(id: 3, text: "&#xE000;HCMATH0&#xE002; 和 $x^2$"),
        ], style: style)
        #expect(entityText.string == "\u{E000}HCMATH0\u{E002} 和 x²")

        // 4-byte emoji before inline math exercises UTF-16 NSRange alignment in the single-pass rebuild
        let emojiMathText = HCNativeProseText.build([
            .paragraph(id: 4, text: "🚀 能量 $E = mc^2$ 与 🧮 $x^2$"),
        ], style: style)
        #expect(emojiMathText.string == "🚀 能量 E = mc² 与 🧮 x²")
        let secondMathRange = (emojiMathText.string as NSString).range(of: "x²")
        #expect(secondMathRange.location != NSNotFound)
        #expect(emojiMathText.attribute(.baselineOffset, at: secondMathRange.location, effectiveRange: nil) != nil)

        // Repeated formulas respect paragraph budget and never leak placeholders
        let repeatedText = HCNativeProseText.build([
            .paragraph(id: 5, text: String(repeating: "$x^2$ ", count: 300)),
        ], style: style)
        #expect(!repeatedText.string.contains("\u{E000}"))
        #expect(repeatedText.string.contains("x²"))
        #expect(repeatedText.string.contains("$x^2$"))
    }
    #endif

    #if canImport(UIKit)
    @Test("HCNativeProseText applies tracking to prose, zero kern to inline code, and dynamically resizes inline math")
    @MainActor
    func nativeProseTypographyAndInlineMathDynamicSize() {
        let standardPalette = HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false, textSize: .standard)
        let standardStyle = HCNativeProseStyle(palette: standardPalette, category: .large)
        let largeStyle = HCNativeProseStyle(palette: standardPalette, category: .extraExtraExtraLarge)

        let textStandard = HCNativeProseText.build([
            .heading(id: 0, level: 1, text: "公式 $E = mc^2$ 与 `code`"),
        ], style: standardStyle)
        let textLarge = HCNativeProseText.build([
            .heading(id: 0, level: 1, text: "公式 $E = mc^2$ 与 `code`"),
        ], style: largeStyle)

        #expect(textStandard.string.contains("E = mc²"))
        let mathRangeStd = (textStandard.string as NSString).range(of: "E = mc²")
        let mathRangeLarge = (textLarge.string as NSString).range(of: "E = mc²")
        let fontStd = textStandard.attribute(.font, at: mathRangeStd.location, effectiveRange: nil) as? UIFont
        let fontLarge = textLarge.attribute(.font, at: mathRangeLarge.location, effectiveRange: nil) as? UIFont
        #expect((fontLarge?.pointSize ?? 0) > (fontStd?.pointSize ?? 0))
        #expect(textStandard.attribute(.baselineOffset, at: mathRangeStd.location, effectiveRange: nil) != nil)
        #expect((textStandard.attribute(.kern, at: mathRangeStd.location, effectiveRange: nil) as? NSNumber)?.doubleValue == 0)

        let codeRange = (textStandard.string as NSString).range(of: "code")
        #expect((textStandard.attribute(.kern, at: codeRange.location, effectiveRange: nil) as? NSNumber)?.doubleValue == 0)

        let headingRange = (textStandard.string as NSString).range(of: "公式")
        let headingKern = (textStandard.attribute(.kern, at: headingRange.location, effectiveRange: nil) as? NSNumber)?.doubleValue ?? 0
        #expect(headingKern < 0)
    }
    #endif
}
