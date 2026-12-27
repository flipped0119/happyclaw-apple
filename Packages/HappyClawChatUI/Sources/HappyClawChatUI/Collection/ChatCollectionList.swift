#if canImport(UIKit)
import HappyClawCore
import HappyClawKit
import HappyClawDesignSystem
import SwiftUI
import UIKit

/// The collection view behind the chat list. It reports live geometry to
/// `CollectionChatViewportAdapter` and keeps a following reader on the newest content.
///
/// - **Bottom pin.** While the controller follows the bottom, a change of content height,
///   viewport height or insets (a streaming reply growing, the keyboard) keeps the offset at the
///   bottom after the layout pass, as SwiftUI's `.defaultScrollAnchor(.bottom, for: .sizeChanges)`
///   did.
/// - **Reader's row.** Rows above the viewport that self-size from their estimate while the
///   reader scrolls up are normally compensated by UIKit (it adjusts the content offset);
///   `keepReaderRow` adds only what a layout pass left uncompensated. Snapshot changes above the
///   reader (older pages) are compensated by `ChatCollectionListCoordinator`.
@MainActor
public final class ChatMessageCollectionView: UICollectionView, ChatCollectionSurface {
    /// Whether the controller currently follows the bottom (bottom pin).
    public var isFollowingBottom: () -> Bool = { false }
    /// Runs after every layout pass, once the bottom pin was applied.
    public var didLayout: (ChatMessageCollectionView) -> Void = { _ in }
    /// Runs when the view enters a window.
    public var didEnterWindow: () -> Void = {}
    /// Resolves an item to its index path in the data source.
    public var indexPathForItem: (ChatCollectionItemID) -> IndexPath? = { _ in nil }

    public var suppressesLayoutCorrections = false
    /// Between `setContentOffset(_:animated: true)` (or a scroll-to-top) and its end: the
    /// animation owns the offset, so the bottom pin waits.
    public var isAnimatingProgrammaticScroll = false
    private var isInLayout = false
    private var lastGeometry: ChatCollectionGeometry?
    /// Width of the last layout pass.
    private var lastLayoutWidth: CGFloat?

    // MARK: ChatCollectionSurface

    /// Off-window the list holds no rows yet (see `ChatCollectionListCoordinator.update`), so it
    /// reports itself unmeasured and scroll commands wait for the first layout in a window.
    public var geometry: ChatCollectionGeometry {
        ChatCollectionGeometry(
            contentOffsetY: contentOffset.y,
            contentHeight: contentSize.height,
            boundsHeight: window == nil ? 0 : bounds.height,
            insetTop: adjustedContentInset.top,
            insetBottom: adjustedContentInset.bottom
        )
    }

    /// The later part rows a message shows (`HCAnswerParts`); empty for a whole message.
    public var rowPartsOfMessage: (String) -> [Int] = { _ in [] }

    /// A split reply counts as one message whose frame is the union of its visible parts.
    public var visibleMessageFrames: [(id: String, frame: CGRect)] {
        ChatCollectionMessageFrames.union(visibleCells.compactMap { cell in
            guard let id = (cell as? ChatCollectionCell)?.itemID else { return nil }
            return (id, cell.frame)
        })
    }

    public func frame(ofMessage id: String) -> CGRect? {
        ChatCollectionMessageFrames.frame(ofMessage: id, parts: rowPartsOfMessage(id)) { frame(of: $0) }
    }

    public func frame(ofMessage id: String, part: Int) -> CGRect? {
        frame(of: .row(ofMessage: id, part: part)) ?? frame(ofMessage: id)
    }

    public func frame(of item: ChatCollectionItemID) -> CGRect? {
        guard let indexPath = indexPathForItem(item) else { return nil }
        return layoutAttributesForItem(at: indexPath)?.frame
    }

    public func setContentOffsetY(_ offsetY: CGFloat, animated: Bool) {
        let target = CGPoint(x: contentOffset.x, y: offsetY)
        if animated {
            isAnimatingProgrammaticScroll = true
            setContentOffset(target, animated: true)
        } else {
            isAnimatingProgrammaticScroll = false
            contentOffset = target
        }
    }

