#if canImport(UIKit)
import HappyClawCore
import HappyClawDesignSystem
import SwiftUI
import UIKit

/// Fonts and colours of native prose, resolved once from the palette.
public struct HCNativeProseStyle: Equatable {
    public let body: UIFont
    public let quote: UIFont
    public let headings: [UIFont] // level 1, 2, 3+
    public let bullet: UIFont
    public let number: UIFont
    public let primary: UIColor
    public let secondary: UIColor
    public let accent: UIColor
    public let codeBackground: UIColor
    /// Everything that changes the layout (not the colours): part of the height cache key.
    public let layoutKey: String
    /// Combined reading scale (`body.pointSize / 17`) used to scale size-tuned tracking proportionally.
    public let textScale: CGFloat

    /// Dynamic Type size the fonts were resolved for (the view's, not only the app's).
    public let category: UIContentSizeCategory

    public init(palette: HappyClawPalette, category: UIContentSizeCategory = .large) {
        self.category = category
        let traits = UITraitCollection(preferredContentSizeCategory: category)
        body = palette.proseUIFont(size: 17, traits: traits)
        quote = palette.proseUIFont(size: 15, traits: traits)
        headings = [
            palette.proseUIFont(size: 21, traits: traits).withWeight(.bold),
            palette.proseUIFont(size: 19, traits: traits).withWeight(.bold),
            palette.proseUIFont(size: 18, traits: traits).withWeight(.semibold),
            palette.proseUIFont(size: 17, traits: traits).withWeight(.semibold),
        ]
        bullet = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits).withWeight(.semibold)
        number = UIFont.monospacedDigitSystemFont(
            ofSize: UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traits).pointSize, weight: .semibold
        ) // hc-allow-fixed-font: Dynamic Type subheadline size
        primary = UIColor(palette.textPrimary)
        secondary = UIColor(palette.textSecondary)
        accent = UIColor(palette.accent)
        codeBackground = UIColor(HCFormulaMetrics.inlineCodeBackgroundColor(for: palette))
        textScale = max(0.5, body.pointSize / HCMarkdownProseStyle.Level.body.basePointSize)
        layoutKey = ([body, quote] + headings + [bullet, number]).map { "\($0.fontName)@\($0.pointSize)" }.joined(separator: ",")
    }
}

@MainActor
extension HCNativeProseStyle {
    private static var last: (palette: HappyClawPalette, category: UIContentSizeCategory, style: HCNativeProseStyle)?

    /// The style for `palette` at the view's Dynamic Type size, built once per change.
    public static func shared(_ palette: HappyClawPalette, dynamicTypeSize: DynamicTypeSize) -> HCNativeProseStyle {
        let category = UIContentSizeCategory(dynamicTypeSize)
        if let last, last.palette == palette, last.category == category { return last.style }
        let style = HCNativeProseStyle(palette: palette, category: category)
        last = (palette, category, style)
        return style
    }
}

extension NSAttributedString.Key {
    /// Link target of native prose (drawn in the accent colour, opened by `HCNativeProseUIView`).
    public static let hcLink = NSAttributedString.Key("io.happyclaw.nativeProse.link")
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        UIFont(descriptor: fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]]), size: pointSize)
    }

    func adding(_ traits: UIFontDescriptor.SymbolicTraits) -> UIFont {
        guard let descriptor = fontDescriptor.withSymbolicTraits(fontDescriptor.symbolicTraits.union(traits)) else { return self }
        return UIFont(descriptor: descriptor, size: pointSize)
    }
}

/// Builds the attributed text of a run of Markdown text blocks, matching `MarkdownBlockView`'s
/// layout: 10 pt between blocks, 4.5 pt line spacing in body text, bullets and numbers hanging.
public enum HCNativeProseText {
    public static let blockSpacing: CGFloat = 10
    public static let bodyLineSpacing: CGFloat = 4.5

    public static func bulletMarker(depth: Int) -> String {
        switch depth % 3 {
        case 1: "◦"
        case 2: "▪"
        default: "•"
        }
    }

