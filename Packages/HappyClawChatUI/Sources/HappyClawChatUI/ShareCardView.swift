import SwiftUI
import HappyClawCore
import HappyClawDesignSystem

/// An image in a reply, loaded before the card is drawn (`ImageRenderer` does not wait for
/// anything to load).
public enum HCShareCardImage: Sendable {
    case bitmap(CGImage)
    /// Not drawn; shown as a placeholder with this reason.
    case unavailable(String)
}

/// What the card shows above and below the reply.
public struct HCShareCardHeader: Equatable, Sendable {
    /// Who wrote the reply (the assistant's name, or the user's for their own message).
    public var title: String
    /// Workspace and session.
    public var subtitle: String?
    /// When it was sent; nil hides it.
    public var timestamp: String?
    /// Model that wrote it, shown in the footer; nil hides it.
    public var model: String?

    public init(title: String, subtitle: String? = nil, timestamp: String? = nil, model: String? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.timestamp = timestamp
        self.model = model
    }
}

/// One share card laid out: the reply's blocks with everything measured, ready to draw.
public struct HCShareCardDocument {
    /// The blocks drawn: the reply's, without those past `maxBodyHeight`.
    public let blocks: [MarkdownBlock]
    public let listDepths: [Int: Int]
    public let images: [Int: HCShareCardImage]
    /// Pre-rendered Mermaid diagrams keyed by Markdown block id; missing entries fall back to source code.
    public let mermaidDiagrams: [Int: HCMermaidRenderedDiagram]
    /// Planned cell widths of each table, by block id (the rules between cells come on top).
    public let tableColumns: [Int: [CGFloat]]
    /// Each code block's highlighted text, by block id, built once instead of on every layout.
    public let codeText: [Int: AttributedString]
    public let theme: HCShareCardTheme
    public let header: HCShareCardHeader
    public let style: HCShareCardLayout.Style
    public let cardWidth: CGFloat
    /// The reply is taller than `HCShareCardLayout.maxBodyHeight`: the blocks past it were dropped
    /// and the body is cut with a fade.
    public let bodyClipped: Bool
    /// Height the body is cut at when `bodyClipped`.
    public let maxBodyHeight: CGFloat

    public var contentWidth: CGFloat { HCShareCardLayout.contentWidth(style: style, cardWidth: cardWidth) }