    /// A nested `layoutIfNeeded()` from inside `layoutSubviews` is skipped: the offset change
    /// already scheduled the next pass.
    public func layoutNow() {
        guard !isInLayout else { return }
        layoutIfNeeded()
    }

    public func reloadAll() {
        reloadData()
        layoutNow()
        resetCorrectionBaseline()
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { didEnterWindow() }
    }

    // MARK: Bottom pin

    public override func layoutSubviews() {
        isInLayout = true
        startAtFreshBottomIfPending()
        let hold = readerHold()
        let following = isFollowingBottom() && !isTracking && !isDecelerating && !isAnimatingProgrammaticScroll
        // A streamed word or step grows the live row (self-sizing invalidation). Lay out the new
        // height and move the bottom pin in the exact same non-animated transaction & pass so cells
        // never slide down for one frame and snap back up on the next.
        if following {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            UIView.performWithoutAnimation {
                super.layoutSubviews()
                // Bounded settle loop: if pinning to the new bottom brings in or resizes a cell
                // that grows contentSize again, re-pin in the same frame instead of stranding above bottom.
                for _ in 0..<3 {
                    guard pinToBottomIfFollowing() else { break }
                    lastGeometry = geometry
                    super.layoutSubviews()
                }
            }
            CATransaction.commit()
        } else {
            super.layoutSubviews()
            if keepReaderRow(hold) {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                UIView.performWithoutAnimation {
                    super.layoutSubviews()
                }
                CATransaction.commit()
            }
        }
        lastGeometry = geometry
        lastLayoutWidth = bounds.width
        didLayout(self)
        isInLayout = false
    }

    /// Rows of a fresh snapshot a following reader opens at the bottom, until the list has a size
    /// to put its offset at the estimated bottom before laying anything out.
    public var pendingFreshBottomRowCount: Int?

    public func startAtFreshBottomIfPending() {
        guard let rows = pendingFreshBottomRowCount else { return }
        guard let start = ChatCollectionSnapshotLanding.freshBottomOffset(
            isFollowing: isFollowingBottom(), isFresh: true, rowCount: rows, geometry: geometry
        ) else {
            // Unsized: wait for the first sized layout. No longer following: nothing to do.
            if !isFollowingBottom() { pendingFreshBottomRowCount = nil }
            return
        }
        pendingFreshBottomRowCount = nil
        HCPerf.mark("list.fresh_bottom", "\(rows)")
        contentOffset.y = start
    }

    /// The row a reader scrolled away from the bottom is looking at, before a layout pass that may
    /// measure rows above it (`ChatCollectionReaderHold`). `nil` while the bottom pin, a landing or
    /// a programmatic animation owns the offset.
    private func readerHold() -> (anchor: ChatCollectionAnchor, offsetY: CGFloat)? {
        guard !suppressesLayoutCorrections, !isAnimatingProgrammaticScroll, geometry.isMeasured,
              !isFollowingBottom(), let anchor = currentAnchor() else { return nil }
        return (anchor, contentOffset.y)
    }

    @discardableResult
    private func keepReaderRow(_ hold: (anchor: ChatCollectionAnchor, offsetY: CGFloat)?) -> Bool {
        guard let hold, let target = ChatCollectionReaderHold.correctedOffset(
            anchor: hold.anchor, offsetBefore: hold.offsetY,
            anchorMinYAfter: frame(of: hold.anchor.id)?.minY, geometry: geometry
        ) else { return false }
        contentOffset.y = target
        return true
    }

    @discardableResult
    private func pinToBottomIfFollowing() -> Bool {
        guard !suppressesLayoutCorrections else { return false }
        let current = geometry
        guard ChatCollectionBottomPin.shouldPin(
            isFollowing: isFollowingBottom(),
            isUserDriving: isTracking || isDecelerating || isAnimatingProgrammaticScroll,
            previous: lastGeometry,
            current: current
        ) else { return false }
        contentOffset.y = current.maxOffsetY
        return true
    }

