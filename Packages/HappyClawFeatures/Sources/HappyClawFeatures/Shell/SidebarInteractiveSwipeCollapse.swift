import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
#if canImport(UIKit)
import UIKit
#endif

extension View {
    /// Attaches an interactive, zero-reflow sidebar swipe-to-collapse and leading-edge swipe-to-expand
    /// gesture layer to the unified regular `NavigationSplitView` shell on UIKit platforms.
    func hcSidebarInteractiveSwipeCollapse(
        isEnabled: Bool,
        isCollapsed: Bool,
        minSidebarWidth: CGFloat,
        maxSidebarWidth: CGFloat,
        preferredSidebarWidth: CGFloat,
        railWidth: CGFloat,
        accentColor: Color,
        sidebarSurfaceColor: Color,
        onCollapse: @escaping @MainActor () -> Void,
        onExpand: @escaping @MainActor () -> Void,
        onCommitWidth: @escaping @MainActor (CGFloat) -> Void
    ) -> some View {
        #if canImport(UIKit)
        background {
            SidebarSwipeCollapseBridge(
                isEnabled: isEnabled,
                isCollapsed: isCollapsed,
                minSidebarWidth: minSidebarWidth,
                maxSidebarWidth: maxSidebarWidth,
                preferredSidebarWidth: preferredSidebarWidth,
                railWidth: railWidth,
                accentColor: accentColor,
                sidebarSurfaceColor: sidebarSurfaceColor,
                onCollapse: onCollapse,
                onExpand: onExpand,
                onCommitWidth: onCommitWidth
            )
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        #else
        self
        #endif
    }
}

#if canImport(UIKit)

/// Bridges `UISplitViewController` into a snapshot-overlay gesture controller so dragging the sidebar
/// divider or non-row sidebar chrome never triggers per-frame SwiftUI layout reflows.
private struct SidebarSwipeCollapseBridge: UIViewControllerRepresentable {
    let isEnabled: Bool
    let isCollapsed: Bool
    let minSidebarWidth: CGFloat
    let maxSidebarWidth: CGFloat
    let preferredSidebarWidth: CGFloat
    let railWidth: CGFloat
    let accentColor: Color
    let sidebarSurfaceColor: Color
    let onCollapse: @MainActor () -> Void
    let onExpand: @MainActor () -> Void
    let onCommitWidth: @MainActor (CGFloat) -> Void

    func makeUIViewController(context: Context) -> Control {
        Control()
    }

    func updateUIViewController(_ control: Control, context: Context) {
        control.isInteractiveEnabled = isEnabled
        control.isCollapsed = isCollapsed
        control.minSidebarWidth = minSidebarWidth
        control.maxSidebarWidth = maxSidebarWidth
        control.preferredSidebarWidth = preferredSidebarWidth
        control.railWidth = railWidth
        control.accentUIColor = UIColor(accentColor)
        control.sidebarSurfaceUIColor = UIColor(sidebarSurfaceColor)
        control.onCollapse = onCollapse
        control.onExpand = onExpand
        control.onCommitWidth = onCommitWidth
        control.scheduleSyncAttachment()
    }

    @MainActor
    final class Control: UIViewController, UIGestureRecognizerDelegate {
        var isInteractiveEnabled = false
        var isCollapsed = false
        var minSidebarWidth: CGFloat = HCSidebarInteractiveDragPolicy.defaultMinWidth
        var maxSidebarWidth: CGFloat = HCSidebarInteractiveDragPolicy.defaultMaxWidth
        var preferredSidebarWidth: CGFloat = HCSidebarInteractiveDragPolicy.defaultSidebarWidth
        var railWidth: CGFloat = HCSidebarInteractiveDragPolicy.defaultRailWidth
        var accentUIColor: UIColor = .tintColor
        var sidebarSurfaceUIColor: UIColor = .secondarySystemGroupedBackground
        var onCollapse: @MainActor () -> Void = {}
        var onExpand: @MainActor () -> Void = {}
        var onCommitWidth: @MainActor (CGFloat) -> Void = { _ in }

        private weak var attachedSplit: UISplitViewController?
        private weak var gestureHostView: UIView?
        private var openPan: UIPanGestureRecognizer?
        private var closePan: UIPanGestureRecognizer?
        private var activeDrag: ActiveDrag?
        private var savedSplitGestureState: (
            presentsWithGesture: Bool,
            displayModeButtonVisibility: UISplitViewController.DisplayModeButtonVisibility
        )?
        private var hasPendingAttachmentSync = false
        private var attachmentGeneration: UInt64 = 0