    public static func build(_ blocks: [MarkdownBlock], listDepths: [Int: Int] = [:], style: HCNativeProseStyle, cacheResult: Bool = true) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for (index, block) in blocks.enumerated() {
            let isLast = index == blocks.count - 1
            let piece: NSAttributedString
            switch block {
            case let .heading(_, level, text):
                let font = style.headings[min(max(level, 1), style.headings.count) - 1]
                let topSpacing = HCMarkdownProseStyle.headingTopPadding(level: level)
                let paragraph = paragraphStyle(lineSpacing: 0, before: topSpacing, isLast: isLast)
                let tracking = HCMarkdownProseStyle.Level.heading(level).trackingPoints(textScale: style.textScale)
                piece = inline(text, font: font, color: style.primary, paragraph: paragraph, style: style, tracking: tracking, cacheResult: cacheResult)
            case let .bullet(id, text):
                let depth = listDepths[id] ?? 0
                piece = hanging(marker: bulletMarker(depth: depth), markerFont: style.bullet, gap: 9, depth: depth, text: text, isLast: isLast, style: style, cacheResult: cacheResult)
            case let .numbered(id, number, text):
                let depth = listDepths[id] ?? 0
                piece = hanging(marker: "\(number).", markerFont: style.number, gap: 8, depth: depth, text: text, isLast: isLast, style: style, cacheResult: cacheResult)
            case let .paragraph(_, text):
                let paragraph = paragraphStyle(lineSpacing: bodyLineSpacing, before: 0, isLast: isLast)
                let tracking = HCMarkdownProseStyle.Level.body.trackingPoints(textScale: style.textScale)
                piece = inline(text, font: style.body, color: style.primary, paragraph: paragraph, style: style, tracking: tracking, cacheResult: cacheResult)
            case let .blockquote(_, text):
                let paragraph = paragraphStyle(lineSpacing: 4, before: 0, isLast: isLast)
                let tracking = HCMarkdownProseStyle.Level.quote.trackingPoints(textScale: style.textScale)
                piece = inline(text, font: style.quote, color: style.secondary, paragraph: paragraph, style: style, tracking: tracking, cacheResult: cacheResult)
            default:
                continue
            }
            if out.length > 0 { out.append(NSAttributedString(string: "\n")) }
            out.append(piece)
        }
        return out
    }

    private static func paragraphStyle(lineSpacing: CGFloat, before: CGFloat, isLast: Bool) -> NSMutableParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        paragraph.paragraphSpacingBefore = before
        // Text layout adds `lineSpacing` after a paragraph's last line too (SwiftUI `Text` only
        // between lines): it is part of the gap to the next block.
        paragraph.paragraphSpacing = isLast ? 0 : max(0, blockSpacing - lineSpacing)
        // No optimal (CJK-aware) line breaking or hyphenation: building their tokenizers and
        // dictionaries on the main thread while measuring was a large part of the scroll cost.
        paragraph.lineBreakStrategy = []
        paragraph.hyphenationFactor = 0
        return paragraph
    }

    private static func hanging(marker: String, markerFont: UIFont, gap: CGFloat, depth: Int, text: String, isLast: Bool, style: HCNativeProseStyle, cacheResult: Bool) -> NSAttributedString {
        let leading: CGFloat = 2 + CGFloat(max(0, depth)) * 16
        let markerWidth = ceil((marker as NSString).size(withAttributes: [.font: markerFont]).width)
        let indent = leading + markerWidth + gap
        let paragraph = paragraphStyle(lineSpacing: bodyLineSpacing, before: 0, isLast: isLast)
        paragraph.firstLineHeadIndent = leading
        paragraph.headIndent = indent
        paragraph.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
        paragraph.defaultTabInterval = indent
        let out = NSMutableAttributedString(string: marker + "\t", attributes: [
            .font: markerFont, .foregroundColor: style.secondary, .paragraphStyle: paragraph,
        ])
        let tracking = HCMarkdownProseStyle.Level.body.trackingPoints(textScale: style.textScale)
        out.append(inline(text, font: style.body, color: style.primary, paragraph: paragraph, style: style, tracking: tracking, cacheResult: cacheResult))
        return out
    }

    /// Inline Markdown (bold, italic, `code`, strikethrough, links, and inline math) of one block.
    /// Line breaks inside a block become line separators, so they keep the block's paragraph spacing.
    /// Plain URLs outside inline code spans are also linked so unbracketed links stay tappable.
    public static func inline(
        _ raw: String,
        font: UIFont,
        color: UIColor,
        paragraph: NSParagraphStyle,
        style: HCNativeProseStyle,
        tracking: CGFloat = 0,
        cacheResult: Bool = true
    ) -> NSAttributedString {
        if let initialMasked = HCFormulaMetrics.maskInlineMath(raw) {
            var masked = initialMasked
            var parsed = inlinePlain(masked.maskedMarkdown, font: font, color: color, paragraph: paragraph, style: style, tracking: tracking, cacheResult: cacheResult)
            var located = HCFormulaMetrics.locateUniquePlaceholderNSRanges(
                in: parsed.string,
                prefix: masked.prefix,
                expectedCount: masked.replacements.count
            )
            if located == nil {
                if let retried = HCFormulaMetrics.maskInlineMath(raw, avoiding: parsed.string) {
                    masked = retried
                    parsed = inlinePlain(masked.maskedMarkdown, font: font, color: color, paragraph: paragraph, style: style, tracking: tracking, cacheResult: false)
                    located = HCFormulaMetrics.locateUniquePlaceholderNSRanges(
                        in: parsed.string,
                        prefix: masked.prefix,
                        expectedCount: masked.replacements.count
                    )
                }
                guard located != nil else {
                    return inlinePlain(raw, font: font, color: color, paragraph: paragraph, style: style, tracking: tracking, cacheResult: cacheResult)
                }
            }
            guard let matches = located, !matches.isEmpty else { return parsed }
            let baseMathFont = HCFormulaMetrics.inlineFormulaUIFont(matching: font)
            let baseline = HCFormulaMetrics.inlineFormulaBaselineOffset(for: font)
            let rebuilt = NSMutableAttributedString()
            let totalLength = parsed.length
            var cursor = 0
            for match in matches {
                let nsRange = match.range
                guard nsRange.location >= cursor, nsRange.location + nsRange.length <= totalLength else {
                    return inlinePlain(raw, font: font, color: color, paragraph: paragraph, style: style, tracking: tracking, cacheResult: cacheResult)
                }
                if nsRange.location > cursor {
                    rebuilt.append(parsed.attributedSubstring(from: NSRange(location: cursor, length: nsRange.location - cursor)))
                }
                var attrs = parsed.attributes(at: nsRange.location, effectiveRange: nil)
                var mathFont = baseMathFont
                if let existingFont = attrs[.font] as? UIFont {
                    let traits = existingFont.fontDescriptor.symbolicTraits.intersection([.traitBold, .traitItalic])
                    if !traits.isEmpty { mathFont = baseMathFont.adding(traits) }
                }
                attrs[.font] = mathFont
                attrs[.baselineOffset] = baseline
                attrs[.kern] = 0
                let formatted = masked.replacements[match.replacementIndex].formatted
                rebuilt.append(NSAttributedString(string: lineSeparated(formatted), attributes: attrs))
                cursor = nsRange.location + nsRange.length
            }
            if cursor < totalLength {
                rebuilt.append(parsed.attributedSubstring(from: NSRange(location: cursor, length: totalLength - cursor)))
            }
            return rebuilt
        }
        return inlinePlain(raw, font: font, color: color, paragraph: paragraph, style: style, tracking: tracking, cacheResult: cacheResult)
    }

    private static func inlinePlain(
        _ raw: String,
        font: UIFont,
        color: UIColor,
        paragraph: NSParagraphStyle,
        style: HCNativeProseStyle,
        tracking: CGFloat,
        cacheResult: Bool
    ) -> NSAttributedString {
        var base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
        if tracking != 0 { base[.kern] = tracking }
        guard let parsed = InlineMarkdown.attributed(raw, cacheResult: cacheResult) else {
            let fallback = NSMutableAttributedString(string: lineSeparated(raw), attributes: base)
            applyPlainLinks(to: fallback, accent: style.accent)
            return fallback
        }
        let out = NSMutableAttributedString()
        for run in parsed.runs {
            var attributes = base
            let intent = run.inlinePresentationIntent ?? []
            let isCode = intent.contains(.code)
            var runFont = font
            if isCode {
                runFont = HappyClawPalette.inlineCodeUIFont(matching: font)
                attributes[.kern] = 0
                attributes[.hcInlineCode] = style.codeBackground
            } else {
                var traits: UIFontDescriptor.SymbolicTraits = []
                if intent.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
                if intent.contains(.emphasized) { traits.insert(.traitItalic) }
                if !traits.isEmpty { runFont = font.adding(traits) }
            }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            attributes[.font] = runFont
            let segment = lineSeparated(String(parsed[run.range].characters))
            if let link = run.link {
                if !isCode, let repaired = ChatPlainLinkDetector.repairedAutolinkMatches(segment: segment, existingLink: link) {
                    let piece = NSMutableAttributedString(string: segment, attributes: attributes)
                    for match in repaired {
                        piece.addAttributes([.hcLink: match.url, .foregroundColor: style.accent], range: match.range)
                    }
                    out.append(piece)
                } else {
                    // Not `.link`: string drawing paints that the system blue, SwiftUI `Text` the tint.
                    attributes[.hcLink] = link
                    attributes[.foregroundColor] = style.accent
                    out.append(NSAttributedString(string: segment, attributes: attributes))
                }
            } else {
                let piece = NSMutableAttributedString(string: segment, attributes: attributes)
                if !isCode {
                    applyPlainLinks(to: piece, accent: style.accent)
                }
                out.append(piece)
            }
        }
        return out
    }

    private static func applyPlainLinks(to text: NSMutableAttributedString, accent: UIColor) {
        let matches = ChatPlainLinkDetector.matches(in: text.string)
        guard !matches.isEmpty else { return }
        for match in matches {
            text.addAttributes([.hcLink: match.url, .foregroundColor: accent], range: match.range)
        }
    }

    public static func lineSeparated(_ text: String) -> String {
        text.contains("\n") ? text.replacingOccurrences(of: "\n", with: "\u{2028}") : text
    }
}

