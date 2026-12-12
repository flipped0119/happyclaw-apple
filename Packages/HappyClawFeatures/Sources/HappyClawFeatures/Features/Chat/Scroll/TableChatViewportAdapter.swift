import CoreGraphics
import Foundation
import HappyClawKit

/// Where a table scroll command should land.
enum ChatTableScrollTarget: Equatable, Sendable {
    case bottom
    case row(String, ChatScrollAnchor)
}

/// The table view behind `TableChatViewportAdapter`: real clip-view geometry and scroll commands.
/// The AppKit coordinator implements it; tests use a fake.
@MainActor
protocol ChatTableViewportHost: AnyObject {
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
final class TableChatViewportAdapter: ChatListViewportAdapter {
    private(set) weak var host: (any ChatTableViewportHost)?
    /// Live accessibility Reduce Motion preference supplied by the hosting `ChatFeatureView`.
    var reduceMotion: () -> Bool = { false }

    struct PendingCommand: Equatable {
        let target: ChatTableScrollTarget
        let animated: Bool
    }

    private(set) var pending: PendingCommand?

    init() {}

    func attach(_ host: any ChatTableViewportHost) {
        self.host = host
        flushPending()
    }

    /// Only the host that is attached may detach: a new surface can attach before the old
    /// one is dismantled.
    func detach(_ host: any ChatTableViewportHost) {
        guard self.host === host else { return }
        self.host = nil
    }

    /// The host applied new rows or a new layout: retry a command whose row was missing or that
    /// arrived before the table had a size.
    func hostDidUpdate() {
        flushPending()
    }

    // MARK: Commands

    func scrollToBottom(animated: Bool) {
        issue(.bottom, animated: animated)
    }

    func scrollTo(_ messageId: String, anchor: ChatScrollAnchor, animated: Bool) {
        issue(.row(messageId, anchor), animated: animated)
    }

    /// Reloads in place: table cells cannot strand the viewport the way a `LazyVStack` does,
    /// so there is nothing to remount and the controller lands again right away.
    @discardableResult
    func rebuildSurface() -> Bool {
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
    }

    private func flushPending() {
        guard let command = pending, let host else { return }
        if host.scroll(to: command.target, animated: command.animated) { pending = nil }
    }

    // MARK: Geometry

    private var geometry: ChatTableGeometry? { host?.tableGeometry }

    var distanceFromBottom: CGFloat? {
        guard let geometry, geometry.viewportHeight > 0 else { return nil }
        return geometry.distanceFromBottom
    }

    var measuredContentHeight: Int? {
        guard let geometry, geometry.viewportHeight > 0 else { return nil }
        return Int(geometry.contentHeight.rounded())
    }

    var viewportOverlapsContent: Bool? { geometry?.makeTracker().viewportOverlapsContent }
    var hasVisibleRows: Bool { geometry?.makeTracker().hasVisibleRows ?? false }
    func isOnScreen(_ messageId: String) -> Bool { geometry?.makeTracker().isOnScreen(messageId) ?? false }
    func isAnchorAligned(_ messageId: String) -> Bool { geometry?.makeTracker().isAnchorAligned(messageId) ?? false }
    func topVisibleId(in messages: [ChatMessage]) -> String? { geometry?.makeTracker().topVisibleId(in: messages) }

    /// A new session surface: a command queued for the previous one must not land on it.
    func resetMeasurements() {
        pending = nil
    }
}