        private struct SnapshotStrip {
            let container: UIView
            let image: UIView
            let sourceRange: ClosedRange<CGFloat>
        }

        private struct ActiveDrag {
            let opening: Bool
            let beside: Bool
            let isRTL: Bool
            let startWidth: CGFloat
            let policy: HCSidebarInteractiveDragPolicy
            let overlay: UIView
            let pageStrip: SnapshotStrip
            let sidebarStrip: SnapshotStrip?
            let openPreviewStrip: UIView?
            let dimView: UIView?
            let blurView: UIVisualEffectView?
            let collapseScrim: UIView
            let collapseIcon: UIImageView
            let guideLine: UIView
            let guidePill: UIView
            var collapseArmed: Bool
            var line: CGFloat
        }

        override func loadView() {
            let empty = UIView()
            empty.isUserInteractionEnabled = false
            empty.backgroundColor = .clear
            view = empty
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            if parent == nil {
                hasPendingAttachmentSync = false
                tearDownDragOverlay()
                uninstallRecognizers()
            } else {
                scheduleSyncAttachment()
            }
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            scheduleSyncAttachment()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            tearDownDragOverlay()
        }

        /// Coalesces recognizer installation and `UISplitViewController.presentsWithGesture` updates
        /// onto the next main run-loop turn so we never mutate the enclosing `UISplitViewController`
        /// synchronously inside its own `_performLayoutForSplitViewControllerColumn:layout:` pass.
        func scheduleSyncAttachment() {
            guard !hasPendingAttachmentSync else { return }
            hasPendingAttachmentSync = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.hasPendingAttachmentSync = false
                self.syncAttachment()
            }
        }

        private func syncAttachment() {
            guard parent != nil,
                  view.window != nil,
                  let split = splitViewController else { return }
            let targetHost = split.parent?.view ?? split.view
            guard let targetHost, targetHost.window != nil else { return }

            if attachedSplit !== split || gestureHostView !== targetHost {
                installRecognizers(on: targetHost, split: split)
            }

            if isInteractiveEnabled {
                if savedSplitGestureState == nil {
                    savedSplitGestureState = (split.presentsWithGesture, split.displayModeButtonVisibility)
                }
                // Preserve the native sidebar toggle button when replacing UIKit's default swipe gesture:
                // UIKit hides the display-mode button whenever `presentsWithGesture == false` under `.automatic`.
                if split.displayModeButtonVisibility == .automatic {
                    split.displayModeButtonVisibility = .always
                }
                if split.presentsWithGesture {
                    split.presentsWithGesture = false
                }
            } else {
                tearDownDragOverlay()
                if let saved = savedSplitGestureState {
                    split.presentsWithGesture = saved.presentsWithGesture
                    split.displayModeButtonVisibility = saved.displayModeButtonVisibility
                    savedSplitGestureState = nil
                }
            }
        }

        private func installRecognizers(on hostView: UIView, split: UISplitViewController) {
            let sameSplit = attachedSplit === split
            let preservedState = sameSplit ? savedSplitGestureState : nil
            uninstallRecognizers(restoreSplitState: !sameSplit)
            attachmentGeneration &+= 1
            attachedSplit = split
            gestureHostView = hostView
            if sameSplit {
                savedSplitGestureState = preservedState
            }

            let open = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            open.maximumNumberOfTouches = 1
            open.delegate = self

            let close = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            close.maximumNumberOfTouches = 1
            close.delegate = self

            hostView.addGestureRecognizer(open)
            hostView.addGestureRecognizer(close)
            openPan = open
            closePan = close
        }

        private func uninstallRecognizers(restoreSplitState: Bool = true) {
            if let openPan {
                openPan.view?.removeGestureRecognizer(openPan)
            }
            if let closePan {
                closePan.view?.removeGestureRecognizer(closePan)
            }
            attachmentGeneration &+= 1
            let generation = attachmentGeneration
            if restoreSplitState, let split = attachedSplit, let saved = savedSplitGestureState {
                DispatchQueue.main.async { [weak self, weak split] in
                    guard let split else { return }
                    if let self, self.attachmentGeneration != generation && self.attachedSplit === split {
                        return
                    }
                    split.presentsWithGesture = saved.presentsWithGesture
                    split.displayModeButtonVisibility = saved.displayModeButtonVisibility
                }
            }
            savedSplitGestureState = nil
            openPan = nil
            closePan = nil
            gestureHostView = nil
            attachedSplit = nil
        }

