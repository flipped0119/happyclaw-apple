#if canImport(UIKit)
import SwiftUI
import UIKit.UIGestureRecognizerSubclass

/// The swipe-to-quote touch handling: a UIKit pan that begins only for a deliberate leftward drag.
///
/// This was a SwiftUI `DragGesture(minimumDistance:)` in `simultaneousGesture`. That gesture starts
/// on movement in any direction, and a vertical drag of about 600 pt/s or faster that started on a
/// reply never reached the list: the page did not scroll. A pan that refuses touches during active
/// list scrolling or inside nested horizontal scrollers (`gestureRecognizer(_:shouldReceive:)`),
/// and fails at once on non-horizontal drags (`gestureRecognizerShouldBegin`), leaves vertical
/// scrolling and sideways scrollers completely uncontested.
public struct HCSwipeToQuotePan: UIGestureRecognizerRepresentable {
    public let enabled: Bool
    public let onBegan: () -> Void
    public let onChanged: (_ translationX: CGFloat) -> Void
    public let onReleased: (_ translationX: CGFloat, _ velocityX: CGFloat) -> Void
    /// The touch sequence is over, however it ended (lifted, cancelled, recognizer reset).
    public let onFinished: () -> Void

    public init(
        enabled: Bool,
        onBegan: @escaping () -> Void,
        onChanged: @escaping (_ translationX: CGFloat) -> Void,
        onReleased: @escaping (_ translationX: CGFloat, _ velocityX: CGFloat) -> Void,
        onFinished: @escaping () -> Void
    ) {
        self.enabled = enabled
        self.onBegan = onBegan
        self.onChanged = onChanged
        self.onReleased = onReleased
        self.onFinished = onFinished
    }

    public func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator()
    }

    public func makeUIGestureRecognizer(context: Context) -> Recognizer {
        let recognizer = Recognizer()
        recognizer.maximumNumberOfTouches = 1
        recognizer.delaysTouchesEnded = false
        recognizer.delegate = context.coordinator
        update(recognizer, context.coordinator)
        return recognizer
    }

    public func updateUIGestureRecognizer(_ recognizer: Recognizer, context: Context) {
        update(recognizer, context.coordinator)
    }

    private func update(_ recognizer: Recognizer, _ coordinator: Coordinator) {
        coordinator.enabled = enabled
        recognizer.onReset = onFinished
        // Toggling `isEnabled = false` mid-drag can synchronously invoke `reset()` inside SwiftUI's
        // view update pass; suppress the synchronous callback here and let `.onChange(of: enabled)`
        // settle the SwiftUI offset outside the update pass.
        recognizer.setEnabledDuringViewUpdate(enabled)
    }

    public func handleUIGestureRecognizerAction(_ recognizer: Recognizer, context: Context) {
        guard !recognizer.suppressesResetCallback else { return }
        let x = recognizer.translation(in: recognizer.view).x
        switch recognizer.state {
        case .began:
            onBegan()
            onChanged(x)
        case .changed:
            onChanged(x)
        case .ended:
            onReleased(x, recognizer.velocity(in: recognizer.view).x)
            onFinished()
        case .cancelled, .failed:
            onFinished()
        default:
            break
        }
    }

    open class Recognizer: UIPanGestureRecognizer {
        public var onReset: (() -> Void)?
        public private(set) var suppressesResetCallback = false
        private weak var trackedTouch: UITouch?
        /// Touch-down point in global/window coordinates (`location(in: nil)`), so direction math
        /// stays in a single coordinate space and immune to cell reflow.
        public private(set) var touchDownGlobal: CGPoint?
        /// Test hooks for driving `gestureRecognizerShouldBegin` without synthetic `UITouch`es.
        public var movementOverrideForTesting: CGSize?
        public var trackedTouchViewOverrideForTesting: UIView?

        public var trackedTouchView: UIView? {
            trackedTouchViewOverrideForTesting ?? trackedTouch?.view
        }

        /// Updates `isEnabled` without synchronously invoking `onReset` during a SwiftUI view update.
        public func setEnabledDuringViewUpdate(_ enabled: Bool) {
            guard isEnabled != enabled else { return }
            suppressesResetCallback = true
            isEnabled = enabled
            suppressesResetCallback = false
        }

        /// Movement since the finger came down. `translation(in:)` leaves out UIKit's ~10 pt
        /// pan hysteresis, leaving too little displacement to judge drag angle.
        public var movement: CGSize {
            if let movementOverrideForTesting { return movementOverrideForTesting }
            guard let touchDownGlobal else { return .zero }
            let now = location(in: nil)
            return CGSize(width: now.x - touchDownGlobal.x, height: now.y - touchDownGlobal.y)
        }

        open override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            if trackedTouch == nil, let touch = touches.first {
                trackedTouch = touch
                touchDownGlobal = touch.location(in: nil)
            }
            super.touchesBegan(touches, with: event)
        }

        open override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            let cancelsTracked = trackedTouch == nil || touches.contains { $0 === trackedTouch }
            super.touchesCancelled(touches, with: event)
            if cancelsTracked {
                trackedTouch = nil
                touchDownGlobal = nil
            }
        }

        /// UIKit resets a recognizer after every touch sequence, also when no action is sent, so a
        /// row can never stay shifted.
        open override func reset() {
            super.reset()
            trackedTouch = nil
            touchDownGlobal = nil
            if !suppressesResetCallback {
                onReset?()
            }
        }
    }

    public final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        public var enabled = false

        public override init() {
            super.init()
        }

        /// Synchronously declines touches before tracking starts when the row is disabled, an
        /// enclosing list is dragging/decelerating, or the touch lands inside a nested horizontal
        /// `UIScrollView`.
        public func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            shouldReceiveTouch(in: touch.view, recognizerView: recognizer.view)
        }

        public func shouldReceiveTouch(in touchView: UIView?, recognizerView: UIView?) -> Bool {
            guard enabled else { return false }
            if HCScrollGestureHierarchy.hasActiveAncestorScroll(from: touchView)
                || (recognizerView !== touchView && HCScrollGestureHierarchy.hasActiveAncestorScroll(from: recognizerView)) {
                return false
            }
            if HCScrollGestureHierarchy.containsNestedHorizontalScroller(from: touchView, stoppingAt: recognizerView) {
                return false
            }
            return true
        }

        /// Asked once per drag, when it has moved far enough to be a pan. Refusing fails this pan
        /// for the rest of the drag, so a vertical scroll never turns into a quote halfway.
        public func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard enabled, let pan = recognizer as? Recognizer else { return false }
            let tracked = pan.trackedTouchView
            // Check both chains so a subview detached mid-touch (e.g. during a streaming update)
            // still sees an enclosing dragging/decelerating list via `pan.view`.
            if HCScrollGestureHierarchy.hasActiveAncestorScroll(from: tracked)
                || (pan.view !== tracked && HCScrollGestureHierarchy.hasActiveAncestorScroll(from: pan.view)) {
                return false
            }
            if HCScrollGestureHierarchy.containsNestedHorizontalScroller(from: tracked, stoppingAt: pan.view) {
                return false
            }
            return HCSwipeToQuotePolicy.shouldEngage(translation: pan.movement)
        }
    }
}
#endif
