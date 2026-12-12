import CoreGraphics
import HappyClawKit

/// What `CollectionChatViewportAdapter` needs from the collection view: live geometry, the
/// frames of the message rows and a way to move. Kept free of UIKit so the adapter is tested
/// with a fake surface on every platform.
@MainActor
protocol ChatCollectionSurface: AnyObject {
    var geometry: ChatCollectionGeometry { get }
    /// Content-space frames of the message rows that currently have a visible cell.
    var visibleMessageFrames: [(id: String, frame: CGRect)] { get }
    /// Content-space layout frame of a message row (measured or estimated); `nil` when the row
    /// is not in the list.
    func frame(ofMessage id: String) -> CGRect?
    func setContentOffsetY(_ offsetY: CGFloat, animated: Bool)
    /// Runs any pending layout now, so freshly measured rows update `geometry`.
    func layoutNow()
    /// Drops every cell and lays the list out again from the data source.
    func reloadAll()
    /// While set, layout passes do not pin the bottom and snapshot applies do not compensate:
    /// the adapter is landing on a target and owns the offset.
    var suppressesLayoutCorrections: Bool { get set }
}

/// Drives the `UICollectionView` chat list for `ChatScrollController`.
///
/// Geometry is read live from the collection view, so nothing is tracked per scrolled frame.
/// Non-animated landings iterate: rows estimated before they were measured change height as the
/// target scrolls in, so the adapter re-aims until the target stops moving. A command issued
/// before the first layout waits for it (`surfaceDidLayout()`). `rebuildSurface()` reloads in
/// place; it never remounts.
@MainActor
final class CollectionChatViewportAdapter: ChatListViewportAdapter {
    enum Command: Equatable {
        case bottom(animated: Bool)
        case row(String, ChatScrollAnchor, animated: Bool)
    }

    /// Re-aim passes for a non-animated landing across estimated rows.
    static let maxLandingPasses = 4

    weak var surface: (any ChatCollectionSurface)?
    /// Live accessibility Reduce Motion preference supplied by the hosting `ChatFeatureView`:
    /// while it is on, every command lands without animation.
    var reduceMotion: () -> Bool = { false }
    /// The latest command that arrived before the surface could scroll.
    private(set) var pendingCommand: Command?

    init() {}

    func scrollToBottom(animated: Bool) { run(.bottom(animated: animated && !reduceMotion())) }

    func scrollTo(_ messageId: String, anchor: ChatScrollAnchor, animated: Bool) {
        run(.row(messageId, anchor, animated: animated && !reduceMotion()))
    }

    /// Reloads in place; the controller lands again right away.
    @discardableResult
    func rebuildSurface() -> Bool {
        surface?.reloadAll()
        return false
    }

    /// Called after every layout pass of the surface: runs a command that was waiting for it.
    func surfaceDidLayout() {
        guard let command = pendingCommand, let surface, surface.geometry.isMeasured else { return }
        pendingCommand = nil
        execute(command, on: surface)
    }

    // MARK: Measurements

    var distanceFromBottom: CGFloat? { measuredGeometry?.distanceFromBottom }
    var measuredContentHeight: Int? { measuredGeometry.map { Int($0.contentHeight.rounded()) } }
    var viewportOverlapsContent: Bool? { rowTracker()?.viewportOverlapsContent }
    var hasVisibleRows: Bool { rowTracker()?.hasVisibleRows ?? false }
    func isOnScreen(_ messageId: String) -> Bool { rowTracker()?.isOnScreen(messageId) ?? false }
    func isAnchorAligned(_ messageId: String) -> Bool { rowTracker()?.isAnchorAligned(messageId) ?? false }
    func topVisibleId(in messages: [ChatMessage]) -> String? { rowTracker()?.topVisibleId(in: messages) }
    func resetMeasurements() { pendingCommand = nil }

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
        guard let surface, surface.geometry.isMeasured else {
            pendingCommand = command
            return
        }
        pendingCommand = nil
        execute(command, on: surface)
    }

    /// Target offset for `command` in `geometry`; `nil` when the row is not in the list.
    static func targetOffset(
        for command: Command,
        geometry: ChatCollectionGeometry,
        frameOfMessage: (String) -> CGRect?
    ) -> CGFloat? {
        switch command {
        case .bottom:
            return geometry.maxOffsetY
        case let .row(id, anchor, _):
            return frameOfMessage(id).map { geometry.offset(toShow: $0, at: anchor) }
        }
    }

    private func execute(_ command: Command, on surface: any ChatCollectionSurface) {
        let animated: Bool = switch command {
        case let .bottom(animated), let .row(_, _, animated): animated
        }
        let frame = { [weak surface] (id: String) in surface?.frame(ofMessage: id) }
        if animated {
            guard let target = Self.targetOffset(for: command, geometry: surface.geometry, frameOfMessage: frame),
                  !surface.geometry.isAt(target) else { return }
            surface.setContentOffsetY(target, animated: true)
            return
        }
        surface.suppressesLayoutCorrections = true
        defer { surface.suppressesLayoutCorrections = false }
        for _ in 0..<Self.maxLandingPasses {
            let geometry = surface.geometry
            guard let target = Self.targetOffset(for: command, geometry: geometry, frameOfMessage: frame),
                  !geometry.isAt(target) else { return }
            surface.setContentOffsetY(target, animated: false)
            surface.layoutNow()
        }
    }
}

