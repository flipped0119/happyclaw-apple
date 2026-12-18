import CoreGraphics
import Foundation

/// Geometry for the full-screen image viewer's pinch / double-tap zoom.
///
/// The platform views (`UIScrollView` on iOS / iPadOS, `NSScrollView` on macOS) do the gesture
/// work; every number they need — the fitted content size, the scale range, where a double tap
/// zooms to and how a smaller-than-viewport image is centred — comes from here so it can be
/// tested without UI.
public enum HCImageZoomGeometry {
    /// Fitted (aspect-fit) size: the image never starts smaller than the viewport allows.
    public static let minimumScale: CGFloat = 1
    /// Upper bound of a pinch; a pinch past it rubber-bands back.
    public static let maximumScale: CGFloat = 5
    /// Where a double tap at the fitted size zooms to.
    public static let doubleTapScale: CGFloat = 2.5
    /// Factor for one ⌘+ / ⌘- step on macOS.
    public static let keyboardStep: CGFloat = 1.5
    /// A scale within this distance of the minimum counts as "not zoomed".
    public static let zoomedEpsilon: CGFloat = 0.01
    /// Two fitted sizes closer than this (relative) are the same image at another resolution,
    /// e.g. the thumbnail replaced by the original; the zoom is kept instead of reset.
    public static let sameImageTolerance: CGFloat = 0.02

    public struct Insets: Equatable, Sendable {
        public var top: CGFloat
        public var left: CGFloat
        public var bottom: CGFloat
        public var right: CGFloat

        public init(top: CGFloat, left: CGFloat, bottom: CGFloat, right: CGFloat) {
            self.top = top
            self.left = left
            self.bottom = bottom
            self.right = right
        }

        public static let zero = Insets(top: 0, left: 0, bottom: 0, right: 0)
    }

    /// Whether a size can be laid out (finite and positive in both dimensions).
    public static func isUsable(_ size: CGSize) -> Bool {
        size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0
    }

    /// Aspect-fit size of an image with natural size `image` inside `viewport`.
    /// Small images are scaled up, like the previous `scaledToFit()` viewer. An unusable natural
    /// size falls back to the whole viewport; an unusable viewport yields `.zero`.
    public static func fittedSize(image: CGSize, in viewport: CGSize) -> CGSize {
        guard isUsable(viewport) else { return .zero }
        guard isUsable(image) else { return viewport }
        let ratio = min(viewport.width / image.width, viewport.height / image.height)
        return CGSize(width: min(viewport.width, image.width * ratio),
                      height: min(viewport.height, image.height * ratio))
    }

    /// `scale` limited to `minimum...maximum`; NaN / infinity fall back to `minimum`.
    public static func clampedScale(_ scale: CGFloat,
                                    minimum: CGFloat = minimumScale,
                                    maximum: CGFloat = maximumScale) -> CGFloat {
        let upper = max(minimum, maximum)
        guard scale.isFinite else { return minimum }
        return min(upper, max(minimum, scale))
    }

    public static func isZoomed(_ scale: CGFloat, minimum: CGFloat = minimumScale) -> Bool {
        scale.isFinite && scale > minimum + zoomedEpsilon
    }

    /// A double tap zooms out when zoomed in, and zooms to `doubleTapScale` from the fitted size.
    public static func doubleTapTargetScale(current: CGFloat,
                                            minimum: CGFloat = minimumScale,
                                            maximum: CGFloat = maximumScale) -> CGFloat {
        isZoomed(current, minimum: minimum) ? minimum : clampedScale(doubleTapScale, minimum: minimum, maximum: maximum)
    }

    /// The next scale for a ⌘+ (`zoomIn`) or ⌘- step, snapping to the minimum when it gets close.
    public static func steppedScale(current: CGFloat, zoomIn: Bool,
                                    minimum: CGFloat = minimumScale,
                                    maximum: CGFloat = maximumScale) -> CGFloat {
        let base = clampedScale(current, minimum: minimum, maximum: maximum)
        let next = zoomIn ? base * keyboardStep : base / keyboardStep
        let clamped = clampedScale(next, minimum: minimum, maximum: maximum)
        return isZoomed(clamped, minimum: minimum) ? clamped : minimum
    }

