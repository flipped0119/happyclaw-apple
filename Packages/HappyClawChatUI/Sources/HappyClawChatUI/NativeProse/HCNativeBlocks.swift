#if canImport(UIKit)
import HappyClawCore
import HappyClawDesignSystem
import SwiftUI
import UIKit

/// Attributed text drawn by `HCNativeProseUIView`: wrapped to the proposed width, or at its
/// natural size (code that scrolls sideways).
public struct HCNativeAttributedText: UIViewRepresentable {
    @Environment(\.openURL) private var openURL
    @Environment(\.chatMessageContextMenuProvider) private var messageMenuProvider
    public let text: NSAttributedString
    /// Layout identity of `text` for the size cache (`HCNativeProseLayout`).
    public let key: String
    public var wraps = true

    public func makeUIView(context: Context) -> HCNativeProseUIView { HCNativeProseUIView() }

    public func updateUIView(_ view: HCNativeProseUIView, context: Context) {
        view.text = text
        view.messageMenuProvider = messageMenuProvider
        let openURL = openURL
        view.openLink = { url in openURL(url) }
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, uiView: HCNativeProseUIView, context: Context) -> CGSize? {
        if wraps, let width = proposal.width, width.isFinite, width > 0 {
            return CGSize(width: width, height: HCNativeProseLayout.height(of: text, key: key, width: width))
        }
        return HCNativeProseLayout.naturalSize(of: text, key: key)
    }
}

/// A Markdown block quote: native text with the accent bar and tinted card of `MarkdownBlockView`.
/// When the quote body holds nested block structure (nested `>`, lists, headings, code fences,
/// tables or images), renders recursively via `MarkdownProseText` (bounded depth).
public struct HCNativeQuote: View {
    @Environment(\.hcPalette) private var palette
    public let block: MarkdownBlock
    public var allowSelection: Bool = true
    public var browserURL: URL? = nil
    public var isStreaming: Bool = false
    public var foldPart: Int? = nil
    public var quoteDepth: Int = 0

    public static func hasNestedBlockStructure(_ text: String) -> Bool {
        let blocks = MarkdownReader.parse(text, cacheResult: false)
        guard !blocks.isEmpty else { return false }
        return blocks.contains {
            if case .paragraph = $0 { return false }
            return true
        }
    }

    public var body: some View {
        Group {
            if case let .blockquote(_, text) = block, quoteDepth < 3, Self.hasNestedBlockStructure(text) {
                MarkdownProseText(
                    content: text,
                    allowSelection: allowSelection,
                    browserURL: browserURL,
                    isStreaming: isStreaming,
                    foldPart: foldPart,
                    quoteDepth: quoteDepth + 1
                )
            } else {
                HCNativeProseBlocks(blocks: [block], allowAsyncMath: !isStreaming)
            }
        }
        .padding(.leading, 13)
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(palette.accent.opacity(0.75))
                .frame(width: 3)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: max(8, palette.cardCornerRadius - 4), style: .continuous)
                .fill(palette.surface.opacity(0.6))
        )
        .hcProseMeasure(enabled: true)
    }
}

/// Highlighted code drawn natively (`HCHighlightedCodeText` on UIKit platforms).
public enum HCNativeCode {
    public static func text(_ shown: AttributedString?, code: String, font: UIFont, color: UIColor) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakStrategy = []
        paragraph.hyphenationFactor = 0
        let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
        guard let shown else { return NSAttributedString(string: code, attributes: base) }
        let out = NSMutableAttributedString()
        for run in shown.runs {
            var attributes = base
            if let tint = run.swiftUI.foregroundColor { attributes[.foregroundColor] = UIColor(tint) }
            out.append(NSAttributedString(string: String(shown[run.range].characters), attributes: attributes))
        }
        return out
    }

    public static func key(code: String, highlighted: Bool, font: UIFont) -> String {
        var hasher = Hasher()
        hasher.combine(code)
        return "code|\(hasher.finalize())|\(code.utf8.count)|\(highlighted)|\(font.fontName)@\(font.pointSize)"
    }
}

/// A Markdown table drawn natively: one view instead of a `Grid` of `Text` per cell. Columns are
/// sized via Alma `PlainTable.cap` water-level widths (`HCMarkdownTablePolicy.columnWidths`) using
/// the outer container's quantized `availableWidth`, so wide columns fill the reading column cleanly
/// while short columns stay compact and ultra-wide tables scroll horizontally.
public struct HCNativeScrollableTable: View {
    public let headers: [String]
    public let rows: [[String]]
    public let alignments: [MarkdownTableAlignment]
    @State private var availableWidth: CGFloat?

