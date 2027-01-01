import CoreGraphics
import Foundation
import HappyClawCore
import HappyClawDesignSystem
import SwiftUI

// MARK: - SwiftUI Inline Formula Baseline Alignment Registry & TextRenderer

/// Tracks downward baseline shifts for inline formula `Image` runs embedded inside SwiftUI `Text`.
///
/// SwiftUI `Text(Image)` always aligns an image's bottom edge to the text baseline, causing
/// subscripts and fractions to float above surrounding words. `HCInlineFormulaBaselineRenderer`
/// translates each formula run downward by its exact KaTeX baseline depth (capped at `deepestShift`
/// ems so very tall formulas never overlap the line below). If two distinct formulas share the exact
/// same logical `(width, height)` with different baseline depths, the later bitmap is padded by 1 px
/// on the right so every `(width, height)` maps unambiguously to its own shift.
public enum HCInlineFormulaBaselineRegistry {
    /// Maximum downward baseline shift in ems of the surrounding font size.
    public nonisolated static let deepestShiftEm: CGFloat = 0.5

    public struct SizeKey: Hashable, Sendable {
        public let widthHundredths: Int
        public let heightHundredths: Int

        public init(_ size: CGSize) {
            self.widthHundredths = Int((size.width * 100).rounded())
            self.heightHundredths = Int((size.height * 100).rounded())
        }
    }

    public struct ShiftTable: Sendable {
        public static let limit = 2048
        public var byKey: [SizeKey: CGFloat] = [:]
        public var order: [SizeKey] = []
        public var deepest: CGFloat = 0

        public init() {}

        /// Records `shift` for `key`. Returns `false` when `key` is already bound to a different shift.
        public mutating func note(_ key: SizeKey, shift: CGFloat) -> Bool {
            if let existing = byKey[key] {
                return abs(existing - shift) < 0.01
            }
            if order.count >= Self.limit {
                byKey[order.removeFirst()] = nil
            }
            byKey[key] = shift
            order.append(key)
            deepest = max(deepest, shift)
            return true
        }
    }

    private final class LockedShiftTable: @unchecked Sendable {
        private let lock = NSLock()
        private var table = ShiftTable()

        func withLock<R>(_ body: (inout ShiftTable) -> R) -> R {
            lock.lock()
            defer { lock.unlock() }
            return body(&table)
        }
    }

    private static let state = LockedShiftTable()

    /// Registers `formula` for inline `Text(Image)` rendering and returns the SwiftUI `Image` whose
    /// size uniquely identifies its baseline shift and whose accessibility label carries `spokenLabel`.
    /// Even zero-baseline formulas are registered so they never collide with an equal-size formula
    /// that has a non-zero baseline shift.
    public nonisolated static func inlineImage(
        for formula: HCKaTeXRenderedFormula,
        fontSize: CGFloat,
        spokenLabel: String = ""
    ) -> Image {
        let rawShift = max(0, min(formula.baselineFromBottom, max(8, fontSize) * deepestShiftEm))
        let clampedShift: CGFloat = rawShift > 0.05 ? rawShift : 0
        let scale = formula.scale > 0 ? formula.scale : 2.0
        var currentCG = formula.cgImage
        for _ in 0 ..< 16 {
            let logical = CGSize(width: CGFloat(currentCG.width) / scale, height: CGFloat(currentCG.height) / scale)
            let key = SizeKey(logical)
            if state.withLock({ $0.note(key, shift: clampedShift) }) {
                break
            }
            guard let wider = padRightByOnePixel(currentCG) else { break }
            currentCG = wider
        }
        let base: Image
        if spokenLabel.isEmpty {
            base = Image(decorative: currentCG, scale: scale)
        } else {
            base = Image(currentCG, scale: scale, label: Text(verbatim: spokenLabel))
        }
        return formula.preservesOriginalColors ? base.renderingMode(.original) : base.renderingMode(.template)
    }

    public nonisolated static func shift(width: CGFloat, height: CGFloat) -> CGFloat? {
        let key = SizeKey(CGSize(width: width, height: height))
        return state.withLock { $0.byKey[key] }
    }

    public nonisolated static var deepestRecordedShift: CGFloat {
        state.withLock { $0.deepest }
    }

    /// Clears all recorded inline baseline shifts (called on account teardown and tests).
    public nonisolated static func reset() {
        state.withLock { $0 = ShiftTable() }
    }

    /// Resets the shift registry (used by deterministic unit tests).
    public nonisolated static func resetForTests() {
        reset()
    }

