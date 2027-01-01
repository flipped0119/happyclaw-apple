import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens

/// Colours and type of the share card. An exported image has its own fixed type scale (it does
/// not follow Dynamic Type) and its own colours (the Mac's neutral grey surfaces are not used), so
/// the same reply exports the same on iPhone, iPad and Mac.
public struct HCShareCardTheme: Sendable {
    public let tokens: HappyClawColorTokens
    /// The app palette for this light/dark variant; brand marks read it from the environment.
    public let palette: HappyClawPalette
    public let fontFamily: HCFontFamily
    public let codeSize: CGFloat

    public init(appPalette: HappyClawPalette, dark: Bool) {
        tokens = HappyClawColorTokens.resolve(scheme: appPalette.scheme, isDark: dark)
        palette = HappyClawPalette(
            scheme: appPalette.scheme, isDark: dark, useAnthropicSerif: appPalette.useAnthropicSerif,
            fontFamily: appPalette.fontFamily, textSize: .standard, wrapsCodeLines: true,
            codeFontSize: appPalette.codeFontSize, brandAccentPreset: appPalette.brandAccentPreset,
            assistantIconStyle: appPalette.assistantIconStyle, reduceGlassEffects: true
        )
        fontFamily = appPalette.fontFamily
        codeSize = min(max(CGFloat(appPalette.codeFontSize), 12), 15)
    }

    public var isDark: Bool { tokens.isDark }
    public var backdrop: Color { Color(token: tokens.groupedBackground) }
    public var card: Color { Color(token: tokens.groupedCard) }
    public var bar: Color { Color(token: isDark ? tokens.surface : tokens.canvas) }
    public var text: Color { Color(token: tokens.textPrimary) }
    public var secondary: Color { Color(token: tokens.textSecondary) }
    public var muted: Color { Color(token: tokens.textMuted) }
    public var accent: Color { Color(token: tokens.accent) }
    public var accentSoft: Color { Color(token: tokens.accentSoft) }
    public var border: Color { Color(token: tokens.border) }
    public var codeBackground: Color { Color(token: tokens.codeBackground) }
    public var success: Color { Color(token: tokens.success) }
    public var danger: Color { Color(token: tokens.danger) }
    public var tableHeader: Color { Color(token: isDark ? tokens.surface : tokens.canvas) }
    /// A tint of the text colour on dark (the code-block fill is near black there and reads as a hole).
    public var inlineCodeBackground: Color { isDark ? text.opacity(0.1) : codeBackground.opacity(0.9) }

    public static let bodySize: CGFloat = 16

    public var proseDesign: Font.Design {
        switch fontFamily {
        case .system: palette.useAnthropicSerif ? .serif : .default
        case .rounded: .rounded
        case .serif: .serif
        case .mono: .monospaced
        }
    }

    public func font(_ size: CGFloat, weight: Font.Weight = .regular, design: Font.Design? = nil) -> Font {
        .system(size: size, weight: weight, design: design ?? proseDesign) // hc-allow-fixed-font: an exported image is laid out at a fixed width
    }

    public var codeFont: Font { font(codeSize, design: .monospaced) }

    /// Inline Markdown for a still image: links drawn as underlined accent text (nothing to tap),
    /// inline code in the code font on a tinted background.
    public func inline(_ raw: String, size: CGFloat = bodySize) -> AttributedString {
        var text = InlineMarkdown.attributed(raw) ?? AttributedString(raw)
        let codeRuns = text.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }.map(\.range)
        let linkRuns = text.runs.filter { $0.link != nil }.map(\.range)
        for range in codeRuns {
            text[range].font = font((size * 0.9).rounded(), design: .monospaced)
            text[range].backgroundColor = inlineCodeBackground
        }
        for range in linkRuns {
            text[range].link = nil
            text[range].foregroundColor = accent
            text[range].underlineStyle = .single
        }
        return text
    }
}

