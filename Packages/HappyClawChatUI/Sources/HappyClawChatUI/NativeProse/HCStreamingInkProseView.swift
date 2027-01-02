import CoreGraphics
import Foundation

/// Pure ink-fade frontier policy for streaming native prose (Alma `ProseFlow` / `StreamTail` parity).
public enum HCStreamingInkRevealPolicy {
    /// Maximum number of trailing UTF-16 code units faded per display-link frame (`0.18 -> 1.0`).
    public static let tailCharacterSpan: Int = 20
    /// Oversized bursts (e.g. reconnect snapshots or >32KB batch jumps) settle immediately without
    /// per-frame attributed-string alpha animation so long replies stay cheap.
    public static let maxAnimatedDeltaUTF16: Int = 256
    /// Maximum total block UTF-16 length eligible for per-frame ink fading: above this cap, copying
    /// and redrawing the whole block at 60 Hz undermines long-text batching, so deltas settle immediately.
    public static let maxAnimatedTotalUTF16: Int = 4_096
    /// Duration (seconds) for newly arrived ink to settle to full opacity after the last delta.
    public static let settleDuration: TimeInterval = 0.24
    /// Minimum alpha at the leading edge of freshly arrived characters.
    public static let edgeAlpha: CGFloat = 0.18

    /// Computes normalized settle progress (`0` = freshly arrived, `1` = fully opaque).
    public nonisolated static func settleProgress(elapsed: TimeInterval) -> CGFloat {
        guard elapsed.isFinite, elapsed > 0 else { return 0 }
        return CGFloat(min(1.0, elapsed / settleDuration))
    }

    /// True when a delta growth should settle immediately instead of running ink-fade frames.
    public nonisolated static func shouldSettleImmediately(
        totalUTF16Length: Int,
        previousUTF16Length: Int
    ) -> Bool {
        let newlyAdded = totalUTF16Length - previousUTF16Length
        return previousUTF16Length <= 0
            || newlyAdded <= 0
            || newlyAdded > maxAnimatedDeltaUTF16
            || totalUTF16Length > maxAnimatedTotalUTF16
    }

    /// Computes the strictly bounded trailing character range (`<= tailCharacterSpan`) that should
    /// fade in, or `nil` once settled or when the burst exceeds `maxAnimatedDeltaUTF16`.
    public nonisolated static func fadeTailRange(
        totalUTF16Length: Int,
        previousUTF16Length: Int,
        progress: CGFloat
    ) -> NSRange? {
        guard totalUTF16Length > 0, progress < 1.0 else { return nil }
        guard !shouldSettleImmediately(totalUTF16Length: totalUTF16Length, previousUTF16Length: previousUTF16Length) else {
            return nil
        }
        let span = min(totalUTF16Length, tailCharacterSpan)
        guard span > 0 else { return nil }
        return NSRange(location: totalUTF16Length - span, length: span)
    }

    /// Alpha for character offset `offset` within `tailRange` (`0 ..< tailRange.length`) at `progress`.
    public nonisolated static func characterAlpha(offsetInTail: Int, tailLength: Int, progress: CGFloat) -> CGFloat {
        guard tailLength > 0 else { return 1.0 }
        let t = CGFloat(offsetInTail + 1) / CGFloat(tailLength) // 0..1 towards end
        // Earlier characters in the tail settle first; the very last character reaches 1.0 at progress == 1.
        let raw = 1.0 - t * (1.0 - progress) * (1.0 - edgeAlpha)
        return min(1.0, max(edgeAlpha, raw))
    }
}

#if canImport(UIKit)
import HappyClawCore
import HappyClawDesignSystem
import QuartzCore
import SwiftUI
import UIKit

/// Draws the currently streaming open Markdown prose block natively with a smooth CoreGraphics
/// ink-settling frontier over newly arrived characters. Rebuilds `NSAttributedString` only when
/// the block's text actually changes, and drives the fade purely via `draw(_:)` without
/// re-parsing Markdown or invalidating SwiftUI layout on every frame.
public final class HCStreamingInkUIView: UIView, UIGestureRecognizerDelegate {
    private var baseText = NSAttributedString()
    private var displayText = NSAttributedString()
    private var previousLength = 0
    private var deltaTimestamp: CFTimeInterval = 0
    private var displayLink: CADisplayLink?
    private var reduceMotion = false
    private var hasInlineCode = false
    private var cachedInlineCodeLayout: HCNativeInlineCodeLayout?
    private var lastSyncedDisplayText: NSAttributedString?
    private var hitTester: HCNativeProseHitTester?
    public private(set) var links: [(title: String, url: URL)] = []
    public var openLink: @MainActor (URL) -> Void = { _ in } {
        didSet { refreshAccessibilityActions() }
    }
    public var startsWithHeading = false {
        didSet { refreshAccessibilityActions() }
    }

