import CoreGraphics
import HappyClawCore
import HappyClawKit

/// What `CollectionChatViewportAdapter` needs from the collection view: live geometry, the
/// frames of the message rows and a way to move. Kept free of UIKit so the adapter is tested
/// with a fake surface on every platform.
@MainActor
public protocol ChatCollectionSurface: AnyObject {
    var geometry: ChatCollectionGeometry { get }
    /// Content-space frames of the message rows that currently have a visible cell.
    var visibleMessageFrames: [(id: String, frame: CGRect)] { get }
    /// Content-space layout frame of a message row (measured or estimated), all its parts for a
    /// split reply; `nil` when the row is not in the list.
    func frame(ofMessage id: String) -> CGRect?
    /// Frame of part `part` of a split reply (0 is its head row), else of the whole message.
    func frame(ofMessage id: String, part: Int) -> CGRect?
    func setContentOffsetY(_ offsetY: CGFloat, animated: Bool)
    /// Runs any pending layout now, so freshly measured rows update `geometry`.
    func layoutNow()
    /// Drops every cell and lays the list out again from the data source.
    func reloadAll()
    /// While set, layout passes do not pin the bottom and snapshot applies do not compensate:
    /// the adapter is landing on a target and owns the offset.
    var suppressesLayoutCorrections: Bool { get set }
    /// Cancels any active resize stabilization anchor when a programmatic scroll takes ownership.
    func cancelResizeAnchor()
}

extension ChatCollectionSurface {
    public func frame(ofMessage id: String, part: Int) -> CGRect? { frame(ofMessage: id) }
    public func cancelResizeAnchor() {}
}

/// Drives the `UICollectionView` chat list for `ChatScrollController`.
///
/// Geometry is read live from the collection view, so nothing is tracked per scrolled frame.
/// Non-animated landings iterate: rows estimated before they were measured change height as the
/// target scrolls in, so the adapter re-aims until the target stops moving. A command issued
/// before the first layout waits for it (`surfaceDidLayout()`). `rebuildSurface()` reloads in
/// place; it never remounts.
@MainActor
public final class CollectionChatViewportAdapter: ChatListViewportAdapter {
    public enum Command: Equatable {
        case bottom(animated: Bool)
        case row(String, ChatScrollAnchor, animated: Bool)
        /// Part `part` (≥ 1) of a split reply: a search hit inside it.
        case part(String, Int, ChatScrollAnchor, animated: Bool)
        /// Direct distance-from-bottom restoration after a rebuild: waits until layout height
        /// reaches `savedGap` before applying offset instead of clamping back to the bottom.
        case directGap(savedGap: CGFloat, fallbackAnchorID: String?, remainingLayoutRetries: Int)
    }

    /// Re-aim passes for a non-animated landing across estimated rows.
    public static let maxLandingPasses = 4
    /// Layout passes to wait for rebuilt content height before falling back.
    public static let maxDirectRestoreRetries = 6

    public weak var surface: (any ChatCollectionSurface)?
    /// Live accessibility Reduce Motion preference supplied by the hosting `ChatFeatureView`:
    /// while it is on, every command lands without animation.
    public var reduceMotion: () -> Bool = { false }
    /// The latest command that arrived before the surface could scroll.
    public private(set) var pendingCommand: Command?
    /// Bounded retry driver for pending `.directGap` restoration when UIKit does not fire another
    /// layout pass on its own.
    private var directGapRetryTask: Task<Void, Never>?
    /// The part of a split reply holding the current search hit: centred jumps to that message
    /// land on the part instead of the whole reply. Cleared by the next jump anywhere else.
    public private(set) var focusedPart: (messageId: String, part: Int)?

    /// The next jumps to `messageId` aim at its part `part` (0: the whole message).
    public func focusPart(_ part: Int, ofMessage messageId: String) {
        focusedPart = part > 0 ? (messageId, part) : nil
    }

    public init() {}

    public func scrollToBottom(animated: Bool) {
        focusedPart = nil
        run(.bottom(animated: animated && !reduceMotion()))
    }

