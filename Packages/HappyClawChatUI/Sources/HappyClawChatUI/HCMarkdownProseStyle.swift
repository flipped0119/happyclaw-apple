import Foundation
import HappyClawCore
import HappyClawDesignSystem
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Wide-screen reading column measure (760 pt, matching the unified centered chat column),
/// size-tuned typography tracking, top-heavy heading rhythm, and Dynamic Type–responsive formula
/// metrics for chat Markdown rendering.
public enum HCMarkdownProseStyle {
    /// Comfortable maximum reading column width in points for wide iPad and macOS viewports.
    /// Aligned with `HCReadingColumnPolicy.defaultContentMaxWidth` (760 pt) so prose fills the
    /// centered reading column evenly without a left-biased dead zone on the right.
    /// Narrower phone / split-view columns naturally offer less width, so the cap is a no-op there.
    public static let readingMeasure: CGFloat = 760

    /// Semantic prose hierarchy used to compute size-tuned tracking.
    public enum Level: Sendable, Equatable, CaseIterable {
        case heading1
        case heading2
        case heading3
        case heading4
        case body
        case quote
        case caption
        case code

        public var basePointSize: CGFloat {
            switch self {
            case .heading1: 21
            case .heading2: 19
            case .heading3: 18
            case .heading4: 17
            case .body: 17
            case .quote: 15
            case .caption: 12
            case .code: 13
            }
        }

        /// Size-tuned letter spacing in `em`: large headings tighten slightly, small captions open
        /// slightly for legibility, and monospaced code stays strictly at `0`.
        public var trackingEm: CGFloat {
            switch self {
            case .heading1: -0.022
            case .heading2: -0.018
            case .heading3: -0.014
            case .heading4: -0.010
            case .body: -0.005
            case .quote: -0.004
            case .caption: 0.015
            case .code: 0
            }
        }

        /// Letter spacing in points scaled by `textScale` (`1.0` at default size).
        public func trackingPoints(textScale: CGFloat = 1) -> CGFloat {
            guard self != .code else { return 0 }
            let safeScale = textScale.isFinite ? min(max(textScale, 0.5), 3.0) : 1
            return trackingEm * basePointSize * safeScale
        }

        public static func heading(_ level: Int) -> Level {
            switch level {
            case 1: .heading1
            case 2: .heading2
            case 3: .heading3
            default: .heading4
            }
        }
    }

    // Precompiled once: `capsMeasure` runs during view evaluation and must never rebuild regexes.
    private static let inlineCodeRegex = try? NSRegularExpression(pattern: "`[^`\\n]*`")
    private static let rawHTMLImageRegex = try? NSRegularExpression(pattern: "<img\\b", options: [.caseInsensitive])
    private static let markdownImageRegex = try? NSRegularExpression(
        pattern: #"!\[[^\]]*\](?:[ \t]*\(([^)]*)\)|[ \t]*\[([^\]]*)\])"#
    )

    /// Top-heavy heading padding so each heading sits visually closer to the body text it introduces
    /// than to the preceding block.
    public static func headingTopPadding(level: Int) -> CGFloat {
        switch level {
        case 1: 12
        case 2: 10
        case 3: 8
        default: 6
        }
    }

    public static func headingBottomPadding(level: Int) -> CGFloat {
        switch level {
        case 1, 2: 2
        default: 0
        }
    }

    /// Deterministic Dynamic Type scale factor (`1.0` at `.large`) shared across iOS and macOS.
    public static func dynamicTypeScale(for size: DynamicTypeSize) -> CGFloat {
        switch size {
        case .xSmall: 0.82
        case .small: 0.88
        case .medium: 0.94
        case .large: 1.00
        case .xLarge: 1.12
        case .xxLarge: 1.24
        case .xxxLarge: 1.35
        case .accessibility1: 1.55
        case .accessibility2: 1.75
        case .accessibility3: 1.95
        case .accessibility4: 2.15
        case .accessibility5: 2.35
        @unknown default: 1.00
        }
    }

