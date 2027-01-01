#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
import HappyClawCore
import SwiftUI

/// Owns the table behind `MacChatTableView`: rows, cells, heights and the viewport.
///
/// Rows change only through `update(from:environment:)` (diffed by id) and row heights only
/// through measurement (offscreen with `ChatTableRowMeasurer`, or reported by a hosted row when
/// its content changes). Each change goes through `preservingViewport`, which keeps a following
/// reader at the bottom and everyone else on the row they were looking at.
@MainActor
public final class MacChatTableCoordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    public private(set) var scrollView: ChatTableScrollView?
    public private(set) var tableView: ChatTableView?
    public private(set) var rows: [ChatTableRow] = []
    public private(set) var indexById: [String: Int] = [:]
    public private(set) var indexByMessageId: [String: Int] = [:]
    public var heights = ChatRowHeightCache()
    private let measurer = ChatTableRowMeasurer()
    /// Waits for the wheel idle timer, resize anchor window, and prefetch ticks; injectable like the controller's.
    public let clock: any Clock<Duration>
    /// Monotonic timestamp source for `resizeAnchor`; injectable in deterministic tests.
    public let now: @Sendable () -> TimeInterval

    /// Scroll phases and geometry samples for the chat page, delivered on the next run-loop
    /// turn: the table scrolls from inside `updateNSView`, where the page must not change state.
    public let scrollEvents: ChatScrollEventRelay

    public init(
        clock: any Clock<Duration> = ContinuousClock(),
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        scheduleScrollEvents: @escaping ChatScrollEventRelay.Scheduler = ChatScrollEventRelay.nextRunLoopTurn
    ) {
        self.clock = clock
        self.now = now
        scrollEvents = ChatScrollEventRelay(schedule: scheduleScrollEvents)
        super.init()
    }

    private var environment = EnvironmentValues()
    private var fingerprint: ChatRowEnvironmentFingerprint?
    private var environmentGeneration = 0
    private var rowContent: (ChatTableRow) -> AnyView = { _ in AnyView(EmptyView()) }
    private(set) weak var adapter: TableChatViewportAdapter?
    public var followsBottom = true
    private var reduceMotion = false

    public var phaseTracker = ChatTableScrollPhaseTracker()
    public var wheelIdleTask: Task<Void, Never>?
    public var lastSample: ScrollSample?
    public var lastAnchor: ChatTableViewportAnchor = .none
    public var lastTopInset: CGFloat = 0
    public var isAnimatingScroll = false
    /// Temporarily reserves collapsed streaming chrome height in the bottom spacer row so
    /// settling a live turn never drops the trailing line in a single frame.
    public var tailRoom = ChatStreamTailRoom()
    public var appliedTailRoomInset: CGFloat = 0
    /// Bounded post-live-turn settle window (1.0s) for absorbing delayed hosted-cell height drops
    /// without letting unrelated later row collapses reuse a stale streaming baseline.
    public static let liveTurnEndSettleWindow: TimeInterval = 1.0
    /// Pre-transition baseline kept briefly across post-live-turn settling height reports so a settled
    /// message that initially measured tall and later shrinks still has its contraction absorbed.
    public var pendingLiveTurnEndBaseline: (tailRoom: ChatStreamTailRoom, contentHeightBefore: CGFloat, expiresAt: TimeInterval)?
    /// 1.5s resize stabilization window keeping the pre-resize anchor locked across multi-frame
    /// self-sizing and suppressing transient off-bottom bucket reports while settling.
    public var resizeAnchor = HCResizeAnchor()
    public var resizeAnchorExpiryTask: Task<Void, Never>?
    public var reportedBeyondStreamingGlance = false
    private var pendingHeights: [String: CGFloat] = [:]
    private var heightFlushScheduled = false
    public var measurePassScheduled = false
    /// The first rows arrived before the table had a size: land on the newest row once it has.
    public var opensAtBottomWhenSized = false
    private var prefetchTask: Task<Void, Never>?
    /// Code-block folds this table has landed (`ChatRowUIStateStore.FoldEvent`).
    private var foldLanding = ChatCollectionFoldLanding()

    public static let columnIdentifier = NSUserInterfaceItemIdentifier("chat-column")
    public static let rowViewIdentifier = NSUserInterfaceItemIdentifier("chat-row")
    /// Rows within this many viewport heights of the band are measured before they show.
    public static let measureMargin: CGFloat = 1.5
    public static let prefetchRowsPerTick = 2
    public static let prefetchInterval: Duration = .milliseconds(24)

    // MARK: - Lifecycle

    public func makeScrollView() -> ChatTableScrollView {
        let scrollView = ChatTableScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.horizontalScrollElasticity = .none
        // Like the SwiftUI list: AppKit insets the content by the toolbar, so rows scroll beneath it.
        scrollView.automaticallyAdjustsContentInsets = true
        scrollView.wantsLayer = true
        scrollView.contentView.drawsBackground = false
        scrollView.contentView.wantsLayer = true
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true
        scrollView.setAccessibilityIdentifier("chat-message-scroll")

        let table = ChatTableView(frame: scrollView.contentView.bounds)
        let column = NSTableColumn(identifier: Self.columnIdentifier)
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.usesAlternatingRowBackgroundColors = false
        table.gridStyleMask = []
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.allowsMultipleSelection = false
        table.allowsTypeSelect = false
        table.allowsColumnReordering = false
        table.allowsColumnResizing = false
        table.focusRingType = .none
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.usesAutomaticRowHeights = false
        table.floatsGroupRows = false
        table.wantsLayer = true
        table.dataSource = self
        table.delegate = self
        scrollView.documentView = table

        scrollView.onWheel = { [weak self] fingers, momentum in
            self?.handlePhaseInput(.wheel(phase: fingers, momentum: momentum))
        }
        scrollView.onEndLiveResize = { [weak self] in
            guard let self else { return }
            if self.resizeAnchor.extendWindow(at: self.now()) {
                self.scheduleResizeAnchorExpiry()
            }
            self.scheduleMeasurePass()
            self.schedulePrefetch()
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(clipBoundsDidChange), name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        center.addObserver(self, selector: #selector(clipFrameDidChange), name: NSView.frameDidChangeNotification, object: scrollView.contentView)
        center.addObserver(self, selector: #selector(liveScrollDidStart), name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        center.addObserver(self, selector: #selector(liveScrollDidEnd), name: NSScrollView.didEndLiveScrollNotification, object: scrollView)

        self.scrollView = scrollView
        tableView = table
        return scrollView
    }

    public func update(from view: MacChatTableView, environment newEnvironment: EnvironmentValues) {
        rowContent = view.rowContent
        scrollEvents.onScrollPhase = view.onScrollPhase
        scrollEvents.onScrollSample = view.onScrollSample
        scrollEvents.onStreamingGlanceThresholdCrossed = view.onStreamingGlanceThresholdCrossed
        reduceMotion = view.reduceMotion
        if followsBottom != view.followsBottom {
            followsBottom = view.followsBottom
            if !followsBottom { pendingLiveTurnEndBaseline = nil }
            if !resizeAnchor.isStabilizing(at: now()) {
                lastAnchor = captureAnchor()
            }
        }
        environment = newEnvironment
        // A fold made before this table existed is not this table's to land.
        foldLanding.prime(newEnvironment.chatRowUIState?.lastFold?.token)
        let newFingerprint = ChatRowEnvironmentFingerprint(newEnvironment)
        var refreshAll = false
        if newFingerprint != fingerprint {
            refreshAll = fingerprint != nil
            fingerprint = newFingerprint
            environmentGeneration &+= 1
            if refreshAll { heights.invalidateAll() }
        }
        syncContentInsets()
        apply(view.rows, freshIds: view.freshIds, refreshAll: refreshAll)
        if adapter !== view.adapter {
            if let adapter { adapter.detach(self) }
            adapter = view.adapter
            view.adapter.attach(self)
        }
    }

    public func dismantle() {
        NotificationCenter.default.removeObserver(self)
        scrollEvents.cancel()
        wheelIdleTask?.cancel()
        wheelIdleTask = nil
        resizeAnchorExpiryTask?.cancel()
        resizeAnchorExpiryTask = nil
        resizeAnchor.reset()
        tailRoom.reset()
        appliedTailRoomInset = 0
        pendingLiveTurnEndBaseline = nil
        reportedBeyondStreamingGlance = false
        prefetchTask?.cancel()
        prefetchTask = nil
        if let adapter { adapter.detach(self) }
        scrollView?.onWheel = nil
        scrollView?.onEndLiveResize = nil
        tableView?.dataSource = nil
        tableView?.delegate = nil
        pendingHeights.removeAll()
    }

    // MARK: - Rows

    /// Applies a new row list: removes and inserts by id, reloads changed rows in place, measures
    /// the rows near the viewport, and keeps the reader's content where it was.
    public func apply(_ newRows: [ChatTableRow], freshIds: Set<String>, refreshAll: Bool) {
        guard let tableView else {
            rows = newRows
            reindex()
            return
        }
        let update = ChatTableUpdate.between(rows, newRows)
        guard !update.isEmpty || refreshAll else {
            adapter?.hostDidUpdate()
            return
        }
        let wasEmpty = rows.isEmpty
        let oldRows = rows
        let isStructural = !update.removed.isEmpty || !update.inserted.isEmpty || update.requiresFullReload
        let isFresh = wasEmpty || (isStructural && ChatTableRow.isFreshRowSet(old: oldRows, new: newRows))
        let hadLiveTurn = oldRows.contains { $0.kind == .liveTurn }
        let hasLiveTurn = newRows.contains { $0.kind == .liveTurn }
        let liveTurnEnded = ChatStreamTailRoom.shouldAbsorbLiveTurnEnd(
            isStructuralChange: isStructural,
            isFresh: isFresh,
            hadLiveTurn: hadLiveTurn,
            hasLiveTurn: hasLiveTurn
        )
        let liveTurnStarted = isStructural && !isFresh && !hadLiveTurn && hasLiveTurn

        let geometryBefore = tableGeometry
        let tailRoomBefore = tailRoom
        let removedIds = Set(update.removed.compactMap { oldRows.indices.contains($0) ? oldRows[$0].id : nil })
        let reloadedIds = Set(update.reloaded.map { newRows[$0].id })

        // Split code-block fold landing: when expanding/collapsing chunks adds or removes part rows
        // for a chunked code block, pin the block's first-chunk header like `ChatCollectionListCoordinator`.
        let splitFoldBefore: (headerId: String, expanding: Bool, headerMinYBefore: CGFloat, offsetBefore: CGFloat)? = {
            guard !isFresh,
                  let geometryBefore,
                  let fold = environment.chatRowUIState?.lastFold,
                  let headerId = Self.splitFoldHeaderRowId(for: fold, in: oldRows),
                  Self.splitFoldHeaderRowId(for: fold, in: newRows) == headerId,
                  let oldHeaderIdx = indexById[headerId],
                  foldLanding.take(fold.token, isChange: isStructural) else {
                return nil
            }
            return (headerId, fold.expanding, tableView.rect(ofRow: oldHeaderIdx).minY, geometryBefore.originY)
        }()

        let anchor: ChatTableViewportAnchor = isFresh
            ? .none
            : (resizeAnchor.activeTarget(at: now(), removedIds: removedIds).map(viewportAnchor(from:))
                ?? captureAnchor(removedIds: removedIds, resizedIds: reloadedIds))

        let clearedAppliedTailInset = (isFresh || liveTurnStarted) && appliedTailRoomInset > ChatStreamTailRoom.epsilon
        if isFresh {
            cancelResizeAnchor()
            tailRoom.reset()
            appliedTailRoomInset = 0
            pendingLiveTurnEndBaseline = nil
            reportedBeyondStreamingGlance = false
        } else if liveTurnStarted {
            tailRoom.reset()
            appliedTailRoomInset = 0
            pendingLiveTurnEndBaseline = nil
        } else if isStructural && !liveTurnEnded {
            pendingLiveTurnEndBaseline = nil
        }

        rows = newRows
        reindex()
        heights.prune(keeping: Set(indexById.keys))
        for id in reloadedIds { heights.invalidate(id) }

        if update.requiresFullReload {
            tableView.reloadData()
        } else if !update.removed.isEmpty || !update.inserted.isEmpty {
            let fades = !reduceMotion && update.inserted.contains { freshIds.contains(newRows[$0].id) }
            tableView.beginUpdates()
            tableView.removeRows(at: update.removed, withAnimation: [])
            tableView.insertRows(at: update.inserted, withAnimation: fades ? [.effectFade] : [])
            tableView.endUpdates()
        }
        let refreshed = refreshAll ? visibleRowIndexes() : update.reloaded
        for index in refreshed {
            guard let cell = tableView.view(atColumn: 0, row: index, makeIfNecessary: false) as? ChatTableCellView else { continue }
            cell.show(rows[index], generation: environmentGeneration, makeRoot: makeRoot)
        }
        // A first fill lands at the bottom, which measures the tail itself; the viewport still
        // sits at the top here and measuring there would be wasted work on every open.
        var changed = wasEmpty ? IndexSet() : measureRowsNearViewport()
        if refreshAll { changed.formUnion(IndexSet(integersIn: 0..<rows.count)) }
        changed.formUnion(update.reloaded)
        if clearedAppliedTailInset, let spacerIdx = bottomSpacerIndex {
            changed.insert(spacerIdx)
        }
        if !changed.isEmpty, !update.requiresFullReload { tableView.noteHeightOfRows(withIndexesChanged: changed) }
        tableView.tile()

        if !wasEmpty, !isFresh, let contentHeightBefore = geometryBefore?.contentHeight, let geometryAfter = tableGeometry {
            if liveTurnEnded {
                pendingLiveTurnEndBaseline = followsBottom
                    ? (tailRoomBefore, contentHeightBefore, now() + Self.liveTurnEndSettleWindow)
                    : nil
                tailRoom.reconcileLiveTurnEnd(
                    from: tailRoomBefore,
                    isFollowing: followsBottom,
                    contentHeightBefore: contentHeightBefore,
                    contentHeightAfter: geometryAfter.contentHeight,
                    boundsHeight: geometryAfter.boundsHeight,
                    insetTop: geometryAfter.topInset,
                    baseInsetBottom: scrollView?.contentInsets.bottom ?? 0
                )
                syncBottomSpacerHeight()
            } else if followsBottom, tailRoom.reservedBottomInset > 0 {
                tailRoom.consumeGrowth(from: contentHeightBefore, to: geometryAfter.contentHeight)
                syncBottomSpacerHeight()
            }
        }

        if wasEmpty {
            if resizeAnchor.lastWidth == nil, heights.width > 0 {
                _ = resizeAnchor.noteWidth(heights.width, at: now()) { nil }
            }
            // Open on the newest row, as the SwiftUI list's `.defaultScrollAnchor(.bottom, for:
            // .initialOffset)` does; the controller's placement (or a queued command) follows.
            opensAtBottomWhenSized = !scroll(to: .bottom, animated: false)
        } else if let splitFoldBefore,
                  let newHeaderIdx = indexById[splitFoldBefore.headerId],
                  let after = tableGeometry {
            if let target = ChatCollectionCodeFold.landingOffset(
                expanding: splitFoldBefore.expanding,
                headerMinYBefore: splitFoldBefore.headerMinYBefore,
                offsetBefore: splitFoldBefore.offsetBefore,
                headerMinYAfter: tableView.rect(ofRow: newHeaderIdx).minY,
                geometry: ChatCollectionGeometry(
                    contentOffsetY: after.originY,
                    contentHeight: after.contentHeight,
                    boundsHeight: after.boundsHeight,
                    insetTop: after.topInset,
                    insetBottom: after.bottomInset
                )
            ) {
                setOrigin(target, animated: false)
            }
            viewportDidChange()
        } else {
            restore(anchor)
        }
        adapter?.hostDidUpdate()
        schedulePrefetch()
    }

    private static func splitFoldHeaderRowId(
        for fold: ChatRowUIStateStore.FoldEvent,
        in rows: [ChatTableRow]
    ) -> String? {
        rows.first { row in
            guard case let .messagePart(message, _, part, rowKey, _) = row.kind else { return false }
            let scope = rowKey ?? message.sendKey
            guard scope == fold.scope || message.id == fold.scope,
                  let code = part.part.code,
                  code.isFirst else {
                return false
            }
            return HCCodeFold.stateKey(chunkedBlock: code.block) == fold.part
        }?.id
    }

    var bottomSpacerIndex: Int? {
        guard let last = rows.indices.last, rows[last].kind == .bottomSpacer else { return nil }
        return last
    }

    @discardableResult
    public func syncBottomSpacerHeight() -> Bool {
        let target = tailRoom.reservedBottomInset
        guard abs(appliedTailRoomInset - target) > ChatStreamTailRoom.epsilon else { return false }
        appliedTailRoomInset = target
        if let tableView, let spacerIdx = bottomSpacerIndex {
            tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integer: spacerIdx))
            tableView.tile()
        }
        return true
    }

    private func reindex() {
        indexById = Dictionary(rows.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        indexByMessageId = Dictionary(
            rows.enumerated().compactMap { offset, row in row.messageId.map { ($0, offset) } },
            uniquingKeysWith: { first, _ in first }
        )
    }

    public func visibleRowIndexes() -> IndexSet {
        guard let tableView, let scrollView else { return [] }
        let range = tableView.rows(in: scrollView.contentView.bounds)
        guard range.location != NSNotFound, range.length > 0 else { return [] }
        return IndexSet(integersIn: range.location..<min(rows.count, range.location + range.length))
    }

    private func makeRoot(_ row: ChatTableRow) -> AnyView {
        AnyView(ChatTableCellRoot(
            rowId: row.id,
            content: content(for: row),
            spacingBelow: row.spacingBelow,
            environment: environment,
            onHeight: { [weak self] id, height in self?.cellReportedHeight(id, height) }
        ))
    }

    private func content(for row: ChatTableRow) -> AnyView {
        if let fixed = row.fixedHeight {
            return AnyView(Color.clear.frame(height: fixed).accessibilityHidden(true))
        }
        return rowContent(row)
    }

    // MARK: - Heights

    /// A hosted row's content changed height (streaming text, an expanded disclosure, a loaded
    /// image). Reports are applied together on the next run-loop turn, outside SwiftUI's update.
    public func cellReportedHeight(_ id: String, _ height: CGFloat) {
        guard let index = indexById[id], rows[index].fixedHeight == nil else { return }
        pendingHeights[id] = height
        guard !heightFlushScheduled else { return }
        heightFlushScheduled = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated { self?.flushReportedHeights() }
        }
    }

    public func flushReportedHeights() {
        heightFlushScheduled = false
        let reports = pendingHeights
        pendingHeights.removeAll()
        guard let tableView else { return }
        var changed = IndexSet()
        for (id, height) in reports {
            guard let index = indexById[id], heights.store(height, for: id) else { continue }
            changed.insert(index)
        }
        guard !changed.isEmpty else { return }
        if let fold = environment.chatRowUIState?.lastFold,
           let index = changed.first(where: { rows[$0].id == fold.scope || rows[$0].messageId == fold.scope }),
           foldLanding.take(fold.token, isChange: true),
           let headerInRow = fold.headerMinYInRow {
            landFold(expanding: fold.expanding, row: index, headerInRow: headerInRow, changed: changed)
            return
        }
        let resized = Set(changed.map { rows[$0].id })
        let contentHeightBefore = tableGeometry?.contentHeight
        let timestamp = now()
        if let baseline = pendingLiveTurnEndBaseline, !timestamp.isFinite || timestamp >= baseline.expiresAt {
            pendingLiveTurnEndBaseline = nil
        }
        preservingViewport(resizedIds: resized) {
            tableView.noteHeightOfRows(withIndexesChanged: changed)
            if followsBottom, let baseline = pendingLiveTurnEndBaseline {
                tableView.tile()
                if let after = tableGeometry {
                    tailRoom.reconcileLiveTurnEnd(
                        from: baseline.tailRoom,
                        isFollowing: true,
                        contentHeightBefore: baseline.contentHeightBefore,
                        contentHeightAfter: after.contentHeight,
                        boundsHeight: after.boundsHeight,
                        insetTop: after.topInset,
                        baseInsetBottom: scrollView?.contentInsets.bottom ?? 0
                    )
                    _ = syncBottomSpacerHeight()
                }
            } else if followsBottom, tailRoom.reservedBottomInset > 0, let contentHeightBefore {
                tableView.tile()
                if let after = tableGeometry {
                    tailRoom.consumeGrowth(from: contentHeightBefore, to: after.contentHeight)
                    _ = syncBottomSpacerHeight()
                }
            }
        }
    }

    /// A code block in row `row` folded or unfolded (its row changed height): keep the block's
    /// header where `ChatCollectionCodeFold.landingOffset` puts it, as the iOS list does. Without
    /// this a collapse deep inside a block anchored on whatever followed the row, or on nothing.
    public func landFold(expanding: Bool, row: Int, headerInRow: CGFloat, changed: IndexSet) {
        guard let tableView else { return }
        guard let before = tableGeometry else {
            tableView.noteHeightOfRows(withIndexesChanged: changed)
            return
        }
        let headerBefore = tableView.rect(ofRow: row).minY + headerInRow
        tableView.noteHeightOfRows(withIndexesChanged: changed)
        tableView.tile()
        if let after = tableGeometry,
           let target = ChatCollectionCodeFold.landingOffset(
               expanding: expanding, headerMinYBefore: headerBefore, offsetBefore: before.originY,
               headerMinYAfter: tableView.rect(ofRow: row).minY + headerInRow,
               geometry: ChatCollectionGeometry(
                   contentOffsetY: after.originY, contentHeight: after.contentHeight, boundsHeight: after.boundsHeight,
                   insetTop: after.topInset, insetBottom: after.bottomInset
               )
           ) {
            setOrigin(target, animated: false)
        }
        viewportDidChange()
    }

    /// Measures the rows `indexes` that lack a height at the current width; returns the rows
    /// whose height changed. The live turn is measured by its own cell while it has one: the
    /// offscreen copy would show its full text, not what the reveal has reached.
    public func measure(_ indexes: IndexSet) -> IndexSet {
        guard let tableView, heights.width > 0 else { return [] }
        var changed = IndexSet()
        for index in indexes where rows.indices.contains(index) {
            let row = rows[index]
            guard row.isMeasurableOffscreen, !heights.isExact(row.id) else { continue }
            if row.kind == .liveTurn,
               tableView.view(atColumn: 0, row: index, makeIfNecessary: false) != nil,
               heights.height(for: row.id) != nil { continue }
            let height = measurer.height(
                of: rowContent(row),
                spacingBelow: row.spacingBelow,
                width: heights.width,
                environment: environment
            )
            if heights.store(height, for: row.id) { changed.insert(index) }
        }
        return changed
    }

    /// Measures the rows within `measureMargin` viewports of the visible band.
    public func measureRowsNearViewport() -> IndexSet {
        guard let tableView, let geometry = tableGeometry, geometry.viewportHeight > 0 else { return [] }
        let margin = geometry.viewportHeight * Self.measureMargin
        let rect = NSRect(x: 0, y: geometry.visibleTop - margin, width: max(1, tableView.bounds.width), height: geometry.viewportHeight + margin * 2)
        let range = tableView.rows(in: rect)
        guard range.location != NSNotFound, range.length > 0 else { return [] }
        return measure(IndexSet(integersIn: range.location..<min(rows.count, range.location + range.length)))
    }

    /// Measures near the viewport on the next run-loop turn (after scrolling moved it).
    public func scheduleMeasurePass() {
        guard !measurePassScheduled else { return }
        measurePassScheduled = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated { self?.runMeasurePass() }
        }
    }

    private func runMeasurePass() {
        measurePassScheduled = false
        guard let tableView, scrollView?.inLiveResize != true else { return }
        // During a live scroll, rows coming into view report their own height from their cell;
        // measuring them offscreen as well would render them twice within the frame.
        guard phaseTracker.phase == .idle else { return }
        let changed = measureRowsNearViewport()
        guard !changed.isEmpty else { return }
        preservingViewport(resizedIds: Set(changed.map { rows[$0].id })) {
            tableView.noteHeightOfRows(withIndexesChanged: changed)
        }
    }

    /// While the list is idle, measures the remaining rows a few at a time, nearest to the
    /// viewport first, so scrolling into history meets exact heights and the scroll bar is true.
    public func schedulePrefetch() {
        guard prefetchTask == nil else { return }
        prefetchTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let clock = self?.clock else { return }
                try? await clock.sleep(for: Self.prefetchInterval)
                guard let self, !Task.isCancelled else { return }
                guard self.phaseTracker.phase == .idle, self.scrollView?.inLiveResize != true, !self.isAnimatingScroll else { continue }
                if !self.prefetchStep() {
                    self.prefetchTask = nil
                    return
                }
            }
        }
    }

    /// Measures up to `prefetchRowsPerTick` rows; returns whether rows are left to measure.
    private func prefetchStep() -> Bool {
        guard let tableView, heights.width > 0 else { return false }
        let pendingRows = rows.indices.filter { rows[$0].isMeasurableOffscreen && rows[$0].kind != .liveTurn && !heights.isExact(rows[$0].id) }
        guard !pendingRows.isEmpty else { return false }
        let visible = visibleRowIndexes()
        let center = visible.isEmpty ? rows.count - 1 : ((visible.first ?? 0) + (visible.last ?? 0)) / 2
        let batch = pendingRows.sorted { abs($0 - center) < abs($1 - center) }.prefix(Self.prefetchRowsPerTick)
        let changed = measure(IndexSet(batch))
        if !changed.isEmpty {
            preservingViewport(resizedIds: Set(changed.map { rows[$0].id })) {
                tableView.noteHeightOfRows(withIndexesChanged: changed)
            }
        }
        return pendingRows.count > batch.count
    }

    // MARK: - NSTableViewDataSource / NSTableViewDelegate

    public func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    public func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard rows.indices.contains(row) else { return 1 }
        if rows[row].kind == .bottomSpacer {
            return max(1, ChatTableRow.bottomAnchorHeight + appliedTailRoomInset)
        }
        return max(1, heights.resolvedHeight(for: rows[row]))
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let cell = (tableView.makeView(withIdentifier: ChatTableCellView.reuseIdentifier, owner: nil) as? ChatTableCellView)
            ?? ChatTableCellView(frame: .zero)
        cell.show(rows[row], generation: environmentGeneration, makeRoot: makeRoot)
        return cell
    }

    public func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        if let reused = tableView.makeView(withIdentifier: Self.rowViewIdentifier, owner: nil) as? ChatTableRowView {
            return reused
        }
        let rowView = ChatTableRowView()
        rowView.identifier = Self.rowViewIdentifier
        return rowView
    }

    public func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
    public func selectionShouldChange(in tableView: NSTableView) -> Bool { false }
}
#endif