    /// Lays out `content`: caps each block's text, measures the unwrapped width of every table
    /// and code block, picks the card width, plans table columns and keeps only the blocks that
    /// fit in `maxBodyHeight`. Callers check `HCShareCardLayout.fitsCard` first.
    @MainActor
    public static func make(content: String, header: HCShareCardHeader, theme: HCShareCardTheme,
                     style: HCShareCardLayout.Style, images: [Int: HCShareCardImage],
                     mermaidDiagrams: [Int: HCMermaidRenderedDiagram] = [:],
                     maxBodyHeight: CGFloat = HCShareCardLayout.maxBodyHeight) -> HCShareCardDocument {
        let capped = HCShareCardTrim.capped(MarkdownReader.parse(content))
        let listDepths = MarkdownReader.listDepths(content)
        var natural = NaturalWidths(theme: theme, mermaidDiagrams: mermaidDiagrams)

        // Lays `blocks` out at the width they need and cuts them at `maxBodyHeight`. Code is
        // measured unhighlighted: highlighting only adds colour.
        func pass(_ blocks: [MarkdownBlock]) -> (draft: HCShareCardDocument, cut: HCShareCardLayout.Truncation) {
            let cardWidth = HCShareCardLayout.cardWidth(style: style, naturalContentWidth: natural.widest(blocks))
            let available = HCShareCardLayout.contentWidth(style: style, cardWidth: cardWidth)
            let draft = HCShareCardDocument(blocks: blocks, listDepths: listDepths, images: images,
                                            mermaidDiagrams: mermaidDiagrams,
                                            tableColumns: natural.columns(blocks, available: available), codeText: [:],
                                            theme: theme, header: header, style: style, cardWidth: cardWidth,
                                            bodyClipped: false, maxBodyHeight: maxBodyHeight)
            let cut = HCShareCardLayout.truncation(
                count: blocks.count, maxHeight: maxBodyHeight,
                spacing: { HCShareCardMarkdown.spacing(before: blocks[$0], after: blocks[$0 - 1]) },
                measure: { HCShareCardMeasure.size(of: HCShareCardMarkdown(document: draft, range: $0), width: available).height }
            )
            return (draft, cut)
        }

        var (draft, cut) = pass(capped.blocks)
        var blocks = Array(capped.blocks.prefix(cut.kept))
        let clipped = capped.cut || cut.clipped
        if cut.clipped, natural.widest(blocks) < natural.widest(capped.blocks) {
            // A dropped table or code block widened the card: lay the kept blocks out at the
            // narrower width, once (they only get taller, so the cut moves up, never down).
            let narrower = HCShareCardLayout.cardWidth(style: style, naturalContentWidth: natural.widest(blocks))
            if narrower < draft.cardWidth {
                (draft, cut) = pass(blocks)
                blocks = Array(blocks.prefix(cut.kept))
            }
        }
        if let top = cut.crossingTop, let last = blocks.indices.last {
            // Of the block crossing the cut only about what shows above it is kept.
            let budget = HCShareCardTrim.bytesFilling(height: maxBodyHeight - top, width: draft.contentWidth)
            blocks[last] = HCShareCardTrim.trim(blocks[last], maxBytes: budget).block
        }
        // Only the kept blocks are highlighted and stay in the view tree: every later layout
        // (preview, export, each band) is bounded by `maxBodyHeight` however long the reply is.
        var codeText: [Int: AttributedString] = [:]
        for case .codeBlock(let id, let language, let code) in blocks {
            if HCMermaidParser.isMermaidLanguage(language), mermaidDiagrams[id] != nil { continue }
            codeText[id] = HCShareCardCodeBlock.highlighted(code, language: language, theme: theme)
        }
        let ids = Set(blocks.map(\.id))
        return HCShareCardDocument(blocks: blocks, listDepths: listDepths.filter { ids.contains($0.key) },
                                   images: images.filter { ids.contains($0.key) },
                                   mermaidDiagrams: mermaidDiagrams.filter { ids.contains($0.key) },
                                   tableColumns: draft.tableColumns.filter { ids.contains($0.key) },
                                   codeText: codeText, theme: theme, header: header, style: style,
                                   cardWidth: draft.cardWidth, bodyClipped: clipped, maxBodyHeight: maxBodyHeight)
    }
}

/// Unwrapped widths of a reply's tables and code blocks, each measured once.
@MainActor
private struct NaturalWidths {
    let theme: HCShareCardTheme
    let mermaidDiagrams: [Int: HCMermaidRenderedDiagram]
    /// Cell widths of each table, by block id.
    private var tables: [Int: [CGFloat]] = [:]
    /// Width of each code block with its padding and border, by block id.
    private var code: [Int: CGFloat] = [:]

    init(theme: HCShareCardTheme, mermaidDiagrams: [Int: HCMermaidRenderedDiagram]) {
        self.theme = theme
        self.mermaidDiagrams = mermaidDiagrams
    }

    /// The widest table or code block of `blocks`, measuring those not seen yet.
    mutating func widest(_ blocks: [MarkdownBlock]) -> CGFloat {
        var widest: CGFloat = 0
        for block in blocks {
            switch block {
            case .table(let id, let headers, let rows, _):
                widest = max(widest, HCShareCardLayout.naturalTableWidth(cells(id: id, headers: headers, rows: rows)))
            case .codeBlock(let id, let language, let source):
                if HCMermaidParser.isMermaidLanguage(language), let diagram = mermaidDiagrams[id] {
                    widest = max(widest, diagram.logicalSize.width + 2 * HCShareCardCodeBlock.padding + 2)
                    continue
                }
                if code[id] == nil {
                    let text = HCShareCardCodeBlock.codeText(AttributedString(source), theme: theme)
                    code[id] = HCShareCardMeasure.idealSize(of: text).width + 2 * HCShareCardCodeBlock.padding + 2
                }
                widest = max(widest, code[id] ?? 0)
            default:
                break
            }
        }
        return widest
    }

    /// Planned cell widths of the tables of `blocks` in `available` width.
    mutating func columns(_ blocks: [MarkdownBlock], available: CGFloat) -> [Int: [CGFloat]] {
        var result: [Int: [CGFloat]] = [:]
        for case .table(let id, let headers, let rows, _) in blocks {
            result[id] = HCShareCardLayout.tableColumnWidths(natural: cells(id: id, headers: headers, rows: rows), available: available)
        }
        return result
    }