    public func scrollTo(_ messageId: String, anchor: ChatScrollAnchor, animated: Bool) {
        let animated = animated && !reduceMotion()
        // Search jumps center their target (`ChatScrollController.jump`); a reading-anchor restore
        // (.top) or the tail nudge (.bottom) on the same message still means the whole message.
        if let focus = focusedPart, focus.messageId == messageId, anchor == .center {
            run(.part(messageId, focus.part, anchor, animated: animated))
            return
        }
        focusedPart = nil
        run(.row(messageId, anchor, animated: animated))
    }

    /// Restores a pre-rebuild distance-from-bottom gap once layout height is ready.
    @discardableResult
    public func restoreSavedGap(_ savedGap: CGFloat, fallbackAnchorID: String?) -> Bool {
        focusedPart = nil
        run(.directGap(
            savedGap: savedGap,
            fallbackAnchorID: fallbackAnchorID,
            remainingLayoutRetries: Self.maxDirectRestoreRetries
        ))
        return true
    }

    /// Reloads in place after clearing stale pending commands so old layout positions never leak
    /// into the rebuilt surface; the controller lands again right away.
    @discardableResult
    public func rebuildSurface() -> Bool {
        cancelDirectGapRetry()
        pendingCommand = nil
        focusedPart = nil
        surface?.cancelResizeAnchor()
        surface?.reloadAll()
        return false
    }

    /// Called after every layout pass of the surface: runs a command that was waiting for it.
    public func surfaceDidLayout() {
        guard let command = pendingCommand, let surface, surface.geometry.isMeasured else { return }
        cancelDirectGapRetry()
        pendingCommand = nil
        execute(command, on: surface)
    }

    public var hasPendingRestore: Bool {
        if case .directGap = pendingCommand { return true }
        return false
    }

    // MARK: Measurements

    public var distanceFromBottom: CGFloat? { measuredGeometry?.distanceFromBottom }
    public var viewportHeight: CGFloat? { measuredGeometry?.boundsHeight }
    public var measuredContentHeight: Int? { measuredGeometry.map { Int($0.contentHeight.rounded()) } }
    public var viewportOverlapsContent: Bool? { rowTracker()?.viewportOverlapsContent }
    public var hasVisibleRows: Bool { rowTracker()?.hasVisibleRows ?? false }
    public func isOnScreen(_ messageId: String) -> Bool { rowTracker()?.isOnScreen(messageId) ?? false }
    public func isAnchorAligned(_ messageId: String) -> Bool { rowTracker()?.isAnchorAligned(messageId) ?? false }
    public func topVisibleId(in messages: [ChatMessage]) -> String? { rowTracker()?.topVisibleId(in: messages) }
    public func cancelPendingCommands() {
        cancelDirectGapRetry()
        pendingCommand = nil
    }

    public func resetMeasurements() {
        cancelDirectGapRetry()
        pendingCommand = nil
        focusedPart = nil
    }

    private func cancelDirectGapRetry() {
        directGapRetryTask?.cancel()
        directGapRetryTask = nil
    }

