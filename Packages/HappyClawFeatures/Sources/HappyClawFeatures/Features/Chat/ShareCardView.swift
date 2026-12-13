import SwiftUI
import HappyClawCore
import HappyClawDesignSystem

/// An image in a reply, loaded before the card is drawn (`ImageRenderer` does not wait for
/// anything to load).
enum HCShareCardImage {
    case bitmap(CGImage)
    /// Not drawn; shown as a placeholder with this reason.
    case unavailable(String)
}

/// What the card shows above and below the reply.
struct HCShareCardHeader: Equatable {
    /// Who wrote the reply (the assistant's name, or the user's for their own message).
    var title: String
    /// Workspace and session.
    var subtitle: String?
    /// When it was sent; nil hides it.
    var timestamp: String?
    /// Model that wrote it, shown in the footer; nil hides it.
    var model: String?
}

/// One share card laid out: the reply's blocks with everything measured, ready to draw.
struct HCShareCardDocument {
    /// The blocks drawn: the reply's, without those past `maxBodyHeight`.
    let blocks: [MarkdownBlock]
    let listDepths: [Int: Int]
    let images: [Int: HCShareCardImage]
    /// Planned cell widths of each table, by block id (the rules between cells come on top).
    let tableColumns: [Int: [CGFloat]]
    /// Each code block's highlighted text, by block id, built once instead of on every layout.
    let codeText: [Int: AttributedString]
    let theme: HCShareCardTheme
    let header: HCShareCardHeader
    let style: HCShareCardLayout.Style
    let cardWidth: CGFloat
    /// The reply is taller than `HCShareCardLayout.maxBodyHeight`: the blocks past it were dropped
    /// and the body is cut with a fade.
    let bodyClipped: Bool
    /// Height the body is cut at when `bodyClipped`.
    let maxBodyHeight: CGFloat

    var contentWidth: CGFloat { HCShareCardLayout.contentWidth(style: style, cardWidth: cardWidth) }

    /// Lays out `content`: measures the unwrapped width of every table and code block, picks the
    /// card width, plans table columns and keeps only the blocks that fit in `maxBodyHeight`.
    /// Callers check `HCShareCardLayout.fitsCard` first.
    @MainActor
    static func make(content: String, header: HCShareCardHeader, theme: HCShareCardTheme,
                     style: HCShareCardLayout.Style, images: [Int: HCShareCardImage],
                     maxBodyHeight: CGFloat = HCShareCardLayout.maxBodyHeight) -> HCShareCardDocument {
        let blocks = MarkdownReader.parse(content)
        var naturalColumns: [Int: [CGFloat]] = [:]
        var codeText: [Int: AttributedString] = [:]
        var widest: CGFloat = 0
        for block in blocks {
            switch block {
            case .table(let id, let headers, let rows):
                let columns = headers.indices.map { column in
                    HCShareCardMeasure.idealSize(of: VStack(alignment: .leading, spacing: 0) {
                        HCShareCardTable.cell(headers[column], header: true, theme: theme)
                        ForEach(Array(rows.enumerated()), id: \.offset) { _, cells in
                            HCShareCardTable.cell(column < cells.count ? cells[column] : "", header: false, theme: theme)
                        }
                    }).width
                }
                naturalColumns[id] = columns
                widest = max(widest, HCShareCardLayout.naturalTableWidth(columns))
            case .codeBlock(let id, let language, let code):
                let text = HCShareCardCodeBlock.highlighted(code, language: language, theme: theme)
                codeText[id] = text
                let width = HCShareCardMeasure.idealSize(of: HCShareCardCodeBlock.codeText(text, theme: theme)).width
                widest = max(widest, width + 2 * HCShareCardCodeBlock.padding + 2)
            default:
                break
            }
        }
        let cardWidth = HCShareCardLayout.cardWidth(style: style, naturalContentWidth: widest)
        let available = HCShareCardLayout.contentWidth(style: style, cardWidth: cardWidth)
        let columns = naturalColumns.mapValues { HCShareCardLayout.tableColumnWidths(natural: $0, available: available) }
        let draft = HCShareCardDocument(blocks: blocks, listDepths: MarkdownReader.listDepths(content), images: images,
                                        tableColumns: columns, codeText: codeText, theme: theme, header: header,
                                        style: style, cardWidth: cardWidth, bodyClipped: false,
                                        maxBodyHeight: maxBodyHeight)
        let cut = HCShareCardLayout.truncation(
            count: blocks.count, maxHeight: maxBodyHeight,
            spacing: { HCShareCardMarkdown.spacing(before: blocks[$0], after: blocks[$0 - 1]) },
            measure: { HCShareCardMeasure.size(of: HCShareCardMarkdown(document: draft, range: $0), width: available).height }
        )
        guard cut.clipped else { return draft }
        // Only the kept blocks stay in the view tree: every later layout (preview, export, each
        // band) is bounded by `maxBodyHeight` however long the reply is.
        let kept = Array(blocks.prefix(cut.kept))
        let ids = Set(kept.map(\.id))
        return HCShareCardDocument(blocks: kept, listDepths: draft.listDepths.filter { ids.contains($0.key) },
                                   images: images.filter { ids.contains($0.key) },
                                   tableColumns: columns.filter { ids.contains($0.key) },
                                   codeText: codeText.filter { ids.contains($0.key) }, theme: theme, header: header,
                                   style: style, cardWidth: cardWidth, bodyClipped: true,
                                   maxBodyHeight: maxBodyHeight)
    }
}

/// Layout measurements through `ImageRenderer`'s size pass, which lays the view out without
/// drawing it.
@MainActor
enum HCShareCardMeasure {
    /// Text snaps to the pixel grid, so pass the scale the view is shown or drawn at.
    static func size<Content: View>(of view: Content, width: CGFloat?, scale: CGFloat = 2) -> CGSize {
        let renderer = ImageRenderer(content: view)
        renderer.proposedSize = ProposedViewSize(width: width, height: nil)
        renderer.scale = scale
        var measured = CGSize.zero
        renderer.render(rasterizationScale: scale) { size, _ in measured = size }
        return measured
    }

    /// The view's size with nothing wrapped.
    static func idealSize<Content: View>(of view: Content) -> CGSize {
        size(of: view.fixedSize(), width: nil)
    }
}

/// The whole exported image: backdrop, card, header, the reply and the signature footer.
struct HCShareCardView: View {
    let document: HCShareCardDocument
    private var theme: HCShareCardTheme { document.theme }
    static let truncationNote = "回复过长，图片只包含前面部分；完整内容请导出 Markdown"
    private var padding: CGFloat { HCShareCardLayout.contentPadding(document.style) }

    var body: some View {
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
