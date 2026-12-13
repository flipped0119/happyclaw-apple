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
        let phone = Layout.plan(size: CGSize(width: 390, height: 600), style: .phone)
        #expect(phone.scale == 3 && phone.pixelWidth == 1_170)
    }
}
