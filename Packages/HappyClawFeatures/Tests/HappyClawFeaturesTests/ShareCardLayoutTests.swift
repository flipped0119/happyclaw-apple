import CoreGraphics
import Testing
@testable import HappyClawFeatures

struct ShareCardLayoutTests {
    typealias Layout = HCShareCardLayout

    // MARK: Card width

    @Test func plainReplyUsesTheDefaultWidths() {
        #expect(Layout.cardWidth(style: .wide, naturalContentWidth: 0) == 720)
        #expect(Layout.cardWidth(style: .wide, naturalContentWidth: 300) == 720)
        #expect(Layout.cardWidth(style: .phone, naturalContentWidth: 0) == 390)
    }

    @Test func wideTableOrCodeWidensTheCard() {
        let chrome = Layout.chromeWidth(.wide)
        #expect(Layout.cardWidth(style: .wide, naturalContentWidth: 800) == (800 + chrome).rounded(.up))
        // Content that already fits keeps the default width.
        #expect(Layout.cardWidth(style: .wide, naturalContentWidth: 720 - chrome) == 720)
    }

    @Test func widthIsCappedAndThePhoneCardNeverWidens() {
        #expect(Layout.cardWidth(style: .wide, naturalContentWidth: 5_000) == 1_200)
        #expect(Layout.cardWidth(style: .phone, naturalContentWidth: 900) == 390)
    }

    @Test func unusableMeasurementsFallBackToTheBase() {
        #expect(Layout.cardWidth(style: .wide, naturalContentWidth: .infinity) == 720)
        #expect(Layout.cardWidth(style: .wide, naturalContentWidth: .nan) == 720)
        #expect(Layout.cardWidth(style: .wide, naturalContentWidth: -10) == 720)
    }

    @Test func contentWidthLeavesRoomForTheChrome() {
        #expect(Layout.contentWidth(style: .wide, cardWidth: 720) == 720 - Layout.chromeWidth(.wide))
        #expect(Layout.contentWidth(style: .phone, cardWidth: 10) == 1)
    }

    // MARK: Table columns

    @Test func columnsThatFitKeepTheirNaturalWidth() {
        #expect(Layout.columnWidths(natural: [100, 200], available: 600) == [100, 200])
        #expect(Layout.columnWidths(natural: [], available: 600).isEmpty)
    }

    @Test func narrowColumnsKeepTheirWidthWhileWideOnesShare() {
        let widths = Layout.columnWidths(natural: [80, 900, 300], available: 600)
        #expect(widths[0] == 80)
        #expect(widths.reduce(0, +) <= 600)
        // The rest split in proportion to their natural width.
        #expect(abs(widths[1] / widths[2] - 3) < 0.05)
    }

    @Test func squeezedColumnsKeepTheMinimum() {
        let widths = Layout.columnWidths(natural: [2_000, 30_000, 40_000], available: 500)
        #expect(widths.allSatisfy { $0 >= Layout.minimumColumnWidth })
        #expect(widths.reduce(0, +) <= 500)
    }

    @Test func tooManyColumnsShareEqually() {
        let widths = Layout.columnWidths(natural: Array(repeating: 400, count: 10), available: 300)
        #expect(widths.allSatisfy { abs($0 - 30) < 0.6 })
        #expect(widths.reduce(0, +) <= 300)
    }

    @Test func degenerateColumnInputsStayFinite() {
        let widths = Layout.columnWidths(natural: [.infinity, .nan, 0], available: 200)
        #expect(widths.count == 3)
        #expect(widths.allSatisfy { $0.isFinite && $0 > 0 })
        #expect(Layout.columnWidths(natural: [500, 500], available: .infinity) == [500, 500])
    }

