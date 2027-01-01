import CoreGraphics
import Foundation
import HappyClawKit

/// Where a table scroll command should land.
public enum ChatTableScrollTarget: Equatable, Sendable {
    case bottom
    case row(String, ChatScrollAnchor)
    /// Part `part` of a long reply split into rows (`HCAnswerParts`) — e.g. in-chat search hit.
    case part(String, Int, ChatScrollAnchor)
}

/// The table view behind `TableChatViewportAdapter`: real clip-view geometry and scroll commands.
/// The AppKit coordinator implements it; tests use a fake.
@MainActor
public protocol ChatTableViewportHost: AnyObject {
    /// The current geometry; `nil` before the table is laid out.
    var tableGeometry: ChatTableGeometry? { get }
    /// Measures the rows the target needs and moves there. Returns `false` when the target is
    /// not a row of the table yet (the command is then retried after the next row update).
    func scroll(to target: ChatTableScrollTarget, animated: Bool) -> Bool
    /// Drops every cell and measured height and lays the table out again, in place.
    func reloadSurface()
}

/// Drives the AppKit table chat list for `ChatScrollController`.
///
/// Geometry comes from the table and clip view on demand, never from per-frame callbacks, and is
/// interpreted with the same rules as the SwiftUI list (`ChatVisibleRowTracker`). A command that
/// arrives before its row exists (the render window grows in the same update, or the table has
/// not received its rows yet) waits for the next row update instead of being lost.
@MainActor
public final class TableChatViewportAdapter: ChatListViewportAdapter {
    private(set) weak var host: (any ChatTableViewportHost)?
    /// Live accessibility Reduce Motion preference supplied by the hosting `ChatFeatureView`.
    public var reduceMotion: () -> Bool = { false }

    public struct PendingCommand: Equatable {
        public let target: ChatTableScrollTarget
        public let animated: Bool
    }

    public private(set) var pending: PendingCommand?
    /// The part of a split reply holding the current search hit: centered jumps to that message
    /// land on the matching part row instead of the whole reply, mirroring `CollectionChatViewportAdapter`.
    public private(set) var focusedPart: (messageId: String, part: Int)?

    public init() {}

    /// The next centered jump to `messageId` aims at its part `part` (including `0`, so matches in
    /// the head of a multi-viewport split reply center on part 0 instead of the whole reply's midpoint).
    public func focusPart(_ part: Int, ofMessage messageId: String) {
        focusedPart = part >= 0 ? (messageId, part) : nil
    }

    public func attach(_ host: any ChatTableViewportHost) {
        self.host = host
        flushPending()
    }

    /// Only the host that is attached may detach: a new surface can attach before the old
    /// one is dismantled.
    public func detach(_ host: any ChatTableViewportHost) {
        guard self.host === host else { return }
        self.host = nil
    }

    /// The host applied new rows or a new layout: retry a command whose row was missing or that
    /// arrived before the table had a size.
    public func hostDidUpdate() {
        flushPending()
    }

    // MARK: Commands

    public func scrollToBottom(animated: Bool) {
        focusedPart = nil
        issue(.bottom, animated: animated)
    }

    public func scrollTo(_ messageId: String, anchor: ChatScrollAnchor, animated: Bool) {
        if let focus = focusedPart, focus.messageId == messageId, anchor == .center {
            issue(.part(messageId, focus.part, anchor), animated: animated)
            return
        }
        focusedPart = nil
        issue(.row(messageId, anchor), animated: animated)
    }

    /// Reloads in place: table cells cannot strand the viewport the way a `LazyVStack` does,
    /// so there is nothing to remount and the controller lands again right away.
    @discardableResult
    public func rebuildSurface() -> Bool {
        focusedPart = nil
        host?.reloadSurface()
        return false
    }

    private func issue(_ target: ChatTableScrollTarget, animated: Bool) {
        let command = PendingCommand(target: target, animated: animated && !reduceMotion())
        guard let host, host.scroll(to: command.target, animated: command.animated) else {
            pending = command
            return
        }
        pending = nil
        if case .part = command.target { focusedPart = nil }
    }

    private func flushPending() {
        guard let command = pending, let host else { return }
        if host.scroll(to: command.target, animated: command.animated) {
            pending = nil
            if case .part = command.target { focusedPart = nil }
        }
    }

    // MARK: Geometry

    private var geometry: ChatTableGeometry? { host?.tableGeometry }

    public var distanceFromBottom: CGFloat? {
        guard let geometry, geometry.viewportHeight > 0 else { return nil }
        return geometry.distanceFromBottom
    }

    public var measuredContentHeight: Int? {
        guard let geometry, geometry.viewportHeight > 0 else { return nil }
        return Int(geometry.contentHeight.rounded())
    }

    public var viewportOverlapsContent: Bool? { geometry?.makeTracker().viewportOverlapsContent }
    public var hasVisibleRows: Bool { geometry?.makeTracker().hasVisibleRows ?? false }
    public func isOnScreen(_ messageId: String) -> Bool { geometry?.makeTracker().isOnScreen(messageId) ?? false }
    public func isAnchorAligned(_ messageId: String) -> Bool { geometry?.makeTracker().isAnchorAligned(messageId) ?? false }
    public func topVisibleId(in messages: [ChatMessage]) -> String? { geometry?.makeTracker().topVisibleId(in: messages) }

    /// A new session surface: a command queued for the previous one must not land on it.
    public func resetMeasurements() {
        pending = nil
        focusedPart = nil
    }
}
