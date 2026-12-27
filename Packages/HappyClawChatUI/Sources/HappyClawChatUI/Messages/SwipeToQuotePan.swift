#if canImport(UIKit)
import SwiftUI
import UIKit.UIGestureRecognizerSubclass

/// The swipe-to-quote touch handling: a UIKit pan that begins only for a leftward drag.
///
/// This was a SwiftUI `DragGesture(minimumDistance:)` in `simultaneousGesture`. That gesture starts
/// on movement in any direction, and a vertical drag of about 600 pt/s or faster that started on a
/// reply never reached the list: the page did not scroll. A pan that refuses to begin
/// (`gestureRecognizerShouldBegin`) fails at once and leaves the touch to the list.
public struct HCSwipeToQuotePan: UIGestureRecognizerRepresentable {
    public let enabled: Bool
    /// Areas of the row that scroll sideways themselves, in `HCSwipeToQuoteSpace.space`.
    public let excluded: [CGRect]
    public let onBegan: () -> Void
    public let onChanged: (_ translationX: CGFloat) -> Void
    public let onReleased: (_ translationX: CGFloat, _ velocityX: CGFloat) -> Void
    /// The touch sequence is over, however it ended (lifted, cancelled, recognizer reset).
    public let onFinished: () -> Void

    public init(
        enabled: Bool,
        excluded: [CGRect],
        onBegan: @escaping () -> Void,
        onChanged: @escaping (_ translationX: CGFloat) -> Void,
        onReleased: @escaping (_ translationX: CGFloat, _ velocityX: CGFloat) -> Void,
        onFinished: @escaping () -> Void
    ) {
        self.enabled = enabled
        self.excluded = excluded
        self.onBegan = onBegan
        self.onChanged = onChanged
        self.onReleased = onReleased
        self.onFinished = onFinished
    }

    public func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(converter: converter)
    }

    public func makeUIGestureRecognizer(context: Context) -> Recognizer {
        let recognizer = Recognizer()
        recognizer.maximumNumberOfTouches = 1
        recognizer.delegate = context.coordinator
        update(recognizer, context.coordinator)
        return recognizer
    }

    public func updateUIGestureRecognizer(_ recognizer: Recognizer, context: Context) {
        update(recognizer, context.coordinator)
    }

    private func update(_ recognizer: Recognizer, _ coordinator: Coordinator) {
        coordinator.enabled = enabled
        coordinator.excluded = excluded
        recognizer.onReset = onFinished
    }

    public func handleUIGestureRecognizerAction(_ recognizer: Recognizer, context: Context) {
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

    public final class Recognizer: UIPanGestureRecognizer {
        public var onReset: (() -> Void)?
        private var touchDown: CGPoint?

        /// Movement since the finger came down. `translation(in:)` leaves out the first 10 pt or so
        /// (3.7 pt was left when asked to begin), too little to tell a direction from.
        public var movement: CGSize {
            guard let touchDown else { return .zero }
            let now = location(in: nil)
            return CGSize(width: now.x - touchDown.x, height: now.y - touchDown.y)
        }

        public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            if touchDown == nil { touchDown = touches.first?.location(in: nil) }
            super.touchesBegan(touches, with: event)
        }

        /// UIKit resets a recognizer after every touch sequence, also when no action is sent, so a
        /// row can never stay shifted.
        public override func reset() {
            super.reset()
            touchDown = nil
            onReset?()
        }
    }

    public final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        public var enabled = false
        public var excluded: [CGRect] = []
        private let converter: CoordinateSpaceConverter

        public init(converter: CoordinateSpaceConverter) {
            self.converter = converter
        }

        /// Asked once per drag, when it has moved far enough to be a pan. Refusing fails this pan
        /// for the rest of the drag, so a vertical scroll never turns into a quote halfway.
        public func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard enabled, let pan = recognizer as? Recognizer else { return false }
            let moved = pan.movement
            let now = converter.location(in: HCSwipeToQuoteSpace.space)
            return HCSwipeToQuotePolicy.shouldEngage(
                translation: moved,
                startLocation: CGPoint(x: now.x - moved.width, y: now.y - moved.height),
                excluded: excluded
            )
        }
    }
}
#endif
