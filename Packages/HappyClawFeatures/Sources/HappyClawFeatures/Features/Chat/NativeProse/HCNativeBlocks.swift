#if canImport(UIKit)
import HappyClawCore
import HappyClawDesignSystem
import SwiftUI
import UIKit

/// Attributed text drawn by `HCNativeProseUIView`: wrapped to the proposed width, or at its
/// natural size (code that scrolls sideways).
struct HCNativeAttributedText: UIViewRepresentable {
    @Environment(\.openURL) private var openURL
    let text: NSAttributedString
    /// Layout identity of `text` for the size cache (`HCNativeProseLayout`).
    let key: String
    var wraps = true

    func makeUIView(context: Context) -> HCNativeProseUIView { HCNativeProseUIView() }

    func updateUIView(_ view: HCNativeProseUIView, context: Context) {
        view.text = text
        let openURL = openURL
        view.openLink = { url in openURL(url) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: HCNativeProseUIView, context: Context) -> CGSize? {
        if wraps, let width = proposal.width, width.isFinite, width > 0 {
            return CGSize(width: width, height: HCNativeProseLayout.height(of: text, key: key, width: width))
        }
        return HCNativeProseLayout.naturalSize(of: text, key: key)
    }
}

/// A Markdown block quote: native text with the accent bar and tinted card of `MarkdownBlockView`.
struct HCNativeQuote: View {
    @Environment(\.hcPalette) private var palette
    let block: MarkdownBlock

    var body: some View {
        HCNativeProseBlocks(blocks: [block])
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
    }
}

/// Highlighted code drawn natively (`HCHighlightedCodeText` on UIKit platforms).
enum HCNativeCode {
    static func text(_ shown: AttributedString?, code: String, font: UIFont, color: UIColor) -> NSAttributedString {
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

    static func key(code: String, highlighted: Bool, font: UIFont) -> String {
        var hasher = Hasher()
        hasher.combine(code)
        return "code|\(hasher.finalize())|\(code.utf8.count)|\(highlighted)|\(font.fontName)@\(font.pointSize)"
    }
}

/// A Markdown table drawn natively: one view instead of a `Grid` of `Text` per cell. Columns are
/// at least 88 pt wide with 10 pt cell padding, rows never wrap (the table scrolls sideways),
/// header and alternate rows tinted, as `NativeMarkdownTable` draws them.
struct HCNativeTable: UIViewRepresentable {
    @Environment(\.hcPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let headers: [String]
    let rows: [[String]]

    func makeUIView(context: Context) -> HCNativeTableUIView { HCNativeTableUIView() }

    func updateUIView(_ view: HCNativeTableUIView, context: Context) {
        view.layout = resolved(context.coordinator)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: HCNativeTableUIView, context: Context) -> CGSize? {
        resolved(context.coordinator).size
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    private func resolved(_ coordinator: Coordinator) -> HCNativeTableLayout {
        let style = HCNativeProseStyle.shared(palette, dynamicTypeSize: dynamicTypeSize)
        if let cached = coordinator.cached, cached.headers == headers, cached.rows == rows, cached.style == style {
            return cached.layout
        }
        let layout = HCNativeTableLayout(headers: headers, rows: rows, palette: palette, style: style)
        coordinator.cached = .init(headers: headers, rows: rows, style: style, layout: layout)
        return layout
    }

    final class Coordinator {
        struct Cached {
            let headers: [String]
            let rows: [[String]]
            let style: HCNativeProseStyle
            let layout: HCNativeTableLayout
        }
        var cached: Cached?
    }
}

/// Cell texts, column widths and row heights of a native table.
struct HCNativeTableLayout {
    static let padding: CGFloat = 10
    static let minimumColumnWidth: CGFloat = 88

    let cells: [[NSAttributedString]] // row 0 is the header
    let columnWidths: [CGFloat]
    let rowHeights: [CGFloat]
    let headerFill: UIColor
    let stripeFill: UIColor
    var size: CGSize { CGSize(width: columnWidths.reduce(0, +), height: rowHeights.reduce(0, +)) }

    @MainActor
    init(headers: [String], rows: [[String]], palette: HappyClawPalette, style: HCNativeProseStyle) {
        let font = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: UITraitCollection(preferredContentSizeCategory: style.category))
        let bold = UIFont.systemFont(ofSize: font.pointSize, weight: .bold) // hc-allow-fixed-font: Dynamic Type caption size
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakStrategy = []
        let columns = max(headers.count, rows.map(\.count).max() ?? 0)
        // Cells are not tappable: links keep the text colour instead of looking like links.
        func cell(_ raw: String, _ cellFont: UIFont) -> NSAttributedString {
            let text = NSMutableAttributedString(
                attributedString: HCNativeProseText.inline(raw, font: cellFont, color: style.primary, paragraph: paragraph, style: style)
            )
            let all = NSRange(location: 0, length: text.length)
            text.removeAttribute(.hcLink, range: all)
            text.addAttribute(.foregroundColor, value: style.primary, range: all)
            return text
        }
        var cells = [headers.map { cell($0, bold) }]
        // A row shorter than the header leaves its last cells empty, as a `GridRow` does.
        cells += rows.map { row in row.map { cell($0, font) } }
        var widths = Array(repeating: Self.minimumColumnWidth, count: columns)
        var heights: [CGFloat] = []
        for row in cells {
            var height: CGFloat = ceil(font.lineHeight)
            for (column, text) in row.enumerated() where column < columns {
                let size = text.boundingRect(
                    with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
                ).size
                widths[column] = max(widths[column], ceil(size.width) + Self.padding * 2)
                height = max(height, ceil(size.height))
            }
            heights.append(height + Self.padding * 2)
        }
        self.cells = cells
        columnWidths = widths
        rowHeights = heights
        headerFill = UIColor(palette.surface)
        stripeFill = UIColor(palette.surface.opacity(0.4))
    }
}

final class HCNativeTableUIView: UIView {
    var layout: HCNativeTableLayout? {
        didSet {
            setNeedsDisplay()
            accessibilityLabel = layout?.cells.map { $0.map(\.string).joined(separator: "，") }.joined(separator: "\n")
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self]) { (view: HCNativeTableUIView, _) in
            view.setNeedsDisplay()
        }
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ rect: CGRect) {
        guard let layout else { return }
        let width = layout.size.width
        var y: CGFloat = 0
        for (index, row) in layout.cells.enumerated() {
            let height = layout.rowHeights[index]
            if index == 0 {
                layout.headerFill.setFill()
                UIRectFill(CGRect(x: 0, y: y, width: width, height: height))
            } else if (index - 1) % 2 == 1 {
                // Data rows: the second, fourth, ... are tinted (`rowIndex` odd in `NativeMarkdownTable`).
                layout.stripeFill.setFill()
                UIRectFill(CGRect(x: 0, y: y, width: width, height: height))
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