        private func tearDownDragOverlay() {
            activeDrag?.overlay.removeFromSuperview()
            activeDrag = nil
        }

        // MARK: - UIGestureRecognizerDelegate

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
            let startX = location.x - translation.x
            let startY = location.y - translation.y
            let isRTL = hostView.effectiveUserInterfaceLayoutDirection == .rightToLeft
            let logicalStartX = isRTL ? (hostView.bounds.width - startX) : startX
            let logicalVx = isRTL ? -velocity.x : velocity.x

            let policy = currentPolicy(containerWidth: hostView.bounds.width)
            let sidebarShown = !isCollapsed && split.displayMode != .secondaryOnly

            if recognizer === openPan {
                guard !sidebarShown else { return false }
                let hostIncludesRail = hostView !== split.view
                return policy.shouldBeginOpenDrag(
                    startX: logicalStartX,
                    vx: logicalVx,
                    vy: velocity.y,
                    hasLeadingRail: isCollapsed && hostIncludesRail,
                    canGoBack: detailCanGoBack(in: split)
                )
            }

            guard recognizer === closePan, sidebarShown else { return false }
            let currentWidth = resolvedSidebarWidth(split: split)
            let beside = Self.isBeside(split)
            let overSwipeableRow = isPointOverSwipeableListRow(
                CGPoint(x: startX, y: startY),
                in: hostView
            )
            return policy.shouldBeginCloseDrag(
                startX: logicalStartX,
                currentSidebarWidth: currentWidth,
                vx: logicalVx,
                vy: velocity.y,
                beside: beside,
                isOverSwipeableRow: overSwipeableRow
            )
        }

        func gestureRecognizer(
            _ recognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy other: UIGestureRecognizer
        ) -> Bool {
            guard isInteractiveEnabled,
                  let hostView = gestureHostView,
                  recognizer === openPan || recognizer === closePan,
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
            return otherView.isDescendant(of: hostView)
        }

        private func isPointOverSwipeableListRow(_ point: CGPoint, in hostView: UIView) -> Bool {
            var current = hostView.hitTest(point, with: nil)
            while let view = current, view !== hostView {
                if view is UICollectionViewCell || view is UITableViewCell {
                    return true
                }
                current = view.superview
            }
            return false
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

        // MARK: - Gesture Lifecycle

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            guard let split = attachedSplit, let hostView = gestureHostView else { return }
            let isRTL = hostView.effectiveUserInterfaceLayoutDirection == .rightToLeft
            switch pan.state {
            case .began:
                beginDrag(split: split, hostView: hostView, opening: pan === openPan)
            case .changed:
                let rawDx = pan.translation(in: hostView).x
                followDrag(dx: isRTL ? -rawDx : rawDx)
            case .ended:
                let rawVx = pan.velocity(in: hostView).x
                finishDrag(velocity: isRTL ? -rawVx : rawVx, cancelled: false)
            case .cancelled, .failed:
                finishDrag(velocity: 0, cancelled: true)
            default:
                break
            }
        }

