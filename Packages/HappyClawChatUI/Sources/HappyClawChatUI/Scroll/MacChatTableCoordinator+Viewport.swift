#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
import HappyClawCore
import SwiftUI

/// Viewport side of the table: geometry snapshots, scroll commands, anchoring and scroll events.
extension MacChatTableCoordinator: ChatTableViewportHost {
    public static let scrollAnimationDuration: TimeInterval = 0.26

    // MARK: - Geometry

    public var tableGeometry: ChatTableGeometry? {
        guard let tableView, let scrollView, !rows.isEmpty else { return nil }
        let bounds = scrollView.contentView.bounds
        let insets = scrollView.contentInsets
        var geometry = ChatTableGeometry(
            originY: bounds.minY,
            boundsHeight: bounds.height,
            topInset: insets.top,
            bottomInset: insets.bottom,
            contentHeight: tableView.rect(ofRow: rows.count - 1).maxY
        )
        for (index, rect) in rowRects(in: geometry) {
            guard let msgId = rows[index].messageId else { continue }
            geometry.visibleMessageRows.append(ChatTableGeometry.Row(id: msgId, minY: rect.minY, maxY: rect.maxY))
        }
        return geometry
    }

    /// Rows intersecting the unobscured band, top to bottom.
    private func rowRects(in geometry: ChatTableGeometry) -> [(Int, NSRect)] {
        guard let tableView, geometry.viewportHeight > 0 else { return [] }
        let band = NSRect(x: 0, y: geometry.visibleTop, width: max(1, tableView.bounds.width), height: geometry.viewportHeight)
        let range = tableView.rows(in: band)
        guard range.location != NSNotFound, range.length > 0 else { return [] }
        return (range.location..<min(rows.count, range.location + range.length)).compactMap { index in
            let rect = tableView.rect(ofRow: index)
            guard rect.maxY > geometry.visibleTop, rect.minY < geometry.visibleBottom else { return nil }
            return (index, rect)
        }
    }

    // MARK: - Anchoring

    public func captureAnchor(removedIds: Set<String> = [], resizedIds: Set<String> = []) -> ChatTableViewportAnchor {
        guard let geometry = tableGeometry, geometry.viewportHeight > 0 else { return .none }
        let candidates = rowRects(in: geometry)
            .filter { rows[$0.0].isAnchorCandidate }
            .map { ChatTableGeometry.Row(id: rows[$0.0].id, minY: $0.1.minY, maxY: $0.1.maxY) }
        let first = ChatTableViewportAnchor.anchorRow(
            among: candidates,
            visibleTop: geometry.visibleTop,
            removedIds: removedIds,
            resizedIds: resizedIds
        )
        return .capture(geometry, followsBottom: followsBottom, firstRow: first)
    }

    public func restore(_ anchor: ChatTableViewportAnchor) {
        guard let tableView, let geometry = tableGeometry,
              let originY = anchor.restoredOriginY(in: geometry, rowMinY: { id in
                  self.indexById[id].map { tableView.rect(ofRow: $0).minY }
              })
        else {
            viewportDidChange()
            return
        }
        setOrigin(originY, animated: false)
        viewportDidChange()
    }

    /// Runs a change to rows or heights and keeps what the reader sees in place.
    public func preservingViewport(removedIds: Set<String> = [], resizedIds: Set<String> = [], _ change: () -> Void) {
        let anchor = captureAnchor(removedIds: removedIds, resizedIds: resizedIds)
        change()
        tableView?.tile()
        restore(anchor)
    }

    /// AppKit adjusts the toolbar inset on its own (window layout, toolbar shown or hidden):
    /// keep the reader's content in place when it does.
    public func syncContentInsets() {
        guard let scrollView else { return }
        let inset = scrollView.contentInsets.top
        guard abs(inset - lastTopInset) >= 0.5 else { return }
        lastTopInset = inset
        restore(lastAnchor)
    }

    // MARK: - Commands

    public func scroll(to target: ChatTableScrollTarget, animated: Bool) -> Bool {
        guard let tableView, let scrollView, !rows.isEmpty, heights.width > 0,
              scrollView.contentView.bounds.height > 0 else { return false }
        switch target {
        case .bottom:
            measureTail()
            tableView.tile()
            guard let geometry = tableGeometry else { return false }
            setOrigin(geometry.bottomOriginY, animated: animated)
        case let .row(id, anchor):
            guard let index = indexById[id] ?? indexByMessageId[id] else { return false }
            measureAround(index, anchor: anchor)
            tableView.tile()
            guard let geometry = tableGeometry else { return false }
            let rect = tableView.rect(ofRow: index)
            setOrigin(geometry.originY(forRowMinY: rect.minY, maxY: rect.maxY, anchor: anchor), animated: animated)
        }
        viewportDidChange()
        return true
    }

    public func reloadSurface() {
        guard let tableView else { return }
        let anchor = captureAnchor()
        heights.removeAll()
        tableView.reloadData()
        _ = measureRowsNearViewport()
        tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
        tableView.tile()
        restore(anchor)
        schedulePrefetch()
    }