/// Heights of native prose per text and width, so a row measured once never lays its text out
/// again (scrolling back, reconfigures, reuse).
@MainActor
public enum HCNativeProseLayout {
    private static let heights: NSCache<NSString, NSNumber> = {
        let cache = NSCache<NSString, NSNumber>()
        cache.countLimit = 8_000
        return cache
    }()

    public static func removeAll() {
        heights.removeAllObjects()
        naturalSizes.removeAllObjects()
    }

    public static func key(_ blocks: [MarkdownBlock], listDepths: [Int: Int] = [:], style: HCNativeProseStyle) -> String {
        var hasher = Hasher()
        for block in blocks {
            hasher.combine(block.nativeTextFingerprint)
            if let depth = listDepths[block.id], depth > 0 {
                hasher.combine(depth)
            }
        }
        return "\(blocks.count)|\(hasher.finalize())|\(style.layoutKey)"
    }

    public static func height(of text: NSAttributedString, key: String, width: CGFloat) -> CGFloat {
        guard width > 0, width.isFinite else { return 0 }
        let cacheKey = "\(key)|\(Int((width * 2).rounded()))" as NSString
        if let cached = heights.object(forKey: cacheKey) { return CGFloat(cached.doubleValue) }
        let height = measure(text, width: width)
        heights.setObject(NSNumber(value: Double(height)), forKey: cacheKey)
        return height
    }

