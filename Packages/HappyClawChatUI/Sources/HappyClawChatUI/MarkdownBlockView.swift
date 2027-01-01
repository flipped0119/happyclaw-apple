import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit
import HappyClawSession

public struct MarkdownProseText: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.hcNativeProseRow) private var nativeProseRow
    #if DEBUG
    @Environment(\.renderProbeScope) private var probeScope
    #endif
    /// Streaming replies re-parse incrementally, keeping finished blocks (per view, not cached globally).
    /// Created only while this view streams: settled rows (nearly all of them) allocate nothing.
    @State private var streamingParser: MarkdownStreamingParser?
    public let content: String
    public var allowSelection: Bool = true

    public var browserURL: URL? = nil
    public var exportMode = false
    public var isStreaming: Bool = false
    /// The part of a split answer this text is (`HCAnswerParts`), so the fold keys of its code
    /// blocks stay apart from other parts' (each part numbers its blocks from 0).
    public var foldPart: Int? = nil
    /// Recursion depth when rendering nested block structure inside a blockquote.
    public var quoteDepth: Int = 0

    public init(
        content: String,
        allowSelection: Bool = true,
        browserURL: URL? = nil,
        exportMode: Bool = false,
        isStreaming: Bool = false,
        foldPart: Int? = nil,
        quoteDepth: Int = 0
    ) {
        self.content = content
        self.allowSelection = allowSelection
        self.browserURL = browserURL
        self.exportMode = exportMode
        self.isStreaming = isStreaming
        self.foldPart = foldPart
        self.quoteDepth = quoteDepth
    }

    private var blocks: [MarkdownBlock] { MarkdownReader.parse(content, cacheResult: !isStreaming) }

    public static func parseBlocks(_ content: String) -> [MarkdownBlock] {
        MarkdownReader.parse(content)
    }

    public var body: some View {
        #if DEBUG
        let _ = RenderProbe.hit(RenderProbe.markdownProseText, scope: probeScope)
        #endif
        let current = isStreaming
            ? (streamingParser?.blocks(for: content) ?? MarkdownReader.parse(content, cacheResult: false))
            : blocks
        let hasListItems = current.contains {
            switch $0 {
            case .bullet, .numbered, .task: true
            default: false
            }
        }
        let listDepths: [Int: Int] = !hasListItems
            ? [:]
            : (isStreaming
                ? (streamingParser?.latestListDepths ?? MarkdownReader.listDepths(content, cacheResult: false))
                : MarkdownReader.listDepths(content, cacheResult: true))
        let lastID = current.last?.id
        proseContent(current, listDepths: listDepths, lastID: lastID)
            .onChange(of: isStreaming, initial: true) { _, streaming in
                if streaming {
                    if streamingParser == nil { streamingParser = MarkdownStreamingParser() }
                } else if streamingParser != nil {
                    streamingParser = nil
                }
            }
    }

    @ViewBuilder
    private func proseContent(_ current: [MarkdownBlock], listDepths: [Int: Int], lastID: Int?) -> some View {
        #if canImport(UIKit)
        if HCNativeProse.isEnabled(isStreaming: isStreaming, exportMode: exportMode, chatRow: nativeProseRow) {
            nativeBody(current, listDepths: listDepths)
        } else if HCNativeProse.isStreamingInkEnabled(isStreaming: isStreaming, exportMode: exportMode, chatRow: nativeProseRow) {
            streamingNativeBody(current, listDepths: listDepths, lastID: lastID)
        } else {
            swiftUIBody(current, listDepths: listDepths, lastID: lastID)
        }
        #else
        swiftUIBody(current, listDepths: listDepths, lastID: lastID)
        #endif
    }

    #if canImport(UIKit)
    /// Settled text: runs of paragraphs, headings and list items drawn natively (`HCNativeProse`).
    private func nativeBody(_ blocks: [MarkdownBlock], listDepths: [Int: Int]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(HCNativeProse.segments(blocks), id: \.id) { segment in
                switch segment {
                case let .text(run):
                    HCNativeProseBlocks(blocks: run, listDepths: listDepths)
                case let .images(imageBlocks):
                    MarkdownImageGalleryView(blocks: imageBlocks)
                        .equatable()
                case let .block(.blockquote(id, text)):
                    HCNativeQuote(
                        block: .blockquote(id: id, text: text),
                        allowSelection: allowSelection,
                        browserURL: browserURL,
                        foldPart: foldPart,
                        quoteDepth: quoteDepth
                    )
                case let .block(.table(_, headers, rows, alignments)):
                    if !HCMarkdownTablePolicy.hasRenderableColumns(headers: headers, rows: rows) {
                        NativeMarkdownTable(headers: headers, rows: rows, alignments: alignments, exportMode: false)
                    } else if MarkdownImageExtractor.containsImage(in: headers, rows: rows) {
                        HCMarkdownExpandableTableContainer(headers: headers, rows: rows, alignments: alignments) {
                            NativeMarkdownTable(headers: headers, rows: rows, alignments: alignments, exportMode: false)
                        }
                    } else {
                        // A wide table scrolls sideways itself: swipe-to-quote must leave drags on it alone.
                        HCMarkdownExpandableTableContainer(headers: headers, rows: rows, alignments: alignments) {
                            HCNativeScrollableTable(headers: headers, rows: rows, alignments: alignments)
                        }
                    }
                case let .block(block):
                    MarkdownBlockView(
                        block: block, sealed: true, isStreaming: false, allowSelection: allowSelection,
                        exportMode: exportMode, browserURL: browserURL, foldPart: foldPart,
                        listDepth: listDepths[block.id] ?? 0, quoteDepth: quoteDepth
                    )
                    .equatable()
                    .modifier(HCCompactBlockContextMenuModifier(enabled: Self.usesCompactBlockContextMenu(block)))
                }
            }
        }
    }

    /// True for compact SwiftUI-rendered blocks in `nativeBody` (task rows, math, inline-math
    /// paragraphs, mermaid diagrams, dividers) that do not have their own native UIKit menu or
    /// image menu, so messages containing only those blocks stay long-pressable.
    private static func usesCompactBlockContextMenu(_ block: MarkdownBlock) -> Bool {
        switch block {
        case .image:
            return false
        case let .codeBlock(_, language, _):
            // Regular code blocks use `HCNativeAttributedText` (which reads `messageMenuProvider`);
            // diff/patch blocks keep text selection without lifting a large multi-line block.
            return HCMermaidParser.isMermaidLanguage(language)
        default:
            return true
        }
    }
    #endif

    private func swiftUIBody(_ current: [MarkdownBlock], listDepths: [Int: Int], lastID: Int?) -> some View {
        let grouped = Self.groupConsecutiveImages(current, enabled: !exportMode)
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(grouped, id: \.id) { entry in
                switch entry {
                case let .gallery(imageBlocks):
                    MarkdownImageGalleryView(blocks: imageBlocks)
                        .equatable()
                case let .single(block):
                    MarkdownBlockView(
                        block: block,
                        sealed: MarkdownBlockView.isSealed(block, lastID: lastID, isStreaming: isStreaming),
                        isStreaming: isStreaming,
                        allowSelection: allowSelection,
                        exportMode: exportMode,
                        browserURL: browserURL,
                        foldPart: foldPart,
                        listDepth: listDepths[block.id] ?? 0,
                        quoteDepth: quoteDepth
                    )
                    .equatable()
                }
            }
        }
    }

    public enum SwiftUIEntry: Equatable {
        case single(MarkdownBlock)
        case gallery([MarkdownBlock])
        public var id: Int {
            switch self {
            case let .single(block): block.id
            case let .gallery(blocks): blocks.first?.id ?? -1
            }
        }
    }

    public nonisolated static func groupConsecutiveImages(_ blocks: [MarkdownBlock], enabled: Bool) -> [SwiftUIEntry] {
        guard enabled else { return blocks.map(SwiftUIEntry.single) }
        var out: [SwiftUIEntry] = []
        var imageRun: [MarkdownBlock] = []
        func flush() {
            if imageRun.count >= 2 { out.append(.gallery(imageRun)) }
            else if let one = imageRun.first { out.append(.single(one)) }
            imageRun = []
        }
        for block in blocks {
            if case .image = block { imageRun.append(block) }
            else { flush(); out.append(.single(block)) }
        }
        flush()
        return out
    }
}