    public init(headers: [String], rows: [[String]], alignments: [MarkdownTableAlignment] = []) {
        self.headers = headers
        self.rows = rows
        self.alignments = alignments
    }

    public var body: some View {
        ScrollView(.horizontal) {
            HCNativeTable(headers: headers, rows: rows, alignments: alignments, availableWidth: availableWidth)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .hcExcludedFromSwipeToQuote()
        .onGeometryChange(for: CGFloat?.self) { proxy in
            HCMarkdownTablePolicy.quantizedAvailableWidth(proxy.size.width)
        } action: { newWidth in
            guard let newWidth, newWidth != availableWidth else { return }
            availableWidth = newWidth
        }
    }
}

public struct HCNativeTable: UIViewRepresentable {
    @Environment(\.hcPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.openURL) private var openURL
    @Environment(\.hcWorkspaceLinkRoot) private var workspaceRoot
    @Environment(\.chatMessageContextMenuProvider) private var messageMenuProvider
    public let headers: [String]
    public let rows: [[String]]
    public let alignments: [MarkdownTableAlignment]
    public var availableWidth: CGFloat? = nil

    public init(
        headers: [String],
        rows: [[String]],
        alignments: [MarkdownTableAlignment] = [],
        availableWidth: CGFloat? = nil
    ) {
        self.headers = headers
        self.rows = rows
        self.alignments = alignments
        self.availableWidth = availableWidth
    }

    public func makeUIView(context: Context) -> HCNativeTableUIView { HCNativeTableUIView() }

    public func updateUIView(_ view: HCNativeTableUIView, context: Context) {
        let nextLayout = resolved(context.coordinator)
        if view.layout?.identity != nextLayout.identity {
            view.layout = nextLayout
        }
        view.workspaceRoot = workspaceRoot
        view.messageMenuProvider = messageMenuProvider
        let openURL = openURL
        view.openLink = { url in openURL(url) }
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, uiView: HCNativeTableUIView, context: Context) -> CGSize? {
        let layout = resolved(context.coordinator)
        return HCMarkdownTablePolicy.resolvedSize(
            columnWidths: layout.columnWidths,
            rowHeights: layout.rowHeights,
            proposedWidth: availableWidth ?? proposal.width,
            minimumFallbackWidth: HCNativeTableLayout.minimumColumnWidth
        )
    }

    public func makeCoordinator() -> Coordinator { Coordinator() }

    private func resolved(_ coordinator: Coordinator) -> HCNativeTableLayout {
        let style = HCNativeProseStyle.shared(palette, dynamicTypeSize: dynamicTypeSize)
        if let cached = coordinator.cached,
           cached.headers == headers,
           cached.rows == rows,
           cached.alignments == alignments,
           cached.style == style,
           cached.availableWidth == availableWidth {
            return cached.layout
        }
        let layout = HCNativeTableLayout(
            headers: headers,
            rows: rows,
            alignments: alignments,
            palette: palette,
            style: style,
            availableWidth: availableWidth
        )
        coordinator.cached = .init(
            headers: headers,
            rows: rows,
            alignments: alignments,
            style: style,
            availableWidth: availableWidth,
            layout: layout
        )
        return layout
    }

    public final class Coordinator {
        public struct Cached {
            public let headers: [String]
            public let rows: [[String]]
            public let alignments: [MarkdownTableAlignment]
            public let style: HCNativeProseStyle
            public let availableWidth: CGFloat?
            public let layout: HCNativeTableLayout
        }
        public var cached: Cached?
    }
}

/// Cell texts, column widths and row heights of a native table.
public struct HCNativeTableLayout {
    public static let padding: CGFloat = 10
    public static let minimumColumnWidth: CGFloat = HCMarkdownTablePolicy.defaultMinimumColumnWidth
    public static let maximumColumnWidth: CGFloat = HCMarkdownTablePolicy.defaultFallbackMaximumColumnWidth
    public static let narrowestCap: CGFloat = HCMarkdownTablePolicy.defaultNarrowestCap