    /// Size of `text` laid out without wrapping (code that scrolls sideways, table cells).
    public static func naturalSize(of text: NSAttributedString, key: String) -> CGSize {
        let cacheKey = "\(key)|natural" as NSString
        if let cached = naturalSizes.object(forKey: cacheKey) { return cached.cgSizeValue }
        let rect = text.boundingRect(
            with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
        )
        let size = CGSize(width: ceil(rect.width), height: ceil(rect.height))
        naturalSizes.setObject(NSValue(cgSize: size), forKey: cacheKey)
        return size
    }

    private static let naturalSizes: NSCache<NSString, NSValue> = {
        let cache = NSCache<NSString, NSValue>()
        cache.countLimit = 4_000
        return cache
    }()

    /// The same string-drawing layout `HCNativeProseUIView.draw` uses.
    public static func measure(_ text: NSAttributedString, width: CGFloat) -> CGFloat {
        let rect = text.boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
        )
        return ceil(rect.height)
    }
}

private extension MarkdownBlock {
    var nativeTextFingerprint: String {
        switch self {
        case let .heading(_, level, text): "h\(level):\(text)"
        case let .bullet(_, text): "b:\(text)"
        case let .numbered(_, index, text): "n\(index):\(text)"
        case let .paragraph(_, text): "p:\(text)"
        case let .blockquote(_, text): "q:\(text)"
        default: ""
        }
    }
}