/// A reply's Markdown as a still image: every block drawn in full, nothing interactive or
/// loaded later (`ImageRenderer` draws one frame, so `.task` content and scroll views would be
/// missing or cut).
public struct HCShareCardMarkdown: View {
    public let document: HCShareCardDocument
    /// The blocks drawn, by index; nil draws them all. Used to measure part of the reply.
    public var range: Range<Int>? = nil

    public var body: some View {
        let blocks = document.blocks
        let range = (range ?? blocks.indices).clamped(to: blocks.indices)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(range, id: \.self) { index in
                HCShareCardBlock(block: blocks[index], document: document)
                    .padding(.top, index == range.lowerBound ? 0 : Self.spacing(before: blocks[index], after: blocks[index - 1]))
            }
        }
    }

    /// Space above `block`: list items sit close together, headings get room above them.
    public static func spacing(before block: MarkdownBlock, after previous: MarkdownBlock) -> CGFloat {
        if case .heading(_, let level, _) = block { return level <= 2 ? 26 : 20 }
        if block.isListItem, previous.isListItem { return 7 }
        if case .heading = previous { return 12 }
        return 16
    }

    public enum BulletShape: Equatable { case disc, ring, square }

    /// Bullet marker of a list item `depth` levels deep, cycling like the Web card.
    public static func bulletShape(depth: Int) -> BulletShape {
        switch max(0, depth) % 3 {
        case 0: .disc
        case 1: .ring
        default: .square
        }
    }
}

extension MarkdownBlock {
    public var isListItem: Bool {
        switch self {
        case .bullet, .numbered, .task: true
        default: false
        }
    }
}

private struct HCShareCardBlock: View {
    let block: MarkdownBlock
    let document: HCShareCardDocument
    private var theme: HCShareCardTheme { document.theme }
    private static let lineSpacing: CGFloat = 6
    private static let indentPerLevel: CGFloat = 24