    public let identity = UUID()
    public let cells: [[NSAttributedString]] // row 0 is the header when `hasHeader` is true
    public let cellInlineCodeLayouts: [[HCNativeInlineCodeLayout?]]
    public let hasHeader: Bool
    public let alignments: [MarkdownTableAlignment]
    public let cellHasLinks: [[Bool]]
    public let hasLinks: Bool
    public let columnWidths: [CGFloat]
    public let rowHeights: [CGFloat]
    public let headerFill: UIColor
    public let stripeFill: UIColor
    public let headerRuleColor: UIColor
    public let rowRuleColor: UIColor
    public var size: CGSize { CGSize(width: columnWidths.reduce(0, +), height: rowHeights.reduce(0, +)) }

    private static func nsTextAlignment(for alignment: MarkdownTableAlignment) -> NSTextAlignment {
        switch alignment {
        case .leading: .natural
        case .center: .center
        case .trailing: .right
        }
    }

    @MainActor
    public init(
        headers: [String],
        rows: [[String]],
        alignments: [MarkdownTableAlignment] = [],
        palette: HappyClawPalette,
        style: HCNativeProseStyle,
        availableWidth: CGFloat? = nil
    ) {
        let font = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: UITraitCollection(preferredContentSizeCategory: style.category))
        let bold = UIFont.systemFont(ofSize: font.pointSize, weight: .bold) // hc-allow-fixed-font: Dynamic Type caption size
        let columns = max(headers.count, rows.map(\.count).max() ?? 0)
        let resolvedAlignments: [MarkdownTableAlignment] = (0..<columns).map { col in
            col < alignments.count ? alignments[col] : .leading
        }
        let paragraphs: [NSMutableParagraphStyle] = resolvedAlignments.map { align in
            let p = NSMutableParagraphStyle()
            p.lineBreakStrategy = []
            p.alignment = Self.nsTextAlignment(for: align)
            return p
        }
        func cell(_ raw: String, column: Int, _ cellFont: UIFont) -> NSAttributedString {
            let normalized = HCMarkdownInlineHTML.rewrite(raw, inTable: true)
            let p = column < paragraphs.count ? paragraphs[column] : NSMutableParagraphStyle()
            return HCNativeProseText.inline(normalized, font: cellFont, color: style.primary, paragraph: p, style: style)
        }
        let hasHeader = !headers.isEmpty
        // Keep a single empty row when both `headers` and `rows` are empty (`emptyTableHasHeaderOnly`),
        // while omitting a phantom header bar when headerless data rows are rendered.
        var cells: [[NSAttributedString]] = (hasHeader || rows.isEmpty)
            ? [headers.enumerated().map { col, text in cell(text, column: col, bold) }]
            : []
        // A row shorter than the header leaves its last cells empty, as a `GridRow` does.
        cells += rows.map { row in row.enumerated().map { col, text in cell(text, column: col, font) } }
        var cellHasLinks: [[Bool]] = []
        var anyLink = false
        for row in cells {
            var rowFlags: [Bool] = []
            rowFlags.reserveCapacity(row.count)
            for text in row {
                let hasLink = HCNativeLinks.containsLink(in: text)
                if hasLink { anyLink = true }
                rowFlags.append(hasLink)
            }
            cellHasLinks.append(rowFlags)
        }
        var naturalWidths = Array(repeating: Self.minimumColumnWidth, count: columns)
        for row in cells {
            for (column, text) in row.enumerated() where column < columns {
                let naturalWidth: CGFloat
                if HCNativeInlineCodeBackgroundRenderer.containsInlineCode(in: text) {
                    naturalWidth = HCNativeInlineCodeLayout.measureNaturalSize(of: text).width
                } else {
                    let natural = text.boundingRect(
                        with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
                        options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
                    ).size
                    naturalWidth = ceil(natural.width)
                }
                let ideal = naturalWidth + Self.padding * 2
                naturalWidths[column] = max(naturalWidths[column], ideal)
            }
        }
        let widths = HCMarkdownTablePolicy.columnWidths(
            naturalWidths: naturalWidths,
            availableWidth: availableWidth,
            minimumColumnWidth: Self.minimumColumnWidth,
            narrowestCap: Self.narrowestCap,
            fallbackMaximumWidth: Self.maximumColumnWidth
        )
        var heights: [CGFloat] = []
        var cellInlineCodeLayouts: [[HCNativeInlineCodeLayout?]] = []
        for row in cells {
            var height: CGFloat = ceil(font.lineHeight)
            var rowLayouts: [HCNativeInlineCodeLayout?] = []
            rowLayouts.reserveCapacity(row.count)
            for (column, text) in row.enumerated() where column < columns {
                let textWidth = max(20, widths[column] - Self.padding * 2)
                if HCNativeInlineCodeBackgroundRenderer.containsInlineCode(in: text) {
                    let inlineLayout = HCNativeInlineCodeLayout(text: text, width: textWidth)
                    height = max(height, inlineLayout.height)
                    rowLayouts.append(inlineLayout)
                } else {
                    let wrapped = text.boundingRect(
                        with: CGSize(width: textWidth, height: .greatestFiniteMagnitude),
                        options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
                    ).size
                    height = max(height, ceil(wrapped.height))
                    rowLayouts.append(nil)
                }
            }
            heights.append(height + Self.padding * 2)
            cellInlineCodeLayouts.append(rowLayouts)
        }
        self.cells = cells
        self.cellInlineCodeLayouts = cellInlineCodeLayouts
        self.hasHeader = hasHeader
        self.alignments = resolvedAlignments
        self.cellHasLinks = cellHasLinks
        self.hasLinks = anyLink
        columnWidths = widths
        rowHeights = heights
        headerFill = UIColor(palette.surface)
        stripeFill = UIColor(palette.surface.opacity(0.4))
        headerRuleColor = UIColor(palette.border.opacity(0.85))
        rowRuleColor = UIColor(palette.border.opacity(0.45))
    }