    private func scheduleDirectGapRetry() {
        cancelDirectGapRetry()
        directGapRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(32))
            guard let self, !Task.isCancelled else { return }
            self.directGapRetryTask = nil
            guard case .directGap = self.pendingCommand, let surface = self.surface else { return }
            surface.layoutNow()
            // If `layoutNow()` did not trigger `surfaceDidLayout()`, drive one bounded retry pass here.
            if case .directGap = self.pendingCommand {
                self.surfaceDidLayout()
            }
        }
    }

    private var measuredGeometry: ChatCollectionGeometry? {
        guard let geometry = surface?.geometry, geometry.isMeasured else { return nil }
        return geometry
    }

    /// A row tracker filled from the live layout, so the landing checks share
    /// `ChatVisibleRowTracker`'s rules with the SwiftUI engine.
    private func rowTracker() -> ChatVisibleRowTracker? {
        guard let surface, let geometry = measuredGeometry else { return nil }
        let tracker = ChatVisibleRowTracker()
        let band = geometry.visibleBand
        tracker.setViewport(top: band.top, bottom: band.bottom, contentHeight: geometry.contentHeight)
        for row in surface.visibleMessageFrames {
            tracker.setVisible(row.id, true)
            tracker.setExtent(row.id, minY: row.frame.minY, maxY: row.frame.maxY)
        }
        return tracker
    }

    // MARK: Commands

    private func run(_ command: Command) {
        surface?.cancelResizeAnchor()
        guard let surface, surface.geometry.isMeasured else {
            pendingCommand = command
            return
        }
        pendingCommand = nil
        execute(command, on: surface)
    }

    /// Target offset for `command` in `geometry`; `nil` when the row is not in the list.
    public static func targetOffset(
        for command: Command,
        geometry: ChatCollectionGeometry,
        frameOfMessage: (String) -> CGRect?,
        frameOfPart: (String, Int) -> CGRect? = { _, _ in nil }
    ) -> CGFloat? {
        switch command {
        case .bottom:
            return geometry.maxOffsetY
        case let .row(id, anchor, _):
            // A split reply spans several screens: `.bottom` lands on the end of its last part,
            // `.top` and `.center` on its head row (a search hit in part 0, a centred restore).
            let frame = anchor == .bottom ? frameOfMessage(id) : (frameOfPart(id, 0) ?? frameOfMessage(id))
            return frame.map { geometry.offset(toShow: $0, at: anchor) }
        case let .part(id, part, anchor, _):
            return (frameOfPart(id, part) ?? frameOfMessage(id)).map { geometry.offset(toShow: $0, at: anchor) }
        case let .directGap(savedGap, _, _):
            return HCChatScrollRecoveryPolicy.directRestoreTarget(
                minOffset: geometry.minOffsetY,
                maxOffset: geometry.maxOffsetY,
                savedGap: savedGap
            )
        }
    }

    private func execute(_ command: Command, on surface: any ChatCollectionSurface) {
        if case let .directGap(savedGap, fallbackAnchorID, remainingRetries) = command {
            let geometry = surface.geometry
            if let target = HCChatScrollRecoveryPolicy.directRestoreTarget(
                minOffset: geometry.minOffsetY,
                maxOffset: geometry.maxOffsetY,
                savedGap: savedGap
            ) {
                surface.suppressesLayoutCorrections = true
                defer { surface.suppressesLayoutCorrections = false }
                if !geometry.isAt(target) {
                    surface.setContentOffsetY(target, animated: false)
                    surface.layoutNow()
                }
                return
            }
            if remainingRetries > 0 {
                // Content height is still unmeasured after rebuild: wait for the next layout pass
                // (with a bounded main-actor retry driver in case no further layout pass arrives)
                // instead of clamping back to the bottom.
                pendingCommand = .directGap(
                    savedGap: savedGap,
                    fallbackAnchorID: fallbackAnchorID,
                    remainingLayoutRetries: remainingRetries - 1
                )
                scheduleDirectGapRetry()
                return
            }
            if let fallbackAnchorID {
                execute(.row(fallbackAnchorID, .top, animated: false), on: surface)
            } else if let fallback = HCChatScrollRecoveryPolicy.fallbackDirectRestoreTarget(
                minOffset: geometry.minOffsetY,
                maxOffset: geometry.maxOffsetY,
                savedGap: savedGap
            ) {
                surface.suppressesLayoutCorrections = true
                defer { surface.suppressesLayoutCorrections = false }
                surface.setContentOffsetY(fallback, animated: false)
                surface.layoutNow()
            }
            return
        }
        let animated: Bool = switch command {
        case let .bottom(animated), let .row(_, _, animated), let .part(_, _, _, animated): animated
        case .directGap: false
        }
        let frame = { [weak surface] (id: String) in surface?.frame(ofMessage: id) }
        let partFrame = { [weak surface] (id: String, part: Int) in surface?.frame(ofMessage: id, part: part) }
        if animated {
            guard let target = Self.targetOffset(
                for: command, geometry: surface.geometry, frameOfMessage: frame, frameOfPart: partFrame
            ),
                  !surface.geometry.isAt(target) else { return }
            surface.setContentOffsetY(target, animated: true)
            return
        }
        surface.suppressesLayoutCorrections = true
        defer { surface.suppressesLayoutCorrections = false }
        for _ in 0..<Self.maxLandingPasses {
            let geometry = surface.geometry
            guard let target = Self.targetOffset(
                for: command, geometry: geometry, frameOfMessage: frame, frameOfPart: partFrame
            ), !geometry.isAt(target) else { return }
            surface.setContentOffsetY(target, animated: false)
            surface.layoutNow()
        }
    }
}

