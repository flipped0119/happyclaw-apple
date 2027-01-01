import CoreGraphics
import Foundation
import HappyClawCore

/// Measured row heights of the table chat list, by row id and column width.
///
/// An entry measured at another width stays as a provisional height (close to right, so the
/// table does not jump) until the row is measured again at the current width. Rows never
/// measured get an estimate from their text length.
public struct ChatRowHeightCache: Equatable {
    public struct Entry: Equatable {
        public var height: CGFloat
        /// Width the height was measured at; `nil` once the row's payload changed.
        public var width: CGFloat?
    }

    /// Changes smaller than this are measurement noise, not a new height.
    public static let tolerance: CGFloat = 0.5
    public static let fallbackHeight: CGFloat = 96

    public private(set) var width: CGFloat = 0
    private var entries: [String: Entry] = [:]

    public var count: Int { entries.count }

    /// Adopts a new column width; returns whether it changed (every entry becomes provisional).
    @discardableResult
    public mutating func setWidth(_ newWidth: CGFloat) -> Bool {
        let rounded = Self.round(newWidth)
        guard abs(rounded - width) >= Self.tolerance else { return false }
        width = rounded
        return true
    }

    /// The last known height of `id`, exact or provisional.
    public func height(for id: String) -> CGFloat? { entries[id]?.height }

    /// Whether `id` was measured at the current width with its current payload.
    public func isExact(_ id: String) -> Bool {
        guard let entryWidth = entries[id]?.width else { return false }
        return abs(entryWidth - width) < Self.tolerance
    }

    /// Records a height measured at the current width; returns whether the stored height changed.
    @discardableResult
    public mutating func store(_ height: CGFloat, for id: String) -> Bool {
        guard height.isFinite, height >= 0 else { return false }
        let value = Self.round(height)
        let previous = entries[id]?.height
        entries[id] = Entry(height: value, width: width)
        guard let previous else { return true }
        return abs(previous - value) >= Self.tolerance
    }

    /// The row's content changed: keep its height as provisional until it is measured again.
    public mutating func invalidate(_ id: String) {
        entries[id]?.width = nil
    }

    /// Every row is provisional (the environment the rows render in changed).
    public mutating func invalidateAll() {
        for key in entries.keys { entries[key]?.width = nil }
    }

    public mutating func removeAll() { entries.removeAll() }

    /// Drops rows that left the table.
    public mutating func prune(keeping ids: Set<String>) {
        entries = entries.filter { ids.contains($0.key) }
    }

    /// Height the table lays `row` out at now.
    public func resolvedHeight(for row: ChatTableRow) -> CGFloat {
        if let fixed = row.fixedHeight { return fixed }
        if let known = entries[row.id]?.height { return known }
        return Self.estimate(for: row, width: width)
    }

    /// A height for a row never measured: lines of its text at the column width, plus chrome.
    /// Only the scroll bar and rows far from the viewport use it; rows near the viewport are
    /// measured before they are shown.
    public static func estimate(for row: ChatTableRow, width: CGFloat) -> CGFloat {
        switch row.kind {
        case .topSpacer: return ChatTableRow.topPadding
        case .bottomSpacer: return ChatTableRow.bottomAnchorHeight
        case .loadOlder, .connectionWarning: return 30 + ChatTableRow.rowSpacing
        case .error: return 56 + ChatTableRow.rowSpacing
        case .liveTurn: return fallbackHeight
        case let .message(message, _):
            let textWidth = max(120, min(width, 760) - 48)
            let charactersPerLine = max(12, textWidth / 8)
            var lines: CGFloat = 0
            let isReport = message.isWorkItemInputReport
            let text = isReport
                ? HCWorkItemReportCardPolicy.parse(message.content).foldedPreview
                : message.content
            let paragraphs = text.split(omittingEmptySubsequences: false, whereSeparator: {
                $0 == "\n" || (isReport && ($0 == "\r" || $0 == "\r\n"))
            })
            for paragraph in paragraphs {
                lines += max(1, (CGFloat(paragraph.count) / charactersPerLine).rounded(.up))
            }
            let chrome: CGFloat = isReport ? 56 : (message.isFromMe ? 40 : 28)
            return round(chrome + min(lines, 400) * 21 + ChatTableRow.rowSpacing)
        case let .messagePart(_, _, part, _, spacingBelow):
            let textWidth = max(120, min(width, 760) - 48)
            let charactersPerLine = max(12, textWidth / 8)
            var lines: CGFloat = 0
            for paragraph in part.text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" }) {
                lines += max(1, (CGFloat(paragraph.count) / charactersPerLine).rounded(.up))
            }
            let chrome: CGFloat = (part.isFirst ? 28 : 0) + (part.isLast ? 24 : 0) + (part.part.code != nil ? 20 : 0)
            return round(chrome + min(lines, 120) * 21 + spacingBelow)
        }
    }

    /// Heights snap to half points so the table never lays rows out on fractional device pixels.
    public static func round(_ value: CGFloat) -> CGFloat {
        (value * 2).rounded(.up) / 2
    }
}
