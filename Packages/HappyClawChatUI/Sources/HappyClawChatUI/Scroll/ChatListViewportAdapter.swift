import CoreGraphics
import Foundation
import HappyClawKit

/// Where a scrolled-to row should sit in the viewport.
public enum ChatScrollAnchor: Equatable, Sendable {
    case top
    case center
    case bottom
}

/// The list engine behind the chat: commands that move it and the measured geometry the
/// controller verifies its landings against. The controller never touches SwiftUI or UIKit;
/// each engine (the SwiftUI `LazyVStack`, a collection view) implements this once.
@MainActor
public protocol ChatListViewportAdapter: AnyObject {
    func scrollToBottom(animated: Bool)
    func scrollTo(_ messageId: String, anchor: ChatScrollAnchor, animated: Bool)
    /// Re-materializes the visible rows when the engine left the viewport blank. Each engine
    /// picks how: in place (return `false`, the controller lands again right away) or by
    /// remounting the list (return `true`). A remounting engine must report the new surface with
    /// `.mount` for the same session; the controller then keeps its rebuild budget and recovery
    /// window and lands once, as the rebuild intended (bottom or the reader's row).
    @discardableResult
    func rebuildSurface() -> Bool

    /// Distance between the bottom of the viewport and the bottom of the content; `nil` before
    /// the first layout.
    var distanceFromBottom: CGFloat? { get }
    var measuredContentHeight: Int? { get }
    /// `false` when the viewport shows none of the content; `nil` before measurement.
    var viewportOverlapsContent: Bool? { get }
    var hasVisibleRows: Bool { get }
    func isOnScreen(_ messageId: String) -> Bool
    func isAnchorAligned(_ messageId: String) -> Bool
    func topVisibleId(in messages: [ChatMessage]) -> String?
    /// Forget all row and viewport measurements (new session surface).
    func resetMeasurements()
}