    /// Re-reads the baseline after the offset was set outside a layout pass (snapshot applies).
    public func resetCorrectionBaseline() { lastGeometry = geometry }

    /// The row kept in place across a layout pass or a snapshot change; read it before
    /// `contentOffset`.
    ///
    /// When a row self-sizes between passes, UIKit moves the layout and the offset together, but the
    /// cells keep their old frames until the next `super.layoutSubviews()`. Pairing an old cell frame
    /// with the new offset counted that shift twice, and the list jumped past whole rows, so rows are
    /// read from the layout. After a width change (rotation, window resize) the layout may move
    /// without the offset: there the cells' frames are what the reader was looking at.
    public func currentAnchor() -> ChatCollectionAnchor? {
        let readsLayout = lastLayoutWidth == bounds.width
        let rows = visibleCells.compactMap { cell -> (id: ChatCollectionItemID, frame: CGRect)? in
            guard let id = (cell as? ChatCollectionCell)?.itemID else { return nil }
            return (id, readsLayout ? frame(of: id) ?? cell.frame : cell.frame)
        }
        return ChatCollectionAnchor.pick(rows: rows, geometry: geometry)
    }
}

/// A cell that remembers which item it shows, so geometry and corrections can name rows
/// without resolving index paths that a pending update may have shifted.
public final class ChatCollectionCell: UICollectionViewCell {
    public var itemID: ChatCollectionItemID?
    /// `ChatCollectionListCoordinator.hostGeneration` the hosting view was built under.
    public var hostGeneration = 0

    public override func prepareForReuse() {
        super.prepareForReuse()
        itemID = nil
    }

    /// Self-sizing: the hosted SwiftUI row lays out here (`HCPerf` lane `list.row_measure`).
    public override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        HCPerf.measure(.rowMeasure) { super.preferredLayoutAttributesFitting(layoutAttributes) }
    }
}

/// Everything one render of the chat page hands the collection list.
public struct ChatCollectionListModel {
    public var itemIDs: [ChatCollectionItemID]
    /// What an item shows now; `nil` once it left the list.
    public var content: (ChatCollectionItemID) -> ChatCollectionRowContent?
    /// The row view for a content value, before the reading-column layout is applied.
    public var view: (ChatCollectionRowContent) -> AnyView
    public var column: ChatCollectionColumn
    /// The reader's latest code-block fold (`ChatCollectionCodeFold`); applied once per token.
    public var foldRequest: ChatCollectionFoldRequest? = nil

    public init(
        itemIDs: [ChatCollectionItemID],
        content: @escaping (ChatCollectionItemID) -> ChatCollectionRowContent?,
        view: @escaping (ChatCollectionRowContent) -> AnyView,
        column: ChatCollectionColumn,
        foldRequest: ChatCollectionFoldRequest? = nil
    ) {
        self.itemIDs = itemIDs
        self.content = content
        self.view = view
        self.column = column
        self.foldRequest = foldRequest
    }
}

/// What the list reports back to the chat page and asks of it.
@MainActor
public struct ChatCollectionCallbacks {
    public var scrollPhaseChanged: (HCChatScrollPolicy.ScrollPhaseKind, HCChatScrollPolicy.ScrollPhaseKind) -> Void
    public var bucketChanged: (HCChatScrollPolicy.BottomBucket) -> Void
    public var contentUnderTopBarChanged: (Bool) -> Void
    public var loadOlderBecameVisible: () -> Void
    /// Following the bottom with nothing else (finger, jump, row disclosure) owning the list.
    public var isFollowingBottom: () -> Bool
    /// The tap-to-dismiss-keyboard rule of `hcResignsComposerOnConversationTap`.
    public var resignComposerOnTap: () -> Bool
    /// Invoked once when the underlying `ChatMessageCollectionView` attaches to the coordinator.
    public var collectionViewDidAttach: ((ChatMessageCollectionView) -> Void)? = nil

