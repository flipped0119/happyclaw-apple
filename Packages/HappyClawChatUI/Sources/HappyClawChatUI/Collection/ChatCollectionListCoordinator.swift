#if canImport(UIKit)
import HappyClawCore
import HappyClawKit
import SwiftUI
import UIKit

/// Owns the data source of `ChatCollectionList`: applies snapshots (keeping the reader's row in
/// place), reconfigures changed rows, and turns `UIScrollView` callbacks into the scroll events
/// `ChatScrollController` gets from the SwiftUI list.
@MainActor
public final class ChatCollectionListCoordinator: NSObject, UICollectionViewDelegate {
    public typealias DataSource = UICollectionViewDiffableDataSource<Int, ChatCollectionItemID>

    public var callbacks: ChatCollectionCallbacks = .inert {
        didSet { tapResigner.resignIfNeeded = callbacks.resignComposerOnTap }
    }
    private(set) weak var collectionView: ChatMessageCollectionView?
    private weak var adapter: CollectionChatViewportAdapter?
    private var dataSource: DataSource?
    private var model: ChatCollectionListModel?
    private var environment = EnvironmentValues()
    private var appearance: ChatCollectionAppearance?
    public private(set) var itemIDs: [ChatCollectionItemID] = [] {
        didSet { rowParts = ChatCollectionMessageFrames.rowParts(itemIDs) }
    }
    /// Later part rows per split message in `itemIDs` (see `ChatCollectionMessageFrames`).
    private var rowParts: [String: [Int]] = [:]
    /// Content each displayed cell was configured with (see `ChatCollectionDiff.plan`).
    public private(set) var configured: [ChatCollectionItemID: ChatCollectionRowContent] = [:]
    private var phase: HCChatScrollPolicy.ScrollPhaseKind = .idle
    private var reportedBucket: HCChatScrollPolicy.BottomBucket?
    private var reportedUnderTopBar: Bool?
    private var geometryReportScheduled = false
    /// Rows were inserted or removed since accessibility last re-read the list.
    private var needsAccessibilityRefresh = false
    /// Theme, text size, column or hosting generation changed: reconfigure every displayed row.
    private var needsFullReconfigure = false
    /// Accessibility state the hosted rows were built under (see `hostGeneration`).
    private var accessibilityEnabled: Bool?
    /// See `ChatCollectionHostGeneration`: cells of an older generation drop their hosting view
    /// and build a fresh one.
    private var hostGeneration = 0
    private let tapResigner = ChatConversationTapResigner.Coordinator(resignIfNeeded: { false })
    /// Code-block folds this list has landed (`ChatCollectionFoldRequest`).
    private var foldLanding = ChatCollectionFoldLanding()

