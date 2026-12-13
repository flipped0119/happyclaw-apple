import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit
import HappyClawSession

struct MarkdownProseText: View {
    @Environment(\.hcPalette) private var palette
    #if DEBUG
    @Environment(\.renderProbeScope) private var probeScope
    #endif
    /// Streaming replies re-parse incrementally, keeping finished blocks (per view, not cached globally).
    /// Created only while this view streams: settled rows (nearly all of them) allocate nothing.
    @State private var streamingParser: MarkdownStreamingParser?
    let content: String
    var allowSelection: Bool = true

    var browserURL: URL? = nil
    var exportMode = false
    var isStreaming: Bool = false
    private var blocks: [MarkdownBlock] { MarkdownReader.parse(content, cacheResult: !isStreaming) }

    static func parseBlocks(_ content: String) -> [MarkdownBlock] {
        MarkdownReader.parse(content)
    }

    var body: some View {
        #if DEBUG
        let _ = RenderProbe.hit(RenderProbe.markdownProseText, scope: probeScope)
        #endif
        let current = isStreaming
            ? (streamingParser?.blocks(for: content) ?? MarkdownReader.parse(content, cacheResult: false))
            : blocks
        let lastID = current.last?.id
        VStack(alignment: .leading, spacing: 10) {
            ForEach(current) { block in
                MarkdownBlockView(
                    block: block,
                    sealed: MarkdownBlockView.isSealed(block, lastID: lastID, isStreaming: isStreaming),
                    isStreaming: isStreaming,
                    allowSelection: allowSelection,
                    exportMode: exportMode,
                    browserURL: browserURL
                )
                .equatable()
                // Per-block, not on the whole stack: a container-level textSelection makes every
                // streaming re-render re-propagate selection state across all blocks.
                .modifier(HCConditionalTextSelection(enabled: allowSelection))
            }
        }
        .onChange(of: isStreaming, initial: true) { _, streaming in
            if streaming {
                if streamingParser == nil { streamingParser = MarkdownStreamingParser() }
            } else if streamingParser != nil {
                streamingParser = nil
            }
        }
    }
}

/// One Markdown block of a message (#114 3.2).
///
/// Equatable on its value inputs, so a streaming reply re-evaluates only the block still being
/// written: blocks before it keep their text and skip `body`. A sealed block (every block of a
/// settled message, and every block but the last of a streaming one) reads its inline Markdown
/// from the process-wide cache; only the open block re-parses on each delta.
struct MarkdownBlockView: View, Equatable {
    @Environment(\.hcPalette) private var palette
    #if DEBUG
    @Environment(\.renderProbeScope) private var probeScope
    #endif
    let block: MarkdownBlock
    let sealed: Bool
    /// The reply is still streaming (code blocks stay unfolded and draw in streaming chunks).
    var isStreaming = false
    let allowSelection: Bool
    let exportMode: Bool
    let browserURL: URL?

    /// The last block of a streaming reply can still grow; every other block is final.
    static func isSealed(_ block: MarkdownBlock, lastID: Int?, isStreaming: Bool) -> Bool {
        !isStreaming || block.id != lastID
    }

    nonisolated static func == (lhs: MarkdownBlockView, rhs: MarkdownBlockView) -> Bool {
        lhs.block == rhs.block && lhs.sealed == rhs.sealed && lhs.isStreaming == rhs.isStreaming
            && lhs.allowSelection == rhs.allowSelection
            && lhs.exportMode == rhs.exportMode && lhs.browserURL == rhs.browserURL
    }