/// One Markdown block of a message (#114 3.2).
///
/// Equatable on its value inputs, so a streaming reply re-evaluates only the block still being
/// written: blocks before it keep their text and skip `body`. A sealed block (every block of a
/// settled message, and every block but the last of a streaming one) reads its inline Markdown
/// from the process-wide cache; only the open block re-parses on each delta.
public struct MarkdownBlockView: View, Equatable {
    @Environment(\.hcPalette) private var palette
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if DEBUG
    @Environment(\.renderProbeScope) private var probeScope
    #endif
    public let block: MarkdownBlock
    public let sealed: Bool
    /// The reply is still streaming (code blocks stay unfolded and draw in streaming chunks).
    public var isStreaming = false
    public let allowSelection: Bool
    public let exportMode: Bool
    public let browserURL: URL?
    public var foldPart: Int? = nil
    public var listDepth: Int = 0
    public var quoteDepth: Int = 0

    public init(
        block: MarkdownBlock,
        sealed: Bool,
        isStreaming: Bool = false,
        allowSelection: Bool,
        exportMode: Bool,
        browserURL: URL?,
        foldPart: Int? = nil,
        listDepth: Int = 0,
        quoteDepth: Int = 0
    ) {
        self.block = block
        self.sealed = sealed
        self.isStreaming = isStreaming
        self.allowSelection = allowSelection
        self.exportMode = exportMode
        self.browserURL = browserURL
        self.foldPart = foldPart
        self.listDepth = listDepth
        self.quoteDepth = quoteDepth
    }

