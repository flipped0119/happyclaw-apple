import CoreGraphics
import Foundation

/// Cross-platform 1.5s resize stabilization window (modeled after Alma `ResizeAnchor`).
///
/// Window resizes, split-screen drags, and device rotations change the list's column width,
/// causing rows to re-measure across multiple layout passes and run-loop turns. Guarding only
/// a single frame leaves subsequent self-sizing passes free to emit transient off-bottom
/// `bucketChanged` events or drift away from the row the reader was looking at.
///
/// `HCResizeAnchor` captures the pre-resize anchor once when width first changes, keeps that
/// original anchor locked across consecutive live-resize frames and post-resize self-sizing for
/// `windowDuration` (default 1.5 s), suppresses transient bucket transitions while settling,
/// and cancels immediately if the user scrolls or jumps programmatically.
public struct HCResizeAnchor: Equatable, Sendable {
    public enum Target: Equatable, Sendable {
        case bottom(distance: CGFloat)
        case row(id: String, offsetFromTop: CGFloat)
    }

    /// Default stabilization window after a width change (1.5 seconds).
    public static let defaultWindowDuration: TimeInterval = 1.5
    /// Width deltas smaller than this are layout rounding noise, not a resize.
    public static let widthTolerance: CGFloat = 0.5

    public let windowDuration: TimeInterval
    public private(set) var lastWidth: CGFloat?
    public private(set) var lastHeight: CGFloat?
    public private(set) var lockedTarget: Target?
    public private(set) var windowDeadline: TimeInterval?

    public init(windowDuration: TimeInterval = Self.defaultWindowDuration) {
        self.windowDuration = (windowDuration.isFinite && windowDuration > 0)
            ? windowDuration
            : Self.defaultWindowDuration
    }

    /// Whether a resize stabilization window is active at monotonic timestamp `now`.
    public func isStabilizing(at now: TimeInterval) -> Bool {
        guard lockedTarget != nil,
              let deadline = windowDeadline,
              now.isFinite,
              deadline.isFinite else {
            return false
        }
        return now < deadline
    }

    /// Suppresses transient bottom-bucket and streaming-glance detach notifications while rows
    /// settle after a width change.
    public func shouldSuppressBucketReport(at now: TimeInterval) -> Bool {
        isStabilizing(at: now)
    }

    /// Records the latest observed column width.
    ///
    /// - Initial valid width sets `lastWidth` without opening a stabilization window.
    /// - Subsequent width changes (`>= widthTolerance`) lock the pre-resize anchor on entry
    ///   (preserving the original anchor across live-resize drags) and extend the deadline by
    ///   `windowDuration`.
    /// - Returns `true` when width changed and a stabilization window was opened or extended.
    @discardableResult
    public mutating func noteWidth(
        _ width: CGFloat,
        at now: TimeInterval,
        capture: () -> Target?
    ) -> Bool {
        guard width.isFinite, width > 0, now.isFinite else { return false }
        guard let previousWidth = lastWidth else {
            lastWidth = width
            return false
        }
        guard abs(width - previousWidth) >= Self.widthTolerance else {
            _ = expireIfNeeded(at: now)
            return false
        }
        lastWidth = width
        let alreadyActive = isStabilizing(at: now)
        if !alreadyActive {
            lockedTarget = capture()
        }
        guard lockedTarget != nil else {
            windowDeadline = nil
            return false
        }
        let nextDeadline = now + windowDuration
        if let existing = windowDeadline, existing.isFinite {
            windowDeadline = max(existing, nextDeadline)
        } else {
            windowDeadline = nextDeadline
        }
        return true
    }

    /// Extends an active stabilization window (for example when live window resizing finishes
    /// and asynchronous post-resize row measurement begins).
    @discardableResult
    public mutating func extendWindow(at now: TimeInterval) -> Bool {
        guard lockedTarget != nil, now.isFinite else { return false }
        let nextDeadline = now + windowDuration
        if let existing = windowDeadline, existing.isFinite {
            windowDeadline = max(existing, nextDeadline)
        } else {
            windowDeadline = nextDeadline
        }
        return true
    }

    /// Returns the locked anchor while stabilizing unless the anchored row was removed.
    public func activeTarget(at now: TimeInterval, removedIds: Set<String> = []) -> Target? {
        guard isStabilizing(at: now), let target = lockedTarget else { return nil }
        if case let .row(id, _) = target, removedIds.contains(id) {
            return nil
        }
        return target
    }

    /// Clears the stabilization window if `now` has reached `windowDeadline`.
    /// Returns `true` if a previously active window just expired.
    @discardableResult
    public mutating func expireIfNeeded(at now: TimeInterval) -> Bool {
        guard lockedTarget != nil else { return false }
        guard let deadline = windowDeadline, now.isFinite, deadline.isFinite else {
            cancel()
            return true
        }
        guard now >= deadline else { return false }
        cancel()
        return true
    }

    /// Unconditionally expires an active window (used when a clock-scheduled expiry task fires).
    @discardableResult
    public mutating func expireNow() -> Bool {
        guard lockedTarget != nil else { return false }
        cancel()
        return true
    }

    /// Cancels the active stabilization window (user scroll, programmatic jump, session switch)
    /// while retaining `lastWidth`.
    public mutating func cancel() {
        lockedTarget = nil
        windowDeadline = nil
    }

    /// Records the latest observed viewport size (width and/or height).
    ///
    /// - Initial valid size seeds `lastWidth`/`lastHeight` without opening a stabilization window.
    /// - Subsequent width or height changes (`>= widthTolerance`) lock the pre-resize anchor once
    ///   on entry and extend the stabilization deadline by `windowDuration`.
    /// - Returns `true` when size changed and a stabilization window was opened or extended.
    @discardableResult
    public mutating func noteSize(
        _ size: CGSize,
        at now: TimeInterval,
        capture: () -> Target?
    ) -> Bool {
        guard size.width.isFinite, size.width > 0,
              size.height.isFinite, size.height > 0,
              now.isFinite else {
            return false
        }
        guard let previousWidth = lastWidth, let previousHeight = lastHeight else {
            lastWidth = size.width
            lastHeight = size.height
            return false
        }
        let widthChanged = abs(size.width - previousWidth) >= Self.widthTolerance
        let heightChanged = abs(size.height - previousHeight) >= Self.widthTolerance
        guard widthChanged || heightChanged else {
            _ = expireIfNeeded(at: now)
            return false
        }
        lastWidth = size.width
        lastHeight = size.height
        let alreadyActive = isStabilizing(at: now)
        if !alreadyActive {
            lockedTarget = capture()
        }
        guard lockedTarget != nil else {
            windowDeadline = nil
            return false
        }
        let nextDeadline = now + windowDuration
        if let existing = windowDeadline, existing.isFinite {
            windowDeadline = max(existing, nextDeadline)
        } else {
            windowDeadline = nextDeadline
        }
        return true
    }

    /// Full reset including `lastWidth` and `lastHeight`.
    public mutating func reset() {
        lockedTarget = nil
        windowDeadline = nil
        lastWidth = nil
        lastHeight = nil
    }
}