    public init(
        scrollPhaseChanged: @escaping (HCChatScrollPolicy.ScrollPhaseKind, HCChatScrollPolicy.ScrollPhaseKind) -> Void,
        bucketChanged: @escaping (HCChatScrollPolicy.BottomBucket) -> Void,
        contentUnderTopBarChanged: @escaping (Bool) -> Void,
        loadOlderBecameVisible: @escaping () -> Void,
        isFollowingBottom: @escaping () -> Bool,
        resignComposerOnTap: @escaping () -> Bool,
        collectionViewDidAttach: ((ChatMessageCollectionView) -> Void)? = nil
    ) {
        self.scrollPhaseChanged = scrollPhaseChanged
        self.bucketChanged = bucketChanged
        self.contentUnderTopBarChanged = contentUnderTopBarChanged
        self.loadOlderBecameVisible = loadOlderBecameVisible
        self.isFollowingBottom = isFollowingBottom
        self.resignComposerOnTap = resignComposerOnTap
        self.collectionViewDidAttach = collectionViewDidAttach
    }

    public static let inert = ChatCollectionCallbacks(
        scrollPhaseChanged: { _, _ in },
        bucketChanged: { _ in },
        contentUnderTopBarChanged: { _ in },
        loadOlderBecameVisible: {},
        isFollowingBottom: { false },
        resignComposerOnTap: { false },
        collectionViewDidAttach: nil
    )
}

/// `UICollectionView` chat list with the existing SwiftUI rows hosted in its cells
/// (`UIHostingConfiguration`). One section, estimated self-sizing heights, a diffable data source
/// keyed by message id; a changed row is reconfigured in place.
public struct ChatCollectionList: UIViewRepresentable {
    public let model: ChatCollectionListModel
    public let adapter: CollectionChatViewportAdapter
    public let callbacks: ChatCollectionCallbacks

    public init(
        model: ChatCollectionListModel,
        adapter: CollectionChatViewportAdapter,
        callbacks: ChatCollectionCallbacks
    ) {
        self.model = model
        self.adapter = adapter
        self.callbacks = callbacks
    }

    public func makeCoordinator() -> ChatCollectionListCoordinator { ChatCollectionListCoordinator() }

    public func makeUIView(context: Context) -> ChatMessageCollectionView {
        let view = ChatMessageCollectionView(frame: .zero, collectionViewLayout: Self.makeLayout())
        view.backgroundColor = .clear
        view.alwaysBounceVertical = true
        view.keyboardDismissMode = .interactive
        view.contentInsetAdjustmentBehavior = .always
        view.selfSizingInvalidation = .enabled
        view.accessibilityIdentifier = "chat-message-scroll"
        if #available(iOS 26.0, *) {
            view.topEdgeEffect.style = .soft
            view.bottomEdgeEffect.style = .soft
        }
        context.coordinator.callbacks = callbacks
        context.coordinator.attach(view, adapter: adapter)
        return view
    }

    public func updateUIView(_ view: ChatMessageCollectionView, context: Context) {
        context.coordinator.callbacks = callbacks
        context.coordinator.update(model: model, environment: context.environment)
    }

    public static func dismantleUIView(_ view: ChatMessageCollectionView, coordinator: ChatCollectionListCoordinator) {
        coordinator.detach()
    }

    public static func makeLayout() -> UICollectionViewCompositionalLayout {
        let size = NSCollectionLayoutSize(
            widthDimension: .fractionalWidth(1),
            heightDimension: .estimated(ChatCollectionMetrics.estimatedRowHeight)
        )
        let group = NSCollectionLayoutGroup.vertical(layoutSize: size, subitems: [NSCollectionLayoutItem(layoutSize: size)])
        let section = NSCollectionLayoutSection(group: group)
        section.interGroupSpacing = ChatCollectionMetrics.rowSpacing
        section.contentInsets = NSDirectionalEdgeInsets(
            top: ChatCollectionMetrics.topPadding,
            leading: 0,
            bottom: ChatCollectionMetrics.bottomClearance,
            trailing: 0
        )
        return UICollectionViewCompositionalLayout(section: section)
    }
}
#endif
