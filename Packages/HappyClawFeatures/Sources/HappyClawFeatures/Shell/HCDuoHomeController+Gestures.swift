#if canImport(UIKit)
import HappyClawCore
import UIKit

extension HCDuoHomeController: UIGestureRecognizerDelegate {
    // MARK: - Interactive 120Hz Drawer Drag Gestures

    func installPrimaryInteractivePopDelegate() {
        primaryNav.loadViewIfNeeded()
        let delegate = HCNavigationInteractivePopDelegate(navigationController: primaryNav)
        primaryInteractivePopDelegate = delegate
        primaryNav.interactivePopGestureRecognizer?.delegate = delegate
        primaryNav.interactivePopGestureRecognizer?.isEnabled = true
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            primaryNav.interactiveContentPopGestureRecognizer?.delegate = delegate
            primaryNav.interactiveContentPopGestureRecognizer?.isEnabled = true
        }
        #endif
    }

    func installDrawerGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleScrimTap))
        scrimView.addGestureRecognizer(tap)
        scrimTap = tap

        let openPan = UIPanGestureRecognizer(target: self, action: #selector(handleDrawerPan(_:)))
        openPan.maximumNumberOfTouches = 1
        openPan.delegate = self
        view.addGestureRecognizer(openPan)
        openEdgePan = openPan

        let closePan = UIPanGestureRecognizer(target: self, action: #selector(handleDrawerPan(_:)))
        closePan.maximumNumberOfTouches = 1
        closePan.delegate = self
        view.addGestureRecognizer(closePan)
        closeDrawerPan = closePan
    }

    @objc private func handleScrimTap() {
        guard !isUsingBookArrangement, isDrawerVisuallyOpen, activeDrawerDragOpening == nil else { return }
        applyDrawerVisualState(open: false, animated: true)
        notifySidebarCollapsedChanged(true)
    }

    @objc private func handleDrawerPan(_ pan: UIPanGestureRecognizer) {
        guard !isUsingBookArrangement else { return }
        let isRTL = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let drawerWidth = max(1, drawerOpenFrame().width)

        switch pan.state {
        case .began:
            let opening = (pan === openEdgePan)
            activeDrawerDragOpening = opening
            activeDrawerDragProgress = opening ? 0 : 1
            scrimView.isHidden = false
            drawerShadowView.isHidden = false
            if opening {
                // Resume the suspended sidebar feed immediately so the user drags out live sessions,
                // never a stale pre-collapse snapshot.
                onDrawerInteractiveRevealChange?(true)
            }
            applyDrawerDragProgress(activeDrawerDragProgress)
        case .changed:
            guard let opening = activeDrawerDragOpening else { return }
            let rawDx = pan.translation(in: view).x
            let logicalDx = isRTL ? -rawDx : rawDx
            let base: CGFloat = opening ? 0 : 1
            let progress = min(max(base + logicalDx / drawerWidth, 0), 1)
            activeDrawerDragProgress = progress
            applyDrawerDragProgress(progress)
        case .ended:
            guard let wasOpening = activeDrawerDragOpening else { return }
            let rawVx = pan.velocity(in: view).x
            let logicalVx = isRTL ? -rawVx : rawVx
            let progress = activeDrawerDragProgress
            activeDrawerDragOpening = nil
            let shouldOpen = HCDuoHomeLayoutPolicy.drawerShouldSettleOpen(
                progress: progress,
                logicalVelocity: logicalVx
            )
            let remaining = max(0.08, shouldOpen ? (1 - progress) : progress)
            let springVelocity = abs(logicalVx) / (remaining * drawerWidth)
            applyDrawerVisualState(open: shouldOpen, animated: true, initialVelocity: springVelocity)
            if wasOpening, !shouldOpen {
                onDrawerInteractiveRevealChange?(false)
            } else if wasOpening, shouldOpen {
                // Once SwiftUI commits `isSidebarCollapsed = false`, clear the transient drag-reveal flag.
                DispatchQueue.main.async { [weak self] in
                    self?.onDrawerInteractiveRevealChange?(false)
                }
            }
            notifySidebarCollapsedChanged(!shouldOpen)
        case .cancelled, .failed:
            cancelActiveDrawerDrag()
        default:
            break
        }
    }

    func applyDrawerDragProgress(_ progress: CGFloat) {
        let clamped = min(max(progress, 0), 1)
        let closedTx = drawerClosedTranslationX(drawerWidth: drawerOpenFrame().width)
        drawerShadowView.transform = CGAffineTransform(translationX: closedTx * (1 - clamped), y: 0)
        scrimView.alpha = targetScrimAlpha * clamped
    }

    func cancelActiveDrawerDrag() {
        guard let wasOpening = activeDrawerDragOpening else { return }
        activeDrawerDragOpening = nil
        if wasOpening {
            onDrawerInteractiveRevealChange?(false)
        }
        applyDrawerVisualState(open: !configuration.isSidebarCollapsed, animated: true)
    }

    private func notifySidebarCollapsedChanged(_ collapsed: Bool) {
        guard collapsed != configuration.isSidebarCollapsed else { return }
        DispatchQueue.main.async { [weak self] in
            self?.onSidebarCollapsedChange?(collapsed)
        }
    }

    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard !isUsingBookArrangement,
              activeDrawerDragOpening == nil,
              view.window != nil,
              view.bounds.width > 0,
              presentedViewController == nil,
              parent?.presentedViewController == nil else {
            return false
        }

        let point = touch.location(in: view)
        let isRTL = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let logicalX = isRTL ? (view.bounds.width - point.x) : point.x

        if recognizer === openEdgePan {
            guard !isDrawerVisuallyOpen,
                  logicalX <= HCDuoHomeLayoutPolicy.drawerOpenEdgeZoneWidth,
                  !detailCanGoBack(),
                  !isPointInsideHorizontalScrollContainer(point, startingAt: touch.view) else {
                return false
            }
            return true
        }

        guard recognizer === closeDrawerPan, isDrawerVisuallyOpen else { return false }
        if isPointInsideHorizontalScrollContainer(point, startingAt: touch.view) {
            return false
        }
        let openFrame = drawerOpenFrame()
        let trailingEdgeLogicalX = openFrame.width + HCDuoHomeLayoutPolicy.drawerEdgeInset
        if logicalX > trailingEdgeLogicalX {
            // Anywhere on the scrim accepts a close drag.
            return true
        }
        // When a navigation destination is pushed inside the floating drawer (e.g. Workspaces, FLP-561),
        // yield the drawer's leading pop-edge zone to the interactive swipe-back gesture.
        if primaryCanGoBack() {
            let leadingPopEdgeEnd = HCDuoHomeLayoutPolicy.drawerEdgeInset
                + HCDuoHomeLayoutPolicy.drawerOpenEdgeZoneWidth
            if logicalX <= leadingPopEdgeEnd {
                return false
            }
        }
        // Inside the drawer (including its trailing edge where iOS trailing `.swipeActions` begin),
        // yield to swipeable list rows so session row actions are never hijacked.
        return !isPointOverSwipeableListRow(point, startingAt: touch.view)
    }

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard let pan = recognizer as? UIPanGestureRecognizer,
              !isUsingBookArrangement else {
            return false
        }
        let velocity = pan.velocity(in: view)
        let isRTL = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let logicalVx = isRTL ? -velocity.x : velocity.x
        guard abs(logicalVx) > abs(velocity.y) * 1.35 else { return false }
        if recognizer === openEdgePan {
            return !isDrawerVisuallyOpen && logicalVx > 0
        }
        if recognizer === closeDrawerPan {
            return isDrawerVisuallyOpen && logicalVx < 0
        }
        return false
    }

    func gestureRecognizer(
        _ recognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy other: UIGestureRecognizer
    ) -> Bool {
        guard !isUsingBookArrangement,
              recognizer === openEdgePan || recognizer === closeDrawerPan,
              recognizer.numberOfTouches > 0,
              other !== openEdgePan,
              other !== closeDrawerPan,
              other is UIPanGestureRecognizer,
              !(other is UIScreenEdgePanGestureRecognizer),
              let otherView = other.view else {
            return false
        }
        if let scrollView = otherView as? UIScrollView, Self.isHorizontallyScrollable(scrollView) {
            return false
        }
        if isPrimaryInteractivePopGesture(other) {
            return false
        }
        return otherView.isDescendant(of: view)
    }

    func primaryCanGoBack() -> Bool {
        guard let primaryRootView = primaryNav.viewIfLoaded else { return false }
        if primaryNav.viewControllers.count > 1 {
            return true
        }
        var stack: [UIViewController] = [primaryNav]
        while let next = stack.popLast() {
            if let nav = next as? UINavigationController,
               nav !== primaryNav,
               nav.viewControllers.count > 1,
               let navView = nav.viewIfLoaded,
               navView.window != nil,
               Self.isViewInteractiveVisibleInHierarchy(navView, upTo: primaryRootView) {
                return true
            }
            stack.append(contentsOf: next.children)
        }
        return false
    }

    func isPrimaryInteractivePopGesture(_ recognizer: UIGestureRecognizer) -> Bool {
        var stack: [UIViewController] = [primaryNav]
        while let next = stack.popLast() {
            if let nav = next as? UINavigationController {
                if nav.interactivePopGestureRecognizer === recognizer {
                    return true
                }
                #if compiler(>=6.2)
                if #available(iOS 26.0, *), nav.interactiveContentPopGestureRecognizer === recognizer {
                    return true
                }
                #endif
            }
            stack.append(contentsOf: next.children)
        }
        return false
    }

    private func detailCanGoBack() -> Bool {
        guard let detailRootView = secondaryNav.viewIfLoaded else { return false }
        var stack: [UIViewController] = [secondaryNav]
        while let next = stack.popLast() {
            if let nav = next as? UINavigationController,
               nav !== secondaryNav,
               nav.viewControllers.count > 1,
               let navView = nav.viewIfLoaded,
               navView.window != nil,
               Self.isViewInteractiveVisibleInHierarchy(navView, upTo: detailRootView) {
                return true
            }
            stack.append(contentsOf: next.children)
        }
        return false
    }

    private func isPointOverSwipeableListRow(_ point: CGPoint, startingAt initialView: UIView?) -> Bool {
        var current = initialView ?? view.hitTest(point, with: nil)
        while let candidate = current, candidate !== view {
            if candidate is UICollectionViewCell || candidate is UITableViewCell {
                return true
            }
            current = candidate.superview
        }
        return false
    }

    private func isPointInsideHorizontalScrollContainer(_ point: CGPoint, startingAt initialView: UIView?) -> Bool {
        var current = initialView ?? view.hitTest(point, with: nil)
        while let candidate = current, candidate !== view {
            if candidate is UISlider { return true }
            if let scrollView = candidate as? UIScrollView, Self.isHorizontallyScrollable(scrollView) {
                return true
            }
            current = candidate.superview
        }
        return false
    }

    private static func isHorizontallyScrollable(_ scrollView: UIScrollView) -> Bool {
        guard scrollView.isScrollEnabled else { return false }
        let horizontalInset = scrollView.adjustedContentInset.left + scrollView.adjustedContentInset.right
        return (scrollView.contentSize.width + horizontalInset) > scrollView.bounds.width + 1
            || scrollView.alwaysBounceHorizontal
    }

    private static func isViewInteractiveVisibleInHierarchy(_ candidateView: UIView, upTo root: UIView) -> Bool {
        var current: UIView? = candidateView
        while let node = current {
            if node.isHidden || node.alpha <= 0.01 || node.layer.opacity <= 0.01 || !node.isUserInteractionEnabled {
                return false
            }
            if node === root { return true }
            current = node.superview
        }
        return true
    }
}
#endif