/// Links of an attributed text, in reading order (for VoiceOver and the tap target).
@MainActor
public enum HCNativeLinks {
    /// Fast zero-allocation check for whether `text` contains any `.hcLink` attribute.
    public static func containsLink(in text: NSAttributedString) -> Bool {
        var found = false
        text.enumerateAttribute(.hcLink, in: NSRange(location: 0, length: text.length)) { value, _, stop in
            let hasURL: Bool = switch value {
            case is URL: true
            case let string as String: URL(string: string) != nil
            default: false
            }
            if hasURL {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    public static func all(in text: NSAttributedString) -> [(title: String, url: URL)] {
        var links: [(String, URL)] = []
        text.enumerateAttribute(.hcLink, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            let url: URL? = switch value {
            case let url as URL: url
            case let string as String: URL(string: string)
            default: nil
            }
            guard let url else { return }
            links.append(((text.string as NSString).substring(with: range), url))
        }
        return links
    }

    /// One VoiceOver action per link ("打开链接：标题").
    public static func actions(for links: [(title: String, url: URL)], open: @escaping @MainActor (URL) -> Void) -> [UIAccessibilityCustomAction] {
        links.map { link in
            let url = link.url
            return UIAccessibilityCustomAction(name: "打开链接：" + link.title) { @MainActor _ in
                open(url)
                return true
            }
        }
    }
}

/// Draws attributed prose with string drawing; taps on links go to `openLink`, and long-pressing
/// a link uses a native `UIContextMenuInteraction` so it wins over the outer message `.contextMenu`
/// only when the touch lands on a link.
public final class HCNativeProseUIView: UIView, UIGestureRecognizerDelegate, UIContextMenuInteractionDelegate {
    public var text = NSAttributedString() {
        didSet {
            guard text != oldValue else { return }
            hitTester = nil
            hasInlineCode = HCNativeInlineCodeBackgroundRenderer.containsInlineCode(in: text)
            cachedInlinePills = nil
            accessibilityLabel = text.string.replacingOccurrences(of: "\u{2028}", with: "\n")
            links = HCNativeLinks.all(in: text)
            refreshAccessibilityActions()
            setNeedsDisplay()
        }
    }
    public var openLink: @MainActor (URL) -> Void = { _ in } {
        didSet { refreshAccessibilityActions() }
    }
    /// The run starts with a heading: VoiceOver's heading rotor stops on it.
    public var startsWithHeading = false {
        didSet { refreshAccessibilityActions() }
    }
    public private(set) var links: [(title: String, url: URL)] = []
    private var hitTester: HCNativeProseHitTester?
    private var hasInlineCode = false
    private var cachedInlinePills: (width: CGFloat, pills: [HCNativeInlineCodeBackgroundRenderer.PillRect])?
    private var activeContextMenuURL: URL?
    /// Coordinates share-sheet presentation across UIKit's variable callback ordering between
    /// `willEndFor` and `UIAction` handler execution (on iOS 14+, `willEndFor` typically fires
    /// BEFORE the action handler).
    private enum ContextMenuLifecycle {
        case idle
        case open
        case dismissing
    }
    private var contextMenuState: ContextMenuLifecycle = .idle
    private var contextMenuSessionID: UInt64 = 0
    private var pendingShareAfterMenuDismiss: (url: URL, point: CGPoint)?
    /// Optional workspace host root so long-pressing a workspace file link offers "预览文件"
    /// instead of a false "不安全的链接" warning.
    public var workspaceRoot: String? = nil
    /// Optional message-level context menu shown when long-pressing non-link prose.
    public var messageMenuProvider: ChatMessageContextMenuProvider? = nil
    private let messageMenuAnchorView = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    private var lastMessageMenuLocation: CGPoint = .zero
    private var activeContextMenuIsMessageMenu = false
    /// Injectable share presenter so unit tests can verify both callback orders without a window.
    public var presentShare: @MainActor (URL, UIView, CGPoint) -> Void = { url, view, point in
        HCLinkPressMenu.presentShareSheet(url: url, from: view, at: point)
    }
    public private(set) lazy var tap: UITapGestureRecognizer = {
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
        addInteraction(UIContextMenuInteraction(delegate: self))
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self]) { (view: HCNativeProseUIView, _) in
            view.cachedInlinePills = nil
            view.setNeedsDisplay()
        }
    }

    public required init?(coder: NSCoder) { nil }

    public override func draw(_ rect: CGRect) {
        if hasInlineCode, let ctx = UIGraphicsGetCurrentContext(), bounds.width > 0 {
            let pills: [HCNativeInlineCodeBackgroundRenderer.PillRect]
            if let cached = cachedInlinePills, abs(cached.width - bounds.width) <= 0.5 {
                pills = cached.pills
            } else {
                pills = HCNativeInlineCodeBackgroundRenderer.pillRects(in: text, width: bounds.width)
                cachedInlinePills = (bounds.width, pills)
            }
            HCNativeInlineCodeBackgroundRenderer.draw(pills, in: ctx)
        }
        text.draw(with: bounds, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
    }

    /// VoiceOver double-tap: a run with one link opens it; with several, the custom actions do.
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

    /// Only a tap on a link (while enclosing scroll views are idle) is this view's; every other
    /// touch (plain prose, fling-stop, scrolling, swipe-to-quote) is declined synchronously at
    /// touch-down so the gesture never holds or delays list touches.
    public func shouldReceiveTap(at point: CGPoint) -> Bool {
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
        if let url = link(at: recognizer.location(in: self)) { openLink(url) }
    }

    public func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        if !links.isEmpty, let hit = linkHit(at: location) {
            contextMenuSessionID &+= 1
            activeContextMenuURL = hit.url
            activeContextMenuIsMessageMenu = false
            pendingShareAfterMenuDismiss = nil
            contextMenuState = .open
            let url = hit.url
            return HCLinkPressMenu.contextMenuConfiguration(
                url: url,
                words: hit.words,
                workspaceRoot: workspaceRoot,
                open: openLink,
                onShare: { [weak self] in
                    self?.requestShareFromContextMenu(url: url, at: location)
                }
            )
        }
        guard let provider = messageMenuProvider else {
            activeContextMenuURL = nil
            activeContextMenuIsMessageMenu = false
            pendingShareAfterMenuDismiss = nil
            contextMenuState = .idle
            return nil
        }
        contextMenuSessionID &+= 1
        activeContextMenuURL = nil
        activeContextMenuIsMessageMenu = true
        pendingShareAfterMenuDismiss = nil
        contextMenuState = .open
        lastMessageMenuLocation = location
        return UIContextMenuConfiguration(
            identifier: ChatMessageContextMenuProvider.messageMenuIdentifier as NSString,
            previewProvider: nil,
            actionProvider: { [weak self] _ in
                guard let self else { return nil }
                return provider.makeMenu { [weak self] url in
                    self?.requestShareFromContextMenu(url: url, at: location)
                }
            }
        )
    }

    public func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configuration: UIContextMenuConfiguration,
        highlightPreviewForItemWithIdentifier identifier: any NSCopying
    ) -> UITargetedPreview? {
        guard activeContextMenuIsMessageMenu,
              (identifier as? String) == ChatMessageContextMenuProvider.messageMenuIdentifier else { return nil }
        return ChatMessageContextMenuProvider.targetedTouchAnchorPreview(
            in: self,
            anchorView: messageMenuAnchorView,
            at: lastMessageMenuLocation
        )
    }

