import CoreGraphics
import Foundation

/// Pure recovery and protection policies for chat scrolling:
/// 1. Preserves scroll offset protection during short streaming glances (`< 100pt`).
/// 2. Plans list rebuild restoration and waits until rebuilt layout height can reach the saved gap
///    instead of clamping back to the bottom.
/// 3. Tracks bounded upward paging quota that resets on fresh user drags or when the oldest row
///    leaves the viewport, and boosts step size past consecutive folded background task rows.
/// 4. Enforces strictly monotonic chat day dividers so stale timestamp updates never insert an
///    earlier date header after newer messages.
public enum HCChatScrollRecoveryPolicy {
    /// Maximum distance from the bottom (pt) where a short user glance during streaming still keeps
    /// offset-adjustment protection active so newly streamed rows never yank the viewport.
    public static let streamingGlanceThreshold: CGFloat = 100
    /// Distance within which a rebuild restores straight to the newest edge.
    public static let rebuildSnapTolerance: CGFloat = 5
    /// Minimum scrollable gap range eligible for direct offset restoration before switching to row anchoring.
    public static let directOffsetRestoreFloor: CGFloat = 400

    /// Whether a content-size transaction should keep UIKit/layout offset compensation disabled so a
    /// reader resting at the bottom or taking a short glance (`< 100pt`) during streaming does not jump.
    public static func preservesOffsetDuringStreamingGlance(
        isFollowing: Bool,
        distanceFromBottom: CGFloat,
        isUserPositioned: Bool,
        isHolding: Bool = false,
        isJumping: Bool = false
    ) -> Bool {
        guard isFollowing, !isHolding, !isJumping else { return false }
        let atNewestEdge = distanceFromBottom <= rebuildSnapTolerance
        let withinGlance = distanceFromBottom < streamingGlanceThreshold
        return atNewestEdge || (withinGlance && isUserPositioned)
    }

    /// True ONLY when the reader intentionally paused slightly above the newest edge
    /// (`rebuildSnapTolerance < distanceFromBottom < streamingGlanceThreshold`), NOT when resting
    /// flush at the newest edge. Used to suppress same-frame bottom pinning during an intentional
    /// streaming glance while preserving normal bottom following at the bottom edge.
    public static func isHoldingStreamingGlance(
        isFollowing: Bool,
        distanceFromBottom: CGFloat,
        isUserPositioned: Bool,
        isHolding: Bool = false,
        isJumping: Bool = false
    ) -> Bool {
        guard isFollowing, isUserPositioned, !isHolding, !isJumping else { return false }
        return distanceFromBottom > rebuildSnapTolerance && distanceFromBottom < streamingGlanceThreshold
    }

    public enum RebuildRestorePlan: Equatable, Sendable {
        case snapToNewest
        case directOffset(gap: CGFloat, fallbackAnchorID: String?)
        case anchorRow(String)
    }

    /// Decides how to restore a reader's scroll position after rebuilding the scroll surface.
    /// Never snaps a scrolled-up reader back to bottom just because `wasFollowing` remained true.
    public static func planRebuildRestore(
        savedGap: CGFloat,
        wasFollowing: Bool,
        viewportHeight: CGFloat,
        anchorID: String?
    ) -> RebuildRestorePlan {
        if savedGap <= rebuildSnapTolerance {
            return .snapToNewest
        }
        if savedGap <= max(viewportHeight, directOffsetRestoreFloor) {
            return .directOffset(gap: savedGap, fallbackAnchorID: anchorID)
        }
        if let anchorID {
            return .anchorRow(anchorID)
        }
        return .directOffset(gap: savedGap, fallbackAnchorID: nil)
    }

    /// Returns the target `contentOffset.y` once the rebuilt scroll view has laid out enough content
    /// height to reach `savedGap` from `maxOffset` (the bottom edge). Returns `nil` while the list is
    /// still unmeasured so callers clear stale position and wait instead of clamping back to bottom.
    public static func directRestoreTarget(
        minOffset: CGFloat,
        maxOffset: CGFloat,
        savedGap: CGFloat
    ) -> CGFloat? {
        let reachable = maxOffset - minOffset
        guard reachable >= savedGap - 1 else { return nil }
        return max(minOffset, maxOffset - savedGap)
    }

    /// Last-resort direct restore target if layout retries exhaust without an anchor row:
    /// only restores when measurable content exceeds `rebuildSnapTolerance`, avoiding a clamp to bottom.
    public static func fallbackDirectRestoreTarget(
        minOffset: CGFloat,
        maxOffset: CGFloat,
        savedGap: CGFloat
    ) -> CGFloat? {
        let reachable = maxOffset - minOffset
        guard reachable > rebuildSnapTolerance else { return nil }
        return max(minOffset, maxOffset - savedGap)
    }
}

/// Bounded automatic older-history paging budget that prevents unattended infinite fetch loops
/// without permanently stalling upward pagination or getting stuck on folded background reports.
public struct HCChatOlderPagingBudget: Equatable, Sendable {
    public static let defaultLimit = 4
    public static let defaultPageStep = 40
    public static let foldedBackgroundPageStep = 100

