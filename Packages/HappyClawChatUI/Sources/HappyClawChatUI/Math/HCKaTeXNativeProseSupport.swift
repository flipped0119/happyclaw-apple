#if canImport(UIKit)
import Foundation
import HappyClawCore
import HappyClawDesignSystem
import SwiftUI
import UIKit

extension NSAttributedString.Key {
    /// Readable spoken representation attached to inline KaTeX `NSTextAttachment` runs for VoiceOver.
    public static let hcInlineFormulaSpokenText = NSAttributedString.Key("io.happyclaw.nativeProse.inlineFormulaSpoken")
}

// MARK: - Native Prose Inline Math Collector & Attachment Builder

/// Bridges `HCNativeProse` (UIKit `NSAttributedString` drawing + TextKit hit testing) with
/// offline KaTeX inline formula rendering via baseline-aligned `NSTextAttachment`s.
public enum HCNativeProseMathSupport {
    public struct InlineFormulaRequest: Hashable, Sendable {
        public let latex: String
        public let fontSize: CGFloat

        public init(latex: String, fontSize: CGFloat) {
            self.latex = latex
            self.fontSize = fontSize
        }
    }

    /// Fast scan checking whether any block in `blocks` contains inline math markers.
    public static func containsInlineMath(in blocks: [MarkdownBlock]) -> Bool {
        for block in blocks {
            switch block {
            case let .paragraph(_, text),
                 let .heading(_, _, text),
                 let .bullet(_, text),
                 let .numbered(_, _, text),
                 let .blockquote(_, text):
                if MarkdownReader.containsInlineMath(text) { return true }
            default:
                continue
            }
        }
        return false
    }

    /// Collects all unique `(latex, fontSize)` inline formulas across `blocks` for async KaTeX pre-rendering.
    public static func collectRequests(
        in blocks: [MarkdownBlock],
        style: HCNativeProseStyle
    ) -> [InlineFormulaRequest] {
        var seen: Set<InlineFormulaRequest> = []
        var requests: [InlineFormulaRequest] = []
        for block in blocks {
            let text: String
            let pointSize: CGFloat
            switch block {
            case let .heading(_, level, raw):
                text = raw
                pointSize = style.headings[min(max(level, 1), style.headings.count) - 1].pointSize
            case let .bullet(_, raw), let .numbered(_, _, raw), let .paragraph(_, raw):
                text = raw
                pointSize = style.body.pointSize
            case let .blockquote(_, raw):
                text = raw
                pointSize = style.quote.pointSize
            default:
                continue
            }
            guard MarkdownReader.containsInlineMath(text) else { continue }
            for segment in HCLaTeXMathFormatter.inlineSegments(in: text) {
                if case let .math(raw, _) = segment {
                    let stripped = HCLaTeXMathFormatter.stripDelimiters(raw)
                    guard !stripped.isEmpty else { continue }
                    let req = InlineFormulaRequest(latex: stripped, fontSize: normalizedPointSize(pointSize))
                    if seen.insert(req).inserted {
                        requests.append(req)
                    }
                }
            }
        }
        return requests
    }

    /// Quantizes font point size to 0.5 pt increments matching KaTeX cache quantization.
    public static func normalizedPointSize(_ pointSize: CGFloat) -> CGFloat {
        guard pointSize.isFinite else { return 17 }
        return min(max((pointSize * 2).rounded() / 2, 11), 48)
    }