    private lazy var tap: UITapGestureRecognizer = {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delaysTouchesEnded = false
        tap.delegate = self
        return tap
    }()

    public override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        addGestureRecognizer(tap)
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self]) { (view: HCStreamingInkUIView, _) in
            view.cachedInlineCodeLayout = nil
            view.lastSyncedDisplayText = nil
            view.setNeedsDisplay()
        }
    }

    public required init?(coder: NSCoder) { nil }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            stopDisplayLink()
        } else if !reduceMotion, displayLink == nil, shouldKeepAnimating(at: CACurrentMediaTime()) {
            startDisplayLink()
        } else if displayText != baseText {
            // Reattached after the 240 ms settle deadline elapsed offscreen: restore full opaque ink.
            settleToFullOpacity()
        }
    }

    public func update(attributed: NSAttributedString, reduceMotion: Bool) {
        self.reduceMotion = reduceMotion
        guard attributed != baseText else {
            if window != nil, displayLink == nil, displayText != baseText,
               reduceMotion || !shouldKeepAnimating(at: CACurrentMediaTime()) {
                settleToFullOpacity()
            }
            return
        }
        let oldLength = baseText.length
        baseText = attributed
        hitTester = nil
        links = HCNativeLinks.all(in: attributed)
        accessibilityLabel = attributed.string.replacingOccurrences(of: "\u{2028}", with: "\n")
        refreshAccessibilityActions()
        hasInlineCode = HCNativeInlineCodeBackgroundRenderer.containsInlineCode(in: attributed)
        cachedInlineCodeLayout = nil
        lastSyncedDisplayText = nil

        if reduceMotion || HCStreamingInkRevealPolicy.shouldSettleImmediately(
            totalUTF16Length: attributed.length,
            previousUTF16Length: oldLength
        ) {
            previousLength = attributed.length
            displayText = attributed
            stopDisplayLink()
            setNeedsDisplay()
            return
        }

        previousLength = oldLength
        deltaTimestamp = CACurrentMediaTime()
        applyInkAlpha(progress: 0)
        if window != nil {
            startDisplayLink()
        }
        setNeedsDisplay()
    }

    private func settleToFullOpacity() {
        displayText = baseText
        previousLength = baseText.length
        stopDisplayLink()
        setNeedsDisplay()
    }

    public override func accessibilityActivate() -> Bool {
        guard links.count == 1, let url = links.first?.url else { return false }
        openLink(url)
        return true
    }

    private func refreshAccessibilityActions() {
        var traits: UIAccessibilityTraits = .staticText
        if !links.isEmpty { traits.insert(.link) }
        if startsWithHeading { traits.insert(.header) }
        accessibilityTraits = traits
        let open = openLink
        accessibilityCustomActions = links.count > 1 ? HCNativeLinks.actions(for: links, open: open) : nil
    }

    public func link(at point: CGPoint) -> URL? {
        guard !links.isEmpty else { return nil }
        let tester = hitTester ?? HCNativeProseHitTester(text: baseText)
        hitTester = tester
        return tester.link(at: point, width: bounds.width)
    }

    private func shouldReceiveTap(at point: CGPoint) -> Bool {
        guard !links.isEmpty else { return false }
        guard !HCScrollGestureHierarchy.hasActiveAncestorScroll(from: self) else { return false }
        return link(at: point) != nil
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === tap else { return true }
        return shouldReceiveTap(at: touch.location(in: self))
    }

    public override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === tap else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        return shouldReceiveTap(at: gestureRecognizer.location(in: self))
    }

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        if let url = link(at: recognizer.location(in: self)) {
            openLink(url)
        }
    }

    func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func shouldKeepAnimating(at now: CFTimeInterval) -> Bool {
        HCStreamingInkRevealPolicy.settleProgress(elapsed: now - deltaTimestamp) < 1.0
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(handleFrame(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func handleFrame(_ link: CADisplayLink) {
        let progress = HCStreamingInkRevealPolicy.settleProgress(elapsed: link.targetTimestamp - deltaTimestamp)
        if progress >= 1.0 {
            displayText = baseText
            previousLength = baseText.length
            stopDisplayLink()
        } else {
            applyInkAlpha(progress: progress)
        }
        setNeedsDisplay()
    }

    private func applyInkAlpha(progress: CGFloat) {
        guard let tailRange = HCStreamingInkRevealPolicy.fadeTailRange(
            totalUTF16Length: baseText.length,
            previousUTF16Length: previousLength,
            progress: progress
        ) else {
            displayText = baseText
            return
        }
        let mutable = NSMutableAttributedString(attributedString: baseText)
        let nsString = mutable.string as NSString
        var cursor = tailRange.location
        let tailEnd = tailRange.location + tailRange.length
        while cursor < tailEnd {
            let composed = nsString.rangeOfComposedCharacterSequence(at: cursor)
            let range = NSIntersectionRange(composed, tailRange)
            guard range.length > 0 else { break }
            let offset = range.location - tailRange.location
            let alpha = HCStreamingInkRevealPolicy.characterAlpha(
                offsetInTail: offset,
                tailLength: tailRange.length,
                progress: progress
            )
            let baseColor = (mutable.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? UIColor)
                ?? UIColor.label
            mutable.addAttribute(.foregroundColor, value: baseColor.withAlphaComponent(alpha), range: range)
            cursor = range.location + range.length
        }
        displayText = mutable
    }

    public override func draw(_ rect: CGRect) {
        if hasInlineCode, let ctx = UIGraphicsGetCurrentContext(), bounds.width > 0 {
            let layout: HCNativeInlineCodeLayout
            if let cached = cachedInlineCodeLayout, abs(cached.width - bounds.width) <= 0.01 {
                layout = cached
            } else {
                layout = HCNativeInlineCodeLayout(text: baseText, width: bounds.width)
                cachedInlineCodeLayout = layout
                lastSyncedDisplayText = baseText
            }
            if lastSyncedDisplayText !== displayText {
                layout.syncForegroundColors(from: displayText)
                lastSyncedDisplayText = displayText
            }
            layout.draw(in: ctx, at: .zero)
            return
        }
        displayText.draw(with: bounds, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
    }
}

/// SwiftUI bridge for the open streaming prose block with smooth CoreGraphics ink reveal.
public struct HCStreamingInkProseBlock: UIViewRepresentable {
    @Environment(\.hcPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    public let block: MarkdownBlock
    public var listDepth: Int = 0

    public init(block: MarkdownBlock, listDepth: Int = 0) {
        self.block = block
        self.listDepth = listDepth
    }

    public func makeUIView(context: Context) -> HCStreamingInkUIView {
        let view = HCStreamingInkUIView()
        view.setContentCompressionResistancePriority(.required, for: .vertical)
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return view
    }

    public func updateUIView(_ view: HCStreamingInkUIView, context: Context) {
        let built = resolved(context.coordinator)
        view.update(attributed: built.text, reduceMotion: reduceMotion)
        if case .heading = block { view.startsWithHeading = true } else { view.startsWithHeading = false }
        let openURL = openURL
        view.openLink = { url in openURL(url) }
    }

    public static func dismantleUIView(_ view: HCStreamingInkUIView, coordinator: Coordinator) {
        view.stopDisplayLink()
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, uiView: HCStreamingInkUIView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let effectiveWidth = HCMarkdownProseStyle.effectiveProseWidth(proposedWidth: width)
        let built = resolved(context.coordinator)
        let height = HCNativeProseLayout.measure(built.text, width: effectiveWidth)
        return CGSize(width: effectiveWidth, height: height)
    }

    public func makeCoordinator() -> Coordinator { Coordinator() }

    private func resolved(_ coordinator: Coordinator) -> (text: NSAttributedString, block: MarkdownBlock) {
        let repaired = Self.repairedBlock(block)
        let style = HCNativeProseStyle.shared(palette, dynamicTypeSize: dynamicTypeSize)
        if let cached = coordinator.cached,
           cached.block == repaired,
           cached.listDepth == listDepth,
           cached.style == style {
            return (cached.text, repaired)
        }
        let depths = listDepth > 0 ? [repaired.id: listDepth] : [:]
        // Disable global InlineMarkdown caching for transient streaming prefixes so settled rows stay cached.
        let text = HCNativeProseText.build([repaired], listDepths: depths, style: style, cacheResult: false)
        coordinator.cached = .init(block: repaired, listDepth: listDepth, style: style, text: text)
        return (text, repaired)
    }

    private static func repairedBlock(_ block: MarkdownBlock) -> MarkdownBlock {
        switch block {
        case let .paragraph(id, text):
            .paragraph(id: id, text: MarkdownStreamingTailRepair.repair(text))
        case let .heading(id, level, text):
            .heading(id: id, level: level, text: MarkdownStreamingTailRepair.repair(text))
        case let .bullet(id, text):
            .bullet(id: id, text: MarkdownStreamingTailRepair.repair(text))
        case let .numbered(id, index, text):
            .numbered(id: id, index: index, text: MarkdownStreamingTailRepair.repair(text))
        default:
            block
        }
    }

    public final class Coordinator {
        public struct Cached {
            public let block: MarkdownBlock
            public let listDepth: Int
            public let style: HCNativeProseStyle
            public let text: NSAttributedString
        }
        public var cached: Cached?
    }
}
#endif