    public func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configuration: UIContextMenuConfiguration,
        dismissalPreviewForItemWithIdentifier identifier: any NSCopying
    ) -> UITargetedPreview? {
        guard activeContextMenuIsMessageMenu,
              (identifier as? String) == ChatMessageContextMenuProvider.messageMenuIdentifier else { return nil }
        return ChatMessageContextMenuProvider.targetedTouchAnchorPreview(
            in: self,
            anchorView: messageMenuAnchorView,
            at: lastMessageMenuLocation
        )
    }

    public func requestShareFromContextMenu(url: URL, at point: CGPoint) {
        switch contextMenuState {
        case .open, .dismissing:
            // Wait for `willEndFor` / its dismiss animator completion so presentation never collides.
            pendingShareAfterMenuDismiss = (url, point)
        case .idle:
            // Menu has already finished dismissing before UIAction ran: present right away.
            presentShare(url, self, point)
        }
    }

    public func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration,
        animator: any UIContextMenuInteractionCommitAnimating
    ) {
        guard let url = activeContextMenuURL,
              HCLinkPressMenu.allowsOpen(url: url, workspaceRoot: workspaceRoot) else { return }
        animator.addCompletion { [weak self] in
            self?.openLink(url)
        }
    }

    public func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        willEndFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        let endedSession = contextMenuSessionID
        activeContextMenuURL = nil
        contextMenuState = .dismissing
        let finish: @MainActor () -> Void = { [weak self] in
            guard let self, self.contextMenuSessionID == endedSession else { return }
            self.contextMenuState = .idle
            self.activeContextMenuIsMessageMenu = false
            if let pending = self.pendingShareAfterMenuDismiss {
                self.pendingShareAfterMenuDismiss = nil
                self.presentShare(pending.url, self, pending.point)
            }
        }
        if let animator {
            animator.addCompletion { finish() }
        } else {
            finish()
        }
    }

    public func link(at point: CGPoint) -> URL? { linkHit(at: point)?.url }

    private func linkHit(at point: CGPoint) -> HCNativeProseHitTester.Hit? {
        let tester = hitTester ?? HCNativeProseHitTester(text: text)
        hitTester = tester
        return tester.hit(at: point, width: bounds.width)
    }
}

