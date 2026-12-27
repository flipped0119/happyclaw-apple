import CoreGraphics

/// Widths, export scale and render bands of the share card (pure, unit-tested).
///
/// Follows the Web client's `share-card-layout.ts`: a 720 pt desktop-style card by default,
/// widened up to 1200 pt when a table or code block needs the room, exported at 2x (3x for the
/// opt-in phone card). Unlike the Web card the reply is not cut at a fixed height: the image is
/// drawn and encoded a band of rows at a time, so its height only meets `maxBodyHeight`.
public enum HCShareCardLayout {
    public enum Style: String, CaseIterable, Identifiable, Sendable {
        /// Desktop-style card, the default.
        case wide
        /// As wide as a phone screen; never widens, tables and code wrap instead.
        case phone
        public var id: String { rawValue }
        public var title: String { self == .wide ? "宽版" : "手机" }
    }

    public static let defaultWidth: CGFloat = 720
    public static let phoneWidth: CGFloat = 390
    public static let maxWidth: CGFloat = 1200

    /// Backdrop visible around the card, per side.
    public static func outerMargin(_ style: Style) -> CGFloat { style == .wide ? 24 : 12 }
    /// Padding between the card's edge and its text, per side.
    public static func contentPadding(_ style: Style) -> CGFloat { style == .wide ? 32 : 18 }
    /// Image width taken by everything but the reply's text column.
    public static func chromeWidth(_ style: Style) -> CGFloat { 2 * (outerMargin(style) + contentPadding(style)) }

    public static func baseWidth(_ style: Style) -> CGFloat { style == .wide ? defaultWidth : phoneWidth }
    public static func widestCard(_ style: Style) -> CGFloat { style == .wide ? maxWidth : phoneWidth }

    /// Image width for a reply whose widest unwrapped table or code block is `naturalContentWidth`
    /// wide: the base width, grown to fit it, never past the style's widest card.
    public static func cardWidth(style: Style, naturalContentWidth: CGFloat) -> CGFloat {
        let base = baseWidth(style)
        guard naturalContentWidth.isFinite, naturalContentWidth > 0 else { return base }
        let needed = (naturalContentWidth + chromeWidth(style)).rounded(.up)
        return min(max(base, needed), widestCard(style))
    }

    /// Width of the reply's text column in a card `cardWidth` wide.
    public static func contentWidth(style: Style, cardWidth: CGFloat) -> CGFloat {
        max(1, cardWidth - chromeWidth(style))
    }

    // MARK: Tables

    /// Narrowest a column is squeezed to before its cells wrap at every character.
    public static let minimumColumnWidth: CGFloat = 72

    /// Column widths for a table whose columns are `natural` wide unwrapped, in `available` width.
    ///
    /// Natural widths are kept when they fit. Otherwise a column narrower than its fair share of
    /// what is left keeps its width, and the rest split the remainder in proportion to their
    /// natural width, no narrower than `minimum`. When even `minimum` per column does not fit,
    /// the columns share `available` equally. The widths never add up to more than `available`
    /// unless there is less than one point per column.
    public static func columnWidths(natural: [CGFloat], available: CGFloat, minimum: CGFloat = minimumColumnWidth) -> [CGFloat] {
        guard !natural.isEmpty else { return [] }
        let widths = natural.map { $0.isFinite ? max(1, $0) : minimum }
        let space = available.isFinite ? max(CGFloat(natural.count), available) : widths.reduce(0, +)
        guard widths.reduce(0, +) > space else { return widths }
        let floor = min(minimum, space / CGFloat(widths.count))
        var result = Array(repeating: CGFloat(0), count: widths.count)
        var fixed = Set<Int>()
        // Columns that fit in their fair share keep their natural width; repeat as the share grows.
        while true {
            let open = widths.indices.filter { !fixed.contains($0) }
            guard !open.isEmpty else { break }
            let remaining = space - fixed.reduce(0) { $0 + result[$1] }
            let share = remaining / CGFloat(open.count)
            let fitting = open.filter { widths[$0] <= share }
            if fitting.isEmpty {
                let total = open.reduce(0) { $0 + widths[$1] }
                for i in open { result[i] = widths[i] / total * remaining }
                // Lift columns under the floor, taking the difference from the wider ones.
                let short = open.filter { result[$0] < floor }
                if !short.isEmpty {
                    let deficit = short.reduce(0) { $0 + floor - result[$1] }
                    let wide = open.filter { result[$0] >= floor }
                    let spare = wide.reduce(0) { $0 + result[$1] - floor }
                    for i in short { result[i] = floor }
                    if spare > 0 {
                        for i in wide { result[i] -= (result[i] - floor) / spare * deficit }
                    } else {
                        for i in open { result[i] = remaining / CGFloat(open.count) }
                    }
                }
                break
            }
            for i in fitting { result[i] = widths[i]; fixed.insert(i) }
        }
        return result.map { ($0 * 2).rounded(.down) / 2 }
    }

    /// Width of the 1 pt rules drawn between `columns` columns. The outer border is stroked inside
    /// the cells and takes no width.
    public static func tableRuleWidth(columns: Int) -> CGFloat { CGFloat(max(0, columns - 1)) }

    /// Unwrapped width of a table whose cells are `natural` wide, rules included.
    public static func naturalTableWidth(_ natural: [CGFloat]) -> CGFloat {
        natural.reduce(0) { $0 + ($1.isFinite ? max(0, $1) : 0) } + tableRuleWidth(columns: natural.count)
    }

