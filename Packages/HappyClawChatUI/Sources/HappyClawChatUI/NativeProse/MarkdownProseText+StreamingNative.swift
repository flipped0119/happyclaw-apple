#if canImport(UIKit)
import HappyClawCore
import SwiftUI

extension MarkdownProseText {
    /// Streaming native prose renderer on UIKit:
    /// - All sealed prose blocks before the open trailing block render via `HCNativeProseBlocks`
    ///   (cached native layout, zero per-tick SwiftUI `Text` rebuilds).
    /// - If the trailing open block is plain native prose (paragraph, heading, bullet, numbered),
    ///   it renders via `HCStreamingInkProseBlock` with CoreGraphics ink-settling reveal.
    /// - Non-prose blocks (streaming code chunks, tables, images, math, quotes) render via
    ///   equatable `MarkdownBlockView` so streaming code chunking stays intact.
    func streamingNativeBody(_ blocks: [MarkdownBlock], listDepths: [Int: Int], lastID: Int?) -> some View {
        let openTrailingProse: MarkdownBlock? = {
            guard let last = blocks.last, HCNativeProse.isNativeText(last) else { return nil }
            return last
        }()
        let sealedPrefix: [MarkdownBlock] = openTrailingProse != nil ? Array(blocks.dropLast()) : blocks

        return VStack(alignment: .leading, spacing: 10) {
            ForEach(HCNativeProse.segments(sealedPrefix), id: \.id) { segment in
                switch segment {
                case let .text(run):
                    HCNativeProseBlocks(blocks: run, listDepths: listDepths, allowAsyncMath: false)
                case let .images(imageBlocks):
                    MarkdownImageGalleryView(blocks: imageBlocks)
                        .equatable()
                case let .block(.blockquote(id, text)) where MarkdownBlockView.isSealed(.blockquote(id: id, text: text), lastID: lastID, isStreaming: isStreaming):
                    HCNativeQuote(
                        block: .blockquote(id: id, text: text),
                        allowSelection: allowSelection,
                        browserURL: browserURL,
                        isStreaming: true,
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
                        HCMarkdownExpandableTableContainer(headers: headers, rows: rows, alignments: alignments) {
                            HCNativeScrollableTable(headers: headers, rows: rows, alignments: alignments)
                        }
                    }
                case let .block(block):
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

            if let openTrailingProse {
                HCStreamingInkProseBlock(
                    block: openTrailingProse,
                    listDepth: listDepths[openTrailingProse.id] ?? 0
                )
                .id(openTrailingProse.id)
            }
        }
    }
}
#endif
