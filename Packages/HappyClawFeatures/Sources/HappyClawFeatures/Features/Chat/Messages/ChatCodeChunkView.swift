import SwiftUI
import HappyClawCore
import HappyClawDesignSystem

/// One line chunk of a huge code block, drawn as its own list row (`HCAnswerParts`).
///
/// Stacked chunk rows read as one block: only the first draws the header (language and a copy
/// button that copies the whole block), only the block's last row closes the rounded border, and
/// a continuing chunk starts where the row above ended (the row pulls itself over the list's row
/// gap, `ChatMessageRow`). Without line wrapping each chunk scrolls sideways, all chunks of a
/// block together (`ChatRowUIStateStore.CodeScroll`), so their lines stay aligned.
///
/// The block is collapsed until the reader expands it: the first chunk then shows
/// `HCCodeFold.collapsedLines` lines, a fade and "展开全部 N 行", and the list leaves out the
/// other chunk rows (`ChatCollectionCodeFold`).
struct ChatCodeChunkView: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.chatRowUIState) private var rowUI
    @Environment(\.chatRowPin) private var rowPin
    let messageId: String
    /// The whole reply: the copy button assembles the block from it on demand.
    let content: String
    let chunk: HCCodeChunk
    let code: String
    @State private var localExpanded = false
    @State private var localScroll = ChatRowUIStateStore.CodeScroll()

    private var foldKey: String { HCCodeFold.stateKey(chunkedBlock: chunk.block) }

    private var expanded: Binding<Bool> {
        ChatRowUIStateStore.binding(rowUI, scope: messageId, part: foldKey, fallback: $localExpanded)
    }

    var body: some View {
        let collapsed = !expanded.wrappedValue
        let isBottom = chunk.isLast || collapsed
        VStack(alignment: .leading, spacing: 0) {
            if chunk.isFirst {
                HCCodeBlockHeader(language: chunk.language) { [messageId, content, chunk, code] in
                    HCAnswerParts.code(ofBlock: chunk.block, in: HCAnswerParts.cached(id: messageId, content: content)) ?? code
                }
            }
            codeBody(collapsed: collapsed)
                .padding(.top, chunk.isFirst ? HCCodeBlockMetrics.padding : isDiff ? HCCodeBlockMetrics.diffRunSpacing : 0)
                .padding(.bottom, isBottom ? HCCodeBlockMetrics.padding : 0)
                .overlay(alignment: .bottom) { if collapsed { HCCodeFade() } }
            if isBottom {
                HCCodeFoldButton(totalLines: chunk.totalLines, isExpanded: !collapsed) {
                    rowPin?.holdForDisclosure()
                    rowUI?.noteFold(scope: messageId, part: foldKey, expanding: collapsed)
                    expanded.wrappedValue = collapsed
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HCCodeBlockBackground(isTop: chunk.isFirst, isBottom: isBottom))
        .accessibilityElement(children: .contain)
    }

    private var isDiff: Bool { HCDiffCodeText.isDiff(chunk.language) }

    @ViewBuilder
    private func codeBody(collapsed: Bool) -> some View {
        if isDiff {
            // Diff lines keep their red/green runs; a run cut by a chunk edge continues below.
            lines(HCDiffCodeText(code: collapsed ? String(HCCodeFold.prefix(code, lines: HCCodeFold.collapsedLines)) : code).equatable())
        } else {
            lines(HCHighlightedCodeText(code: code, language: chunk.language, lineLimit: collapsed ? HCCodeFold.collapsedLines : nil).equatable())
        }
    }

    /// Wrapped to the column, or scrolled sideways together with the block's other chunks.
    @ViewBuilder
    private func lines(_ text: some View) -> some View {
        if palette.wrapsCodeLines {
            text
                .padding(.horizontal, HCCodeBlockMetrics.padding)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ChatCodeSyncedScroll(sync: rowUI?.codeScroll(ChatRowUIStateStore.key(scope: messageId, part: foldKey)) ?? localScroll) {
                text
            }
        }
    }
}

/// A horizontal scroll view that follows, and leads, the other chunks of its block.
private struct ChatCodeSyncedScroll<Content: View>: View {
    let sync: ChatRowUIStateStore.CodeScroll
    @ViewBuilder let content: () -> Content
    @State private var position = ScrollPosition(edge: .leading)
    /// The offset this view last reported or was moved to, so its own scroll is never echoed back.
    @State private var ownOffset: CGFloat = 0

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            content()
                .padding(.horizontal, HCCodeBlockMetrics.padding)
                .fixedSize(horizontal: true, vertical: false)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                    if width > sync.contentWidth + 0.5 { sync.contentWidth = width }
                }
                // Every chunk as wide as the widest: all scroll equally far, lines stay aligned.
                .frame(minWidth: sync.contentWidth, alignment: .leading)
        }
        .scrollPosition($position)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x } action: { _, x in
            ownOffset = x
            if abs(sync.offset - x) > 0.5 { sync.offset = x }
        }
        .onChange(of: sync.offset, initial: true) { _, x in
            guard abs(ownOffset - x) > 0.5 else { return }
            ownOffset = x
            position.scrollTo(x: x)
        }
    }
}