        private func beginDrag(split: UISplitViewController, hostView: UIView, opening: Bool) {
            let bounds = hostView.bounds
            guard bounds.width > 0, bounds.height > 0 else { return }

            let isRTL = hostView.effectiveUserInterfaceLayoutDirection == .rightToLeft
            let startWidth = resolvedSidebarWidth(split: split)
            let beside = Self.isBeside(split)
            let hostIncludesRail = hostView !== split.view
            let effectiveRail = (opening && !hostIncludesRail) ? 0 : railWidth
            let policy = currentPolicy(containerWidth: bounds.width, railWidth: effectiveRail)

            // In overlay mode (`.oneOverSecondary`), capture the secondary detail column independently
            // so closing the overlaid sidebar reveals the underlying detail instead of a second sidebar copy.
            let pageSnapshot: UIView?
            if !beside, !opening, let secondaryView = split.viewController(for: .secondary)?.view {
                pageSnapshot = secondaryView.snapshotView(afterScreenUpdates: false)
                    ?? hostView.snapshotView(afterScreenUpdates: false)
            } else {
                pageSnapshot = hostView.snapshotView(afterScreenUpdates: false)
            }
            guard let pageSnapshot else { return }

            let overlay = UIView(frame: bounds)
            // Intercept touches while the drag snapshot overlay is active/settling so underlying
            // controls cannot accidentally trigger taps beneath the animated preview.
            overlay.isUserInteractionEnabled = true
            overlay.clipsToBounds = true
            hostView.addSubview(overlay)

            let snapshotWidth = pageSnapshot.bounds.width > 0 ? pageSnapshot.bounds.width : bounds.width
            let pageRange: ClosedRange<CGFloat>
            if !beside {
                pageRange = 0 ... snapshotWidth
            } else if opening {
                pageRange = Self.physicalRange(leading: effectiveRail, trailing: bounds.width, totalWidth: bounds.width, isRTL: isRTL)
            } else {
                pageRange = Self.physicalRange(leading: min(startWidth, bounds.width), trailing: bounds.width, totalWidth: bounds.width, isRTL: isRTL)
            }
            let pageStrip = Self.makeStrip(snapshot: pageSnapshot, sourceRange: pageRange, in: overlay)

            var dimView: UIView?
            if !beside {
                let shade = UIView(frame: bounds)
                shade.backgroundColor = .black
                shade.alpha = 0
                shade.isUserInteractionEnabled = false
                overlay.addSubview(shade)
                dimView = shade
            }

            var sidebarStrip: SnapshotStrip?
            var openPreviewStrip: UIView?
            if opening {
                let preview = UIView(frame: Self.leadingRect(width: policy.railWidth, totalWidth: bounds.width, height: bounds.height, isRTL: isRTL))
                preview.backgroundColor = sidebarSurfaceUIColor
                preview.clipsToBounds = true
                preview.isUserInteractionEnabled = false
                overlay.addSubview(preview)
                openPreviewStrip = preview
            } else if let sidebarSnapshot = hostView.snapshotView(afterScreenUpdates: false) {
                sidebarStrip = Self.makeStrip(
                    snapshot: sidebarSnapshot,
                    sourceRange: Self.physicalRange(leading: 0, trailing: min(startWidth, bounds.width), totalWidth: bounds.width, isRTL: isRTL),
                    in: overlay
                )
            }

            var blurView: UIVisualEffectView?
            if !UIAccessibility.isReduceTransparencyEnabled {
                let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
                blur.alpha = 0
                blur.isUserInteractionEnabled = false
                overlay.addSubview(blur)
                blurView = blur
            }

            let collapseScrim = UIView()
            collapseScrim.backgroundColor = UIColor.black.withAlphaComponent(policy.armedScrimAlpha)
            collapseScrim.alpha = 0
            collapseScrim.isUserInteractionEnabled = false

            let iconConfig = UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
            let collapseIcon = UIImageView(image: UIImage(systemName: "xmark", withConfiguration: iconConfig))
            collapseIcon.tintColor = .white
            collapseIcon.contentMode = .center
            collapseIcon.sizeToFit()
            collapseIcon.transform = CGAffineTransform(scaleX: 0.82, y: 0.82)
            collapseScrim.addSubview(collapseIcon)
            overlay.addSubview(collapseScrim)

            let guideLine = UIView()
            guideLine.backgroundColor = accentUIColor.withAlphaComponent(0.75)
            guideLine.isUserInteractionEnabled = false
            overlay.addSubview(guideLine)

            let guidePill = UIView()
            guidePill.backgroundColor = accentUIColor
            guidePill.layer.cornerRadius = 2
            guidePill.isUserInteractionEnabled = false
            overlay.addSubview(guidePill)

            let initialLine = opening ? policy.railWidth : min(startWidth, policy.maxWidth)
            let drag = ActiveDrag(
                opening: opening,
                beside: beside,
                isRTL: isRTL,
                startWidth: startWidth,
                policy: policy,
                overlay: overlay,
                pageStrip: pageStrip,
                sidebarStrip: sidebarStrip,
                openPreviewStrip: openPreviewStrip,
                dimView: dimView,
                blurView: blurView,
                collapseScrim: collapseScrim,
                collapseIcon: collapseIcon,
                guideLine: guideLine,
                guidePill: guidePill,
                collapseArmed: false,
                line: initialLine
            )
            layoutDrag(drag, blurRadius: 0)
            activeDrag = drag
        }