    public func attach(_ collectionView: ChatMessageCollectionView, adapter: CollectionChatViewportAdapter) {
        self.collectionView = collectionView
        self.adapter = adapter
        adapter.surface = collectionView
        collectionView.delegate = self
        let registration = UICollectionView.CellRegistration<ChatCollectionCell, ChatCollectionItemID> { [weak self] cell, _, id in
            self?.configure(cell, id: id)
        }
        dataSource = DataSource(collectionView: collectionView) { collectionView, indexPath, id in
            collectionView.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: id)
        }
        collectionView.indexPathForItem = { [weak self] id in self?.dataSource?.indexPath(for: id) }
        collectionView.rowPartsOfMessage = { [weak self] id in self?.rowParts[id] ?? [] }
        collectionView.isFollowingBottom = { [weak self] in self?.callbacks.isFollowingBottom() ?? false }
        collectionView.didLayout = { [weak self] view in self?.collectionViewDidLayout(view) }
        collectionView.didEnterWindow = { [weak self] in self?.applyPendingModel() }
        tapResigner.resignIfNeeded = callbacks.resignComposerOnTap
        tapResigner.install(on: collectionView)
        callbacks.collectionViewDidAttach?(collectionView)
    }

    public func detach() {
        tapResigner.install(on: nil)
        if let adapter, let collectionView, adapter.surface === collectionView { adapter.surface = nil }
        collectionView?.delegate = nil
        collectionView?.didLayout = { _ in }
        collectionView?.didEnterWindow = {}
    }

    // MARK: Updates

    public func update(model: ChatCollectionListModel, environment: EnvironmentValues) {
        let perf = HCPerf.begin(.snapshotApply)
        defer { HCPerf.end(perf) }
        self.model = model
        self.environment = environment
        // A fold made before this list existed is not this list's to land.
        foldLanding.prime(environment.chatRowUIState?.lastFold?.token)
        let next = ChatCollectionAppearance(column: model.column, environment: environment)
        if appearance != nil, appearance != next { needsFullReconfigure = true }
        appearance = next
        let host = ChatCollectionHostGeneration.advance(
            hostGeneration, accessibilityWas: accessibilityEnabled, accessibilityIs: environment.accessibilityEnabled
        )
        accessibilityEnabled = environment.accessibilityEnabled
        if host.rebuild {
            hostGeneration = host.generation
            needsFullReconfigure = true
            needsAccessibilityRefresh = true
        }
        // Off-window (not yet shown, or covered by a pushed screen) the list keeps what it shows;
        // the latest model is applied when it enters a window, which also gives it the size the
        // first scroll commands wait for.
        guard let dataSource, collectionView?.window != nil else { return }

        let plan = ChatCollectionDiff.plan(old: itemIDs, new: model.itemIDs, configured: configured, current: model.content)
        let reconfigure = needsFullReconfigure ? model.itemIDs.filter { configured[$0] != nil } : plan.reconfigure
        needsFullReconfigure = false
        guard plan.applySnapshot || !reconfigure.isEmpty else { return }

        var snapshot: NSDiffableDataSourceSnapshot<Int, ChatCollectionItemID>
        if plan.applySnapshot {
            snapshot = NSDiffableDataSourceSnapshot()
            snapshot.appendSections([0])
            snapshot.appendItems(model.itemIDs, toSection: 0)
        } else {
            snapshot = dataSource.snapshot()
        }
        if !reconfigure.isEmpty { snapshot.reconfigureItems(reconfigure) }
        let fresh = plan.applySnapshot && ChatCollectionSnapshotLanding.isFreshRowSet(old: itemIDs, new: model.itemIDs)
        // A fold the reader just made, whose header row is in the list before and after.
        let oldIDs = itemIDs
        let fold = model.foldRequest.flatMap { request -> ChatCollectionFoldRequest? in
            guard foldLanding.take(request.token, isChange: plan.applySnapshot),
                  oldIDs.contains(request.header), model.itemIDs.contains(request.header) else { return nil }
            return request
        }
        itemIDs = model.itemIDs
        if plan.applySnapshot { needsAccessibilityRefresh = true }
        if let fold {
            applyFold(snapshot, fold: fold)
        } else {
            apply(snapshot, structural: plan.applySnapshot, fresh: fresh)
        }
    }

    /// Applies a snapshot that adds or removes a code block's chunk rows, keeping the block's
    /// header where `ChatCollectionCodeFold.landingOffset` puts it (never at the bottom pin).
    private func applyFold(_ snapshot: NSDiffableDataSourceSnapshot<Int, ChatCollectionItemID>, fold: ChatCollectionFoldRequest) {
        guard let dataSource, let collectionView, collectionView.geometry.isMeasured,
              let headerBefore = collectionView.frame(of: fold.header)?.minY else {
            apply(snapshot, structural: true)
            return
        }
        let offsetBefore = collectionView.contentOffset.y
        collectionView.suppressesLayoutCorrections = true
        dataSource.apply(snapshot, animatingDifferences: false)
        collectionView.layoutNow()
        if let headerAfter = collectionView.frame(of: fold.header)?.minY,
           let target = ChatCollectionCodeFold.landingOffset(
               expanding: fold.expanding, headerMinYBefore: headerBefore, offsetBefore: offsetBefore,
               headerMinYAfter: headerAfter, geometry: collectionView.geometry
           ) {
            collectionView.setContentOffsetY(target, animated: false)
        }
        collectionView.suppressesLayoutCorrections = false
        collectionView.layoutNow()
        collectionView.resetCorrectionBaseline()
    }

    /// The list entered a window: show the model it was handed meanwhile.
    private func applyPendingModel() {
        guard let model else { return }
        update(model: model, environment: environment)
    }

    /// Applies without animation and, unless following the bottom, puts the reader's row back
    /// where it was (older pages prepended above it, rows inserted or removed above it).
    private func apply(_ snapshot: NSDiffableDataSourceSnapshot<Int, ChatCollectionItemID>, structural: Bool, fresh: Bool = false) {
        guard let dataSource else { return }
        guard let collectionView, structural else {
            dataSource.apply(snapshot, animatingDifferences: false)
            return
        }
        let following = callbacks.isFollowingBottom()
        let anchor = following ? nil : collectionView.currentAnchor()
        let offsetBefore = collectionView.contentOffset.y
        collectionView.suppressesLayoutCorrections = true
        // A session opened at its newest rows: lay out only those (see `freshBottomOffset`). The
        // offset moves before the apply, which already lays out the rows at the offset it finds;
        // a list without a size yet starts there on its first sized layout.
        collectionView.pendingFreshBottomRowCount = ChatCollectionSnapshotLanding.pendingFreshBottomRows(
            current: collectionView.pendingFreshBottomRowCount,
            isFollowing: following, isFresh: fresh, rowCount: snapshot.numberOfItems
        )
        collectionView.startAtFreshBottomIfPending()
        dataSource.apply(snapshot, animatingDifferences: false)
        guard collectionView.geometry.isMeasured else {
            // No size yet (it just entered the window): a layout now would measure the rows at
            // the top edge for nothing. The first sized layout starts at the bottom and pins.
            collectionView.suppressesLayoutCorrections = false
            return
        }
        collectionView.layoutNow()
        if let target = ChatCollectionSnapshotLanding.offset(
            isFollowing: following,
            anchor: anchor,
            anchorNewMinY: anchor.flatMap { collectionView.frame(of: $0.id)?.minY },
            offsetBefore: offsetBefore,
            geometry: collectionView.geometry
        ) {
            collectionView.setContentOffsetY(target, animated: false)
        }
        collectionView.suppressesLayoutCorrections = false
        collectionView.layoutNow()
        collectionView.resetCorrectionBaseline()
    }

    private func configure(_ cell: ChatCollectionCell, id: ChatCollectionItemID) {
        let perf = HCPerf.begin(.rowConfigure)
        defer { HCPerf.end(perf) }
        cell.itemID = id
        cell.backgroundConfiguration = .clear()
        guard let model, let appearance, let content = model.content(id) else {
            configured[id] = nil
            cell.contentConfiguration = nil
            return
        }
        configured[id] = content
        if cell.hostGeneration != hostGeneration {
            cell.contentConfiguration = nil
            cell.hostGeneration = hostGeneration
        }
        let row = model.view(content)
        let environment = environment
        cell.contentConfiguration = UIHostingConfiguration {
            ChatTopAlignedRowLayout {
                ChatCollectionHostedRow(rowID: id, environment: environment) {
                    row
                        .padding(.horizontal, appearance.column.horizontalPadding)
                        .frame(maxWidth: appearance.column.contentMaxWidth)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .margins(.all, 0)
        .minSize(height: 0)
    }

    // MARK: Geometry

    private func collectionViewDidLayout(_ view: ChatMessageCollectionView) {
        adapter?.surfaceDidLayout()
        scheduleGeometryReport()
    }

    /// Layout passes run inside UIKit's layout cycle; the controller hears about them on the
    /// next main-actor turn so its reactions never re-enter layout.
    private func scheduleGeometryReport() {
        guard !geometryReportScheduled else { return }
        geometryReportScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.geometryReportScheduled = false
            self.reportGeometry()
        }
    }

    private func reportGeometry() {
        guard let collectionView, collectionView.geometry.isMeasured else { return }
        let geometry = collectionView.geometry
        if needsAccessibilityRefresh {
            // The collection view's accessibility container keeps the rows it last read until it
            // scrolls; without this, VoiceOver and UI tests do not see rows that were just added.
            // Nobody reads it while assistive technology (VoiceOver, an attached UI test) is off.
            needsAccessibilityRefresh = false
            if accessibilityEnabled == true || UIAccessibility.isVoiceOverRunning {
                UIAccessibility.post(notification: .layoutChanged, argument: nil)
            }
        }
        let underTopBar = geometry.isContentUnderTopBar
        if underTopBar != reportedUnderTopBar {
            reportedUnderTopBar = underTopBar
            callbacks.contentUnderTopBarChanged(underTopBar)
        }
        // Skip an off-bottom bucket only when the collection view ALREADY has a pending layout pass
        // that will synchronously pin the bottom; never swallow an off-bottom state once layout settled
        // (e.g. after a programmatic animation ended while a cell grew), or recovery would stall.
        if let bucket = geometry.bottomBucket, bucket != reportedBucket {
            let skipTransientRepin = !bucket.isWithinReArm
                && !bucket.isStranded
                && callbacks.isFollowingBottom()
                && !collectionView.isTracking
                && !collectionView.isDecelerating
                && !collectionView.isAnimatingProgrammaticScroll
                && collectionView.layer.needsLayout()
            if !skipTransientRepin {
                reportedBucket = bucket
                callbacks.bucketChanged(bucket)
            }
        }
    }

    private func setPhase(_ next: HCChatScrollPolicy.ScrollPhaseKind) {
        guard next != phase else { return }
        let old = phase
        phase = next
        callbacks.scrollPhaseChanged(old, next)
    }

    // MARK: UICollectionViewDelegate / UIScrollViewDelegate

    public func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if (cell as? ChatCollectionCell)?.itemID == .loadOlder {
            // A cell appears during layout; ask for the page on the next turn.
            DispatchQueue.main.async { [weak self] in self?.callbacks.loadOlderBecameVisible() }
        }
    }

    public func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if let id = (cell as? ChatCollectionCell)?.itemID { configured[id] = nil }
    }

    public func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool { false }

    public func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool { false }

    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        self.collectionView?.isAnimatingProgrammaticScroll = false
        setPhase(.interacting)
    }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        setPhase(decelerate ? .decelerating : .idle)
        if !decelerate { scheduleGeometryReport() }
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        setPhase(.idle)
    }

    public func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        self.collectionView?.isAnimatingProgrammaticScroll = false
        scheduleGeometryReport()
    }

    /// A status-bar tap is the reader's own scroll to the top: it stops following the bottom.
    public func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        self.collectionView?.isAnimatingProgrammaticScroll = true
        setPhase(.interacting)
        return true
    }

    public func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        self.collectionView?.isAnimatingProgrammaticScroll = false
        setPhase(.idle)
    }
}
#endif