    /// The rect, in unscaled content coordinates, that `UIScrollView.zoom(to:animated:)` should
    /// show so the tapped `point` ends up in the middle of the viewport at `targetScale`.
    /// The point is first clamped into the content, so a tap on the letterbox still zooms the image.
    public static func zoomRect(centeredAt point: CGPoint,
                                targetScale: CGFloat,
                                viewport: CGSize,
                                content: CGSize) -> CGRect {
        guard isUsable(viewport), targetScale.isFinite, targetScale > 0 else { return .zero }
        let scale = targetScale
        let width = viewport.width / scale
        let height = viewport.height / scale
        let x = isUsable(content) ? min(max(point.x.isFinite ? point.x : 0, 0), content.width) : 0
        let y = isUsable(content) ? min(max(point.y.isFinite ? point.y : 0, 0), content.height) : 0
        return CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height)
    }

    /// Insets that centre content smaller than the viewport along each axis (zero once it is larger).
    public static func centeringInsets(content: CGSize, viewport: CGSize) -> Insets {
        guard viewport.width.isFinite, viewport.height.isFinite,
              content.width.isFinite, content.height.isFinite else { return .zero }
        let horizontal = max(0, (viewport.width - content.width) / 2)
        let vertical = max(0, (viewport.height - content.height) / 2)
        return Insets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
    }

    /// Where the middle of the viewport sits in the content, as a fraction (0...1) of each axis.
    /// Used to keep the same spot in view when the viewport resizes while zoomed. Content that
    /// fits on an axis (or an unusable size) reports the middle, 0.5.
    public static func normalizedVisibleCenter(contentOffset: CGPoint, content: CGSize, viewport: CGSize) -> CGPoint {
        func axis(_ offset: CGFloat, _ length: CGFloat, _ visible: CGFloat) -> CGFloat {
            guard offset.isFinite, length.isFinite, visible.isFinite, length > visible, length > 0 else { return 0.5 }
            return min(max((offset + visible / 2) / length, 0), 1)
        }
        return CGPoint(x: axis(contentOffset.x, content.width, viewport.width),
                       y: axis(contentOffset.y, content.height, viewport.height))
    }

    /// Content offset that puts the fraction `center` of the content in the middle of the
    /// viewport, limited to the scrollable range `-inset ... content - viewport + inset`.
    public static func contentOffset(centering center: CGPoint, content: CGSize, viewport: CGSize, insets: Insets) -> CGPoint {
        func axis(_ fraction: CGFloat, _ length: CGFloat, _ visible: CGFloat, _ lead: CGFloat, _ trail: CGFloat) -> CGFloat {
            let low = -lead
            guard fraction.isFinite, length.isFinite, visible.isFinite, lead.isFinite, trail.isFinite else { return low }
            let high = max(low, length - visible + trail)
            return min(max(fraction * length - visible / 2, low), high)
        }
        return CGPoint(x: axis(center.x, content.width, viewport.width, insets.left, insets.right),
                       y: axis(center.y, content.height, viewport.height, insets.top, insets.bottom))
    }

    /// Whether a new fitted size means another picture (reset the zoom) rather than the same picture
    /// at a higher resolution (keep the zoom).
    public static func shouldResetZoom(previousFitted: CGSize, newFitted: CGSize) -> Bool {
        guard isUsable(previousFitted), isUsable(newFitted) else { return true }
        // Relative tolerance with a 1pt floor: a thin panorama's short side rounds by a point.
        func differs(_ old: CGFloat, _ new: CGFloat) -> Bool {
            abs(old - new) > max(old * sameImageTolerance, 1)
        }
        return differs(previousFitted.width, newFitted.width) || differs(previousFitted.height, newFitted.height)
    }
}