        private func followDrag(dx: CGFloat) {
            guard var drag = activeDrag else { return }
            let sample = drag.policy.sample(
                startWidth: drag.startWidth,
                dx: dx,
                opening: drag.opening,
                reduceTransparency: UIAccessibility.isReduceTransparencyEnabled
            )
            drag.line = sample.line

            if sample.collapseArmed != drag.collapseArmed {
                drag.collapseArmed = sample.collapseArmed
                if sample.collapseArmed {
                    HCHaptics.light()
                }
                let targetAlpha: CGFloat = sample.collapseArmed ? 1 : 0
                let targetTransform = sample.collapseArmed
                    ? CGAffineTransform.identity
                    : CGAffineTransform(scaleX: 0.82, y: 0.82)
                if UIAccessibility.isReduceMotionEnabled {
                    drag.collapseScrim.alpha = targetAlpha
                    drag.collapseIcon.transform = targetTransform
                } else {
                    UIView.animate(withDuration: 0.16, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
                        drag.collapseScrim.alpha = targetAlpha
                        drag.collapseIcon.transform = targetTransform
                    }
                }
            }

            layoutDrag(drag, blurRadius: sample.blurRadius)
            activeDrag = drag
        }

        private func finishDrag(velocity: CGFloat, cancelled: Bool) {
            guard let drag = activeDrag else { return }
            let targetLine: CGFloat
            let willShowSidebar: Bool
            if cancelled {
                // Cancellation snaps back to the original geometry without mutating shell width/visibility.
                willShowSidebar = !drag.opening
                targetLine = drag.opening ? drag.policy.railWidth : drag.startWidth
            } else {
                let outcome = drag.policy.outcome(
                    line: drag.line,
                    velocity: velocity,
                    opening: drag.opening,
                    beside: drag.beside
                )
                switch outcome {
                case .collapse(let landingLine):
                    willShowSidebar = false
                    targetLine = landingLine
                    if !drag.opening {
                        onCollapse()
                    }
                case .resize(let settledWidth):
                    willShowSidebar = true
                    targetLine = settledWidth
                    onCommitWidth(settledWidth)
                    if drag.opening {
                        onExpand()
                    }
                }
            }

            var settled = drag
            settled.line = targetLine
            let distance = targetLine - drag.line

            let fadeOut: () -> Void = { [weak self] in
                UIView.animate(withDuration: 0.14) {
                    drag.overlay.alpha = 0
                } completion: { _ in
                    drag.overlay.removeFromSuperview()
                    if self?.activeDrag?.overlay === drag.overlay {
                        self?.activeDrag = nil
                    }
                }
            }

            if UIAccessibility.isReduceMotionEnabled {
                layoutDrag(settled, blurRadius: 0)
                if willShowSidebar {
                    drag.collapseScrim.alpha = 0
                }
                fadeOut()
                return
            }

            let initialSpringVelocity: CGFloat
            if abs(distance) > 1 {
                initialSpringVelocity = min(max(velocity / distance, -12), 12)
            } else {
                initialSpringVelocity = 0
            }

            UIView.animate(
                springDuration: 0.28,
                bounce: 0,
                initialSpringVelocity: initialSpringVelocity
            ) {
                self.layoutDrag(settled, blurRadius: 0)
                if willShowSidebar {
                    drag.collapseScrim.alpha = 0
                }
            } completion: { _ in
                fadeOut()
            }
        }

        // MARK: - Overlay Geometry