    /// Combined reading scale from system Dynamic Type and in-app reading size preference.
    public static func effectiveTextScale(
        dynamicTypeSize: DynamicTypeSize,
        textSize: HCTextSizeScale
    ) -> CGFloat {
        dynamicTypeScale(for: dynamicTypeSize) * CGFloat(textSize.multiplier)
    }

    /// Effective prose column width for a proposed container width.
    public static func effectiveProseWidth(proposedWidth: CGFloat) -> CGFloat {
        guard proposedWidth.isFinite, proposedWidth > 0 else { return proposedWidth }
        return min(proposedWidth, readingMeasure)
    }

    /// Whether a parsed `MarkdownBlock` should wrap at `readingMeasure` on wide viewports.
    ///
    /// Prose paragraphs, headings, lists, task rows, quotes, dividers, and math blocks stay inside
    /// the 680 pt reading column. Code blocks, GFM tables, and content images stay full width.
    public static func capsMeasure(for block: MarkdownBlock) -> Bool {
        switch block {
        case .codeBlock, .table, .image:
            return false
        case let .paragraph(_, text):
            return !containsNonFormulaImage(in: text)
        case .heading, .bullet, .numbered, .task, .blockquote, .alert, .details, .divider, .math:
            return true
        }
    }

    /// True when `markdown` contains a non-formula Markdown image or raw `<img>` tag outside inline code.
    public static func containsNonFormulaImage(in markdown: String) -> Bool {
        guard markdown.contains("![") || markdown.contains("<img") || markdown.contains("<IMG") else {
            return false
        }
        let prose: String
        if let inlineCodeRegex {
            prose = inlineCodeRegex.stringByReplacingMatches(
                in: markdown,
                range: NSRange(markdown.startIndex..., in: markdown),
                withTemplate: ""
            )
        } else {
            prose = markdown
        }
        let fullRange = NSRange(prose.startIndex..., in: prose)
        if let rawHTMLImageRegex, rawHTMLImageRegex.firstMatch(in: prose, range: fullRange) != nil {
            return true
        }
        guard let markdownImageRegex else { return true }
        let ns = prose as NSString
        for match in markdownImageRegex.matches(in: prose, range: fullRange) {
            let inlineRange = match.range(at: 1)
            if inlineRange.location != NSNotFound {
                let destination = ns.substring(with: inlineRange).trimmingCharacters(in: .whitespacesAndNewlines)
                if destination.lowercased().hasPrefix("happyclaw-math:") {
                    continue
                }
            }
            return true
        }
        return false
    }
}

/// Constrains child layout width to `maxWidth` without forcing narrow children to expand.
/// Preserves leading alignment inside wide chat columns while leaving short bubbles untouched.
public struct HCMaxWidthLayout: Layout {
    public let maxWidth: CGFloat

    public init(maxWidth: CGFloat = HCMarkdownProseStyle.readingMeasure) {
        self.maxWidth = maxWidth
    }

    public func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let cappedProposal = ProposedViewSize(
            width: proposal.width.map { min($0, maxWidth) },
            height: proposal.height
        )
        return subview.sizeThatFits(cappedProposal)
    }

    public func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let subview = subviews.first else { return }
        let cappedProposal = ProposedViewSize(
            width: min(bounds.width, maxWidth),
            height: proposal.height
        )
        subview.place(at: bounds.origin, anchor: .topLeading, proposal: cappedProposal)
    }
}

public struct HCProseMeasureModifier: ViewModifier {
    public let enabled: Bool
    public let maxWidth: CGFloat

    public init(enabled: Bool, maxWidth: CGFloat = HCMarkdownProseStyle.readingMeasure) {
        self.enabled = enabled
        self.maxWidth = maxWidth
    }