    private nonisolated static func padRightByOnePixel(_ cg: CGImage) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: cg.width + 1,
            height: cg.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        return ctx.makeImage()
    }
}

/// Custom SwiftUI `TextRenderer` that lowers inline KaTeX formula runs onto the surrounding text baseline.
/// Attached ONLY to text blocks that actually contain at least one rendered KaTeX inline formula image.
public nonisolated struct HCInlineFormulaBaselineRenderer: TextRenderer {
    public init() {}

    public var displayPadding: EdgeInsets {
        EdgeInsets(top: 0, leading: 0, bottom: HCInlineFormulaBaselineRegistry.deepestRecordedShift, trailing: 0)
    }

    public func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        let hasShifts = HCInlineFormulaBaselineRegistry.deepestRecordedShift > 0
        for line in layout {
            guard hasShifts, line.contains(where: { Self.shift(of: $0) != nil }) else {
                context.draw(line)
                continue
            }
            for run in line {
                if let dy = Self.shift(of: run) {
                    var lowered = context
                    lowered.translateBy(x: 0, y: dy)
                    lowered.draw(run)
                } else {
                    context.draw(run)
                }
            }
        }
    }

    private static func shift(of run: Text.Layout.Run) -> CGFloat? {
        let bounds = run.typographicBounds
        guard bounds.descent == 0,
              let dy = HCInlineFormulaBaselineRegistry.shift(width: bounds.width, height: bounds.ascent),
              dy > 0 else {
            return nil
        }
        return dy
    }
}

// MARK: - SwiftUI Inline KaTeX Prose View (macOS, Tasks, Non-NativeProse Views)

