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
                    foldPart: foldPart,
                    quoteDepth: quoteDepth + 1
                )
            } else {
                HCNativeProseBlocks(blocks: [block])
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
/// at least 88 pt wide with 10 pt cell padding, rows never wrap (the table scrolls sideways),
/// header and alternate rows tinted, as `NativeMarkdownTable` draws them.
public struct HCNativeTable: UIViewRepresentable {
    @Environment(\.hcPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.openURL) private var openURL
    @Environment(\.hcWorkspaceLinkRoot) private var workspaceRoot
    @Environment(\.chatMessageContextMenuProvider) private var messageMenuProvider
    public let headers: [String]
    public let rows: [[String]]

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
            proposedWidth: proposal.width,
            minimumFallbackWidth: HCNativeTableLayout.minimumColumnWidth
        )
    }

    public func makeCoordinator() -> Coordinator { Coordinator() }

    private func resolved(_ coordinator: Coordinator) -> HCNativeTableLayout {
        let style = HCNativeProseStyle.shared(palette, dynamicTypeSize: dynamicTypeSize)
        if let cached = coordinator.cached, cached.headers == headers, cached.rows == rows, cached.style == style {
            return cached.layout
        }
        let layout = HCNativeTableLayout(headers: headers, rows: rows, palette: palette, style: style)
        coordinator.cached = .init(headers: headers, rows: rows, style: style, layout: layout)
        return layout
    }

    public final class Coordinator {
        public struct Cached {
            public let headers: [String]
            public let rows: [[String]]
            public let style: HCNativeProseStyle
            public let layout: HCNativeTableLayout
        }
        public var cached: Cached?
    }
}

/// Cell texts, column widths and row heights of a native table.
public struct HCNativeTableLayout {
    public static let padding: CGFloat = 10
    public static let minimumColumnWidth: CGFloat = 88
    public static let maximumColumnWidth: CGFloat = 260

    public let identity = UUID()
    public let cells: [[NSAttributedString]] // row 0 is the header when `hasHeader` is true
    public let hasHeader: Bool
    public let cellHasLinks: [[Bool]]
    public let hasLinks: Bool
    public let columnWidths: [CGFloat]
    public let rowHeights: [CGFloat]
    public let headerFill: UIColor
    public let stripeFill: UIColor
    public var size: CGSize { CGSize(width: columnWidths.reduce(0, +), height: rowHeights.reduce(0, +)) }

    @MainActor
    public init(headers: [String], rows: [[String]], palette: HappyClawPalette, style: HCNativeProseStyle) {
        let font = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: UITraitCollection(preferredContentSizeCategory: style.category))
        let bold = UIFont.systemFont(ofSize: font.pointSize, weight: .bold) // hc-allow-fixed-font: Dynamic Type caption size
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakStrategy = []
        let columns = max(headers.count, rows.map(\.count).max() ?? 0)
        func cell(_ raw: String, _ cellFont: UIFont) -> NSAttributedString {
            let normalized = HCMarkdownInlineHTML.rewrite(raw, inTable: true)
            return HCNativeProseText.inline(normalized, font: cellFont, color: style.primary, paragraph: paragraph, style: style)
        }
        let hasHeader = !headers.isEmpty
        // Keep a single empty row when both `headers` and `rows` are empty (`emptyTableHasHeaderOnly`),
        // while omitting a phantom header bar when headerless data rows are rendered.
        var cells: [[NSAttributedString]] = (hasHeader || rows.isEmpty) ? [headers.map { cell($0, bold) }] : []
        // A row shorter than the header leaves its last cells empty, as a `GridRow` does.
        cells += rows.map { row in row.map { cell($0, font) } }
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
        var widths = Array(repeating: Self.minimumColumnWidth, count: columns)
        for row in cells {
            for (column, text) in row.enumerated() where column < columns {
                let natural = text.boundingRect(
                    with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
                ).size
                let ideal = ceil(natural.width) + Self.padding * 2
                widths[column] = min(Self.maximumColumnWidth, max(widths[column], ideal))
            }
        }
        var heights: [CGFloat] = []
        for row in cells {
            var height: CGFloat = ceil(font.lineHeight)
            for (column, text) in row.enumerated() where column < columns {
                let textWidth = max(20, widths[column] - Self.padding * 2)
                let wrapped = text.boundingRect(
                    with: CGSize(width: textWidth, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
                ).size
                height = max(height, ceil(wrapped.height))
            }
            heights.append(height + Self.padding * 2)
        }
        self.cells = cells
        self.hasHeader = hasHeader
        self.cellHasLinks = cellHasLinks
        self.hasLinks = anyLink
        columnWidths = widths
        rowHeights = heights
        headerFill = UIColor(palette.surface)
        stripeFill = UIColor(palette.surface.opacity(0.4))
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
        var y: CGFloat = 0
        for (index, row) in layout.cells.enumerated() {
            let height = layout.rowHeights[index]
            if layout.hasHeader && index == 0 {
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
                    let frame = CGRect(x: x + HCNativeTableLayout.padding, y: y + HCNativeTableLayout.padding,
                                       width: columnWidth - HCNativeTableLayout.padding * 2, height: height - HCNativeTableLayout.padding * 2)
                    row[column].draw(with: frame, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                }
                x += columnWidth
            }
            y += height
        }
    }

}
#endif