    public func body(content: Content) -> some View {
        if enabled {
            HCMaxWidthLayout(maxWidth: maxWidth) {
                content
            }
        } else {
            content
        }
    }
}

public extension View {
    func hcProseMeasure(
        enabled: Bool = true,
        maxWidth: CGFloat = HCMarkdownProseStyle.readingMeasure
    ) -> some View {
        modifier(HCProseMeasureModifier(enabled: enabled, maxWidth: maxWidth))
    }
}

// MARK: - Dynamic Type & In-App Text Size Responsive Formula Metrics

/// Resolved point size, baseline alignment offset, and cache identity for inline and block formulas.
/// Changes whenever system `DynamicTypeSize` or in-app `HCTextSizeScale` changes so rendered math
/// immediately recalculates its size and baseline.
public struct HCFormulaMetrics: Sendable, Equatable {
    public let pointSize: CGFloat
    public let baselineOffset: CGFloat
    public let minLineHeight: CGFloat
    public let identityKey: String

    public static func resolve(
        basePointSize: CGFloat,
        dynamicTypeSize: DynamicTypeSize,
        textSize: HCTextSizeScale,
        isBlock: Bool = false
    ) -> HCFormulaMetrics {
        let scale = HCMarkdownProseStyle.effectiveTextScale(
            dynamicTypeSize: dynamicTypeSize,
            textSize: textSize
        )
        let opticalFactor: CGFloat = isBlock ? 1.10 : 1.02
        let rawSize = basePointSize * scale * opticalFactor
        let clampedSize = min(max(rawSize, 11), 48)
        let roundedSize = (clampedSize * 2).rounded() / 2
        // Subtle optical baseline lift keeps Unicode math superscripts/operators centered with prose x-height.
        let baseline: CGFloat = isBlock ? 0 : -((roundedSize * 0.03 * 2).rounded() / 2)
        let lineHeight = ceil(roundedSize * 1.32)
        let key = "math|\(isBlock ? "b" : "i")|\(Int((roundedSize * 10).rounded()))|\(Int((baseline * 10).rounded()))|\(textSize.rawValue)"
        return HCFormulaMetrics(
            pointSize: roundedSize,
            baselineOffset: baseline,
            minLineHeight: lineHeight,
            identityKey: key
        )
    }

    struct MaskedInlineMath {
        let prefix: String
        let maskedMarkdown: String
        let replacements: [(placeholder: String, formatted: String)]
        let rawLatex: [String]
    }

    private static let placeholderTerminatorScalar = Unicode.Scalar(0xE002)
    private static let maxPlaceholderPrefixAttempts = 8