/// Renders Markdown inline prose containing `$...$` / `\(...\)` formulas in SwiftUI:
/// - Immediately renders `HCLaTeXMathFormatter` placeholders so frame 1 is never blank.
/// - Asynchronously renders uncached inline formulas via `HCKaTeXRenderer` (skipped while streaming).
/// - Once rendered, composes styled `AttributedString` runs with baseline-aligned `Text(Image)` runs
///   via `HCInlineFormulaBaselineRenderer`, preserving surrounding bold/italic/code/links.
public struct HCInlineMathProseText: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.displayScale) private var displayScale

    public let raw: String
    public let basePointSize: CGFloat
    public let sealed: Bool
    public let isStreaming: Bool
    public let allowSelection: Bool
    public let exportMode: Bool
    public var renderer: HCKaTeXRenderer = .shared

    @State private var loadedRevision = 0
    @State private var availableWidth: CGFloat?

    public init(
        raw: String,
        basePointSize: CGFloat,
        sealed: Bool,
        isStreaming: Bool,
        allowSelection: Bool,
        exportMode: Bool,
        renderer: HCKaTeXRenderer = .shared
    ) {
        self.raw = raw
        self.basePointSize = basePointSize
        self.sealed = sealed
        self.isStreaming = isStreaming
        self.allowSelection = allowSelection
        self.exportMode = exportMode
        self.renderer = renderer
    }

    private struct FetchKey: Equatable {
        let raw: String
        let fontSize: CGFloat
        let isDark: Bool
        let scale: CGFloat
        let active: Bool
    }

    private var effectiveRenderScale: CGFloat {
        #if canImport(UIKit)
        max(1.0, displayScale)
        #else
        WebKitKaTeXRenderPage.density
        #endif
    }

    public var body: some View {
        let effective = (isStreaming && !sealed) ? MarkdownStreamingTailRepair.repair(raw) : raw
        let scale = effectiveRenderScale
        let textScale = HCMarkdownProseStyle.effectiveTextScale(dynamicTypeSize: dynamicTypeSize, textSize: palette.textSize)
        let formulaFontSize = min(max((basePointSize * textScale * 2).rounded() / 2, 11), 48)
        let shouldRenderKaTeX = !exportMode && !isStreaming
        let fetchKey = FetchKey(
            raw: effective,
            fontSize: formulaFontSize,
            isDark: palette.isDark,
            scale: scale,
            active: shouldRenderKaTeX
        )

        let _ = loadedRevision
        let built = buildComposedText(
            effective: effective,
            formulaFontSize: formulaFontSize,
            scale: scale,
            maxInlineWidth: availableWidth,
            useKaTeX: !isStreaming
        )
        let displayedCachedCount = built.cachedCount

        VStack(alignment: .leading, spacing: 0) {
            Color.clear
                .frame(maxWidth: .infinity, minHeight: 0, maxHeight: 0)
                .onGeometryChange(for: CGFloat?.self) { proxy in
                    let w = HCMarkdownProseStyle.effectiveProseWidth(proposedWidth: proxy.size.width)
                    return (w.isFinite && w > 0) ? floor(w) : nil
                } action: { newWidth in
                    guard newWidth != availableWidth else { return }
                    availableWidth = newWidth
                }
                .accessibilityHidden(true)

            renderedTextView(built: built)
        }
            .task(id: fetchKey) {
                guard fetchKey.active else { return }
                let formulas = Self.extractUniqueInlineLatex(from: fetchKey.raw)
                guard !formulas.isEmpty else { return }
                var cachedNow = 0
                for latex in formulas {
                    guard !Task.isCancelled else { return }
                    if renderer.cachedFormula(
                        latex: latex,
                        isDisplay: false,
                        fontSize: fetchKey.fontSize,
                        isDark: fetchKey.isDark,
                        scale: fetchKey.scale
                    ) != nil {
                        cachedNow += 1
                        continue
                    }
                    if renderer.cachedFailure(
                        latex: latex,
                        isDisplay: false,
                        fontSize: fetchKey.fontSize,
                        isDark: fetchKey.isDark,
                        scale: fetchKey.scale
                    ) != nil {
                        continue
                    }
                    if let _ = try? await renderer.render(
                        latex: latex,
                        isDisplay: false,
                        fontSize: fetchKey.fontSize,
                        isDark: fetchKey.isDark,
                        scale: fetchKey.scale,
                        cancellable: true
                    ) {
                        cachedNow += 1
                    }
                }
                if cachedNow != displayedCachedCount, !Task.isCancelled {
                    loadedRevision &+= 1
                }
            }
    }

    private struct ComposedResult {
        let text: Text
        let hasRenderedFormulaImage: Bool
        let pureAttributed: AttributedString?
        let linkReferenceAttributed: AttributedString?
        let cachedCount: Int
    }

    @ViewBuilder
    private func renderedTextView(built: ComposedResult) -> some View {
        if built.hasRenderedFormulaImage {
            #if canImport(UIKit)
            if let ref = built.linkReferenceAttributed, let links = HCTextLinks(ref) {
                if allowSelection {
                    built.text
                        .textRenderer(HCInlineFormulaBaselineRenderer())
                        .modifier(HCLinkPressModifier(links: links))
                        .textSelection(.enabled)
                } else {
                    built.text
                        .textRenderer(HCInlineFormulaBaselineRenderer())
                        .modifier(HCLinkPressModifier(links: links))
                }
            } else if allowSelection {
                built.text
                    .textRenderer(HCInlineFormulaBaselineRenderer())
                    .textSelection(.enabled)
            } else {
                built.text
                    .textRenderer(HCInlineFormulaBaselineRenderer())
            }
            #else
            if allowSelection {
                built.text
                    .textRenderer(HCInlineFormulaBaselineRenderer())
                    .textSelection(.enabled)
            } else {
                built.text
                    .textRenderer(HCInlineFormulaBaselineRenderer())
            }
            #endif
        } else if let attributed = built.pureAttributed {
            #if canImport(UIKit)
            if let links = HCTextLinks(attributed) {
                if allowSelection {
                    Text(attributed)
                        .modifier(HCLinkPressModifier(links: links))
                        .textSelection(.enabled)
                } else {
                    Text(attributed)
                        .modifier(HCLinkPressModifier(links: links))
                }
            } else if allowSelection {
                Text(attributed).textSelection(.enabled)
            } else {
                Text(attributed)
            }
            #else
            if allowSelection {
                Text(attributed).textSelection(.enabled)
            } else {
                Text(attributed)
            }
            #endif
        } else {
            built.text
        }
    }

    private func buildComposedText(
        effective: String,
        formulaFontSize: CGFloat,
        scale: CGFloat,
        maxInlineWidth: CGFloat?,
        useKaTeX: Bool
    ) -> ComposedResult {
        guard useKaTeX,
              let resolved = HCFormulaMetrics.resolveMaskedAttributed(
                  effective,
                  basePointSize: basePointSize,
                  dynamicTypeSize: dynamicTypeSize,
                  palette: palette,
                  cacheResult: sealed
              ) else {
            let fallback = HCFormulaMetrics.inlineAttributedText(
                effective,
                basePointSize: basePointSize,
                dynamicTypeSize: dynamicTypeSize,
                palette: palette,
                cacheResult: sealed
            )
            return ComposedResult(
                text: Text(fallback),
                hasRenderedFormulaImage: false,
                pureAttributed: fallback,
                linkReferenceAttributed: nil,
                cachedCount: 0
            )
        }

        let metrics = HCFormulaMetrics.resolve(
            basePointSize: basePointSize,
            dynamicTypeSize: dynamicTypeSize,
            textSize: palette.textSize,
            isBlock: false
        )
        let regularMathFont = Font.system(size: metrics.pointSize, weight: .regular, design: .serif) // hc-allow-fixed-font: dynamically scaled by DynamicTypeSize and palette.textSize
        let boldMathFont = Font.system(size: metrics.pointSize, weight: .bold, design: .serif) // hc-allow-fixed-font: dynamically scaled by DynamicTypeSize and palette.textSize

        var seenCachedLatex: Set<String> = []
        var fittedByIndex: [Int: HCKaTeXRenderedFormula] = [:]
        for idx in resolved.masked.rawLatex.indices {
            let tex = resolved.masked.rawLatex[idx]
            if let hit = renderer.cachedFormula(
                latex: tex,
                isDisplay: false,
                fontSize: formulaFontSize,
                isDark: palette.isDark,
                scale: scale
            ) {
                seenCachedLatex.insert(tex)
                if let fitted = HCKaTeXInlineFitPolicy.fitted(hit, maxWidth: maxInlineWidth) {
                    fittedByIndex[idx] = fitted
                }
            }
        }

        let hasUsableImage = resolved.matches.contains { match in
            let existing = resolved.combined[match.range].runs.first?.attributes ?? AttributeContainer()
            return existing.link == nil && fittedByIndex[match.replacementIndex] != nil
        }

        guard hasUsableImage else {
            let fallback = HCFormulaMetrics.replacingPlaceholders(
                in: resolved.combined,
                matches: resolved.matches,
                replacements: resolved.masked.replacements,
                metrics: metrics
            )
            return ComposedResult(
                text: Text(fallback),
                hasRenderedFormulaImage: false,
                pureAttributed: fallback,
                linkReferenceAttributed: nil,
                cachedCount: seenCachedLatex.count
            )
        }

        var parts: [Text] = []
        var linkReference = AttributedString()
        var cursor = resolved.combined.startIndex
        for match in resolved.matches {
            if cursor < match.range.lowerBound {
                let slice = AttributedString(resolved.combined[cursor ..< match.range.lowerBound])
                parts.append(Text(slice))
                linkReference.append(slice)
            }
            let existing = resolved.combined[match.range].runs.first?.attributes ?? AttributeContainer()
            let formatted = resolved.masked.replacements[match.replacementIndex].formatted
            // Keep interactive Markdown links (`[$x^2$](url)`) as attributed runs so link tap targets stay intact.
            if existing.link == nil, let formula = fittedByIndex[match.replacementIndex] {
                let img = HCInlineFormulaBaselineRegistry.inlineImage(
                    for: formula,
                    fontSize: formulaFontSize,
                    spokenLabel: formatted
                )
                parts.append(Text(img))
                linkReference.append(AttributedString("\u{FFFC}"))
            } else {
                let intent = existing.inlinePresentationIntent ?? []
                var mathFont = intent.contains(.stronglyEmphasized) ? boldMathFont : regularMathFont
                if intent.contains(.emphasized) {
                    mathFont = mathFont.italic()
                }
                var run = AttributedString(formatted, attributes: existing)
                run.font = mathFont
                run.baselineOffset = metrics.baselineOffset
                run.tracking = 0
                parts.append(Text(run))
                linkReference.append(run)
            }
            cursor = match.range.upperBound
        }
        if cursor < resolved.combined.endIndex {
            let tail = AttributedString(resolved.combined[cursor ..< resolved.combined.endIndex])
            parts.append(Text(tail))
            linkReference.append(tail)
        }

        let joined = parts.reduce(Text(verbatim: "")) { $0 + $1 }
        return ComposedResult(
            text: joined,
            hasRenderedFormulaImage: true,
            pureAttributed: nil,
            linkReferenceAttributed: linkReference,
            cachedCount: seenCachedLatex.count
        )
    }

    public nonisolated static func extractUniqueInlineLatex(from text: String) -> [String] {
        guard MarkdownReader.containsInlineMath(text) else { return [] }
        var seen: Set<String> = []
        var out: [String] = []
        for segment in HCLaTeXMathFormatter.inlineSegments(in: text) {
            if case let .math(raw, _) = segment {
                let stripped = HCLaTeXMathFormatter.stripDelimiters(raw)
                if !stripped.isEmpty, seen.insert(stripped).inserted {
                    out.append(stripped)
                }
            }
        }
        return out
    }
}