    public private(set) var used: Int
    public private(set) var inFlight: Bool
    public let limit: Int

    public init(limit: Int = HCChatOlderPagingBudget.defaultLimit, used: Int = 0, inFlight: Bool = false) {
        self.limit = max(1, limit)
        self.used = max(0, used)
        self.inFlight = inFlight
    }

    public static func autoFillAllowed(
        used: Int,
        hasMore: Bool,
        isLoading: Bool,
        limit: Int = HCChatOlderPagingBudget.defaultLimit
    ) -> Bool {
        hasMore && !isLoading && used < limit
    }

    /// Claims one automatic page slot when eligible and no request from this budget is in flight.
    @discardableResult
    public mutating func begin(hasMore: Bool, isLoading: Bool) -> Bool {
        guard !inFlight, Self.autoFillAllowed(used: used, hasMore: hasMore, isLoading: isLoading, limit: limit) else {
            return false
        }
        inFlight = true
        used += 1
        return true
    }

    /// Releases the in-flight guard once the claimed page finishes or cancels.
    public mutating func finish() {
        inFlight = false
    }

    /// Resets the burst counter whenever the user starts a fresh drag gesture.
    public mutating func userDragged() {
        used = 0
    }

    /// Resets the burst counter once loaded older rows push the oldest-edge sentinel off screen.
    public mutating func oldestEdgeCleared() {
        used = 0
    }

    /// Resets all budget state on session switch.
    public mutating func reset() {
        used = 0
        inFlight = false
    }

    /// Whether a fresh user drag should immediately kick off older paging because the viewport is
    /// already sitting on the oldest loaded rows.
    public func shouldPrefetchOnDrag(
        hasMore: Bool,
        isLoading: Bool,
        oldestIds: [String],
        visibleIds: Set<String>
    ) -> Bool {
        guard hasMore, !isLoading, !inFlight else { return false }
        if oldestIds.isEmpty { return true }
        return oldestIds.contains { visibleIds.contains($0) }
    }

    /// Returns a larger page step when the oldest visible rows are consecutive folded background
    /// task/report entries so pagination clears collapsed runs without stalling.
    public static func pageStep(oldestIsFoldedBackground: Bool) -> Int {
        oldestIsFoldedBackground ? foldedBackgroundPageStep : defaultPageStep
    }
}

/// Strictly monotonic day-divider policy for chat timelines.
/// Ensures stale timestamp updates on older/re-synced messages never insert an earlier date header
/// below newer messages.
public enum HCChatDateDividerPolicy {
    public struct DayDivider: Equatable, Sendable {
        public let messageId: String
        public let dayStart: Date
        public let label: String

        public init(messageId: String, dayStart: Date, label: String) {
            self.messageId = messageId
            self.dayStart = dayStart
            self.label = label
        }
    }

    /// Computes strictly non-decreasing day dividers across `messages` in display order.
    /// Any message whose timestamp falls earlier than the running `highWaterDayStart` is clamped
    /// to `highWaterDayStart` and never produces a backwards date divider.
    public static func monotonicDayDividers(
        messages: [(id: String, date: Date)],
        calendar: Calendar = .current,
        now: Date = .now
    ) -> [DayDivider] {
        var result: [DayDivider] = []
        var highWaterDayStart: Date?

        for message in messages {
            let dayStart = calendar.startOfDay(for: message.date)
            if let highWater = highWaterDayStart {
                guard dayStart.timeIntervalSinceReferenceDate > highWater.timeIntervalSinceReferenceDate else { continue }
                highWaterDayStart = dayStart
            } else {
                highWaterDayStart = dayStart
            }
            result.append(
                DayDivider(
                    messageId: message.id,
                    dayStart: dayStart,
                    label: formatDayLabel(dayStart, now: now, calendar: calendar)
                )
            )
        }
        return result
    }

    /// Maps each message ID that opens a new monotonic day section to its formatted label.
    public static func dividerLabelByMessageId(
        messages: [(id: String, date: Date)],
        calendar: Calendar = .current,
        now: Date = .now
    ) -> [String: String] {
        let dividers = monotonicDayDividers(messages: messages, calendar: calendar, now: now)
        return Dictionary(dividers.map { ($0.messageId, $0.label) }, uniquingKeysWith: { _, latest in latest })
    }

    /// Formats a day start date into a concise localized Chinese chat divider label.
    public static func formatDayLabel(
        _ dayStart: Date,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> String {
        if calendar.isDate(dayStart, inSameDayAs: now) {
            return "今天"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(dayStart, inSameDayAs: yesterday) {
            return "昨天"
        }
        let nowYear = calendar.component(.year, from: now)
        let targetYear = calendar.component(.year, from: dayStart)
        let month = calendar.component(.month, from: dayStart)
        let day = calendar.component(.day, from: dayStart)
        if nowYear == targetYear {
            return "\(month)月\(day)日"
        }
        return "\(targetYear)年\(month)月\(day)日"
    }
}
