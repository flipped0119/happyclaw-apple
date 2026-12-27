import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

extension View {
    /// Gives focus back to the conversation when the user taps it while the composer is typing.
    /// `resignIfNeeded` runs on each tap, drops the composer focus when appropriate and returns whether
    /// it did; the first responder is then resigned too (iOS). Taps on links or buttons also count.
    public func hcResignsComposerOnConversationTap(_ resignIfNeeded: @escaping () -> Bool) -> some View {
        #if canImport(UIKit)
        background { ChatConversationTapResigner(resignIfNeeded: resignIfNeeded) }
        #else
        self
        #endif
    }
}

#if canImport(UIKit)
/// A SwiftUI tap gesture on the scroll view never fires over message text, code blocks or
/// buttons, because their own UIKit recognizers (text selection, links) take the touch first. This
/// installs one non-cancelling tap recognizer on the enclosing `UIScrollView` that runs alongside
/// every other recognizer, so links, buttons and selection keep working. A tap that only stops a
/// fling does not count.
public struct ChatConversationTapResigner: UIViewRepresentable {
    public var resignIfNeeded: () -> Bool

    public func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.coordinator = context.coordinator
        view.isUserInteractionEnabled = false
        return view
    }

    public func updateUIView(_ uiView: AnchorView, context: Context) {
        context.coordinator.resignIfNeeded = resignIfNeeded
    }

    public static func dismantleUIView(_ uiView: AnchorView, coordinator: Coordinator) {
        coordinator.install(on: nil)
    }

    public func makeCoordinator() -> Coordinator { Coordinator(resignIfNeeded: resignIfNeeded) }

    @MainActor
    public final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        public var resignIfNeeded: () -> Bool
        /// Resigns the first responder; injectable for tests.
        public var resignFirstResponder: () -> Void = {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        /// Whether the touch that started this tap landed on a decelerating list.
        private var touchStoppedFling = false
        public private(set) weak var installedOn: UIScrollView?
        public private(set) lazy var recognizer: UITapGestureRecognizer = {
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
            tap.cancelsTouchesInView = false
            tap.delaysTouchesEnded = false
            tap.delegate = self
            return tap
        }()

        public init(resignIfNeeded: @escaping () -> Bool) { self.resignIfNeeded = resignIfNeeded }

        /// Moves the recognizer to `scrollView`, or removes it when nil.
        public func install(on scrollView: UIScrollView?) {
            guard scrollView !== installedOn else { return }
            installedOn?.removeGestureRecognizer(recognizer)
            scrollView?.addGestureRecognizer(recognizer)
            installedOn = scrollView
        }

        @objc public func tapped() {
            guard !touchStoppedFling, resignIfNeeded() else { return }
            resignFirstResponder()
        }

        // The fling stops on touch down, so decline touches while the list is scrolling or
        // decelerating instead of attaching the tap recognizer to a fling-stop gesture.
        public func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            shouldReceiveTouch(in: touch.view)
        }

        public func shouldReceiveTouch(in touchView: UIView?) -> Bool {
            // A tap inside an editable text view (the composer) places the caret or starts a
            // selection; it must never also drop the keyboard.
            if Self.isInsideEditableText(touchView) { return false }
            if let scrollView = installedOn, HCScrollGestureHierarchy.isActivelyScrolling(scrollView) {
                touchStoppedFling = true
                return false
            }
            if HCScrollGestureHierarchy.hasActiveAncestorScroll(from: touchView) {
                touchStoppedFling = true
                return false
            }
            touchStoppedFling = false
            return true
        }

        public static func isInsideEditableText(_ view: UIView?) -> Bool {
            var node = view
            while let current = node {
                if let textView = current as? UITextView, textView.isEditable { return true }
                if current is UITextField { return true }
                node = current.superview
            }
            return false
        }

        public func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        // A double tap selects text; let it win instead of also dropping the keyboard.
        public func gestureRecognizer(_ g: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
            (other as? UITapGestureRecognizer).map { $0.numberOfTapsRequired > 1 } ?? false
        }
    }

    public final class AnchorView: UIView {
        public weak var coordinator: Coordinator?

        public override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { coordinator?.install(on: nil); return }
            var node = superview
            while let current = node, !(current is UIScrollView) { node = current.superview }
            coordinator?.install(on: node as? UIScrollView)
        }
    }
}
#endif