    var body: some View {
        #if DEBUG
        let _ = RenderProbe.hit(sealed ? RenderProbe.sealedMarkdownBlock : RenderProbe.openMarkdownBlock, scope: probeScope)
        #endif
        switch block {
        case .heading(_, let level, let text):
            inlineText(text)
                .font(level == 1 ? .title3.weight(.bold) : (level == 2 ? .headline.weight(.bold) : .subheadline.weight(.semibold)))
                .foregroundStyle(palette.textPrimary)
                .padding(.top, level == 1 ? 6 : 4)
        case .bullet(_, let text):
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Text("•")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                inlineText(text)
                    .font(palette.proseFont(size: 17))
                    .foregroundStyle(palette.textPrimary)
                    .lineSpacing(4.5)
            }
            .padding(.leading, 2)
        case .numbered(_, let index, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(index).")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(palette.textSecondary)
                inlineText(text)
                    .font(palette.proseFont(size: 17))
                    .foregroundStyle(palette.textPrimary)
                    .lineSpacing(4.5)
            }
            .padding(.leading, 2)
        case .blockquote(_, let text):
            // The bar is an overlay sized by the text: as a sibling in an HStack its height was
            // flexible and stretched to whatever height the list proposed (the 320 pt row
            // estimate while a cell self-sizes), leaving blank space under a short quote.
            inlineText(text)
                .font(palette.proseFont(size: 15))
                .foregroundStyle(palette.textSecondary)
                .lineSpacing(4)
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
        case .table(_, let headers, let rows):
            NativeMarkdownTable(headers: headers, rows: rows, exportMode: exportMode)
        case .codeBlock(_, let language, let code):
            if exportMode {
                VStack(alignment: .leading, spacing: 6) {
                    Text(language).font(.caption).foregroundStyle(palette.textMuted)
                    HighlightedCodeText(code: code, language: language).font(palette.codeFont)
                }.padding(12).frame(maxWidth: .infinity, alignment: .leading).background(palette.codeBackground)
            } else if language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "mermaid" {
                HCMermaidDiagramCard(source: code)
            } else {
                MarkdownCodeBlockView(
                    language: language, code: code, deferHighlighting: !allowSelection, browserURL: browserURL,
                    isStreaming: isStreaming, foldKey: HCCodeFold.stateKey(markdownBlock: block.id)
                )
            }
        case .task(_, let checked, let text):
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: checked ? "checkmark.square" : "square")
                    .accessibilityLabel(checked ? "已完成" : "未完成")
                inlineText(text)
            }
        case .divider:
            Divider().padding(.vertical, 6)
        case .math(_, let source):
            if exportMode {
                Text(HCLaTeXMathFormatter.format(source)).hcFont(.body, weight: .regular, design: .serif)
            } else {
                HCLaTeXBlockView(latex: source)
            }
        case .image(_, let alt, let source):
            if exportMode {
                Text("[图片" + (alt.isEmpty ? "" : "：" + alt) + "]")
                    .font(palette.proseFont(size: 15))
                    .foregroundStyle(palette.textMuted)
            } else {
                MarkdownImageView(alt: alt, source: source)
            }
        case .paragraph(_, let text):
            VStack(alignment: .leading, spacing: 10) {
                inlineText(text)
                    .font(palette.proseFont(size: 17))
                    .foregroundStyle(palette.textPrimary)
                    .lineSpacing(4.5)
                if !exportMode, MarkdownReader.containsInlineMath(text) {
                    MarkdownBrowserLink(url: browserURL)
                }
            }
        }
    }

    @ViewBuilder
    private func inlineText(_ raw: String) -> some View {
        // Sealed text is cached process-wide; the open block's transient prefixes bypass the LRU.
        if let attributed = InlineMarkdown.attributed(raw, cacheResult: sealed) {
            Text(attributed)
        } else {
            Text(raw)
        }
    }
}

private struct HCConditionalTextSelection: ViewModifier {
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.textSelection(.enabled)
        } else {
            content
        }
    }
}