    /// Measures from the last row up until one and a half viewports are exact, so a landing at
    /// the bottom shows final heights.
    private func measureTail() {
        guard let geometry = tableGeometry else { return }
        var covered: CGFloat = 0
        var indexes = IndexSet()
        for index in rows.indices.reversed() {
            indexes.insert(index)
            covered += heights.resolvedHeight(for: rows[index])
            if covered >= geometry.viewportHeight * Self.measureMargin { break }
        }
        let changed = measure(indexes)
        if !changed.isEmpty { tableView?.noteHeightOfRows(withIndexesChanged: changed) }
    }

    /// Measures the target row and one viewport on the side the anchor puts on screen.
    private func measureAround(_ index: Int, anchor: ChatScrollAnchor) {
        guard let geometry = tableGeometry else { return }
        let span = geometry.viewportHeight
        var indexes = IndexSet(integer: index)
        func extend(_ order: some Sequence<Int>, limit: CGFloat) {
            var covered: CGFloat = 0
            for neighbor in order where rows.indices.contains(neighbor) {
                indexes.insert(neighbor)
                covered += heights.resolvedHeight(for: rows[neighbor])
                if covered >= limit { break }
            }
        }
        switch anchor {
        case .top:
            extend((index + 1)..<rows.count, limit: span)
        case .bottom:
            extend(stride(from: index - 1, through: 0, by: -1), limit: span)
        case .center:
            extend((index + 1)..<rows.count, limit: span / 2)
            extend(stride(from: index - 1, through: 0, by: -1), limit: span / 2)
        }
        let changed = measure(indexes)
        if !changed.isEmpty { tableView?.noteHeightOfRows(withIndexesChanged: changed) }
    }

    public func setOrigin(_ originY: CGFloat, animated: Bool) {
        guard let scrollView else { return }
        let clip = scrollView.contentView
        let target = NSPoint(x: clip.bounds.origin.x, y: originY)
        if animated {
            isAnimatingScroll = true
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.scrollAnimationDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                clip.animator().setBoundsOrigin(target)
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let scrollView = self.scrollView else { return }
                    self.isAnimatingScroll = false
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                    self.viewportDidChange()
                }
            }
            return
        }
        guard abs(clip.bounds.origin.y - originY) >= 0.25 || isAnimatingScroll else { return }
        if isAnimatingScroll {
            // Supersede the running animation instead of fighting its next frame.
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                clip.animator().setBoundsOrigin(target)
            }
            isAnimatingScroll = false
        } else {
            clip.setBoundsOrigin(target)
        }
        scrollView.reflectScrolledClipView(clip)
    }

    // MARK: - Events

    @objc public func clipBoundsDidChange() {
        syncContentInsets()
        viewportDidChange()
        scheduleMeasurePass()
    }

    @objc public func clipFrameDidChange() {
        guard let tableView, let scrollView else { return }
        let anchor = lastAnchor
        lastTopInset = scrollView.contentInsets.top
        let width = scrollView.contentView.bounds.width
        if abs(tableView.frame.width - width) >= 0.5 {
            tableView.setFrameSize(NSSize(width: width, height: tableView.frame.height))
            tableView.sizeLastColumnToFit()
        }
        if heights.setWidth(width), !rows.isEmpty {
            // Rows keep their provisional heights; cells on screen report the new ones.
            if !scrollView.inLiveResize { _ = measureRowsNearViewport() }
            tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
            schedulePrefetch()
        }
        tableView.tile()
        restore(anchor)
        if opensAtBottomWhenSized, scroll(to: .bottom, animated: false) {
            opensAtBottomWhenSized = false
        }
        adapter?.hostDidUpdate()
    }

    @objc public func liveScrollDidStart() {
        handlePhaseInput(.liveScrollStarted)
    }

    @objc public func liveScrollDidEnd() {
        handlePhaseInput(.liveScrollEnded)
    }

    public func handlePhaseInput(_ input: ChatTableScrollPhaseTracker.Input) {
        if let change = phaseTracker.handle(input) {
            scrollEvents.phaseChanged(old: change.old, new: change.new)
            if change.new == .idle {
                scheduleMeasurePass()
                schedulePrefetch()
            }
        }
        if case .wheel = input {
            wheelIdleTask?.cancel()
            wheelIdleTask = nil
            guard phaseTracker.needsWheelIdleTimer else { return }
            let clock = clock
            wheelIdleTask = Task { @MainActor [weak self] in
                try? await clock.sleep(for: ChatTableScrollPhaseTracker.wheelIdleDelay)
                guard !Task.isCancelled else { return }
                self?.handlePhaseInput(.wheelIdle)
            }
        }
    }

    /// Records where the reader is and tells the chat view what changed (top bar, bottom bucket)
    /// on the next run-loop turn (`ChatScrollEventRelay`).
    public func viewportDidChange() {
        guard let geometry = tableGeometry else { return }
        lastAnchor = captureAnchor()
        let sample = ScrollSample(geometry)
        guard sample != lastSample else { return }
        lastSample = sample
        scrollEvents.sampleChanged(sample)
    }
}
#endif