    var body: some View {
        switch block {
        case .heading(_, let level, let text):
            heading(level: level, text: text)
        case .paragraph(_, let text):
            prose(text)
        case .bullet(let id, let text):
            listItem(id: id, text: text) {
                bulletMarker(depth: document.listDepths[id] ?? 0)
            }
        case .numbered(let id, let index, let text):
            listItem(id: id, text: text) {
                Text(index + ".")
                    .font(theme.font(HCShareCardTheme.bodySize, weight: .medium, design: .default).monospacedDigit())
                    .foregroundStyle(theme.secondary)
            }
        case .task(let id, let checked, let text):
            listItem(id: id, text: text) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(theme.font(HCShareCardTheme.bodySize, design: .default))
                    .foregroundStyle(checked ? theme.accent : theme.muted)
            }
        case .blockquote(_, let text):
            Text(theme.inline(text))
                .font(theme.font(HCShareCardTheme.bodySize - 0.5))
                .foregroundStyle(theme.secondary)
                .lineSpacing(Self.lineSpacing - 1)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 16)
                .padding(.trailing, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                // The bar is sized by the quote: as a flexible sibling it would take any height offered.
                .overlay(alignment: .leading) {
                    Rectangle().fill(theme.accent.opacity(0.8)).frame(width: 3)
                }
                .background(theme.accentSoft.opacity(theme.isDark ? 0.6 : 0.45))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        case .alert(_, let kind, let text):
            alertBlock(kind: kind, text: text)
        case .details(_, let summary, let body):
            detailsBlock(summary: summary, body: body)
        case .table(let id, let headers, let rows, let alignments):
            HCShareCardTable(headers: headers, rows: rows, alignments: alignments, widths: document.tableColumns[id] ?? [], theme: theme)
        case .codeBlock(let id, let language, let code):
            if HCMermaidParser.isMermaidLanguage(language), let diagram = document.mermaidDiagrams[id] {
                HCShareCardMermaidBlock(
                    diagram: diagram,
                    title: HCMermaidDisplayPolicy.cardTitle(from: HCMermaidParser.diagramKindTitle(code)),
                    contentWidth: document.contentWidth,
                    theme: theme
                )
            } else {
                HCShareCardCodeBlock(language: language, text: document.codeText[id] ?? AttributedString(code), theme: theme)
            }
        case .math(_, let source):
            mathBlock(source)
        case .divider:
            Rectangle().fill(theme.border.opacity(0.9)).frame(height: 1).padding(.vertical, 4)
        case .image(let id, let alt, _):
            image(document.images[id] ?? .unavailable("图片未加载"), alt: alt)
        }
    }

    private func heading(level: Int, text: String) -> some View {
        let size: CGFloat = switch level {
        case 1: 26
        case 2: 22
        case 3: 19
        default: 17
        }
        return VStack(alignment: .leading, spacing: 8) {
            Text(theme.inline(text, size: size))
                .font(theme.font(size, weight: level <= 2 ? .bold : .semibold))
                .foregroundStyle(theme.text)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            if level <= 2 {
                Rectangle().fill(theme.border.opacity(0.7)).frame(height: 1)
            }
        }
    }

    private func prose(_ text: String) -> some View {
        Text(theme.inline(text))
            .font(theme.font(HCShareCardTheme.bodySize))
            .foregroundStyle(theme.text)
            .lineSpacing(Self.lineSpacing)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func listItem<Marker: View>(id: Int, text: String, @ViewBuilder marker: () -> Marker) -> some View {
        let depth = CGFloat(document.listDepths[id] ?? 0)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            marker().frame(minWidth: 18, alignment: .trailing)
            prose(text)
        }
        .padding(.leading, depth * Self.indentPerLevel)
    }

    /// Disc, ring, square by nesting depth. Drawn as shapes: glyphs like "▪" fall back to an emoji
    /// font that ignores the text colour (a black box on the dark card).
    private func bulletMarker(depth: Int) -> some View {
        Text("•")
            .font(theme.font(HCShareCardTheme.bodySize))
            .hidden() // keeps the marker on the item's first text baseline
            .overlay {
                Group {
                    switch HCShareCardMarkdown.bulletShape(depth: depth) {
                    case .disc: Circle().fill(theme.secondary)
                    case .ring: Circle().strokeBorder(theme.secondary, lineWidth: 1.2)
                    case .square: Rectangle().fill(theme.secondary)
                    }
                }
                .frame(width: 5.5, height: 5.5)
            }
    }

    private func alertBlock(kind: HCMarkdownAlertKind, text: String) -> some View {
        let tint: Color = switch kind {
        case .note: theme.accent
        case .tip: theme.success
        case .important: Color.indigo.opacity(theme.isDark ? 0.85 : 0.8)
        case .warning: Color(token: theme.tokens.warning)
        case .caution: theme.danger
        }
        let icon: String = switch kind {
        case .note: "info.circle"
        case .tip: "lightbulb"
        case .important: "exclamationmark.bubble"
        case .warning: "exclamationmark.triangle"
        case .caution: "exclamationmark.octagon"
        }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(theme.font(13, weight: .semibold, design: .default))
                Text(kind.displayTitle)
                    .font(theme.font(14, weight: .semibold, design: .default))
            }
            .foregroundStyle(tint)
            if !text.isEmpty {
                prose(text)
            }
        }
        .padding(.leading, 12)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) {
            Rectangle().fill(tint.opacity(0.8)).frame(width: 2)
        }
    }

    private func detailsBlock(summary: String, body: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.down")
                    .font(theme.font(12, weight: .semibold, design: .default))
                    .foregroundStyle(theme.muted)
                Text(theme.inline(summary.isEmpty ? "详细信息" : summary))
                    .font(theme.font(HCShareCardTheme.bodySize, weight: .medium))
                    .foregroundStyle(theme.text)
            }
            if !body.isEmpty {
                prose(body)
                    .padding(.leading, 12)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(theme.border.opacity(0.75)).frame(width: 2)
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func mathBlock(_ source: String) -> some View {
        let formatted = HCLaTeXMathFormatter.canFormat(source)
        return VStack(spacing: 6) {
            Text(formatted ? HCLaTeXMathFormatter.format(source) : source)
                .font(formatted ? theme.font(19, design: .serif) : theme.codeFont)
                .foregroundStyle(theme.text)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(theme.codeBackground.opacity(0.55)))
    }

    @ViewBuilder
    private func image(_ image: HCShareCardImage, alt: String) -> some View {
        switch image {
        case .bitmap(let cgImage):
            VStack(alignment: .leading, spacing: 6) {
                Image(decorative: cgImage, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    // Never upscaled past the bitmap's own pixels at 2x, never taller than a screen and a half.
                    .frame(maxWidth: min(document.contentWidth, CGFloat(cgImage.width) / 2),
                           maxHeight: 900, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(theme.border, lineWidth: 1))
                if !alt.isEmpty {
                    Text(alt).font(theme.font(13)).foregroundStyle(theme.muted)
                }
            }
        case .unavailable(let reason):
            Label(alt.isEmpty ? reason : alt + " · " + reason, systemImage: "photo")
                .font(theme.font(14))
                .foregroundStyle(theme.muted)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(theme.codeBackground.opacity(0.5)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(theme.border, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        }
    }
}

/// A Markdown table with borders and a shaded header row; columns use the widths the card planned
/// and their cells wrap instead of being cut.
public struct HCShareCardTable: View {
    public let headers: [String]
    public let rows: [[String]]
    public let alignments: [MarkdownTableAlignment]
    public let widths: [CGFloat]
    public let theme: HCShareCardTheme
    public static let cellPadding = EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12)
    public static let fontSize: CGFloat = 14.5

    public init(
        headers: [String],
        rows: [[String]],
        alignments: [MarkdownTableAlignment] = [],
        widths: [CGFloat],
        theme: HCShareCardTheme
    ) {
        self.headers = headers
        self.rows = rows
        self.alignments = alignments
        self.widths = widths
        self.theme = theme
    }

    private func frameAlignment(for column: Int) -> Alignment {
        switch HCMarkdownTableFullscreenPolicy.alignment(at: column, in: alignments) {
        case .leading: .topLeading
        case .center: .top
        case .trailing: .topTrailing
        }
    }

    private func textAlignment(for column: Int) -> TextAlignment {
        switch HCMarkdownTableFullscreenPolicy.alignment(at: column, in: alignments) {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row(headers, header: true)
            ForEach(Array(rows.enumerated()), id: \.offset) { index, cells in
                Rectangle().fill(theme.border).frame(height: 1)
                row(cells, header: false)
                    .background(index.isMultiple(of: 2) ? Color.clear : theme.tableHeader.opacity(0.55))
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(theme.border, lineWidth: 1))
    }

    /// Width of the rule between two columns; `HCShareCardLayout.tableRuleWidth` adds them up.
    public static let ruleWidth: CGFloat = 1

    private func row(_ cells: [String], header: Bool) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(headers.indices), id: \.self) { column in
                if column > 0 { Rectangle().fill(theme.border).frame(width: Self.ruleWidth) }
                let alignment = frameAlignment(for: column)
                Self.cell(column < cells.count ? cells[column] : "", header: header, theme: theme)
                    .multilineTextAlignment(textAlignment(for: column))
                    .frame(width: column < widths.count ? widths[column] : nil, alignment: alignment)
                    .frame(maxHeight: .infinity, alignment: alignment)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(header ? theme.tableHeader : Color.clear)
    }

    /// One cell's text with its padding; also used to measure a column's unwrapped width.
    public static func cell(_ value: String, header: Bool, theme: HCShareCardTheme) -> some View {
        Text(theme.inline(value, size: fontSize))
            .font(theme.font(fontSize, weight: header ? .semibold : .regular))
            .foregroundStyle(theme.text)
            .lineSpacing(3)
            .padding(cellPadding)
    }
}

/// A pre-rendered Mermaid diagram block inside a static share card, matching the card's theme
/// with rounded borders and crisp aspect-fit sizing (never upscaled past native logical pixels).
struct HCShareCardMermaidBlock: View {
    let diagram: HCMermaidRenderedDiagram
    let title: String
    let contentWidth: CGFloat
    let theme: HCShareCardTheme

    var body: some View {
        let innerMaxWidth = max(120, contentWidth - 2 * HCShareCardCodeBlock.padding)
        let targetWidth = min(innerMaxWidth, max(1, diagram.logicalSize.width))
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(theme.font(11, weight: .semibold, design: .default))
                    .foregroundStyle(theme.accent)
                Text(title)
                    .font(theme.font(12, weight: .semibold, design: .default))
                    .foregroundStyle(theme.muted)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, HCShareCardCodeBlock.padding)
            .padding(.vertical, 8)
            .background(theme.border.opacity(theme.isDark ? 0.35 : 0.25))

            diagram.swiftUIImage
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(maxWidth: targetWidth, maxHeight: 1200, alignment: .center)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(HCShareCardCodeBlock.padding)
        }
        .background(theme.codeBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(theme.border.opacity(0.9), lineWidth: 1)
        )
    }
}