    /// The last block of a streaming reply can still grow; every other block is final.
    public static func isSealed(_ block: MarkdownBlock, lastID: Int?, isStreaming: Bool) -> Bool {
        !isStreaming || block.id != lastID
    }

    public nonisolated static func == (lhs: MarkdownBlockView, rhs: MarkdownBlockView) -> Bool {
        lhs.block == rhs.block && lhs.sealed == rhs.sealed && lhs.isStreaming == rhs.isStreaming
            && lhs.allowSelection == rhs.allowSelection
            && lhs.exportMode == rhs.exportMode && lhs.browserURL == rhs.browserURL
            && lhs.foldPart == rhs.foldPart && lhs.listDepth == rhs.listDepth && lhs.quoteDepth == rhs.quoteDepth
    }

    private func headingFont(level: Int) -> Font {
        switch level {
        case 1: palette.proseFont(size: 21).weight(.bold)
        case 2: palette.proseFont(size: 19).weight(.bold)
        case 3: palette.proseFont(size: 18).weight(.semibold)
        default: palette.proseFont(size: 17).weight(.semibold)
        }
    }

    private var bulletGlyph: String {
        switch listDepth % 3 {
        case 1: "◦"
        case 2: "▪"
        default: "•"
        }
    }

    private static func hasNestedQuoteBlocks(_ text: String) -> Bool {
        let parsed = MarkdownReader.parse(text, cacheResult: false)
        return parsed.contains {
            if case .paragraph = $0 { return false }
            return true
        }
    }

    private func headingPointSize(level: Int) -> CGFloat {
        HCMarkdownProseStyle.Level.heading(level).basePointSize
    }