/// TextKit layout of the drawn text, built on the first tap: which link a point is on.
public final class HCNativeProseHitTester {
    private let storage: NSTextStorage
    private let manager = NSLayoutManager()
    private let container = NSTextContainer()

    public init(text: NSAttributedString) {
        storage = NSTextStorage(attributedString: text)
        container.lineFragmentPadding = 0
        manager.usesFontLeading = true
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
    }

    public struct Hit: Equatable {
        public let url: URL
        /// The link's visible words (for the look-alike warning).
        public let words: String
    }

    public func link(at point: CGPoint, width: CGFloat) -> URL? { hit(at: point, width: width)?.url }

    public func hit(at point: CGPoint, width: CGFloat) -> Hit? {
        guard width > 0, width.isFinite, storage.length > 0 else { return nil }
        container.size = CGSize(width: width, height: .greatestFiniteMagnitude)
        manager.ensureLayout(for: container)
        guard manager.numberOfGlyphs > 0 else { return nil }
        let usedRect = manager.usedRect(for: container)
        guard !usedRect.isEmpty, usedRect.insetBy(dx: -6, dy: -8).contains(point) else { return nil }
        let clamped = CGPoint(
            x: min(max(point.x, usedRect.minX), max(usedRect.minX, usedRect.maxX - 0.5)),
            y: min(max(point.y, usedRect.minY), max(usedRect.minY, usedRect.maxY - 0.5))
        )
        var fraction: CGFloat = 0
        let index = manager.characterIndex(for: clamped, in: container, fractionOfDistanceBetweenInsertionPoints: &fraction)
        guard index < storage.length else { return nil }
        let glyphRange = manager.glyphRange(forCharacterRange: NSRange(location: index, length: 1), actualCharacterRange: nil)
        guard glyphRange.location != NSNotFound,
              glyphRange.length > 0,
              glyphRange.location + glyphRange.length <= manager.numberOfGlyphs else { return nil }
        let glyphRect = manager.boundingRect(forGlyphRange: glyphRange, in: container)
        guard glyphRect.insetBy(dx: -6, dy: -8).contains(point) else { return nil }
        var range = NSRange()
        let url: URL? = switch storage.attribute(.hcLink, at: index, effectiveRange: &range) {
        case let url as URL: url
        case let string as String: URL(string: string)
        default: nil
        }
        guard let url else { return nil }
        let words = (storage.string as NSString).substring(with: range).replacingOccurrences(of: "\u{2028}", with: " ")
        return Hit(url: url, words: words)
    }
}