/// Code block with language header bar, theme code font size, line-wrap toggle support,
/// Diff red/green syntax highlighting (Hermex `MarkdownDiffCodeBlock` parity), and one-tap copy.
///
/// Over `HCCodeFold.minimumLines` lines a settled block shows its first lines and "展开全部 N 行"
/// (state kept per message and block in `ChatRowUIStateStore`). While its reply streams, the code
/// is drawn as `HCStreamingCodeChunks`: sealed 40-line chunks keep their text and layout, only
/// the open last chunk changes with each revealed word.
private struct MarkdownCodeBlockView: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatRowUIState) private var rowUI
    @Environment(\.chatRowStateScope) private var rowScope
    @Environment(\.chatRowPin) private var rowPin
    #if DEBUG
    @Environment(\.renderProbeScope) private var probeScope
    #endif
    let language: String
    let code: String
    var deferHighlighting: Bool = false
    var browserURL: URL? = nil
    /// The reply this block is in is still streaming: never folded, drawn as streaming chunks.
    var isStreaming = false
    /// `ChatRowUIStateStore` part key of this block's fold state.
    var foldKey: String = ""
    @State private var localExpanded = false
    /// Created only while streaming (settled blocks allocate nothing).
    @State private var streamingChunks: HCStreamingCodeChunks?

    private var isDiffBlock: Bool { HCDiffCodeText.isDiff(language) }

    private var expanded: Binding<Bool> {
        ChatRowUIStateStore.binding(rowUI, scope: rowScope, part: foldKey, fallback: $localExpanded)
    }

    var body: some View {
        #if DEBUG
        let _ = RenderProbe.hit(RenderProbe.markdownCodeBlockView, scope: probeScope)
        #endif
        let radius = HCCodeBlockMetrics.cornerRadius(palette)
        let lineCount = isStreaming ? 0 : code.utf8.reduce(1) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
        let foldable = HCCodeFold.isFoldable(lineCount: lineCount, isStreaming: isStreaming)
        let collapsed = foldable && !expanded.wrappedValue
        VStack(alignment: .leading, spacing: 0) {
            HCCodeBlockHeader(language: language) { code }

            if language.lowercased() == "mermaid" {
                MarkdownSourceFallback(source: code, title: "Mermaid 源码", browserURL: browserURL).padding(12)
            } else if palette.wrapsCodeLines {
                codeBodyView(collapsed: collapsed)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .bottom) { if collapsed { HCCodeFade() } }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    codeBodyView(collapsed: collapsed)
                        .padding(12)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .overlay(alignment: .bottom) { if collapsed { HCCodeFade() } }
            }
            if foldable {
                HCCodeFoldButton(totalLines: lineCount, isExpanded: !collapsed) {
                    rowPin?.holdForDisclosure()
                    rowUI?.noteFold(scope: rowScope, part: foldKey, expanding: collapsed)
                    expanded.wrappedValue = collapsed
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(palette.codeBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(palette.border.opacity(palette.borderOpacity), lineWidth: 0.7)
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .onChange(of: isStreaming, initial: true) { _, streaming in
            if streaming {
                if streamingChunks == nil { streamingChunks = HCStreamingCodeChunks() }
            } else if streamingChunks != nil {
                streamingChunks = nil
            }
        }
    }

    @ViewBuilder
    private func codeBodyView(collapsed: Bool) -> some View {
        if isDiffBlock {
            HCDiffCodeText(code: collapsed ? String(HCCodeFold.prefix(code, lines: HCCodeFold.collapsedLines)) : code)
        } else if isStreaming {
            // Before `onChange` has stored this view's chunker (its first frame, or a recycled
            // row), a throwaway one cuts the same chunks, so nothing is laid out whole meanwhile.
            let chunks = (streamingChunks ?? HCStreamingCodeChunks()).update(code)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(chunks.sealed.indices, id: \.self) { index in
                    // Sealed text never changes: equal inputs skip the body and keep its layout.
                    // Highlighted now, so the settled reply finds its chunks in the cache.
                    HCHighlightedCodeText(code: chunks.sealed[index], language: language).equatable()
                }
                if !chunks.tail.isEmpty || chunks.sealed.isEmpty {
                    Text(chunks.tail)
                        .font(palette.codeFont)
                        .foregroundStyle(palette.textPrimary)
                }
            }
        } else {
            HCHighlightedCodeText(
                code: code, language: language, deferHighlighting: deferHighlighting,
                lineLimit: collapsed ? HCCodeFold.collapsedLines : nil
            )
        }
    }
}

/// Consecutive diff lines of the same kind, rendered as one text run.
struct HCDiffRun: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable { case added, removed, hunk, context }
    let id: Int
    let kind: Kind
    let text: String

    static func kind(of line: Substring) -> Kind {
        if line.hasPrefix("@@") { return .hunk }
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return .added }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return .removed }
        return .context
    }

    static func runs(in code: String) -> [HCDiffRun] {
        var runs: [HCDiffRun] = []
        var current: Kind?
        var lines: [Substring] = []
        func flush() {
            guard let kind = current else { return }
            // An empty line still takes a line's height.
            runs.append(HCDiffRun(id: runs.count, kind: kind, text: lines.map { $0.isEmpty ? " " : String($0) }.joined(separator: "\n")))
        }
        for line in code.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let next = kind(of: line)
            if next != current { flush(); current = next; lines = [] }
            lines.append(line)
        }
        flush()
        return runs
    }
}
