import CoreGraphics
import Foundation

/// Pure layout and fallback guards for native Markdown tables so empty or malformed tables
/// never clamp a container to a 0–1 pt hairline and transient zero widths never poison caches.
public enum HCMarkdownTablePolicy {
    public static let defaultMinimumColumnWidth: CGFloat = 88
    public static let defaultNarrowestCap: CGFloat = 120
    public static let defaultFallbackMaximumColumnWidth: CGFloat = 260

    /// Positive-width guard for `.onGeometryChange` callbacks: rejects `0`, negative, `NaN`, and `infinity`.
    public static func sanitizedWidth(_ width: CGFloat) -> CGFloat? {
        guard width.isFinite, width > 0 else { return nil }
        return width
    }

    /// Quantizes container width down to `step`-point increments (default 8 pt) while rejecting
    /// `0`, negative, `NaN`, and `infinity`. Quantizing down avoids drag/split-view resize jitter
    /// and never rounds above the real container width.
    public static func quantizedAvailableWidth(_ width: CGFloat, step: CGFloat = 8) -> CGFloat? {
        guard let valid = sanitizedWidth(width) else { return nil }
        guard step.isFinite, step > 1 else { return floor(valid) > 0 ? floor(valid) : valid }
        let quantized = floor(valid / step) * step
        if quantized > 0 { return quantized }
        let floored = floor(valid)
        return floored > 0 ? floored : valid
    }

    /// Alma `PlainTable.cap` water-level column width allocation.
    ///
    /// - When all natural widths fit inside `availableWidth`, every column keeps its natural width
    ///   (short tables are never stretched apart).
    /// - When the natural sum exceeds `availableWidth`, a single uniform water-level cap is computed
    ///   so short columns keep their natural widths while wide columns share all remaining horizontal
    ///   space up to `availableWidth`, floored at `narrowestCap` so very wide multi-column tables
    ///   scroll horizontally instead of crushing columns into illegible slivers.
    /// - When `availableWidth` is `nil` or non-positive/non-finite (e.g. before initial layout),
    ///   columns clamp to `fallbackMaximumWidth`.
    public static func columnWidths(
        naturalWidths: [CGFloat],
        availableWidth: CGFloat?,
        minimumColumnWidth: CGFloat = defaultMinimumColumnWidth,
        narrowestCap: CGFloat = defaultNarrowestCap,
        fallbackMaximumWidth: CGFloat = defaultFallbackMaximumColumnWidth
    ) -> [CGFloat] {
        guard !naturalWidths.isEmpty else { return [] }
        let safeMin = (minimumColumnWidth.isFinite && minimumColumnWidth > 0)
            ? minimumColumnWidth
            : defaultMinimumColumnWidth
        let safeFallbackMax = max(
            safeMin,
            (fallbackMaximumWidth.isFinite && fallbackMaximumWidth > 0)
                ? fallbackMaximumWidth
                : defaultFallbackMaximumColumnWidth
        )
        let normalized = naturalWidths.map { raw -> CGFloat in
            guard raw.isFinite, raw > 0 else { return safeMin }
            return max(safeMin, ceil(raw))
        }

        guard let validAvailable = availableWidth.flatMap(sanitizedWidth) else {
            return normalized.map { min($0, safeFallbackMax) }
        }

        let budget = floor(validAvailable)
        let total = normalized.reduce(0, +)
        if total <= budget {
            return normalized
        }

        let safeNarrowest = max(
            safeMin,
            (narrowestCap.isFinite && narrowestCap > 0) ? narrowestCap : defaultNarrowestCap
        )
        let sorted = normalized.sorted()
        var remaining = budget
        var remainingCount = sorted.count
        var waterLevel = safeNarrowest

        for width in sorted {
            let share = remaining / CGFloat(remainingCount)
            if width <= share {
                remaining -= width
                remainingCount -= 1
            } else {
                waterLevel = max(safeNarrowest, floor(share))
                break
            }
        }

        return normalized.map { min($0, waterLevel) }
    }

    /// Total column count across `headers` and `rows`.
    public static func columnCount(headers: [String], rows: [[String]]) -> Int {
        max(headers.count, rows.map(\.count).max() ?? 0)
    }

    /// Whether a parsed table has at least one column that can be rendered as a grid.
    public static func hasRenderableColumns(headers: [String], rows: [[String]]) -> Bool {
        columnCount(headers: headers, rows: rows) > 0
    }

    /// Plain readable fallback text when a table block has zero renderable columns or missing headers.
    public static func fallbackText(headers: [String], rows: [[String]]) -> String {
        var lines: [String] = []
        let headerLine = headers.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " | ")
        if !headerLine.isEmpty { lines.append(headerLine) }
        for row in rows {
            let rowLine = row.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " | ")
            if !rowLine.isEmpty { lines.append(rowLine) }
        }
        return lines.joined(separator: "\n")
    }

    /// Resolves a safe rendered size for a native table view given `columnWidths`, `rowHeights`,
    /// and a SwiftUI `proposedWidth`, guaranteeing width never collapses to 0–1 pt on empty columns.
    public static func resolvedSize(
        columnWidths: [CGFloat],
        rowHeights: [CGFloat],
        proposedWidth: CGFloat?,
        minimumFallbackWidth: CGFloat = 88,
        minimumFallbackHeight: CGFloat = 24
    ) -> CGSize {
        let totalHeight = rowHeights.reduce(0, +)
        let safeHeight = totalHeight.isFinite && totalHeight > 0 ? totalHeight : minimumFallbackHeight
        guard !columnWidths.isEmpty else {
            let fallbackWidth = proposedWidth.flatMap(sanitizedWidth) ?? minimumFallbackWidth
            return CGSize(width: fallbackWidth, height: safeHeight)
        }
        let totalWidth = columnWidths.reduce(0, +)
        let safeWidth = totalWidth.isFinite && totalWidth > 0
            ? totalWidth
            : (proposedWidth.flatMap(sanitizedWidth) ?? minimumFallbackWidth)
        return CGSize(width: safeWidth, height: safeHeight)
    }
}