    public var body: some View {
        #if DEBUG
        let _ = RenderProbe.hit(sealed ? RenderProbe.sealedMarkdownBlock : RenderProbe.openMarkdownBlock, scope: probeScope)
        #endif
        let textScale = HCMarkdownProseStyle.effectiveTextScale(dynamicTypeSize: dynamicTypeSize, textSize: palette.textSize)
        switch block {
        case .heading(_, let level, let text):
            inlineText(text, basePointSize: headingPointSize(level: level))
                .font(headingFont(level: level))
                .tracking(HCMarkdownProseStyle.Level.heading(level).trackingPoints(textScale: textScale))
                .foregroundStyle(palette.textPrimary)
                .padding(.top, HCMarkdownProseStyle.headingTopPadding(level: level))
                .padding(.bottom, HCMarkdownProseStyle.headingBottomPadding(level: level))
                .hcProseMeasure(enabled: !exportMode)
        case .bullet(_, let text):
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Text(bulletGlyph)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                inlineText(text, basePointSize: HCMarkdownProseStyle.Level.body.basePointSize)
                    .font(palette.proseFont(size: 17))
                    .tracking(HCMarkdownProseStyle.Level.body.trackingPoints(textScale: textScale))
                    .foregroundStyle(palette.textPrimary)
                    .lineSpacing(4.5)
            }
            .padding(.leading, 2 + CGFloat(max(0, listDepth)) * 16)
            .hcProseMeasure(enabled: !exportMode)
        case .numbered(_, let index, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(index).")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(palette.textSecondary)
                inlineText(text, basePointSize: HCMarkdownProseStyle.Level.body.basePointSize)
                    .font(palette.proseFont(size: 17))
                    .tracking(HCMarkdownProseStyle.Level.body.trackingPoints(textScale: textScale))
                    .foregroundStyle(palette.textPrimary)
                    .lineSpacing(4.5)
            }
            .padding(.leading, 2 + CGFloat(max(0, listDepth)) * 16)
            .hcProseMeasure(enabled: !exportMode)
        case .blockquote(_, let text):
            // The bar is an overlay sized by the text: as a sibling in an HStack its height was
            // flexible and stretched to whatever height the list proposed (the 320 pt row
            // estimate while a cell self-sizes), leaving blank space under a short quote.
            Group {
                if quoteDepth < 3, Self.hasNestedQuoteBlocks(text) {
                    MarkdownProseText(
                        content: text,
                        allowSelection: allowSelection,
                        browserURL: browserURL,
                        exportMode: exportMode,
                        isStreaming: isStreaming,
                        foldPart: foldPart,
                        quoteDepth: quoteDepth + 1
                    )
                } else {
                    inlineText(text, basePointSize: HCMarkdownProseStyle.Level.quote.basePointSize)
                        .font(palette.proseFont(size: 15))
                        .tracking(HCMarkdownProseStyle.Level.quote.trackingPoints(textScale: textScale))
                        .foregroundStyle(palette.textSecondary)
                        .lineSpacing(4)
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
            .hcProseMeasure(enabled: !exportMode)
        case .alert(let id, let kind, let text):
            HCMarkdownAlertBlockView(
                blockID: id,
                kind: kind,
                text: text,
                allowSelection: allowSelection,
                browserURL: browserURL,
                exportMode: exportMode,
                isStreaming: isStreaming,
                foldPart: foldPart,
                quoteDepth: quoteDepth
            )
        case .details(let id, let summary, let body):
            HCMarkdownDetailsBlockView(
                blockID: id,
                summary: summary,
                bodyText: body,
                allowSelection: allowSelection,
                browserURL: browserURL,
                exportMode: exportMode,
                isStreaming: isStreaming,
                foldPart: foldPart,
                quoteDepth: quoteDepth
            )
        case .table(_, let headers, let rows, let alignments):
            HCMarkdownExpandableTableContainer(headers: headers, rows: rows, alignments: alignments, allowFullscreen: !exportMode) {
                if allowSelection && !exportMode {
                    NativeMarkdownTable(headers: headers, rows: rows, alignments: alignments, exportMode: exportMode)
                        .textSelection(.enabled)
                } else {
                    NativeMarkdownTable(headers: headers, rows: rows, alignments: alignments, exportMode: exportMode)
                }
            }
        case .codeBlock(_, let language, let code):
            if exportMode {
                if HCMermaidParser.isMermaidLanguage(language),
                   let diagram = cachedMermaidDiagramForExport(code) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(HCMermaidDisplayPolicy.cardTitle(from: HCMermaidParser.diagramKindTitle(code)))
                            .font(.caption)
                            .foregroundStyle(palette.textMuted)
                        diagram.swiftUIImage
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .frame(maxWidth: diagram.logicalSize.width, alignment: .leading)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.codeBackground)
                    .clipShape(RoundedRectangle(cornerRadius: max(8, palette.cardCornerRadius - 4), style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: max(8, palette.cardCornerRadius - 4), style: .continuous)
                            .strokeBorder(palette.border.opacity(palette.borderOpacity), lineWidth: HCCodeBlockMetrics.borderLineWidth)
                    )
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(language).font(.caption).foregroundStyle(palette.textMuted)
                        HighlightedCodeText(code: code, language: language).font(palette.codeFont)
                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading).background(palette.codeBackground)
                }
            } else if HCMermaidParser.isMermaidLanguage(language) {
                HCMermaidDiagramCard(source: code, isStreaming: isStreaming && !sealed)
            } else {
                MarkdownCodeBlockView(
                    language: language, code: code, deferHighlighting: !allowSelection, browserURL: browserURL,
                    isStreaming: isStreaming, exportMode: exportMode,
                    foldKey: HCCodeFold.stateKey(markdownBlock: block.id, part: foldPart)
                )
            }
        case .task(_, let checked, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(.body)
                    .foregroundStyle(checked ? palette.accent : palette.textSecondary)
                    .accessibilityLabel(checked ? "已完成" : "未完成")
                inlineText(text, basePointSize: HCMarkdownProseStyle.Level.body.basePointSize)
                    .font(palette.proseFont(size: 17))
                    .tracking(HCMarkdownProseStyle.Level.body.trackingPoints(textScale: textScale))
                    .foregroundStyle(checked ? palette.textSecondary : palette.textPrimary)
                    .lineSpacing(4.5)
            }
            .padding(.leading, 2 + CGFloat(max(0, listDepth)) * 16)
            .hcProseMeasure(enabled: !exportMode)
        case .divider:
            Divider().padding(.vertical, 6)
                .hcProseMeasure(enabled: !exportMode)
        case .math(_, let source):
            if exportMode {
                HCLaTeXExportBlockView(latex: source)
            } else {
                HCLaTeXBlockView(latex: source, isStreaming: isStreaming && !sealed)
                    .hcProseMeasure(enabled: true)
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
            inlineText(text, basePointSize: HCMarkdownProseStyle.Level.body.basePointSize)
                .font(palette.proseFont(size: 17))
                .tracking(HCMarkdownProseStyle.Level.body.trackingPoints(textScale: textScale))
                .foregroundStyle(palette.textPrimary)
                .lineSpacing(4.5)
                .hcProseMeasure(enabled: !exportMode && HCMarkdownProseStyle.capsMeasure(for: block))
        }
    }

    private func cachedMermaidDiagramForExport(_ code: String) -> HCMermaidRenderedDiagram? {
        let theme = HCMermaidTheme.from(palette: palette)
        let preferredScale: CGFloat
        #if canImport(UIKit)
        preferredScale = max(1.0, displayScale)
        #else
        preferredScale = WebKitMermaidRenderPage.density
        #endif
        if let hit = HCMermaidRenderer.shared.cachedDiagram(
            source: code,
            theme: theme,
            maxWidth: HCMermaidRenderer.defaultMaxWidth,
            fontSize: HCMermaidRenderer.defaultFontSize,
            scale: preferredScale
        ) {
            return hit
        }
        guard abs(preferredScale - HCMermaidRenderer.defaultRenderScale) > 0.05 else { return nil }
        return HCMermaidRenderer.shared.cachedDiagram(
            source: code,
            theme: theme,
            maxWidth: HCMermaidRenderer.defaultMaxWidth,
            fontSize: HCMermaidRenderer.defaultFontSize,
            scale: HCMermaidRenderer.defaultRenderScale
        )
    }

    @ViewBuilder
    private func inlineText(_ raw: String, basePointSize: CGFloat = HCMarkdownProseStyle.Level.body.basePointSize) -> some View {
        let effective = (isStreaming && !sealed) ? MarkdownStreamingTailRepair.repair(raw) : raw
        if MarkdownReader.containsInlineMath(effective), !(isStreaming && !sealed) {
            HCInlineMathProseText(
                raw: raw,
                basePointSize: basePointSize,
                sealed: sealed,
                isStreaming: isStreaming,
                allowSelection: allowSelection,
                exportMode: exportMode
            )
        } else {
            let attributed = HCFormulaMetrics.inlineAttributedText(
                effective,
                basePointSize: basePointSize,
                dynamicTypeSize: dynamicTypeSize,
                palette: palette,
                cacheResult: sealed
            )
            #if canImport(UIKit)
            if let links = HCTextLinks(attributed) {
                if allowSelection {
                    Text(attributed)
                        .modifier(HCLinkPressModifier(links: links))
                        .textSelection(.enabled)
                } else {
                    Text(attributed)
                        .modifier(HCLinkPressModifier(links: links))
                }
            } else if allowSelection {
                Text(attributed).textSelection(.enabled)
            } else {
                Text(attributed)
            }
            #else
            if allowSelection {
                Text(attributed).textSelection(.enabled)
            } else {
                Text(attributed)
            }
            #endif
        }
    }
}