/// A code block: language bar, syntax colours, lines wrapped at the card width.
public struct HCShareCardCodeBlock: View {
    public let language: String
    /// The code, highlighted once by `HCShareCardDocument.make`.
    public let text: AttributedString
    public let theme: HCShareCardTheme
    public static let padding: CGFloat = 12

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(theme.font(11, weight: .semibold, design: .default))
                Text(label)
                    .font(theme.font(12, weight: .semibold, design: .monospaced))
                Spacer(minLength: 0)
            }
            .foregroundStyle(theme.muted)
            .padding(.horizontal, Self.padding)
            .padding(.vertical, 8)
            .background(theme.border.opacity(theme.isDark ? 0.35 : 0.25))
            Self.codeText(text, theme: theme)
                .fixedSize(horizontal: false, vertical: true)
                .padding(Self.padding)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(theme.codeBackground)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(theme.border.opacity(0.9), lineWidth: 1))
    }

    private var label: String {
        let trimmed = language.trimmingCharacters(in: .whitespaces)
        if HCMermaidParser.isMermaidLanguage(trimmed) { return "mermaid · 源码" }
        return trimmed.isEmpty ? "code" : trimmed
    }

    /// The highlighted code as one text; also used to measure its unwrapped width.
    public static func codeText(_ text: AttributedString, theme: HCShareCardTheme) -> Text {
        Text(text)
            .font(theme.codeFont)
            .foregroundStyle(theme.text)
    }

    /// Code longer than this is drawn in the plain code colour: highlighting runs on the main
    /// actor while the card is laid out (the same budget as `LightweightSyntax`).
    public static let maxHighlightedBytes = 16_384

    public static func highlighted(_ code: String, language: String, theme: HCShareCardTheme) -> AttributedString {
        guard code.utf8.count <= maxHighlightedBytes else { return AttributedString(code) }
        let lower = language.lowercased()
        guard lower == "diff" || lower == "patch" else {
            return HCSyntaxHighlighter.highlight(code, language: language, isDark: theme.isDark)
        }
        var result = AttributedString()
        for (index, run) in HCDiffRun.runs(in: code).enumerated() {
            var piece = AttributedString((index == 0 ? "" : "\n") + run.text)
            switch run.kind {
            case .added: piece.foregroundColor = theme.success
            case .removed: piece.foregroundColor = theme.danger
            case .hunk: piece.foregroundColor = theme.accent
            case .context: break
            }
            result.append(piece)
        }
        return result
    }
}
