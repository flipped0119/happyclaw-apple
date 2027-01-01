#if canImport(UIKit)
import HappyClawCore
import UIKit

extension SidebarSwipeCollapseBridge.Control {
    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard isInteractiveEnabled,
              activeDrag == nil,
              let split = attachedSplit,
              let hostView = gestureHostView,
              hostView.window != nil,
              hostView.bounds.width > 0,
              split.presentedViewController == nil,
              split.parent?.presentedViewController == nil else {
            return false
        }

        let point = touch.location(in: hostView)
        let isRTL = hostView.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let logicalX = isRTL ? (hostView.bounds.width - point.x) : point.x
        let policy = currentPolicy(containerWidth: hostView.bounds.width)
        let sidebarShown = !isCollapsed && split.displayMode != .secondaryOnly
        let insideHorizontalScroll = isPointInsideHorizontalScrollContainer(
            point,
            startingAt: touch.view,
            in: hostView
        )

        if recognizer === openPan {
            guard !sidebarShown else { return false }
            let hostIncludesRail = hostView !== split.view
            return policy.shouldReceiveOpenTouch(
                startX: logicalX,
                hasLeadingRail: isCollapsed && hostIncludesRail,
                canGoBack: detailCanGoBack(in: split),
                isInsideHorizontalScrollContainer: insideHorizontalScroll
            )
        }

        guard recognizer === closePan, sidebarShown else { return false }
        let currentWidth = resolvedSidebarWidth(split: split)
        let overSwipeableRow = isPointOverSwipeableListRow(
            point,
            startingAt: touch.view,
            in: hostView
        )
        return policy.shouldReceiveCloseTouch(
            startX: logicalX,
            currentSidebarWidth: currentWidth,
            isOverSwipeableRow: overSwipeableRow,
            isInsideHorizontalScrollContainer: insideHorizontalScroll
        )
    }

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard isInteractiveEnabled,
              activeDrag == nil,
              let split = attachedSplit,
              let hostView = gestureHostView,
              hostView.window != nil,
              hostView.bounds.width > 0,
              split.presentedViewController == nil,
              split.parent?.presentedViewController == nil,
              let pan = recognizer as? UIPanGestureRecognizer else {
            return false
        }

        let velocity = pan.velocity(in: hostView)
        let translation = pan.translation(in: hostView)
        let location = pan.location(in: hostView)
        let startPoint = CGPoint(x: location.x - translation.x, y: location.y - translation.y)
        let startX = startPoint.x
        let isRTL = hostView.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let logicalStartX = isRTL ? (hostView.bounds.width - startX) : startX
        let logicalVx = isRTL ? -velocity.x : velocity.x

        let policy = currentPolicy(containerWidth: hostView.bounds.width)
        let sidebarShown = !isCollapsed && split.displayMode != .secondaryOnly
        let insideHorizontalScroll = isPointInsideHorizontalScrollContainer(
            startPoint,
            startingAt: nil,
            in: hostView
        )

        if recognizer === openPan {
            guard !sidebarShown else { return false }
            let hostIncludesRail = hostView !== split.view
            return policy.shouldBeginOpenDrag(
                startX: logicalStartX,
                vx: logicalVx,
                vy: velocity.y,
                hasLeadingRail: isCollapsed && hostIncludesRail,
                canGoBack: detailCanGoBack(in: split),
                isInsideHorizontalScrollContainer: insideHorizontalScroll
            )
        }

        guard recognizer === closePan, sidebarShown else { return false }
        let currentWidth = resolvedSidebarWidth(split: split)
        let beside = Self.isBeside(split)
        let overSwipeableRow = isPointOverSwipeableListRow(
            startPoint,
            startingAt: nil,
            in: hostView
        )
        return policy.shouldBeginCloseDrag(
            startX: logicalStartX,
            currentSidebarWidth: currentWidth,
            vx: logicalVx,
            vy: velocity.y,
            beside: beside,
            isOverSwipeableRow: overSwipeableRow,
            isInsideHorizontalScrollContainer: insideHorizontalScroll
        )
    }

    func gestureRecognizer(
        _ recognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy other: UIGestureRecognizer
    ) -> Bool {
        guard isInteractiveEnabled,
              let hostView = gestureHostView,
              recognizer === openPan || recognizer === closePan,
              recognizer.numberOfTouches > 0,
              other !== openPan,
              other !== closePan,
              other is UIPanGestureRecognizer,
              let otherView = other.view else {
            return false
        }
        // Never delay system screen-edge gestures (e.g. detail navigation interactive pop).
        if other is UIScreenEdgePanGestureRecognizer {
            return false
        }
        // Never stall nested horizontal scroll views (code blocks, tables, horizontal carousels).
        if let scrollView = otherView as? UIScrollView, Self.isHorizontallyScrollable(scrollView) {
            return false
        }
        return otherView.isDescendant(of: hostView)
    }

    private func isPointOverSwipeableListRow(
        _ point: CGPoint,
        startingAt initialView: UIView?,
        in hostView: UIView
    ) -> Bool {
        var current = initialView ?? hostView.hitTest(point, with: nil)
        while let view = current, view !== hostView {
            if view is UICollectionViewCell || view is UITableViewCell {
                return true
            }
            current = view.superview
        }
        return false
    }

    private func isPointInsideHorizontalScrollContainer(
        _ point: CGPoint,
        startingAt initialView: UIView?,
        in hostView: UIView
    ) -> Bool {
        var current = initialView ?? hostView.hitTest(point, with: nil)
        while let view = current, view !== hostView {
            if view is UISlider {
                return true
            }
            if let scrollView = view as? UIScrollView, Self.isHorizontallyScrollable(scrollView) {
                return true
            }
            current = view.superview
        }
        return false
    }

    private static func isHorizontallyScrollable(_ scrollView: UIScrollView) -> Bool {
        guard scrollView.isScrollEnabled else { return false }
        let horizontalInset = scrollView.adjustedContentInset.left + scrollView.adjustedContentInset.right
        let scrollableWidth = scrollView.contentSize.width + horizontalInset
        return scrollableWidth > scrollView.bounds.width + 1 || scrollView.alwaysBounceHorizontal
    }

    private func detailCanGoBack(in split: UISplitViewController) -> Bool {
        guard let detail = split.viewController(for: .secondary),
              let detailRootView = detail.viewIfLoaded else { return false }
        var stack: [UIViewController] = [detail]
        while let next = stack.popLast() {
            if let nav = next as? UINavigationController,
               nav.viewControllers.count > 1,
               let navView = nav.viewIfLoaded,
               navView.window != nil,
               Self.isViewVisibleInHierarchy(navView, upTo: detailRootView) {
                return true
            }
            stack.append(contentsOf: next.children)
        }
        return false
    }

    /// Rejects kept-alive inactive `HCSectionStack` tabs (which hide via `.opacity(0)` /
    /// `.allowsHitTesting(false)` / `.disabled(true)`) so an inactive section's pushed route
    /// never blocks leading-edge sidebar expansion in the active section.
    private static func isViewVisibleInHierarchy(_ view: UIView, upTo root: UIView) -> Bool {
        var current: UIView? = view
        while let candidate = current {
            if candidate.isHidden || candidate.alpha <= 0.01 || candidate.layer.opacity <= 0.01 || !candidate.isUserInteractionEnabled {
                return false
            }
            if candidate === root {
                return true
            }
            current = candidate.superview
        }
        return true
    }
}
#endif