        private func layoutDrag(_ drag: ActiveDrag, blurRadius: CGFloat) {
            let width = drag.overlay.bounds.width
            let height = drag.overlay.bounds.height
            let line = min(max(drag.line, 0), width)
            let isRTL = drag.isRTL

            if drag.beside {
                Self.placeStrip(
                    drag.pageStrip,
                    into: Self.physicalRange(leading: line, trailing: max(line, width), totalWidth: width, isRTL: isRTL)
                )
            } else {
                Self.placeStrip(drag.pageStrip, into: 0 ... width)
                drag.dimView?.alpha = drag.startWidth > 0 ? 0.24 * min(1, line / drag.startWidth) : 0
            }

            let leadingFrame = Self.leadingRect(width: line, totalWidth: width, height: height, isRTL: isRTL)
            if let sidebarStrip = drag.sidebarStrip {
                Self.placeStrip(
                    sidebarStrip,
                    into: Self.physicalRange(leading: 0, trailing: line, totalWidth: width, isRTL: isRTL)
                )
            }
            if let openPreviewStrip = drag.openPreviewStrip {
                openPreviewStrip.frame = leadingFrame
            }

            if let blurView = drag.blurView {
                blurView.frame = leadingFrame
                let normalized = drag.policy.maxBlurRadius > 0
                    ? min(max(blurRadius / drag.policy.maxBlurRadius, 0), 1)
                    : 0
                blurView.alpha = normalized * 0.72
            }

            drag.collapseScrim.frame = leadingFrame
            drag.collapseIcon.center = CGPoint(x: line / 2, y: height / 2)

            let physicalLineX = isRTL ? (width - line) : line
            let lineWidth: CGFloat = 2
            let clampedLineX = min(max(physicalLineX - lineWidth / 2, 0), max(0, width - lineWidth))
            drag.guideLine.frame = CGRect(x: clampedLineX, y: 0, width: lineWidth, height: height)

            let pillWidth: CGFloat = 4
            let pillHeight: CGFloat = 36
            let pillX = min(max(physicalLineX - pillWidth / 2, 0), max(0, width - pillWidth))
            drag.guidePill.frame = CGRect(
                x: pillX,
                y: (height - pillHeight) / 2,
                width: pillWidth,
                height: pillHeight
            )
        }

        private static func leadingRect(
            width span: CGFloat,
            totalWidth: CGFloat,
            height: CGFloat,
            isRTL: Bool
        ) -> CGRect {
            let x = isRTL ? max(0, totalWidth - span) : 0
            return CGRect(x: x, y: 0, width: span, height: height)
        }

        private static func physicalRange(
            leading: CGFloat,
            trailing: CGFloat,
            totalWidth: CGFloat,
            isRTL: Bool
        ) -> ClosedRange<CGFloat> {
            let lo = min(max(leading, 0), totalWidth)
            let hi = min(max(trailing, lo), totalWidth)
            if isRTL {
                let rtlLo = max(0, totalWidth - hi)
                let rtlHi = max(rtlLo, totalWidth - lo)
                return rtlLo ... rtlHi
            }
            return lo ... hi
        }

        private func currentPolicy(
            containerWidth: CGFloat,
            railWidth customRailWidth: CGFloat? = nil
        ) -> HCSidebarInteractiveDragPolicy {
            HCSidebarInteractiveDragPolicy.forContainer(
                width: containerWidth,
                minWidth: minSidebarWidth,
                maxWidth: maxSidebarWidth,
                defaultWidth: preferredSidebarWidth,
                railWidth: customRailWidth ?? railWidth
            )
        }

        private func resolvedSidebarWidth(split: UISplitViewController) -> CGFloat {
            let live = split.primaryColumnWidth
            if live.isFinite, live > 0 {
                return live
            }
            return preferredSidebarWidth
        }

        private static func isBeside(_ split: UISplitViewController) -> Bool {
            split.displayMode == .oneBesideSecondary || split.displayMode == .twoBesideSecondary
        }

        private static func makeStrip(
            snapshot: UIView,
            sourceRange: ClosedRange<CGFloat>,
            in overlay: UIView
        ) -> SnapshotStrip {
            let container = UIView(frame: overlay.bounds)
            container.clipsToBounds = true
            container.isUserInteractionEnabled = false
            container.addSubview(snapshot)
            overlay.addSubview(container)
            return SnapshotStrip(container: container, image: snapshot, sourceRange: sourceRange)
        }

        private static func placeStrip(_ strip: SnapshotStrip, into target: ClosedRange<CGFloat>) {
            let height = strip.container.superview?.bounds.height ?? 0
            let span = max(target.upperBound - target.lowerBound, 0)
            strip.container.frame = CGRect(x: target.lowerBound, y: 0, width: span, height: height)
            let sourceSpan = strip.sourceRange.upperBound - strip.sourceRange.lowerBound
            let scale = sourceSpan > 0 ? max(span / sourceSpan, 0.001) : 1
            strip.image.transform = CGAffineTransform(scaleX: scale, y: 1)
            strip.image.center = CGPoint(
                x: (strip.image.bounds.width / 2 - strip.sourceRange.lowerBound) * scale,
                y: height / 2
            )
        }
    }
}

#endif
