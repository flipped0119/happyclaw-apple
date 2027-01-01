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
/// other chunk rows (`ChatCollectionCodeFold`). Expanded, "收起" sits in the header and under the
/// last chunk. A block the reader watched stream opens expanded (`isCodeExpanded`).
public struct ChatCodeChunkView: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.chatRowUIState) private var rowUI
    @Environment(\.chatRowStateScope) private var rowScope
    @Environment(\.chatRowPin) private var rowPin
    public let messageId: String
    /// The whole reply: the copy button assembles the block from it on demand.
    public let content: String
    public let chunk: HCCodeChunk
    public let code: String

    public init(messageId: String, content: String, chunk: HCCodeChunk, code: String) {
        self.messageId = messageId
        self.content = content
        self.chunk = chunk
        self.code = code
    }
    @State private var localExpanded = false
    @State private var localWrapOverride: HCCodeBlockWrapOverride? = nil
    @State private var localScroll = ChatRowUIStateStore.CodeScroll()
    @AccessibilityFocusState private var toggleFocused: Bool

    /// List-scope UI state key (`sendKey` / `rowKey`), matching `ChatFeatureView+CollectionList`
    /// and `ChatCollectionCodeFold` across optimistic/synthetic → persisted swaps.
    private var stateScope: String { rowScope ?? messageId }
    private var foldKey: String { HCCodeFold.stateKey(chunkedBlock: chunk.block) }
    private var stateKey: String { ChatRowUIStateStore.key(scope: stateScope, part: foldKey) }

    private var wrapsLinesBinding: Binding<Bool> {
        HCCodeBlockWrapPolicy.binding(
            store: rowUI,
            scope: stateScope,
            foldKey: foldKey,
            globalDefault: palette.wrapsCodeLines,
            localOverride: $localWrapOverride
        )
    }

    private var expanded: Binding<Bool> {
        let (messageId, stateScope, content, chunk, code) = (messageId, stateScope, content, chunk, code)
        return ChatRowUIStateStore.codeBinding(rowUI, scope: stateScope, part: foldKey, fingerprint: {
            chunk.isFirst ? HCCodeFold.fingerprint(code)
                : ChatCollectionCodeFold.fingerprint(ofBlock: chunk.block, in: HCAnswerParts.cached(id: messageId, content: content))
        }, fallback: $localExpanded)
    }

    public var body: some View {
        let layout = Self.layout(chunk, collapsed: !expanded.wrappedValue)
        let wrapBinding = wrapsLinesBinding
        let effectiveWraps = wrapBinding.wrappedValue
        VStack(alignment: .leading, spacing: 0) {
            if chunk.isFirst {
                HCCodeBlockHeader(language: chunk.language, code: { [messageId, content, chunk, code] in
                    HCAnswerParts.code(ofBlock: chunk.block, in: HCAnswerParts.cached(id: messageId, content: content)) ?? code
                }, precomputedHTMLPreviewable: chunk.isHTMLPreviewable, wrapsLines: wrapBinding, accessory: {
                    if layout.headerCollapse {
                        HCCodeFoldButton(totalLines: chunk.totalLines, isExpanded: true, compact: true) { toggle(expanding: false) }
                            .accessibilityFocused($toggleFocused)
                    }
                })
            }
            codeBody(collapsed: layout.cutsLines, wrapsLines: effectiveWraps)
                .padding(.top, chunk.isFirst ? HCCodeBlockMetrics.padding : isDiff ? HCCodeBlockMetrics.diffRunSpacing : 0)
                .padding(.bottom, layout.isBottom ? HCCodeBlockMetrics.padding : 0)
                .overlay(alignment: .bottom) { if layout.cutsLines { HCCodeFade() } }
            if layout.bottomButton {
                let collapsed = layout.cutsLines
                HCCodeFoldButton(totalLines: chunk.totalLines, isExpanded: !collapsed) { toggle(expanding: collapsed) }
                    .accessibilityFocused($toggleFocused)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HCCodeBlockBackground(isTop: chunk.isFirst, isBottom: layout.isBottom))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(HCCodeChunkAccessibility.label(language: chunk.language, index: chunk.index, count: chunk.count))
        .onChange(of: chunk.isFirst && rowUI?.foldFocus.key == stateKey, initial: true) { _, wanted in
            // The control the reader pressed may have gone with its row: the first chunk takes
            // VoiceOver focus on the control it shows now.
            guard wanted else { return }
            rowUI?.foldFocus.key = nil
            toggleFocused = true
        }
    }

    /// What a chunk row draws: a collapsed block shows only its first chunk, cut short under a
    /// fade with "展开全部 N 行"; expanded, the first chunk has "收起" in its header and the last
    /// one "收起" under its lines. A later chunk drawn while collapsed (a row on its way out)
    /// draws no control.
    public struct Layout: Equatable {
        public var cutsLines: Bool
        public var isBottom: Bool
        public var bottomButton: Bool
        public var headerCollapse: Bool
    }

    public nonisolated static func layout(_ chunk: HCCodeChunk, collapsed: Bool) -> Layout {
        let cuts = collapsed && chunk.isFirst
        return Layout(
            cutsLines: cuts,
            isBottom: chunk.isLast || cuts,
            bottomButton: cuts || (!collapsed && chunk.isLast),
            headerCollapse: !collapsed && chunk.isFirst
        )
    }

    private func toggle(expanding: Bool) {
        guard let rowUI else {
            localExpanded = expanding
            return
        }
        Self.toggleFold(rowUI: rowUI, rowPin: rowPin, scope: stateScope, block: chunk.block, expanding: expanding)
    }

    /// What pressing a chunked block's fold control does (the button, and the Debug autopilot).
    public static func toggleFold(rowUI: ChatRowUIStateStore, rowPin: ChatRowPin?, scope: String, block: Int, expanding: Bool) {
        let part = HCCodeFold.stateKey(chunkedBlock: block)
        let key = ChatRowUIStateStore.key(scope: scope, part: part)
        rowPin?.holdForDisclosure()
        rowUI.noteFold(scope: scope, part: part, expanding: expanding)
        rowUI.setCode(key, expanding)
        rowUI.requestFoldFocus(key)
    }

    private var isDiff: Bool { HCDiffCodeText.isDiff(chunk.language) }

    @ViewBuilder
    private func codeBody(collapsed: Bool, wrapsLines: Bool) -> some View {
        if isDiff {
            // Diff lines keep their red/green runs; a run cut by a chunk edge continues below.
            lines(HCDiffCodeText(code: collapsed ? String(HCCodeFold.prefix(code, lines: HCCodeFold.collapsedLines)) : code).equatable(), wrapsLines: wrapsLines)
        } else {
            // Collapsed: the first source lines (wrapped or not), not the first visual lines.
            let shown = collapsed ? String(HCCodeFold.prefix(code, lines: HCCodeFold.collapsedLines)) : code
            lines(HCHighlightedCodeText(code: shown, language: chunk.language, wrapsLines: wrapsLines).equatable(), wrapsLines: wrapsLines)
        }
    }

    /// Wrapped to the column, or scrolled sideways together with the block's other chunks.
    @ViewBuilder
    private func lines(_ text: some View, wrapsLines: Bool) -> some View {
        if wrapsLines {
            text
                .padding(.horizontal, HCCodeBlockMetrics.padding)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ChatCodeSyncedScroll(sync: rowUI?.codeScroll(stateKey) ?? localScroll, chunk: chunk.index) {
                text
            }
            // A reused row showing another block starts with its own scroll position.
            .id(stateKey)
        }
    }
}

/// A horizontal scroll view that follows, and leads, the other chunks of its block.
private struct ChatCodeSyncedScroll<Content: View>: View {
    let sync: ChatRowUIStateStore.CodeScroll
    let chunk: Int
    @ViewBuilder let content: () -> Content
    @State private var position = ScrollPosition(edge: .leading)
    /// The offset this view last reported or was moved to, so its own scroll is never echoed back.
    @State private var ownOffset: CGFloat = 0

    var body: some View {
        ScrollView(.horizontal) {
            content()
                .padding(.horizontal, HCCodeBlockMetrics.padding)
                .fixedSize(horizontal: true, vertical: false)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                    guard let validWidth = HCMarkdownTablePolicy.sanitizedWidth(width) else { return }
                    sync.report(width: validWidth, chunk: chunk)
                }
                // Every chunk as wide as the widest: all scroll equally far, lines stay aligned.
                .frame(minWidth: sync.contentWidth, alignment: .leading)
        }
        .scrollIndicators(.hidden)
        .hcExcludedFromSwipeToQuote()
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