    @Test func tableCellsPlusRulesFitTheAvailableWidth() {
        // A table is its cells plus one 1 pt rule between each two columns; the outer border is
        // stroked inside. Each case: cells that fit, squeezed, and far too many columns.
        let cases: [([CGFloat], CGFloat)] = [
            ([100, 200, 150], 600), ([300, 400, 500, 260], 600), ([80, 900, 300], 354),
            (Array(repeating: 200, count: 9), 354), (Array(repeating: 50, count: 7), 900),
        ]
        for (natural, available) in cases {
            let widths = Layout.tableColumnWidths(natural: natural, available: available)
            #expect(widths.count == natural.count)
            #expect(widths.reduce(0, +) + Layout.tableRuleWidth(columns: widths.count) <= available,
                    "\(natural) in \(available)")
        }
        // A table that fits keeps its natural cells; its width counts each rule once.
        #expect(Layout.tableColumnWidths(natural: [100, 200, 150], available: 600) == [100, 200, 150])
        #expect(Layout.naturalTableWidth([100, 200, 150]) == 452)
        #expect(Layout.naturalTableWidth([]) == 0)
        #expect(Layout.tableRuleWidth(columns: 1) == 0)
        // Exactly as wide as the room: nothing is squeezed.
        #expect(Layout.tableColumnWidths(natural: [100, 100], available: 201) == [100, 100])
        #expect(Layout.tableColumnWidths(natural: [100, 100], available: 200).reduce(0, +) <= 199)
    }

    // MARK: Truncation

    /// Blocks of the given heights, 10 pt apart; records every range measured.
    private func truncate(_ heights: [CGFloat], max: CGFloat, group: Int = 16) -> (kept: Int, clipped: Bool, calls: [Range<Int>]) {
        var calls: [Range<Int>] = []
        let result = Layout.truncation(count: heights.count, maxHeight: max, group: group, spacing: { _ in 10 }) { range in
            calls.append(range)
            return heights[range].reduce(0, +) + CGFloat(range.count - 1) * 10
        }
        return (result.kept, result.clipped, calls)
    }

    @Test func shortReplyIsKeptWholeInOneMeasurement() {
        let result = truncate([100, 200, 50], max: 1_000)
        #expect(result.kept == 3 && !result.clipped)
        #expect(result.calls == [0..<3])
        #expect(truncate([], max: 1_000).kept == 0)
        // Exactly at the limit still fits.
        #expect(truncate([495, 495], max: 1_000).clipped == false)
    }

    @Test func blocksPastTheCutAreDroppedAndTheCrossingOneKept() {
        // 0...100, 110...310, 320...620 crosses 500: kept and drawn clipped; the rest dropped.
        let result = truncate([100, 200, 300, 400, 500], max: 500)
        #expect(result.kept == 3 && result.clipped)
        // A block that would start at or past the cut is not kept at all.
        let atCut = truncate([495, 100], max: 500)
        #expect(atCut.kept == 1 && atCut.clipped)
        // One block taller than the whole body is kept, clipped.
        let single = truncate([5_000, 10], max: 500)
        #expect(single.kept == 1 && single.clipped)
    }

    @Test func longReplyIsMeasuredInGroupsAndStopsAtTheCut() {
        let heights = Array(repeating: CGFloat(90), count: 10_000)
        let result = truncate(heights, max: 4_050, group: 16)
        // 100 pt per block (90 + 10 gap): block 40 (4000...4090) is the one crossing 4050.
        #expect(result.kept == 41 && result.clipped)
        // Two whole groups, the crossing group, then one block at a time up to the cut; nothing
        // after it is ever measured.
        #expect(result.calls.count < 40)
        #expect(result.calls.allSatisfy { $0.upperBound <= 48 })
    }

    @Test func contentLimitCountsUTF8Bytes() {
        let ascii = String(repeating: "a", count: Layout.maxContentBytes)
        #expect(Layout.fitsCard(ascii))
        #expect(!Layout.fitsCard(ascii + "a"))
        // A CJK character is three bytes: a third as many characters already exceed the limit.
        #expect(!Layout.fitsCard(String(repeating: "长", count: Layout.maxContentBytes / 3 + 1)))
    }

    // MARK: Scale

    @Test func smallCardKeepsThePreferredScale() {
        #expect(Layout.exportScale(width: 720, height: 2_000, preferred: 2) == 2)
        #expect(Layout.preferredScale(.wide) == 2)
        #expect(Layout.preferredScale(.phone) == 3)
    }

    @Test func hugeCardScalesDownWithinTheBudgetButNotBelowOne() {
        let scale = Layout.exportScale(width: 1_200, height: 40_000, preferred: 2)
        #expect(scale < 2 && scale >= 1)
        #expect(1_200 * 40_000 * scale * scale <= Layout.maxImagePixels + 1)
        #expect(Layout.exportScale(width: 4_000, height: 400_000, preferred: 2) == 1)
        #expect(Layout.exportScale(width: 0, height: 0, preferred: 3) == 3)
    }

    @Test func exactBudgetBoundaryKeepsThePreferredScale() {
        let budget: CGFloat = 9_000_000
        // 1_000 x 2_250 points at 2x is exactly 9 M pixels; one more row of points tips it over.
        #expect(Layout.exportScale(width: 1_000, height: 2_250, preferred: 2, maxPixels: budget) == 2)
        #expect(Layout.exportScale(width: 1_000, height: 2_251, preferred: 2, maxPixels: budget) < 2)
        #expect(Layout.exportScale(width: 390, height: 900, preferred: 1) == 1)
    }

    // MARK: Bands

    @Test func bandsCoverEveryRowOnceWithinTheBudget() {
        let bands = Layout.bands(pixelWidth: 1_440, pixelHeight: 30_001, budget: 6_000_000)
        let rowsPerBand = 6_000_000 / 1_440
        #expect(bands.count == Int((30_001.0 / Double(rowsPerBand)).rounded(.up)))
        #expect(bands.first?.top == 0)
        #expect(bands.reduce(0) { $0 + $1.rows } == 30_001)
        for (previous, next) in zip(bands, bands.dropFirst()) { #expect(next.top == previous.top + previous.rows) }
        #expect(bands.allSatisfy { $0.rows * 1_440 <= 6_000_000 })
    }

    @Test func shortCardIsOneBandAndWideRowsStillProgress() {
        #expect(Layout.bands(pixelWidth: 1_440, pixelHeight: 900) == [.init(top: 0, rows: 900)])
        // A row wider than the budget still makes one-row bands.
        #expect(Layout.bands(pixelWidth: 10, pixelHeight: 3, budget: 5).count == 3)
        #expect(Layout.bands(pixelWidth: 0, pixelHeight: 10).isEmpty)
        #expect(Layout.bands(pixelWidth: 10, pixelHeight: 0).isEmpty)
    }

    @Test func planRoundsToWholePixels() {
        let plan = Layout.plan(size: CGSize(width: 720, height: 1_000.4), style: .wide)
        #expect(plan.scale == 2)
        #expect(plan.pixelWidth == 1_440)
        #expect(plan.pixelHeight == 2_001)
        #expect(plan.bands.reduce(0) { $0 + $1.rows } == 2_001)
        // A fractional last row is drawn, not cut; an exact size gains no row from float noise.
        #expect(Layout.plan(size: CGSize(width: 720, height: 1_000.2), style: .wide).pixelHeight == 2_001)
        #expect(Layout.plan(size: CGSize(width: 720, height: 1_000), style: .wide).pixelHeight == 2_000)
        #expect(Layout.plan(size: CGSize(width: 1_000, height: 3_333.3), scale: 1.5).pixelHeight == 5_000)
        let phone = Layout.plan(size: CGSize(width: 390, height: 600), style: .phone)
        #expect(phone.scale == 3 && phone.pixelWidth == 1_170)
    }
}