    /// Builds a baseline-aligned `NSAttributedString` attachment run for a cached KaTeX formula.
    ///
    /// `NSTextAttachment.bounds` uses typographic y-up coordinates relative to the text baseline:
    /// setting `origin.y = -formula.baselineFromBottom` places the formula's own baseline directly
    /// onto the surrounding prose line's baseline.
    @MainActor
    public static func attachmentString(
        for formula: HCKaTeXRenderedFormula,
        spokenFallback: String,
        attributes: [NSAttributedString.Key: Any]
    ) -> NSAttributedString {
        let baseImage = UIImage(cgImage: formula.cgImage, scale: formula.scale, orientation: .up)
        let foreground = (attributes[.foregroundColor] as? UIColor) ?? .label
        let displayImage: UIImage
        if formula.preservesOriginalColors {
            displayImage = baseImage.withRenderingMode(.alwaysOriginal)
        } else {
            displayImage = baseImage.withTintColor(foreground, renderingMode: .alwaysOriginal)
        }
        let attachment = NSTextAttachment()
        attachment.image = displayImage
        attachment.bounds = CGRect(
            x: 0,
            y: -formula.baselineFromBottom,
            width: formula.logicalSize.width,
            height: formula.logicalSize.height
        )
        let result = NSMutableAttributedString(attachment: attachment)
        var merged = attributes
        merged.removeValue(forKey: .baselineOffset)
        merged[.kern] = 0
        merged[.hcInlineFormulaSpokenText] = spokenFallback
        result.addAttributes(merged, range: NSRange(location: 0, length: result.length))
        return result
    }

    /// Computes a deterministic signature of currently cached inline KaTeX images in `blocks`
    /// (including column width quantization) so `HCNativeProseLayout` invalidates cached fallback
    /// heights whenever KaTeX bitmaps arrive or column width changes affect fitting.
    @MainActor
    public static func layoutMathSignature(
        for blocks: [MarkdownBlock],
        style: HCNativeProseStyle,
        scale: CGFloat,
        renderer: HCKaTeXRenderer?,
        maxInlineWidth: CGFloat? = nil
    ) -> String {
        guard let renderer, containsInlineMath(in: blocks) else { return "" }
        let requests = collectRequests(in: blocks, style: style)
        guard !requests.isEmpty else { return "" }
        var hasher = Hasher()
        var renderedCount = 0
        let quantizedWidth: Int = maxInlineWidth.flatMap { ($0.isFinite && $0 > 0) ? Int(floor($0)) : nil } ?? 0
        for req in requests {
            if let hit = renderer.cachedFormula(
                latex: req.latex,
                isDisplay: false,
                fontSize: req.fontSize,
                isDark: style.isDark,
                scale: scale
            ) {
                renderedCount += 1
                if let fitted = HCKaTeXInlineFitPolicy.fitted(hit, maxWidth: maxInlineWidth) {
                    hasher.combine(req.latex)
                    hasher.combine(Int((fitted.logicalSize.width * 10).rounded()))
                    hasher.combine(Int((fitted.logicalSize.height * 10).rounded()))
                    hasher.combine(Int((fitted.baselineFromBottom * 10).rounded()))
                } else {
                    hasher.combine("wrap:\(req.latex)")
                }
            }
        }
        guard renderedCount > 0 else { return "" }
        return "|katex:\(renderedCount):\(quantizedWidth):\(hasher.finalize())"
    }

    /// Produces a VoiceOver-friendly string replacing inline formula attachments (`\u{FFFC}`)
    /// with their readable mathematical text instead of the raw object replacement character.
    public static func accessibleText(for attributed: NSAttributedString) -> String {
        guard attributed.length > 0 else { return "" }
        let full = attributed.string
        guard full.contains("\u{FFFC}") else {
            return full.replacingOccurrences(of: "\u{2028}", with: "\n")
        }
        var output = ""
        output.reserveCapacity(full.count)
        let nsFull = full as NSString
        attributed.enumerateAttribute(
            .hcInlineFormulaSpokenText,
            in: NSRange(location: 0, length: attributed.length)
        ) { value, range, _ in
            if let spoken = value as? String {
                output.append(spoken)
            } else {
                output.append(nsFull.substring(with: range).replacingOccurrences(of: "\u{2028}", with: "\n"))
            }
        }
        return output
    }
}

// MARK: - Native Prose Host View (Zero Overhead Without Math, Async KaTeX When Present)