    private mutating func cells(id: Int, headers: [String], rows: [[String]]) -> [CGFloat] {
        if let known = tables[id] { return known }
        let theme = theme
        let measured = headers.indices.map { column in
            HCShareCardMeasure.idealSize(of: VStack(alignment: .leading, spacing: 0) {
                HCShareCardTable.cell(headers[column], header: true, theme: theme)
                ForEach(Array(rows.enumerated()), id: \.offset) { _, cells in
                    HCShareCardTable.cell(column < cells.count ? cells[column] : "", header: false, theme: theme)
                }
            }).width
        }
        tables[id] = measured
        return measured
    }
}

/// Layout measurements through `ImageRenderer`'s size pass, which lays the view out without
/// drawing it.
@MainActor
public enum HCShareCardMeasure {
    /// Text snaps to the pixel grid, so pass the scale the view is shown or drawn at.
    public static func size<Content: View>(of view: Content, width: CGFloat?, scale: CGFloat = 2) -> CGSize {
        let renderer = ImageRenderer(content: view)
        renderer.proposedSize = ProposedViewSize(width: width, height: nil)
        renderer.scale = scale
        var measured = CGSize.zero
        renderer.render(rasterizationScale: scale) { size, _ in measured = size }
        return measured
    }

    /// The view's size with nothing wrapped.
    public static func idealSize<Content: View>(of view: Content) -> CGSize {
        size(of: view.fixedSize(), width: nil)
    }
}

/// The whole exported image: backdrop, card, header, the reply and the signature footer.
public struct HCShareCardView: View {
    public let document: HCShareCardDocument
    private var theme: HCShareCardTheme { document.theme }
    public static let truncationNote = "回复过长，图片只包含前面部分；完整内容请导出 Markdown"
    private var padding: CGFloat { HCShareCardLayout.contentPadding(document.style) }

    public init(document: HCShareCardDocument) {
        self.document = document
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, padding)
                .padding(.vertical, document.style == .wide ? 18 : 14)
                .background(theme.bar)
            rule
            replyBody
                .padding(.horizontal, padding)
                .padding(.vertical, document.style == .wide ? 28 : 20)
            rule
            footer
                .padding(.horizontal, padding)
                .padding(.vertical, 12)
                .background(theme.bar)
        }
        .background(theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(theme.border, lineWidth: 1))
        .padding(HCShareCardLayout.outerMargin(document.style))
        .frame(width: document.cardWidth)
        .background(theme.backdrop)
        .environment(\.hcPalette, theme.palette)
        .environment(\.colorScheme, theme.isDark ? .dark : .light)
        .environment(\.dynamicTypeSize, .large)
    }

    private var rule: some View { Rectangle().fill(theme.border.opacity(0.8)).frame(height: 1) }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            HCBrandMark(size: document.style == .wide ? 36 : 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(document.header.title)
                    .font(theme.font(16, weight: .semibold))
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                if let subtitle = document.header.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(theme.font(13))
                        .foregroundStyle(theme.muted)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 12)
            if let timestamp = document.header.timestamp, !timestamp.isEmpty {
                Text(timestamp)
                    .font(theme.font(13, design: .default).monospacedDigit())
                    .foregroundStyle(theme.muted)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }

    private var replyBody: some View {
        HCShareCardMarkdown(document: document)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .frame(maxHeight: document.bodyClipped ? document.maxBodyHeight : nil, alignment: .top)
            .clipped()
            .overlay(alignment: .bottom) {
                if document.bodyClipped {
                    VStack(spacing: 0) {
                        LinearGradient(colors: [theme.card.opacity(0), theme.card], startPoint: .top, endPoint: .bottom)
                            .frame(height: 120)
                        Text(Self.truncationNote)
                            .font(theme.font(13))
                            .foregroundStyle(theme.muted)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(theme.card)
                    }
                }
            }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            HCBrandMark(size: 16)
            Text("来自 HappyClaw")
                .font(theme.font(13, weight: .semibold))
                .foregroundStyle(theme.accent)
            Spacer(minLength: 12)
            if let model = document.header.model, !model.isEmpty {
                Text(model)
                    .font(theme.font(12, design: .monospaced))
                    .foregroundStyle(theme.muted)
                    .lineLimit(1)
            }
        }
    }
}