    private static func stableHash64(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01b3
        }
        return hash
    }

    /// Replaces inline math segments with collision-free, fixed-width Private Use Area tokens so
    /// surrounding Markdown emphasis (`**... $x$ ...**`) and links (`[... $x$ ...](url)`) parse
    /// intact before restoring styled formula runs. Bounded attempts + fixed-width hashed nonces
    /// guarantee O(n) time and O(1) prefix length even on adversarial PUA inputs.
    static func maskInlineMath(_ raw: String, avoiding decodedText: String? = nil) -> MaskedInlineMath? {
        guard raw.utf8.count <= HCLaTeXMathFormatter.maximumInlineInputBytes,
              MarkdownReader.containsInlineMath(raw)
        else { return nil }
        let segments = HCLaTeXMathFormatter.inlineSegments(in: raw)
        guard segments.contains(where: { if case .math = $0 { return true }; return false }) else {
            return nil
        }
        let baseHash = stableHash64(raw)
        var chosenPrefix: String?
        for attempt in 0 ..< maxPlaceholderPrefixAttempts {
            let candidate: String
            if attempt == 0 {
                candidate = "\u{E000}HCMATH"
            } else {
                let nonce = String(baseHash &+ UInt64(attempt), radix: 16)
                candidate = "\u{E000}HCM\(nonce)_"
            }
            if !raw.contains(candidate), decodedText?.contains(candidate) != true {
                chosenPrefix = candidate
                break
            }
        }
        guard let prefix = chosenPrefix else { return nil }
        var masked = ""
        masked.reserveCapacity(raw.utf8.count)
        var replacements: [(placeholder: String, formatted: String)] = []
        var rawLatex: [String] = []
        for segment in segments {
            switch segment {
            case let .text(chunk):
                masked.append(chunk)
            case let .math(raw, formatted):
                let token = "\(prefix)\(replacements.count)\u{E002}"
                masked.append(token)
                replacements.append((token, formatted))
                rawLatex.append(HCLaTeXMathFormatter.stripDelimiters(raw))
            }
        }
        return MaskedInlineMath(prefix: prefix, maskedMarkdown: masked, replacements: replacements, rawLatex: rawLatex)
    }

    /// Single-pass O(n) scan over Unicode scalars that locates every placeholder token
    /// (`<prefix><index>\u{E002}`) and verifies each expected index `0..<expectedCount`
    /// appears strictly once. Works uniformly on both `String.unicodeScalars` and
    /// `AttributedString.unicodeScalars` across macOS 15+ and iOS 26+.
    static func locateUniquePlaceholders<Scalars: Collection>(
        in scalars: Scalars,
        prefix: String,
        expectedCount: Int
    ) -> [(range: Range<Scalars.Index>, replacementIndex: Int)]? where Scalars.Element == Unicode.Scalar {
        guard expectedCount > 0 else { return [] }
        let prefixScalars = Array(prefix.unicodeScalars)
        guard let firstPrefixScalar = prefixScalars.first,
              let terminatorScalar = placeholderTerminatorScalar
        else { return nil }

        var seen = Array(repeating: false, count: expectedCount)
        var matches: [(range: Range<Scalars.Index>, replacementIndex: Int)] = []
        matches.reserveCapacity(expectedCount)

        let end = scalars.endIndex
        var idx = scalars.startIndex

        while idx < end {
            guard scalars[idx] == firstPrefixScalar else {
                idx = scalars.index(after: idx)
                continue
            }
            var cursor = idx
            var matchedPrefix = true
            for scalar in prefixScalars {
                if cursor == end || scalars[cursor] != scalar {
                    matchedPrefix = false
                    break
                }
                cursor = scalars.index(after: cursor)
            }
            guard matchedPrefix else {
                idx = scalars.index(after: idx)
                continue
            }

            let digitStart = cursor
            var parsedIndex = 0
            var digitCount = 0
            var leadingZeroInvalid = false
            var outOfRange = false
            while cursor < end {
                let v = scalars[cursor].value
                guard v >= 0x30, v <= 0x39 else { break }
                if digitCount == 1, parsedIndex == 0 {
                    leadingZeroInvalid = true
                }
                if !outOfRange {
                    let digit = Int(v - 0x30)
                    let (mul, o1) = parsedIndex.multipliedReportingOverflow(by: 10)
                    let (sum, o2) = mul.addingReportingOverflow(digit)
                    if o1 || o2 || sum >= expectedCount {
                        outOfRange = true
                    } else {
                        parsedIndex = sum
                    }
                }
                digitCount += 1
                cursor = scalars.index(after: cursor)
            }

            var matchedTerminator = false
            if digitCount > 0, !leadingZeroInvalid, !outOfRange, cursor < end, scalars[cursor] == terminatorScalar {
                cursor = scalars.index(after: cursor)
                matchedTerminator = true
            }

            if matchedTerminator {
                if seen[parsedIndex] {
                    return nil
                }
                seen[parsedIndex] = true
                matches.append((range: idx ..< cursor, replacementIndex: parsedIndex))
                idx = cursor
            } else {
                // `prefix` begins with `\u{E000}` and never repeats `\u{E000}` internally, so
                // jumping to `digitStart` cannot skip an overlapping occurrence of `prefix`.
                idx = digitStart
            }
        }

        guard matches.count == expectedCount else { return nil }
        return matches
    }

    /// Single-pass O(n) UTF-16 `NSRange` locator for `NSAttributedString` callers.
    static func locateUniquePlaceholderNSRanges(
        in plain: String,
        prefix: String,
        expectedCount: Int
    ) -> [(range: NSRange, replacementIndex: Int)]? {
        guard let matches = locateUniquePlaceholders(
            in: plain.unicodeScalars,
            prefix: prefix,
            expectedCount: expectedCount
        ) else {
            return nil
        }
        var result: [(range: NSRange, replacementIndex: Int)] = []
        result.reserveCapacity(matches.count)
        var utf16Offset = 0
        var cursor = plain.startIndex
        for match in matches {
            utf16Offset += plain.utf16.distance(from: cursor, to: match.range.lowerBound)
            let loc = utf16Offset
            let len = plain.utf16.distance(from: match.range.lowerBound, to: match.range.upperBound)
            utf16Offset += len
            cursor = match.range.upperBound
            result.append((range: NSRange(location: loc, length: len), replacementIndex: match.replacementIndex))
        }
        return result
    }

    /// Rebuilds `combined` in a single left-to-right O(n) pass, replacing located placeholders with
    /// styled inline math runs while preserving surrounding Markdown attributes.
    static func replacingPlaceholders(
        in combined: AttributedString,
        matches: [(range: Range<AttributedString.Index>, replacementIndex: Int)],
        replacements: [(placeholder: String, formatted: String)],
        metrics: HCFormulaMetrics
    ) -> AttributedString {
        guard !matches.isEmpty else { return combined }
        var rebuilt = AttributedString()
        var cursor = combined.startIndex
        let regularMathFont = Font.system(size: metrics.pointSize, weight: .regular, design: .serif) // hc-allow-fixed-font: dynamically scaled by DynamicTypeSize and palette.textSize
        let boldMathFont = Font.system(size: metrics.pointSize, weight: .bold, design: .serif) // hc-allow-fixed-font: dynamically scaled by DynamicTypeSize and palette.textSize
        for match in matches {
            if cursor < match.range.lowerBound {
                rebuilt.append(combined[cursor ..< match.range.lowerBound])
            }
            let existing = combined[match.range].runs.first?.attributes ?? AttributeContainer()
            let intent = existing.inlinePresentationIntent ?? []
            var mathFont = intent.contains(.stronglyEmphasized) ? boldMathFont : regularMathFont
            if intent.contains(.emphasized) {
                mathFont = mathFont.italic()
            }
            var run = AttributedString(replacements[match.replacementIndex].formatted, attributes: existing)
            run.font = mathFont
            run.baselineOffset = metrics.baselineOffset
            run.tracking = 0
            rebuilt.append(run)
            cursor = match.range.upperBound
        }
        if cursor < combined.endIndex {
            rebuilt.append(combined[cursor ..< combined.endIndex])
        }
        return rebuilt
    }

    struct ResolvedMaskedAttributed {
        let masked: MaskedInlineMath
        let combined: AttributedString
        let matches: [(range: Range<AttributedString.Index>, replacementIndex: Int)]
    }

    static func resolveMaskedAttributed(
        _ raw: String,
        basePointSize: CGFloat,
        dynamicTypeSize: DynamicTypeSize,
        palette: HappyClawPalette,
        cacheResult: Bool
    ) -> ResolvedMaskedAttributed? {
        guard let initialMasked = maskInlineMath(raw) else { return nil }
        var masked = initialMasked
        var combined = stylingInlineCodeSpans(
            ChatPlainLinkDetector.linkedInlineMarkdown(masked.maskedMarkdown, cacheResult: cacheResult),
            palette: palette
        )
        var located = locateUniquePlaceholders(
            in: combined.unicodeScalars,
            prefix: masked.prefix,
            expectedCount: masked.replacements.count
        )
        if located == nil {
            let firstPlain = String(combined.characters)
            if let retried = maskInlineMath(raw, avoiding: firstPlain) {
                masked = retried
                combined = stylingInlineCodeSpans(
                    ChatPlainLinkDetector.linkedInlineMarkdown(masked.maskedMarkdown, cacheResult: false),
                    palette: palette
                )
                located = locateUniquePlaceholders(
                    in: combined.unicodeScalars,
                    prefix: masked.prefix,
                    expectedCount: masked.replacements.count
                )
            }
        }
        guard let matches = located else { return nil }
        return ResolvedMaskedAttributed(masked: masked, combined: combined, matches: matches)
    }

    /// Builds inline attributed text with prose runs, neutral-tracking inline code runs, and
    /// dynamically sized + baseline-aligned inline LaTeX math runs while preserving surrounding
    /// Markdown emphasis and links across formulas.
    public static func inlineAttributedText(
        _ raw: String,
        basePointSize: CGFloat,
        dynamicTypeSize: DynamicTypeSize,
        palette: HappyClawPalette,
        cacheResult: Bool
    ) -> AttributedString {
        guard let resolved = resolveMaskedAttributed(
            raw,
            basePointSize: basePointSize,
            dynamicTypeSize: dynamicTypeSize,
            palette: palette,
            cacheResult: cacheResult
        ) else {
            return stylingInlineCodeSpans(
                ChatPlainLinkDetector.linkedInlineMarkdown(raw, cacheResult: cacheResult),
                palette: palette
            )
        }
        let metrics = resolve(
            basePointSize: basePointSize,
            dynamicTypeSize: dynamicTypeSize,
            textSize: palette.textSize,
            isBlock: false
        )
        return replacingPlaceholders(
            in: resolved.combined,
            matches: resolved.matches,
            replacements: resolved.masked.replacements,
            metrics: metrics
        )
    }

    /// Resolved inline code pill fill color (subtle translucent tint in dark mode, warm code surface in light mode).
    public static func inlineCodeBackgroundColor(for palette: HappyClawPalette) -> Color {
        palette.isDark ? palette.textPrimary.opacity(0.11) : palette.codeBackground
    }

    /// Ensures inline code spans never inherit surrounding prose letter-spacing and carry the
    /// palette's subtle inline code background highlight.
    static func stylingInlineCodeSpans(_ source: AttributedString, palette: HappyClawPalette? = nil) -> AttributedString {
        var hasCode = false
        for run in source.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                hasCode = true
                break
            }
        }
        guard hasCode else { return source }
        let codeBG = palette.map(inlineCodeBackgroundColor(for:))
        var out = source
        for run in out.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                out[run.range].tracking = 0
                if let codeBG {
                    out[run.range].backgroundColor = codeBG
                }
            }
        }
        return out
    }

    /// Backward-compatible helper retained for unit tests checking inline code tracking reset.
    static func resettingInlineCodeTracking(_ source: AttributedString) -> AttributedString {
        stylingInlineCodeSpans(source, palette: nil)
    }

    #if canImport(UIKit)
    public static func inlineFormulaUIFont(matching proseFont: UIFont) -> UIFont {
        let size = min(max((proseFont.pointSize * 1.02 * 2).rounded() / 2, 11), 48)
        let base = UIFont.systemFont(ofSize: size, weight: .regular) // hc-allow-fixed-font: derived from Dynamic Type scaled proseFont
        if let serifDescriptor = base.fontDescriptor.withDesign(.serif) {
            return UIFont(descriptor: serifDescriptor, size: size)
        }
        return base
    }

    public static func inlineFormulaBaselineOffset(for proseFont: UIFont) -> CGFloat {
        let size = min(max((proseFont.pointSize * 1.02 * 2).rounded() / 2, 11), 48)
        return -((size * 0.03 * 2).rounded() / 2)
    }
    #endif
}