/// A run of Markdown text blocks drawn natively (`HCNativeProseUIView`), sized from `HCNativeProseLayout`.
///
/// When none of `blocks` contains inline math (the common case), renders `HCNativeProseRepresentable`
/// directly with zero task/state overhead. When inline math is present, renders `HCLaTeXMathFormatter`
/// placeholders synchronously on frame 1 (or cached KaTeX attachments immediately), renders any uncached
/// inline formulas asynchronously via `HCKaTeXRenderer`, and upgrades seamlessly to baseline-aligned
/// `NSTextAttachment`s without disrupting link taps, context menus, or dynamic font changes.
public struct HCNativeProseBlocks: View {
    public let blocks: [MarkdownBlock]
    public var listDepths: [Int: Int] = [:]
    public var mathRenderer: HCKaTeXRenderer = .shared
    /// False while a reply is actively streaming so sealed prefix blocks never shift height mid-stream.
    public var allowAsyncMath: Bool = true

    public init(
        blocks: [MarkdownBlock],
        listDepths: [Int: Int] = [:],
        mathRenderer: HCKaTeXRenderer = .shared,
        allowAsyncMath: Bool = true
    ) {
        self.blocks = blocks
        self.listDepths = listDepths
        self.mathRenderer = mathRenderer
        self.allowAsyncMath = allowAsyncMath
    }

    public var body: some View {
        if allowAsyncMath, HCNativeProseMathSupport.containsInlineMath(in: blocks) {
            HCNativeProseMathHost(blocks: blocks, listDepths: listDepths, mathRenderer: mathRenderer)
        } else {
            HCNativeProseRepresentable(blocks: blocks, listDepths: listDepths, mathRenderer: nil, mathRevision: 0)
        }
    }
}

private struct HCNativeProseMathHost: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.displayScale) private var displayScale

    let blocks: [MarkdownBlock]
    let listDepths: [Int: Int]
    let mathRenderer: HCKaTeXRenderer

    @State private var mathRevision = 0
    @State private var availableWidth: CGFloat?

    private struct FetchKey: Equatable {
        let requests: [HCNativeProseMathSupport.InlineFormulaRequest]
        let isDark: Bool
        let scale: CGFloat
    }

    var body: some View {
        let style = HCNativeProseStyle.shared(palette, dynamicTypeSize: dynamicTypeSize)
        let scale = max(1.0, displayScale)
        let requests = HCNativeProseMathSupport.collectRequests(in: blocks, style: style)
        let fetchKey = FetchKey(requests: requests, isDark: palette.isDark, scale: scale)
        let displayedCachedCount = requests.reduce(0) { count, req in
            let hit = mathRenderer.cachedFormula(
                latex: req.latex,
                isDisplay: false,
                fontSize: req.fontSize,
                isDark: palette.isDark,
                scale: scale
            ) != nil
            return count + (hit ? 1 : 0)
        }

        HCNativeProseRepresentable(
            blocks: blocks,
            listDepths: listDepths,
            mathRenderer: mathRenderer,
            mathRevision: mathRevision,
            maxInlineWidth: availableWidth
        )
        .onGeometryChange(for: CGFloat?.self) { proxy in
            let w = HCMarkdownProseStyle.effectiveProseWidth(proposedWidth: proxy.size.width)
            return (w.isFinite && w > 0) ? floor(w) : nil
        } action: { newWidth in
            guard newWidth != availableWidth else { return }
            availableWidth = newWidth
        }
        .task(id: fetchKey) {
            guard !fetchKey.requests.isEmpty else { return }
            var cachedNow = 0
            for req in fetchKey.requests {
                guard !Task.isCancelled else { return }
                if mathRenderer.cachedFormula(
                    latex: req.latex,
                    isDisplay: false,
                    fontSize: req.fontSize,
                    isDark: fetchKey.isDark,
                    scale: fetchKey.scale
                ) != nil {
                    cachedNow += 1
                    continue
                }
                if mathRenderer.cachedFailure(
                    latex: req.latex,
                    isDisplay: false,
                    fontSize: req.fontSize,
                    isDark: fetchKey.isDark,
                    scale: fetchKey.scale
                ) != nil {
                    continue
                }
                if let _ = try? await mathRenderer.render(
                    latex: req.latex,
                    isDisplay: false,
                    fontSize: req.fontSize,
                    isDark: fetchKey.isDark,
                    scale: fetchKey.scale,
                    cancellable: true
                ) {
                    cachedNow += 1
                }
            }
            if cachedNow != displayedCachedCount, !Task.isCancelled {
                mathRevision &+= 1
            }
        }
    }
}

