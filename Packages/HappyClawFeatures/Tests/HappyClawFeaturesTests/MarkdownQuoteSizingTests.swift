import CoreGraphics
import SwiftUI
import Testing
import HappyClawCore
@testable import HappyClawFeatures

/// The collection list self-sizes a cell by proposing its estimated height (320 pt) first; the
/// quote bar, a flexible-height shape beside the text, took all of it and left a blank band
/// under a short trailing quote (the last part of a split reply).
@MainActor
struct MarkdownQuoteSizingTests {
    private func height(of block: MarkdownBlock, proposedHeight: CGFloat) -> CGFloat? {
        let view = MarkdownBlockView(block: block, sealed: true, allowSelection: false, exportMode: true, browserURL: nil)
        let renderer = ImageRenderer(content: view)
        renderer.proposedSize = ProposedViewSize(width: 320, height: proposedHeight)
        return renderer.cgImage.map { CGFloat($0.height) / renderer.scale }
    }

    @Test func shortQuoteKeepsItsOwnHeightUnderATallProposal() throws {
        let quote = MarkdownBlock.blockquote(id: 0, text: "结论：附件上传的主因在主线程同步工作。")
        let compact = try #require(height(of: quote, proposedHeight: 40))
        let proposedTall = try #require(height(of: quote, proposedHeight: 320))
        #expect(proposedTall < 120)
        #expect(abs(proposedTall - compact) <= 1)
    }

    @Test func topAlignedRowLayoutDoesNotInflateShortRowsUnder320ptEstimate() throws {
        let row = ChatTopAlignedRowLayout {
            Text("你好")
                .font(.body)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        let compactRenderer = ImageRenderer(content: row)
        compactRenderer.proposedSize = ProposedViewSize(width: 320, height: nil)
        let natural = try #require(compactRenderer.cgImage.map { CGFloat($0.height) / compactRenderer.scale })

        let estimatedRenderer = ImageRenderer(content: row)
        estimatedRenderer.proposedSize = ProposedViewSize(width: 320, height: 320)
        let underEstimate = try #require(estimatedRenderer.cgImage.map { CGFloat($0.height) / estimatedRenderer.scale })

        #expect(underEstimate < 80)
        #expect(abs(underEstimate - natural) <= 1)
    }
}
