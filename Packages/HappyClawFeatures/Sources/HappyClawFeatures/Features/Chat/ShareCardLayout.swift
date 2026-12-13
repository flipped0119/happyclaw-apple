import CoreGraphics

/// Widths, export scale and render bands of the share card (pure, unit-tested).
///
/// Follows the Web client's `share-card-layout.ts`: a 720 pt desktop-style card by default,
/// widened up to 1200 pt when a table or code block needs the room, exported at 2x (3x for the
/// opt-in phone card). Unlike the Web card the reply is not cut at a fixed height: the image is
/// drawn and encoded a band of rows at a time, so its height only meets `maxBodyHeight`.
enum HCShareCardLayout {
    enum Style: String, CaseIterable, Identifiable, Sendable {
        /// Desktop-style card, the default.
        case wide
        /// As wide as a phone screen; never widens, tables and code wrap instead.
        case phone
        var id: String { rawValue }
        var title: String { self == .wide ? "宽版" : "手机" }
    }

    static let defaultWidth: CGFloat = 720
    static let phoneWidth: CGFloat = 390
    static let maxWidth: CGFloat = 1200

    /// Backdrop visible around the card, per side.
    static func outerMargin(_ style: Style) -> CGFloat { style == .wide ? 24 : 12 }
    /// Padding between the card's edge and its text, per side.
    static func contentPadding(_ style: Style) -> CGFloat { style == .wide ? 32 : 18 }
    /// Image width taken by everything but the reply's text column.
    static func chromeWidth(_ style: Style) -> CGFloat { 2 * (outerMargin(style) + contentPadding(style)) }

    static func baseWidth(_ style: Style) -> CGFloat { style == .wide ? defaultWidth : phoneWidth }
    static func widestCard(_ style: Style) -> CGFloat { style == .wide ? maxWidth : phoneWidth }

    /// Image width for a reply whose widest unwrapped table or code block is `naturalContentWidth`
    /// wide: the base width, grown to fit it, never past the style's widest card.
    static func cardWidth(style: Style, naturalContentWidth: CGFloat) -> CGFloat {
        let base = baseWidth(style)
        guard naturalContentWidth.isFinite, naturalContentWidth > 0 else { return base }
        let needed = (naturalContentWidth + chromeWidth(style)).rounded(.up)
        return min(max(base, needed), widestCard(style))
    }

    /// Width of the reply's text column in a card `cardWidth` wide.
    static func contentWidth(style: Style, cardWidth: CGFloat) -> CGFloat {
        max(1, cardWidth - chromeWidth(style))
    }

    // MARK: Tables

    /// Narrowest a column is squeezed to before its cells wrap at every character.
    static let minimumColumnWidth: CGFloat = 72

    /// Column widths for a table whose columns are `natural` wide unwrapped, in `available` width.
    ///
    /// Natural widths are kept when they fit. Otherwise a column narrower than its fair share of
    /// what is left keeps its width, and the rest split the remainder in proportion to their
    /// natural width, no narrower than `minimum`. When even `minimum` per column does not fit,
    /// the columns share `available` equally. The widths never add up to more than `available`
    /// unless there is less than one point per column.
    static func columnWidths(natural: [CGFloat], available: CGFloat, minimum: CGFloat = minimumColumnWidth) -> [CGFloat] {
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

    // MARK: Export

    /// Tallest reply body drawn; a longer one is cut with a fade (about 40 screens of text).
    static let maxBodyHeight: CGFloat = 40_000
    /// Most pixels one exported image holds; a card past it exports at a lower scale.
    static let maxImagePixels: CGFloat = 100_000_000
    /// Pixels drawn and encoded at a time (about 24 MB of bitmap).
    static let bandPixelBudget = 6_000_000

    static func preferredScale(_ style: Style) -> CGFloat { style == .wide ? 2 : 3 }

    /// Largest scale <= `preferred` whose image stays within `maxPixels`, never below 1.
    static func exportScale(width: CGFloat, height: CGFloat, preferred: CGFloat, maxPixels: CGFloat = maxImagePixels) -> CGFloat {
        let area = width * height
        guard area.isFinite, area > 0, preferred > 1 else { return max(1, preferred) }
        guard area * preferred * preferred > maxPixels else { return preferred }
        return max(1, min(preferred, (maxPixels / area).squareRoot()))
    }

    /// Rows of pixels drawn and encoded together.
    struct Band: Equatable, Sendable {
        let top: Int
        let rows: Int
    }

    /// Bands covering `pixelHeight` rows top to bottom, each at most `budget` pixels.
    static func bands(pixelWidth: Int, pixelHeight: Int, budget: Int = bandPixelBudget) -> [Band] {
        guard pixelWidth > 0, pixelHeight > 0 else { return [] }
        let rowsPerBand = max(1, budget / pixelWidth)
        return stride(from: 0, to: pixelHeight, by: rowsPerBand).map {
            Band(top: $0, rows: min(rowsPerBand, pixelHeight - $0))
        }
    }

    /// How one measured card is exported.
    struct Plan: Equatable, Sendable {
        let scale: CGFloat
        let pixelWidth: Int
        let pixelHeight: Int
        let bands: [Band]
    }

    static func plan(size: CGSize, style: Style, maxPixels: CGFloat = maxImagePixels, bandBudget: Int = bandPixelBudget) -> Plan {
        let scale = exportScale(width: size.width, height: size.height, preferred: preferredScale(style), maxPixels: maxPixels)
        return plan(size: size, scale: scale, bandBudget: bandBudget)
    }

    /// The plan for a card already measured at `scale`.
    static func plan(size: CGSize, scale: CGFloat, bandBudget: Int = bandPixelBudget) -> Plan {
        let width = max(1, Int((size.width * scale).rounded()))
        let height = max(1, Int((size.height * scale).rounded()))
        return Plan(scale: scale, pixelWidth: width, pixelHeight: height,
                    bands: bands(pixelWidth: width, pixelHeight: height, budget: bandBudget))
    }
}