    /// Cell widths of a table drawn in `available` width: the cells plus the rules between them
    /// fit (see `columnWidths` for how they are shared).
    public static func tableColumnWidths(natural: [CGFloat], available: CGFloat) -> [CGFloat] {
        columnWidths(natural: natural, available: available - tableRuleWidth(columns: natural.count))
    }

    // MARK: Truncation

    /// Replies past this many UTF-8 bytes are not drawn at all: the sheet offers the Markdown
    /// export instead. Far more than `maxBodyHeight` holds, so it only bounds the parse and the
    /// one block that crosses the cut.
    public static let maxContentBytes = 256 * 1024

    public static func fitsCard(_ content: String) -> Bool { content.utf8.count <= maxContentBytes }

    /// Blocks laid out together per measurement before falling back to one at a time.
    public static let truncationGroup = 16

    /// Where the body is cut.
    public struct Truncation: Equatable {
        /// Leading blocks drawn.
        public let kept: Int
        /// Blocks were dropped or the last one crosses the limit.
        public let clipped: Bool
        /// Top of the last kept block when it crosses the limit (it is drawn clipped).
        public let crossingTop: CGFloat?
    }

    /// How many leading blocks the card draws so its body is at most `maxHeight` tall.
    ///
    /// Blocks are kept through the first one that crosses `maxHeight` (it is drawn clipped, so
    /// the text reaches the fade); everything after it is dropped and never laid out.
    /// `measure(range)` is the height of those blocks laid out together, `spacing(index)` the gap
    /// above a block after the first. Blocks are measured `group` at a time and one at a time only
    /// inside the group that crosses, so a short reply is one measurement.
    public static func truncation(count: Int, maxHeight: CGFloat, group: Int = truncationGroup,
                           spacing: (Int) -> CGFloat, measure: (Range<Int>) -> CGFloat) -> Truncation {
        let group = max(1, group)
        var bottom: CGFloat = 0
        var start = 0
        while start < count {
            let end = min(count, start + group)
            let gap = start == 0 ? 0 : spacing(start)
            let height = measure(start..<end)
            if bottom + gap + height <= maxHeight {
                bottom += gap + height
                start = end
                continue
            }
            for index in start..<end {
                let gap = index == 0 ? 0 : spacing(index)
                // Starts at or below the cut: nothing of it would show.
                if index > 0, bottom + gap >= maxHeight { return Truncation(kept: index, clipped: true, crossingTop: nil) }
                let top = bottom + gap
                bottom = top + measure(index..<index + 1)
                if bottom > maxHeight { return Truncation(kept: index + 1, clipped: true, crossingTop: top) }
            }
            start = end
        }
        return Truncation(kept: count, clipped: false, crossingTop: nil)
    }

    // MARK: Export

    /// Tallest reply body drawn; a longer one is cut with a fade (about 40 screens of text) and
    /// the blocks past the cut are dropped before anything else lays the card out.
    public static let maxBodyHeight: CGFloat = 40_000
    /// Most pixels one exported image holds; a card past it exports at a lower scale.
    public static let maxImagePixels: CGFloat = 100_000_000
    /// Pixels drawn and encoded at a time (about 24 MB of bitmap).
    public static let bandPixelBudget = 6_000_000

    public static func preferredScale(_ style: Style) -> CGFloat { style == .wide ? 2 : 3 }

    /// Largest scale <= `preferred` whose image stays within `maxPixels`, never below 1.
    public static func exportScale(width: CGFloat, height: CGFloat, preferred: CGFloat, maxPixels: CGFloat = maxImagePixels) -> CGFloat {
        let area = width * height
        guard area.isFinite, area > 0, preferred > 1 else { return max(1, preferred) }
        guard area * preferred * preferred > maxPixels else { return preferred }
        return max(1, min(preferred, (maxPixels / area).squareRoot()))
    }

    /// Rows of pixels drawn and encoded together.
    public struct Band: Equatable, Sendable {
        public let top: Int
        public let rows: Int
    }

    /// Bands covering `pixelHeight` rows top to bottom, each at most `budget` pixels.
    public static func bands(pixelWidth: Int, pixelHeight: Int, budget: Int = bandPixelBudget) -> [Band] {
        guard pixelWidth > 0, pixelHeight > 0 else { return [] }
        let rowsPerBand = max(1, budget / pixelWidth)
        return stride(from: 0, to: pixelHeight, by: rowsPerBand).map {
            Band(top: $0, rows: min(rowsPerBand, pixelHeight - $0))
        }
    }

    /// How one measured card is exported.
    public struct Plan: Equatable, Sendable {
        public let scale: CGFloat
        public let pixelWidth: Int
        public let pixelHeight: Int
        public let bands: [Band]
    }

    public static func plan(size: CGSize, style: Style, maxPixels: CGFloat = maxImagePixels, bandBudget: Int = bandPixelBudget) -> Plan {
        let scale = exportScale(width: size.width, height: size.height, preferred: preferredScale(style), maxPixels: maxPixels)
        return plan(size: size, scale: scale, bandBudget: bandBudget)
    }

    /// The plan for a card already measured at `scale`.
    public static func plan(size: CGSize, scale: CGFloat, bandBudget: Int = bandPixelBudget) -> Plan {
        let width = max(1, Int((size.width * scale).rounded()))
        // Up, so a fractional last row is drawn instead of cut; the tolerance keeps float noise
        // on an exact size from adding a row.
        let height = max(1, Int((size.height * scale - 0.01).rounded(.up)))
        return Plan(scale: scale, pixelWidth: width, pixelHeight: height,
                    bands: bands(pixelWidth: width, pixelHeight: height, budget: bandBudget))
    }
}
