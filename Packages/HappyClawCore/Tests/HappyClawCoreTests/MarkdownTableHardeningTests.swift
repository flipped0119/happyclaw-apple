import CoreGraphics
import Foundation
import HappyClawCore
import Testing

@Suite("Markdown table GFM parsing & anti-collapse policy")
struct MarkdownTableHardeningTests {
    @Test("Supports valid GFM tables without outer pipes and mixed outer pipes")
    func parsesPipeLessAndMixedGFMTables() {
        let pipeLess = """
        Component | Owner | Status
        --- | :-: | ---:
        Parser | Core | Ready
        Planner | Layout | `a\\|b`
        """
        let blocks = MarkdownReader.parse(pipeLess, cacheResult: false)
        #expect(blocks == [
            .table(
                id: 0,
                headers: ["Component", "Owner", "Status"],
                rows: [
                    ["Parser", "Core", "Ready"],
                    ["Planner", "Layout", "`a|b`"],
                ],
                alignments: [.leading, .center, .trailing]
            ),
        ])

        // Leading-only, trailing-only, and trailing empty cell variants
        let leadingOnly = MarkdownReader.parse("| a | b\n| --- | ---\n| 1 | 2", cacheResult: false)
        #expect(leadingOnly == [.table(id: 0, headers: ["a", "b"], rows: [["1", "2"]], alignments: [.leading, .leading])])

        let trailingOnly = MarkdownReader.parse("a | b |\n--- | --- |\n1 | 2 |", cacheResult: false)
        #expect(trailingOnly == [.table(id: 0, headers: ["a", "b"], rows: [["1", "2"]], alignments: [.leading, .leading])])

        let emptyTrailingCell = MarkdownReader.parse("| a | b |\n| --- | --- |\n| 1 | |", cacheResult: false)
        #expect(emptyTrailingCell == [.table(id: 0, headers: ["a", "b"], rows: [["1", ""]], alignments: [.leading, .leading])])
    }

    @Test("Preserves escaped pipes, trailing escaped backslashes, and unescaped pipes inside code spans")
    func preservesEscapedPipesAndBackslashes() {
        #expect(MarkdownReader.tableCells(#"a\|b | `c|d` | `e\|f`"#) == ["a|b", "`c|d`", "`e|f`"])
        // Trailing escaped backslash before closing pipe must still strip the closing pipe.
        #expect(MarkdownReader.tableCells(#"| a\\ | b\\|"#) == [#"a\"#, #"b\"#])
        // Trailing escaped pipe must NOT be stripped as a closing border.
        #expect(MarkdownReader.tableCells(#"| a | b\|"#) == ["a", "b|"])
        #expect(MarkdownReader.tableCells("   ").isEmpty)
    }

    @Test("Rejects malformed tables and divider lines after pipe-containing prose")
    func rejectsMalformedTablesAndDividerFalsePositives() {
        // Prose containing `|` followed by horizontal rule `---` (no `|` in separator) is NOT a table.
        let proseThenRule = "Option A | Option B\n---"
        let proseBlocks = MarkdownReader.parse(proseThenRule, cacheResult: false)
        #expect(proseBlocks == [
            .paragraph(id: 0, text: "Option A | Option B"),
            .divider(id: 1),
        ])

        // Escaped pipe in prose followed by `---` is NOT a table.
        let escapedThenRule = #"a\|b"# + "\n---"
        let escapedBlocks = MarkdownReader.parse(escapedThenRule, cacheResult: false)
        #expect(escapedBlocks == [
            .paragraph(id: 0, text: #"a\|b"#),
            .divider(id: 1),
        ])

        // Header/separator column count mismatch is NOT a GFM table.
        let mismatch = "A | B\n--- | --- | ---\n1 | 2 | 3"
        let mismatchBlocks = MarkdownReader.parse(mismatch, cacheResult: false)
        #expect(mismatchBlocks.allSatisfy {
            if case .table = $0 { return false }
            return true
        })

        // Invalid colon-only separator cell is NOT a table.
        let colonOnly = "A | B\n: | ---\n1 | 2"
        let colonBlocks = MarkdownReader.parse(colonOnly, cacheResult: false)
        #expect(colonBlocks.allSatisfy {
            if case .table = $0 { return false }
            return true
        })
    }

    @Test("Zero-column or empty table plans never clamp to 0-1 pt and fall back cleanly")
    func zeroColumnFallbackAndWidthGuards() {
        #expect(!HCMarkdownTablePolicy.hasRenderableColumns(headers: [], rows: []))
        #expect(HCMarkdownTablePolicy.hasRenderableColumns(headers: [], rows: [["x", "y"]]))
        #expect(HCMarkdownTablePolicy.columnCount(headers: [], rows: [["x", "y"]]) == 2)

        // Resolved size on empty or zero column widths uses offered width or minimum fallback, never 0-1pt.
        let withOffer = HCMarkdownTablePolicy.resolvedSize(columnWidths: [], rowHeights: [], proposedWidth: 340)
        #expect(withOffer.width == 340)
        #expect(withOffer.height >= 24)

        let zeroColumns = HCMarkdownTablePolicy.resolvedSize(columnWidths: [0, 0], rowHeights: [32], proposedWidth: 320)
        #expect(zeroColumns.width == 320)
        #expect(zeroColumns.height == 32)

        let withoutOffer = HCMarkdownTablePolicy.resolvedSize(columnWidths: [], rowHeights: [], proposedWidth: 0)
        #expect(withoutOffer.width == 88)
        #expect(withoutOffer.height >= 24)

        let normalTable = HCMarkdownTablePolicy.resolvedSize(columnWidths: [88, 120], rowHeights: [34, 34], proposedWidth: 320)
        #expect(normalTable == CGSize(width: 208, height: 68))

        // Fallback text joins non-empty rows cleanly.
        #expect(HCMarkdownTablePolicy.fallbackText(headers: [], rows: [["A", "B"], ["1", "2"]]) == "A | B\n1 | 2")
        #expect(HCMarkdownTablePolicy.fallbackText(headers: [], rows: []).isEmpty)
    }

    @Test("Positive width guard rejects zero, negative, NaN, and infinity")
    func sanitizedWidthRejectsNonPositiveAndNonFinite() {
        #expect(HCMarkdownTablePolicy.sanitizedWidth(0) == nil)
        #expect(HCMarkdownTablePolicy.sanitizedWidth(-12) == nil)
        #expect(HCMarkdownTablePolicy.sanitizedWidth(.nan) == nil)
        #expect(HCMarkdownTablePolicy.sanitizedWidth(.infinity) == nil)
        #expect(HCMarkdownTablePolicy.sanitizedWidth(-.infinity) == nil)
        #expect(HCMarkdownTablePolicy.sanitizedWidth(320) == 320)
    }

    @Test("Quantized available width ignores invalid values and rounds down to 8pt buckets")
    func quantizedAvailableWidthGuardsJitter() {
        #expect(HCMarkdownTablePolicy.quantizedAvailableWidth(0) == nil)
        #expect(HCMarkdownTablePolicy.quantizedAvailableWidth(-40) == nil)
        #expect(HCMarkdownTablePolicy.quantizedAvailableWidth(.nan) == nil)
        #expect(HCMarkdownTablePolicy.quantizedAvailableWidth(.infinity) == nil)
        #expect(HCMarkdownTablePolicy.quantizedAvailableWidth(760) == 760)
        #expect(HCMarkdownTablePolicy.quantizedAvailableWidth(763.7) == 760)
        #expect(HCMarkdownTablePolicy.quantizedAvailableWidth(393) == 392)
    }

    @Test("Alma water-level columnWidths fills wide column, keeps short tables tight, and preserves narrowestCap horizontal scroll")
    func waterLevelColumnWidthsAllocation() {
        // Wide single long column on 760pt iPad reading column: short cols stay exact, long col takes remaining room
        let wideThreeCol = HCMarkdownTablePolicy.columnWidths(
            naturalWidths: [88, 190, 950],
            availableWidth: 760,
            narrowestCap: 120
        )
        #expect(wideThreeCol == [88, 190, 482])
        #expect(wideThreeCol.reduce(0, +) == 760)

        // Two long columns share leftover space evenly after short column takes its natural width
        let twoLongCols = HCMarkdownTablePolicy.columnWidths(
            naturalWidths: [88, 500, 600],
            availableWidth: 760,
            narrowestCap: 120
        )
        #expect(twoLongCols == [88, 336, 336])
        #expect(twoLongCols.reduce(0, +) == 760)

        // All-short table does NOT stretch apart to fill 760pt
        let allShort = HCMarkdownTablePolicy.columnWidths(
            naturalWidths: [88, 120, 140],
            availableWidth: 760,
            narrowestCap: 120
        )
        #expect(allShort == [88, 120, 140])

        // Many wide columns on compact 360pt screen hit narrowestCap floor (120pt) so table scrolls horizontally
        let manyCols = HCMarkdownTablePolicy.columnWidths(
            naturalWidths: [150, 180, 200, 220, 240, 260, 280],
            availableWidth: 360,
            narrowestCap: 120
        )
        #expect(manyCols == Array(repeating: CGFloat(120), count: 7))
        #expect(manyCols.reduce(0, +) > 360)

        // Mixed many-column table keeps naturally short columns (< 120pt) at natural widths and caps wide ones at 120pt
        let mixedMany = HCMarkdownTablePolicy.columnWidths(
            naturalWidths: [88, 95, 300, 300, 300, 300],
            availableWidth: 360,
            narrowestCap: 120
        )
        #expect(mixedMany == [88, 95, 120, 120, 120, 120])

        // Nil / invalid availableWidth falls back to 260pt clamp; invalid natural widths fall back to 88pt minimum
        let unmeasured = HCMarkdownTablePolicy.columnWidths(
            naturalWidths: [88, 950],
            availableWidth: nil
        )
        #expect(unmeasured == [88, 260])

        let invalidAvailable = HCMarkdownTablePolicy.columnWidths(
            naturalWidths: [.nan, -5, 400],
            availableWidth: .nan
        )
        #expect(invalidAvailable == [88, 88, 260])
        #expect(HCMarkdownTablePolicy.columnWidths(naturalWidths: [], availableWidth: 760).isEmpty)
    }
}