/// A run of Markdown text blocks drawn natively, sized from `HCNativeProseLayout`'s cache.
public struct HCNativeProseBlocks: UIViewRepresentable {
    @Environment(\.hcPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.openURL) private var openURL
    @Environment(\.hcWorkspaceLinkRoot) private var workspaceRoot
    @Environment(\.chatMessageContextMenuProvider) private var messageMenuProvider
    public let blocks: [MarkdownBlock]
    public var listDepths: [Int: Int] = [:]

    public func makeUIView(context: Context) -> HCNativeProseUIView {
        let view = HCNativeProseUIView()
        view.setContentCompressionResistancePriority(.required, for: .vertical)
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return view
    }

    public func updateUIView(_ view: HCNativeProseUIView, context: Context) {
        view.text = resolved(context.coordinator).text
        if case .heading = blocks.first { view.startsWithHeading = true } else { view.startsWithHeading = false }
        view.workspaceRoot = workspaceRoot
        view.messageMenuProvider = messageMenuProvider
        let openURL = openURL
        view.openLink = { url in openURL(url) }
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, uiView: HCNativeProseUIView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let effectiveWidth = HCMarkdownProseStyle.effectiveProseWidth(proposedWidth: width)
        let content = resolved(context.coordinator)
        return CGSize(width: effectiveWidth, height: HCNativeProseLayout.height(of: content.text, key: content.key, width: effectiveWidth))
    }

    public func makeCoordinator() -> Coordinator { Coordinator() }

    /// The attributed text, rebuilt only when the blocks, list depths, palette or text size change.
    private func resolved(_ coordinator: Coordinator) -> (text: NSAttributedString, key: String) {
        let style = HCNativeProseStyle.shared(palette, dynamicTypeSize: dynamicTypeSize)
        if let cached = coordinator.cached, cached.blocks == blocks, cached.listDepths == listDepths, cached.style == style {
            return (cached.text, cached.key)
        }
        let text = HCNativeProseText.build(blocks, listDepths: listDepths, style: style)
        let key = HCNativeProseLayout.key(blocks, listDepths: listDepths, style: style)
        coordinator.cached = .init(blocks: blocks, listDepths: listDepths, style: style, text: text, key: key)
        return (text, key)
    }

    public final class Coordinator {
        public struct Cached {
            public let blocks: [MarkdownBlock]
            public let listDepths: [Int: Int]
            public let style: HCNativeProseStyle
            public let text: NSAttributedString
            public let key: String
        }
        public var cached: Cached?
    }
}
#endif
