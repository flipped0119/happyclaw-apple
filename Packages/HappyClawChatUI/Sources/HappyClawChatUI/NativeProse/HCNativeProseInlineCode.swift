#if canImport(UIKit)
import CoreGraphics
import Foundation
import UIKit

extension NSAttributedString.Key {
    /// Inline code pill background fill color drawn behind monospaced code runs in `HCNativeProseUIView`.
    public static let hcInlineCode = NSAttributedString.Key("io.happyclaw.nativeProse.inlineCode")
}

/// Computes and draws subtle rounded pill backgrounds behind `.hcInlineCode` spans in native prose.
@MainActor
public enum HCNativeInlineCodeBackgroundRenderer {
    public struct PillRect: Equatable {
        public let rect: CGRect
        public let color: UIColor

        public init(rect: CGRect, color: UIColor) {
            self.rect = rect
            self.color = color
        }
    }

    public static let horizontalPadding: CGFloat = 2.5
    public static let verticalPadding: CGFloat = 1.0
    public static let cornerRadius: CGFloat = 4

    /// Fast zero-allocation check so paragraphs without inline code skip layout-manager setup completely.
    public static func containsInlineCode(in text: NSAttributedString) -> Bool {
        guard text.length > 0 else { return false }
        var found = false
        text.enumerateAttribute(.hcInlineCode, in: NSRange(location: 0, length: text.length)) { value, _, stop in
            if value is UIColor {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    /// Computes line-fragment-aware rounded pill rects for every `.hcInlineCode` run in `text`
    /// laid out at `width` using the same unified TextKit layout engine that draws the text.
    public static func pillRects(in text: NSAttributedString, width: CGFloat) -> [PillRect] {
        HCNativeInlineCodeLayout(text: text, width: width).pills
    }

    public static func draw(_ pills: [PillRect], in context: CGContext) {
        guard !pills.isEmpty else { return }
        context.saveGState()
        for pill in pills {
            let path = UIBezierPath(roundedRect: pill.rect, cornerRadius: cornerRadius)
            context.setFillColor(pill.color.cgColor)
            context.addPath(path.cgPath)
            context.fillPath()
        }
        context.restoreGState()
    }
}

/// Single-engine TextKit layout that measures height, computes baseline-anchored inline-code pill
/// geometry (free of `paragraphStyle.lineSpacing` bloat), and draws both pills and glyphs from the
/// exact same `NSLayoutManager` instance.
@MainActor
public final class HCNativeInlineCodeLayout {
    public struct GlyphSpanMetrics: Equatable {
        public let characterRange: NSRange
        public let pillRect: CGRect
        public let glyphBounds: CGRect
        public let baselineY: CGFloat
        public let fontLineHeight: CGFloat

        public init(
            characterRange: NSRange,
            pillRect: CGRect,
            glyphBounds: CGRect,
            baselineY: CGFloat,
            fontLineHeight: CGFloat
        ) {
            self.characterRange = characterRange
            self.pillRect = pillRect
            self.glyphBounds = glyphBounds
            self.baselineY = baselineY
            self.fontLineHeight = fontLineHeight
        }
    }

    private struct TypographicMetrics {
        let ascender: CGFloat
        let descender: CGFloat
        let lineHeight: CGFloat
        let baselineOffset: CGFloat
    }

    public let width: CGFloat
    public let usedRect: CGRect
    public let height: CGFloat
    public let pills: [HCNativeInlineCodeBackgroundRenderer.PillRect]
    public let spanMetrics: [GlyphSpanMetrics]

    private let storage: NSTextStorage
    private let manager: NSLayoutManager
    private let container: NSTextContainer

    public init(text: NSAttributedString, width: CGFloat) {
        let safeWidth = (width.isFinite && width > 0) ? width : 0
        self.width = safeWidth
        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: safeWidth, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.usesFontLeading = true
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        self.storage = storage
        self.manager = manager
        self.container = container

        guard safeWidth > 0, text.length > 0 else {
            self.usedRect = .zero
            self.height = 0
            self.pills = []
            self.spanMetrics = []
            return
        }

        manager.ensureLayout(for: container)

        let totalGlyphs = manager.numberOfGlyphs
        var computedPills: [HCNativeInlineCodeBackgroundRenderer.PillRect] = []
        var computedMetrics: [GlyphSpanMetrics] = []
        var maxPillMaxY: CGFloat = 0

        if totalGlyphs > 0 {
            text.enumerateAttribute(.hcInlineCode, in: NSRange(location: 0, length: text.length)) { value, charRange, _ in
                guard let color = value as? UIColor, charRange.length > 0 else { return }
                let glyphRange = manager.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
                guard glyphRange.location != NSNotFound,
                      glyphRange.length > 0,
                      glyphRange.location + glyphRange.length <= totalGlyphs else { return }

                manager.enumerateLineFragments(forGlyphRange: glyphRange) { lineRect, _, _, lineGlyphRange, _ in
                    let segGlyphRange = NSIntersectionRange(glyphRange, lineGlyphRange)
                    guard segGlyphRange.length > 0 else { return }

                    let segCharRange = manager.characterRange(forGlyphRange: segGlyphRange, actualGlyphRange: nil)
                    let metrics = Self.typographicMetrics(in: storage, charRange: segCharRange)
                    let representativeGlyph = Self.firstVisibleGlyph(in: segGlyphRange, manager: manager)
                    let glyphLocation = manager.location(forGlyphAt: representativeGlyph)

                    // `location(forGlyphAt:)` gives the exact baseline Y relative to `lineRect.minY`.
                    let baselineY = lineRect.minY + glyphLocation.y - metrics.baselineOffset
                    let glyphTop = baselineY - metrics.ascender
                    let glyphBottom = baselineY - metrics.descender // UIFont.descender is negative
                    guard glyphBottom > glyphTop else { return }

                    let vPad = HCNativeInlineCodeBackgroundRenderer.verticalPadding
                    let hPad = HCNativeInlineCodeBackgroundRenderer.horizontalPadding
                    // Clamp vertical expansion within the line fragment's own vertical band so adjacent
                    // wrapped inline-code lines never overlap (even when `paragraphStyle.lineSpacing == 0`
                    // in table cells or headings).
                    let bandMinY = max(0, lineRect.minY)
                    let bandMaxY = max(bandMinY, lineRect.maxY)
                    let pillMinY = max(bandMinY, glyphTop - vPad)
                    let pillMaxY = min(bandMaxY, glyphBottom + vPad)
                    let resolvedMinY = pillMaxY > pillMinY ? pillMinY : bandMinY
                    let resolvedMaxY = pillMaxY > pillMinY ? pillMaxY : bandMaxY
                    let pillHeight = resolvedMaxY - resolvedMinY
                    guard pillHeight > 0 else { return }

                    manager.enumerateEnclosingRects(
                        forGlyphRange: segGlyphRange,
                        withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                        in: container
                    ) { enclosingRect, _ in
                        guard enclosingRect.width > 0 else { return }
                        let glyphMinX = max(0, enclosingRect.minX)
                        let glyphMaxX = min(safeWidth, enclosingRect.maxX)
                        guard glyphMaxX > glyphMinX else { return }

                        let minX = max(0, enclosingRect.minX - hPad)
                        let maxX = min(safeWidth, enclosingRect.maxX + hPad)
                        guard maxX > minX else { return }

                        let pillRect = CGRect(x: minX, y: resolvedMinY, width: maxX - minX, height: pillHeight)
                        let glyphBounds = CGRect(
                            x: glyphMinX,
                            y: glyphTop,
                            width: glyphMaxX - glyphMinX,
                            height: glyphBottom - glyphTop
                        )
                        computedPills.append(.init(rect: pillRect, color: color))
                        computedMetrics.append(.init(
                            characterRange: segCharRange,
                            pillRect: pillRect,
                            glyphBounds: glyphBounds,
                            baselineY: baselineY,
                            fontLineHeight: metrics.lineHeight
                        ))
                        if pillRect.maxY > maxPillMaxY {
                            maxPillMaxY = pillRect.maxY
                        }
                    }
                }
            }
        }

        let measuredUsedRect = manager.usedRect(for: container)
        let rawHeight = max(0, max(measuredUsedRect.maxY, maxPillMaxY))
        self.usedRect = measuredUsedRect
        self.height = rawHeight.isFinite ? ceil(rawHeight) : 0
        self.pills = computedPills
        self.spanMetrics = computedMetrics
    }

    /// Draws inline-code pills and text glyphs (plus inline `NSTextAttachment`s and strikethroughs)
    /// from the exact same `NSLayoutManager` layout.
    public func draw(in context: CGContext, at origin: CGPoint = .zero) {
        guard width > 0, storage.length > 0 else { return }
        let glyphRange = manager.glyphRange(for: container)
        guard glyphRange.location != NSNotFound, glyphRange.length > 0 else { return }

        if !pills.isEmpty {
            context.saveGState()
            if origin != .zero {
                context.translateBy(x: origin.x, y: origin.y)
            }
            HCNativeInlineCodeBackgroundRenderer.draw(pills, in: context)
            context.restoreGState()
        }

        let needsPush = UIGraphicsGetCurrentContext() !== context
        if needsPush {
            UIGraphicsPushContext(context)
        }
        defer {
            if needsPush {
                UIGraphicsPopContext()
            }
        }
        manager.drawGlyphs(forGlyphRange: glyphRange, at: origin)
    }

    /// Updates `.foregroundColor` runs in-place without invalidating glyph layout (used by
    /// `HCStreamingInkUIView` during the 240 ms trailing ink-fade animation).
    public func syncForegroundColors(from attributed: NSAttributedString) {
        guard attributed.length == storage.length, storage.length > 0 else { return }
        let fullRange = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.removeAttribute(.foregroundColor, range: fullRange)
        attributed.enumerateAttribute(.foregroundColor, in: fullRange) { value, range, _ in
            if let value {
                storage.addAttribute(.foregroundColor, value: value, range: range)
            }
        }
        storage.endEditing()
    }

    /// Measures wrapped height using the same unified TextKit layout engine used for drawing.
    public static func measureHeight(of text: NSAttributedString, width: CGFloat) -> CGFloat {
        HCNativeInlineCodeLayout(text: text, width: width).height
    }

    /// Measures natural unwrapped size using the same unified TextKit layout engine.
    /// Paragraph alignments are normalized to `.left` on a temporary copy so centered/right-aligned
    /// table cells do not pick up unbounded container offsets in `usedRect.maxX`.
    public static func measureNaturalSize(of text: NSAttributedString) -> CGSize {
        guard text.length > 0 else { return .zero }
        let normalized = leftAlignedCopyForNaturalMeasurement(text)
        let storage = NSTextStorage(attributedString: normalized)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.usesFontLeading = true
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        let used = manager.usedRect(for: container)
        let w = used.maxX.isFinite ? ceil(max(0, used.maxX)) : 0
        let h = used.maxY.isFinite ? ceil(max(0, used.maxY)) : 0
        return CGSize(width: w, height: h)
    }

    private static func leftAlignedCopyForNaturalMeasurement(_ text: NSAttributedString) -> NSAttributedString {
        let fullRange = NSRange(location: 0, length: text.length)
        var needsCopy = false
        text.enumerateAttribute(.paragraphStyle, in: fullRange) { value, _, stop in
            if let style = value as? NSParagraphStyle, style.alignment != .left {
                needsCopy = true
                stop.pointee = true
            }
        }
        guard needsCopy else { return text }
        let mutable = NSMutableAttributedString(attributedString: text)
        mutable.enumerateAttribute(.paragraphStyle, in: fullRange) { value, range, _ in
            guard let style = value as? NSParagraphStyle, style.alignment != .left else { return }
            let copy = (style.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            copy.alignment = .left
            mutable.addAttribute(.paragraphStyle, value: copy, range: range)
        }
        return mutable
    }

    private static func firstVisibleGlyph(in glyphRange: NSRange, manager: NSLayoutManager) -> Int {
        var idx = glyphRange.location
        let end = glyphRange.location + glyphRange.length
        while idx < end {
            let prop = manager.propertyForGlyph(at: idx)
            if !prop.contains(.null) && !prop.contains(.controlCharacter) {
                return idx
            }
            idx += 1
        }
        return glyphRange.location
    }

    private static func typographicMetrics(in storage: NSTextStorage, charRange: NSRange) -> TypographicMetrics {
        let fallback = UIFont.preferredFont(forTextStyle: .body)
        guard charRange.location != NSNotFound,
              charRange.length > 0,
              charRange.location + charRange.length <= storage.length else {
            return TypographicMetrics(
                ascender: fallback.ascender,
                descender: fallback.descender,
                lineHeight: fallback.lineHeight,
                baselineOffset: 0
            )
        }
        var maxAscender: CGFloat = -.greatestFiniteMagnitude
        var minDescender: CGFloat = .greatestFiniteMagnitude
        var maxLineHeight: CGFloat = 0
        var foundFont = false
        storage.enumerateAttribute(.font, in: charRange) { value, _, _ in
            guard let font = value as? UIFont else { return }
            foundFont = true
            maxAscender = max(maxAscender, font.ascender)
            minDescender = min(minDescender, font.descender)
            maxLineHeight = max(maxLineHeight, font.lineHeight)
        }
        let baselineOffset = (storage.attribute(.baselineOffset, at: charRange.location, effectiveRange: nil) as? NSNumber)
            .map { CGFloat($0.doubleValue) } ?? 0
        let safeBaseline = baselineOffset.isFinite ? baselineOffset : 0
        guard foundFont else {
            return TypographicMetrics(
                ascender: fallback.ascender,
                descender: fallback.descender,
                lineHeight: fallback.lineHeight,
                baselineOffset: safeBaseline
            )
        }
        return TypographicMetrics(
            ascender: maxAscender,
            descender: minDescender,
            lineHeight: maxLineHeight,
            baselineOffset: safeBaseline
        )
    }
}
#endif