/// Code block with language header bar, theme code font size, line-wrap toggle support,
/// Diff red/green syntax highlighting (Hermex `MarkdownDiffCodeBlock` parity), and one-tap copy.
///
/// Over `HCCodeFold.minimumLines` lines a settled block shows its first lines and "展开全部 N 行"
/// (state kept per message and block in `ChatRowUIStateStore`); a block the reader watched stream
/// opens expanded. While its reply streams, the code is drawn as `HCStreamingCodeChunks`: sealed
/// 40-line chunks keep their text and layout, only the open last chunk changes with each word.
/// Exports never fold.
public struct MarkdownCodeBlockView: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.chatRowUIState) private var rowUI
    @Environment(\.chatRowStateScope) private var rowScope
    @Environment(\.chatRowPin) private var rowPin
    @Environment(\.chatRowReportsCodeHeader) private var reportsHeader
    #if DEBUG
    @Environment(\.renderProbeScope) private var probeScope
    #endif
    public let language: String
    public let code: String
    public var deferHighlighting: Bool = false
    public var browserURL: URL? = nil
    /// The reply this block is in is still streaming: never folded, drawn as streaming chunks.
    public var isStreaming = false
    /// An export (share image, export text): never folded, every line drawn.
    public var exportMode = false
    /// `ChatRowUIStateStore` part key of this block's fold state.
    public var foldKey: String = ""
    @State private var localExpanded = false
    @State private var localWrapOverride: HCCodeBlockWrapOverride? = nil
    /// Created only while streaming (settled blocks allocate nothing).
    @State private var streamingChunks: HCStreamingCodeChunks?
    /// The block's top in its row, written as it moves (no re-render), read by a fold.
    @State private var headerY = HeaderY()
    @AccessibilityFocusState private var toggleFocused: Bool

    public final class HeaderY {
        public var value: CGFloat?
    }

    private var isDiffBlock: Bool { HCDiffCodeText.isDiff(language) }

    private var wrapsLinesBinding: Binding<Bool> {
        HCCodeBlockWrapPolicy.binding(
            store: rowUI,
            scope: rowScope,
            foldKey: foldKey,
            globalDefault: palette.wrapsCodeLines,
            localOverride: $localWrapOverride
        )
    }

    private var expanded: Binding<Bool> {
        let code = code
        return ChatRowUIStateStore.codeBinding(
            rowUI, scope: rowScope, part: foldKey, fingerprint: { HCCodeFold.fingerprint(code) }, fallback: $localExpanded
        )
    }

    /// Whether a settled block of `lineCount` lines folds here.
    public nonisolated static func folds(lineCount: Int, isStreaming: Bool, exportMode: Bool) -> Bool {
        HCCodeFold.isFoldable(lineCount: lineCount, isStreaming: isStreaming, exportMode: exportMode)
    }

    public var body: some View {
        #if DEBUG
        let _ = RenderProbe.hit(RenderProbe.markdownCodeBlockView, scope: probeScope)
        #endif
        let radius = HCCodeBlockMetrics.cornerRadius(palette)
        let lineCount = isStreaming ? 0 : code.utf8.reduce(1) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
        let foldable = Self.folds(lineCount: lineCount, isStreaming: isStreaming, exportMode: exportMode)
        let collapsed = foldable && !expanded.wrappedValue
        let wrapBinding = wrapsLinesBinding
        let effectiveWraps = wrapBinding.wrappedValue
        VStack(alignment: .leading, spacing: 0) {
            HCCodeBlockHeader(
                language: language,
                code: { code },
                allowHTMLPreview: !isStreaming && !exportMode,
                wrapsLines: (!isStreaming && !exportMode) ? wrapBinding : nil,
                accessory: {
                    if foldable, !collapsed {
                        HCCodeFoldButton(totalLines: lineCount, isExpanded: true, compact: true) { toggle(expanding: false) }
                    }
                }
            )

            if effectiveWraps {
                codeBodyView(collapsed: collapsed, wrapsLines: true)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .bottom) { if collapsed { HCCodeFade() } }
            } else {
                ScrollView(.horizontal) {
                    codeBodyView(collapsed: collapsed, wrapsLines: false)
                        .padding(12)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .scrollIndicators(.hidden)
                .hcExcludedFromSwipeToQuote()
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .overlay(alignment: .bottom) { if collapsed { HCCodeFade() } }
            }
            if foldable {
                // Stays where it is when the block toggles, so VoiceOver keeps it in focus.
                HCCodeFoldButton(totalLines: lineCount, isExpanded: !collapsed) { toggle(expanding: collapsed) }
                    .accessibilityFocused($toggleFocused)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(palette.codeBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(palette.border.opacity(palette.borderOpacity), lineWidth: HCCodeBlockMetrics.borderLineWidth)
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .modifier(HeaderYReporter(enabled: reportsHeader && foldable, box: headerY))
        .onChange(of: isStreaming, initial: true) { _, streaming in
            if streaming {
                if streamingChunks == nil { streamingChunks = HCStreamingCodeChunks() }
            } else if streamingChunks != nil {
                streamingChunks = nil
            }
        }
    }

    private func toggle(expanding: Bool) {
        rowPin?.holdForDisclosure()
        rowUI?.noteFold(scope: rowScope, part: foldKey, expanding: expanding, headerMinYInRow: headerY.value)
        expanded.wrappedValue = expanding
        toggleFocused = true
    }

    @ViewBuilder
    private func codeBodyView(collapsed: Bool, wrapsLines: Bool) -> some View {
        if isDiffBlock {
            HCDiffCodeText(code: collapsed ? String(HCCodeFold.prefix(code, lines: HCCodeFold.collapsedLines)) : code)
        } else if isStreaming {
            // Before `onChange` has stored this view's chunker (its first frame, or a recycled
            // row), a throwaway one cuts the same chunks, so nothing is laid out whole meanwhile.
            let chunks = (streamingChunks ?? HCStreamingCodeChunks()).update(code)
            let _ = noteIfLong()
            VStack(alignment: .leading, spacing: 0) {
                ForEach(chunks.sealed.indices, id: \.self) { index in
                    // Sealed text never changes: equal inputs skip the body and keep its layout.
                    // Highlighted now, so the settled reply finds its chunks in the cache.
                    HCHighlightedCodeText(code: chunks.sealed[index], language: language, selectable: false, wrapsLines: wrapsLines).equatable()
                }
                if !chunks.tail.isEmpty || chunks.sealed.isEmpty {
                    Text(chunks.tail)
                        .font(palette.codeFont)
                        .foregroundStyle(palette.textPrimary)
                }
            }
        } else {
            // Collapsed: the first source lines (wrapped or not), not the first visual lines.
            HCHighlightedCodeText(
                code: collapsed ? String(HCCodeFold.prefix(code, lines: HCCodeFold.collapsedLines)) : code,
                language: language, deferHighlighting: deferHighlighting, wrapsLines: wrapsLines
            )
        }
    }

    /// A streaming block that grew past the fold threshold is one the reader is watching: it
    /// stays open once its reply settles. Noted once per block (no observed state changes).
    private func noteIfLong() {
        guard let chunks = streamingChunks, let rowUI else { return }
        Self.noteIfLong(chunks, in: rowUI)
    }

    public static func noteIfLong(_ chunks: HCStreamingCodeChunks, in store: ChatRowUIStateStore) {
        guard !chunks.notedLong, chunks.lineCount > HCCodeFold.minimumLines, let first = chunks.sealed.first else { return }
        chunks.notedLong = true
        store.noteStreamedLongCode(HCCodeFold.fingerprint(first))
    }
}

/// Writes the block's top in its row (`ChatRowCoordinateSpace`) into `box`, only where rows
/// land folds by it (the Mac table) and only for a foldable block.
private struct HeaderYReporter: ViewModifier {
    let enabled: Bool
    let box: MarkdownCodeBlockView.HeaderY

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGFloat?.self) { proxy in
            enabled ? proxy.frame(in: .named(ChatRowCoordinateSpace.name)).minY : nil
        } action: { newValue in
            box.value = newValue
        }
    }
}

/// Consecutive diff lines of the same kind, rendered as one text run.
public struct HCDiffRun: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case added, removed, hunk, context }
    public let id: Int
    public let kind: Kind
    public let text: String

    public static func kind(of line: Substring) -> Kind {
        if line.hasPrefix("@@") { return .hunk }
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return .added }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return .removed }
        return .context
    }

    public static func runs(in code: String) -> [HCDiffRun] {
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