/// Underlying UIKit representable for `HCNativeProseBlocks`.
struct HCNativeProseRepresentable: UIViewRepresentable {
    @Environment(\.hcPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.displayScale) private var displayScale
    @Environment(\.openURL) private var openURL
    @Environment(\.hcWorkspaceLinkRoot) private var workspaceRoot
    @Environment(\.chatMessageContextMenuProvider) private var messageMenuProvider
    let blocks: [MarkdownBlock]
    var listDepths: [Int: Int] = [:]
    var mathRenderer: HCKaTeXRenderer? = nil
    var mathRevision: Int = 0
    var maxInlineWidth: CGFloat? = nil

    func makeUIView(context: Context) -> HCNativeProseUIView {
        let view = HCNativeProseUIView()
        view.setContentCompressionResistancePriority(.required, for: .vertical)
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: HCNativeProseUIView, context: Context) {
        let widthHint = maxInlineWidth ?? (view.bounds.width > 0 ? floor(view.bounds.width) : nil)
        view.text = resolved(context.coordinator, maxInlineWidth: widthHint).text
        if case .heading = blocks.first { view.startsWithHeading = true } else { view.startsWithHeading = false }
        view.workspaceRoot = workspaceRoot
        view.messageMenuProvider = messageMenuProvider
        let openURL = openURL
        view.openLink = { url in openURL(url) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: HCNativeProseUIView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let effectiveWidth = HCMarkdownProseStyle.effectiveProseWidth(proposedWidth: width)
        let content = resolved(context.coordinator, maxInlineWidth: floor(effectiveWidth))
        return CGSize(width: effectiveWidth, height: HCNativeProseLayout.height(of: content.text, key: content.key, width: effectiveWidth))
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    private func resolved(_ coordinator: Coordinator, maxInlineWidth: CGFloat?) -> (text: NSAttributedString, key: String) {
        let style = HCNativeProseStyle.shared(palette, dynamicTypeSize: dynamicTypeSize)
        let scale = max(1.0, displayScale)
        let mathSignature = HCNativeProseMathSupport.layoutMathSignature(
            for: blocks,
            style: style,
            scale: scale,
            renderer: mathRenderer,
            maxInlineWidth: maxInlineWidth
        )
        if let cached = coordinator.cached,
           cached.blocks == blocks,
           cached.listDepths == listDepths,
           cached.style == style,
           cached.mathSignature == mathSignature,
           cached.mathRevision == mathRevision,
           cached.maxInlineWidth == maxInlineWidth {
            return (cached.text, cached.key)
        }
        let text = HCNativeProseText.build(
            blocks,
            listDepths: listDepths,
            style: style,
            mathRenderer: mathRenderer,
            displayScale: scale,
            maxInlineAttachmentWidth: maxInlineWidth
        )
        let key = HCNativeProseLayout.key(blocks, listDepths: listDepths, style: style, mathSignature: mathSignature)
        coordinator.cached = .init(
            blocks: blocks,
            listDepths: listDepths,
            style: style,
            mathSignature: mathSignature,
            mathRevision: mathRevision,
            maxInlineWidth: maxInlineWidth,
            text: text,
            key: key
        )
        return (text, key)
    }

    final class Coordinator {
        struct Cached {
            let blocks: [MarkdownBlock]
            let listDepths: [Int: Int]
            let style: HCNativeProseStyle
            let mathSignature: String
            let mathRevision: Int
            let maxInlineWidth: CGFloat?
            let text: NSAttributedString
            let key: String
        }
        var cached: Cached?
    }
}
#endif
