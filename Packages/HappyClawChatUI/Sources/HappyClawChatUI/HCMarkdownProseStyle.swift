import Foundation
import HappyClawCore
import HappyClawDesignSystem
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Wide-screen reading column measure (680 pt), size-tuned typography tracking, top-heavy heading
/// rhythm, and Dynamic Type–responsive formula metrics for chat Markdown rendering.
public enum HCMarkdownProseStyle {
    /// Comfortable maximum reading column width in points for wide iPad and macOS viewports.
    /// Narrower phone / split-view columns naturally offer less width, so the cap is a no-op there.
    public static let readingMeasure: CGFloat = 680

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
        case .heading, .bullet, .numbered, .task, .blockquote, .divider, .math:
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
        let maskedMarkdown: String
        let replacements: [(placeholder: String, formatted: String)]
    }

    /// Replaces inline math segments with collision-free Private Use Area tokens so surrounding
    /// Markdown emphasis (`**... $x$ ...**`) and links (`[... $x$ ...](url)`) parse intact before
    /// restoring styled formula runs. `avoiding` lets callers retry if Markdown entity decoding
    /// (e.g. `&#xE000;`) materialized a token matching the initial prefix.
    static func maskInlineMath(_ raw: String, avoiding decodedText: String? = nil) -> MaskedInlineMath? {
        guard MarkdownReader.containsInlineMath(raw) else { return nil }
        let segments = HCLaTeXMathFormatter.inlineSegments(in: raw)
        guard segments.contains(where: { if case .math = $0 { return true }; return false }) else {
            return nil
        }
        var prefix = "\u{E000}HCMATH"
        while raw.contains(prefix) || (decodedText?.contains(prefix) == true) {
            prefix.append("\u{E001}")
        }
        var masked = ""
        var replacements: [(placeholder: String, formatted: String)] = []
        for segment in segments {
            switch segment {
            case let .text(chunk):
                masked.append(chunk)
            case let .math(_, formatted):
                let token = "\(prefix)\(replacements.count)\u{E002}"
                masked.append(token)
                replacements.append((token, formatted))
            }
        }
        return MaskedInlineMath(maskedMarkdown: masked, replacements: replacements)
    }

    /// Verifies that every placeholder occurs exactly once in the parsed Markdown text so HTML
    /// character entities (e.g. `&#xE000;`) in user text can never collide with math tokens.
    static func placeholdersAreUnique(in parsedText: String, replacements: [(placeholder: String, formatted: String)]) -> Bool {
        for (placeholder, _) in replacements {
            guard let first = parsedText.range(of: placeholder),
                  let last = parsedText.range(of: placeholder, options: .backwards),
                  first == last
            else {
                return false
            }
        }
        return true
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
        guard let initialMasked = maskInlineMath(raw) else {
            return resettingInlineCodeTracking(
                ChatPlainLinkDetector.linkedInlineMarkdown(raw, cacheResult: cacheResult)
            )
        }
        let metrics = resolve(
            basePointSize: basePointSize,
            dynamicTypeSize: dynamicTypeSize,
            textSize: palette.textSize,
            isBlock: false
        )
        var masked = initialMasked
        var combined = resettingInlineCodeTracking(
            ChatPlainLinkDetector.linkedInlineMarkdown(masked.maskedMarkdown, cacheResult: cacheResult)
        )
        let firstPlain = String(combined.characters)
        if !placeholdersAreUnique(in: firstPlain, replacements: masked.replacements) {
            if let retried = maskInlineMath(raw, avoiding: firstPlain) {
                masked = retried
                combined = resettingInlineCodeTracking(
                    ChatPlainLinkDetector.linkedInlineMarkdown(masked.maskedMarkdown, cacheResult: false)
                )
            }
            guard placeholdersAreUnique(in: String(combined.characters), replacements: masked.replacements) else {
                return resettingInlineCodeTracking(
                    ChatPlainLinkDetector.linkedInlineMarkdown(raw, cacheResult: cacheResult)
                )
            }
        }
        for (placeholder, formatted) in masked.replacements {
            guard let range = combined.range(of: placeholder) else { continue }
            let existing = combined[range].runs.first?.attributes ?? AttributeContainer()
            let intent = existing.inlinePresentationIntent ?? []
            let weight: Font.Weight = intent.contains(.stronglyEmphasized) ? .bold : .regular
            var mathFont = Font.system(size: metrics.pointSize, weight: weight, design: .serif) // hc-allow-fixed-font: dynamically scaled by DynamicTypeSize and palette.textSize
            if intent.contains(.emphasized) {
                mathFont = mathFont.italic()
            }
            var run = AttributedString(formatted, attributes: existing)
            run.font = mathFont
            run.baselineOffset = metrics.baselineOffset
            run.tracking = 0
            combined.replaceSubrange(range, with: run)
        }
        return combined
    }

    /// Ensures inline code spans never inherit surrounding prose letter-spacing.
    static func resettingInlineCodeTracking(_ source: AttributedString) -> AttributedString {
        var hasCode = false
        for run in source.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                hasCode = true
                break
            }
        }
        guard hasCode else { return source }
        var out = source
        for run in out.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                out[run.range].tracking = 0
            }
        }
        return out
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
