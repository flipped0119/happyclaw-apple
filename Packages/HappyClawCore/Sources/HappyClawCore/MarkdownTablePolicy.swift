import CoreGraphics
import Foundation

/// Pure layout and fallback guards for native Markdown tables so empty or malformed tables
/// never clamp a container to a 0–1 pt hairline and transient zero widths never poison caches.
public enum HCMarkdownTablePolicy {
    /// Positive-width guard for `.onGeometryChange` callbacks: rejects `0`, negative, `NaN`, and `infinity`.
    public static func sanitizedWidth(_ width: CGFloat) -> CGFloat? {
        guard width.isFinite, width > 0 else { return nil }
        return width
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