    public func cellAt(point: CGPoint) -> (text: NSAttributedString, localPoint: CGPoint, textWidth: CGFloat, hasLink: Bool)? {
        var y: CGFloat = 0
        for (rowIdx, row) in cells.enumerated() {
            let h = rowHeights[rowIdx]
            if point.y >= y, point.y < y + h {
                var x: CGFloat = 0
                for (colIdx, w) in columnWidths.enumerated() {
                    if point.x >= x, point.x < x + w {
                        guard colIdx < row.count else { return nil }
                        let local = CGPoint(x: point.x - (x + Self.padding), y: point.y - (y + Self.padding))
                        let hasLink = rowIdx < cellHasLinks.count && colIdx < cellHasLinks[rowIdx].count
                            ? cellHasLinks[rowIdx][colIdx]
                            : false
                        return (row[colIdx], local, max(20, w - Self.padding * 2), hasLink)
                    }
                    x += w
                }
                return nil
            }
            y += h
        }
        return nil
    }
}

public final class HCNativeTableUIView: UIView, UIGestureRecognizerDelegate, UIContextMenuInteractionDelegate {
    public var layout: HCNativeTableLayout? {
        didSet {
            setNeedsDisplay()
            accessibilityLabel = layout?.cells.map { $0.map(\.string).joined(separator: "，") }.joined(separator: "\n")
        }
    }
    public var openLink: @MainActor (URL) -> Void = { _ in }
    public var workspaceRoot: String? = nil
    public var messageMenuProvider: ChatMessageContextMenuProvider? = nil
    /// Injectable share presenter so unit tests can verify both callback orders without a window.
    public var presentShare: @MainActor (URL, UIView, CGPoint) -> Void = { url, view, point in
        HCLinkPressMenu.presentShareSheet(url: url, from: view, at: point)
    }
    private let messageMenuAnchorView = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    private var lastMessageMenuLocation: CGPoint = .zero
    private var activeMenuURL: URL?
    private var activeMenuIsMessageMenu = false
    private var menuSessionID: UInt64 = 0
    private var menuState = 0 // 0=idle, 1=open, 2=dismissing
    private var pendingShare: (url: URL, point: CGPoint)?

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
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self]) { (view: HCNativeTableUIView, _) in
            view.setNeedsDisplay()
        }
    }

    public required init?(coder: NSCoder) { nil }

    private func linkHit(at point: CGPoint) -> HCNativeProseHitTester.Hit? {
        guard let hitCell = layout?.cellAt(point: point), hitCell.hasLink else { return nil }
        return HCNativeProseHitTester(text: hitCell.text).hit(at: hitCell.localPoint, width: hitCell.textWidth)
    }

    public func shouldReceiveTap(at point: CGPoint) -> Bool {
        guard layout?.hasLinks == true else { return false }
        guard !HCScrollGestureHierarchy.hasActiveAncestorScroll(from: self) else { return false }
        return linkHit(at: point) != nil
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === tap else { return true }
        return shouldReceiveTap(at: touch.location(in: self))
    }

    public override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === tap else { return super.gestureRecognizerShouldBegin(gestureRecognizer) }
        return shouldReceiveTap(at: gestureRecognizer.location(in: self))
    }

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        if let hit = linkHit(at: recognizer.location(in: self)) { openLink(hit.url) }
    }

    public func requestShareFromContextMenu(url: URL, at point: CGPoint) {
        if menuState == 0 {
            presentShare(url, self, point)
        } else {
            pendingShare = (url, point)
        }
    }

    public func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        if let hit = linkHit(at: location) {
            menuSessionID &+= 1
            activeMenuURL = hit.url
            activeMenuIsMessageMenu = false
            pendingShare = nil
            menuState = 1
            let url = hit.url
            return HCLinkPressMenu.contextMenuConfiguration(
                url: url, words: hit.words, workspaceRoot: workspaceRoot, open: openLink,
                onShare: { [weak self] in
                    self?.requestShareFromContextMenu(url: url, at: location)
                }
            )
        }
        guard let provider = messageMenuProvider else {
            activeMenuURL = nil; activeMenuIsMessageMenu = false; pendingShare = nil; menuState = 0
            return nil
        }
        menuSessionID &+= 1
        activeMenuURL = nil
        activeMenuIsMessageMenu = true
        pendingShare = nil
        menuState = 1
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
        guard activeMenuIsMessageMenu,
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
        guard activeMenuIsMessageMenu,
              (identifier as? String) == ChatMessageContextMenuProvider.messageMenuIdentifier else { return nil }
        return ChatMessageContextMenuProvider.targetedTouchAnchorPreview(
            in: self,
            anchorView: messageMenuAnchorView,
            at: lastMessageMenuLocation
        )
    }

    public func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration,
        animator: any UIContextMenuInteractionCommitAnimating
    ) {
        guard let url = activeMenuURL, HCLinkPressMenu.allowsOpen(url: url, workspaceRoot: workspaceRoot) else { return }
        animator.addCompletion { [weak self] in self?.openLink(url) }
    }

    public func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        willEndFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        let session = menuSessionID
        activeMenuURL = nil
        menuState = 2
        let finish: @MainActor () -> Void = { [weak self] in
            guard let self, self.menuSessionID == session else { return }
            self.menuState = 0
            self.activeMenuIsMessageMenu = false
            if let pending = self.pendingShare {
                self.pendingShare = nil
                self.presentShare(pending.url, self, pending.point)
            }
        }
        if let animator { animator.addCompletion { finish() } } else { finish() }
    }

    public override func draw(_ rect: CGRect) {
        guard let layout else { return }
        let width = layout.size.width
        let ctx = UIGraphicsGetCurrentContext()
        var y: CGFloat = 0
        for (index, row) in layout.cells.enumerated() {
            let height = layout.rowHeights[index]
            let isHeaderRow = layout.hasHeader && index == 0
            if isHeaderRow {
                layout.headerFill.setFill()
                UIRectFill(CGRect(x: 0, y: y, width: width, height: height))
            } else {
                let dataIndex = layout.hasHeader ? (index - 1) : index
                if dataIndex % 2 == 1 {
                    // Data rows: the second, fourth, ... are tinted (`rowIndex` odd in `NativeMarkdownTable`).
                    layout.stripeFill.setFill()
                    UIRectFill(CGRect(x: 0, y: y, width: width, height: height))
                }
            }
            var x: CGFloat = 0
            for (column, columnWidth) in layout.columnWidths.enumerated() {
                if column < row.count {
                    let cellText = row[column]
                    let frame = CGRect(x: x + HCNativeTableLayout.padding, y: y + HCNativeTableLayout.padding,
                                       width: columnWidth - HCNativeTableLayout.padding * 2, height: height - HCNativeTableLayout.padding * 2)
                    if let ctx,
                       index < layout.cellInlineCodeLayouts.count,
                       column < layout.cellInlineCodeLayouts[index].count,
                       let inlineLayout = layout.cellInlineCodeLayouts[index][column] {
                        inlineLayout.draw(in: ctx, at: frame.origin)
                    } else {
                        cellText.draw(with: frame, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                    }
                }
                x += columnWidth
            }
            // Crisp horizontal hairline under header (1pt) and between data rows (0.5pt).
            let isLastRow = index == layout.cells.count - 1
            if isHeaderRow || !isLastRow {
                let ruleHeight: CGFloat = isHeaderRow ? 1.0 : 0.5
                (isHeaderRow ? layout.headerRuleColor : layout.rowRuleColor).setFill()
                UIRectFill(CGRect(x: 0, y: y + height - ruleHeight, width: width, height: ruleHeight))
            }
            y += height
        }
    }

}
#endif
