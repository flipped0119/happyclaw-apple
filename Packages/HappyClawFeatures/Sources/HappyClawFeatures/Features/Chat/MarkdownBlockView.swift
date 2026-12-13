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
    let allowSelection: Bool
    let exportMode: Bool
    let browserURL: URL?

    /// The last block of a streaming reply can still grow; every other block is final.
    static func isSealed(_ block: MarkdownBlock, lastID: Int?, isStreaming: Bool) -> Bool {
        !isStreaming || block.id != lastID
    }

    nonisolated static func == (lhs: MarkdownBlockView, rhs: MarkdownBlockView) -> Bool {
        lhs.block == rhs.block && lhs.sealed == rhs.sealed && lhs.allowSelection == rhs.allowSelection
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
                MarkdownCodeBlockView(language: language, code: code, deferHighlighting: !allowSelection, browserURL: browserURL)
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
private struct MarkdownCodeBlockView: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if DEBUG
    @Environment(\.renderProbeScope) private var probeScope
    #endif
    let language: String
    let code: String
    var deferHighlighting: Bool = false
    var browserURL: URL? = nil
    @State private var copied = false
    /// This view's own highlighting result. The shared cache only speeds things up: a block it does
    /// not keep (too large) is still shown highlighted from here.
    @State private var localHighlight: HighlightedCode?

    private var isDiffBlock: Bool {
        let lower = language.lowercased()
        return lower == "diff" || lower == "patch"
    }

    var body: some View {
        #if DEBUG
        let _ = RenderProbe.hit(RenderProbe.markdownCodeBlockView, scope: probeScope)
        #endif
        let radius = max(10, palette.cardCornerRadius - 2)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language.isEmpty ? "code" : language)
                    .font(.caption2.weight(.semibold).monospaced())
                    .foregroundStyle(palette.textMuted)
                Spacer()
                Button {
                    HCClipboard.copy(code)
                    HCHaptics.success()
                    withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                        copied = true
                    }
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                            copied = false
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .hcScaledFont(size: 10, weight: .semibold)
                            .hcSymbolReplace()
                        Text(copied ? "已复制" : "复制")
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(copied ? palette.success : palette.textSecondary)
                    .padding(.horizontal, 8)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(HCTactileButtonStyle(.capsule))
                .accessibilityLabel(copied ? "代码已复制" : "复制代码块")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(palette.surface.opacity(0.65))

            Divider()
                .overlay(palette.border.opacity(0.6))

            if language.lowercased() == "mermaid" {
                MarkdownSourceFallback(source: code, title: "Mermaid 源码", browserURL: browserURL).padding(12)
            } else if palette.wrapsCodeLines {
                codeBodyView
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    codeBodyView
                        .padding(12)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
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
    }

    @ViewBuilder
    private var codeBodyView: some View {
        if isDiffBlock {
            // One Text per run of same-kind lines instead of one Text + shape per line
            // (RFC-0003 P0-5): a 400-line patch is a handful of views, not 800.
            VStack(alignment: .leading, spacing: 2) {
                ForEach(HCDiffRun.runs(in: code)) { run in
                    diffRunRow(run)
                }
            }
            .textSelection(.enabled)
        } else {
            // A block seen before (this view or a recycled one) is highlighted on its first frame.
            let display = HighlightedCodeCache.prepareDisplay(
                code: code, language: language, isDark: palette.isDark,
                deferHighlighting: deferHighlighting, local: localHighlight
            )
            let shown = display.shown
            #if DEBUG
            let _ = shown.map { _ in RenderProbe.hit(RenderProbe.highlightedCodeShown, scope: probeScope) }
            #endif
            Text(shown ?? AttributedString(code))
                .font(palette.codeFont)
                .foregroundStyle(palette.textPrimary)
                .textSelection(.enabled)
                .task(id: shown == nil ? display.key : nil) {
                    guard let cacheKey = display.key, shown == nil else { return }
                    let rawCode = code
                    let rawLang = language
                    let dark = palette.isDark
                    // Tokenizing and attributing both run off the main actor; the result is shared
                    // when it fits the cache and held by this view either way.
                    let result = await OffMainWork.run(priority: .utility) {
                        HighlightedCodeCache.highlight(code: rawCode, key: cacheKey) {
                            HCSyntaxHighlighter.highlight(rawCode, language: rawLang, isDark: dark)
                        }
                    }
                    guard !Task.isCancelled else { return }
                    localHighlight = result
                }
        }
    }

    @ViewBuilder
    private func diffRunRow(_ run: HCDiffRun) -> some View {
        let fg: Color = switch run.kind {
        case .added: palette.success
        case .removed: palette.danger
        case .hunk: palette.accent
        case .context: palette.textPrimary
        }
        let bg: Color = switch run.kind {
        case .added: palette.success.opacity(palette.isDark ? 0.16 : 0.12)
        case .removed: palette.danger.opacity(palette.isDark ? 0.16 : 0.12)
        case .hunk: palette.accentSoft
        case .context: .clear
        }
        Text(run.text)
            .font(palette.codeFont)
            .foregroundStyle(fg)
            .lineSpacing(2)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(bg))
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
