import SwiftUI
import HappyClawCore
import HappyClawFeatureSupport

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Pinch / double-tap zoomable full-screen image used by every image lightbox.
///
/// iOS / iPadOS (and Designed for iPad on Mac) use `UIScrollView`'s own zooming: the pinch is
/// anchored at the fingers, scales between `HCImageZoomGeometry.minimumScale` and `maximumScale`
/// and rubber-bands past them; one finger pans a zoomed image; a double tap toggles 1× ↔ 2.5×
/// around the tapped point. The native Mac app uses `NSScrollView` magnification (trackpad pinch
/// at the cursor, double-click, ⌘+ / ⌘- / ⌘0). A different picture resets the zoom; the same
/// picture at a higher resolution (thumbnail → original) keeps it.
///
/// It takes the decoded bitmap rather than a SwiftUI `Image`: the platform image view draws the
/// `CGImage` itself, so a zoomed image shows its own pixels instead of a magnified rendering of
/// the fitted size, and the natural size comes from the bitmap without measuring a view.
public struct HCZoomableLightboxImage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public let bitmap: ChatBitmap
    public let isActivePage: Bool
    public let resetZoomToken: Int

    public init(bitmap: ChatBitmap, isActivePage: Bool = true, resetZoomToken: Int = 0) {
        self.bitmap = bitmap
        self.isActivePage = isActivePage
        self.resetZoomToken = resetZoomToken
    }

    public var body: some View {
        HCZoomScrollContainer(
            cgImage: bitmap.cgImage,
            reduceMotion: reduceMotion,
            isActivePage: isActivePage,
            resetZoomToken: resetZoomToken
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Accessibility of the zooming view: one image element whose value is the zoom level
/// (also how UI tests read the result of a pinch) and whose activation toggles the zoom.
public enum HCZoomAccessibility {
    public static let identifier = "hc-lightbox-zoom"
    public static let label = "图片"
    #if canImport(UIKit)
    /// VoiceOver's own gestures on this element (adjustable): swipe up / down, double tap.
    public static let hint = "向上或向下轻扫调整缩放，连按两下切换"
    #else
    public static let hint = "双指捏合、连按两下或 ⌘+ / ⌘- 缩放，⌘0 还原"
    #endif

    public static func value(scale: CGFloat) -> String {
        let percent = scale.isFinite ? Int((scale * 100).rounded()) : 100
        return "缩放 \(percent)%"
    }
}

private extension CGImage {
    /// Pixel size; the viewer draws one image pixel per point at 1× before fitting.
    var naturalSize: CGSize { CGSize(width: width, height: height) }
}

#if canImport(UIKit)

private struct HCZoomScrollContainer: UIViewRepresentable {
    let cgImage: CGImage
    let reduceMotion: Bool
    let isActivePage: Bool
    let resetZoomToken: Int

    func makeUIView(context: Context) -> HCZoomingScrollView {
        let view = HCZoomingScrollView(cgImage: cgImage, reduceMotion: reduceMotion)
        view.update(cgImage: cgImage, reduceMotion: reduceMotion, isActivePage: isActivePage, resetZoomToken: resetZoomToken)
        return view
    }

    func updateUIView(_ view: HCZoomingScrollView, context: Context) {
        view.update(cgImage: cgImage, reduceMotion: reduceMotion, isActivePage: isActivePage, resetZoomToken: resetZoomToken)
    }
}

/// `UIScrollView` whose zooming view is a `UIImageView` at the aspect-fit size.
public final class HCZoomingScrollView: UIScrollView, UIScrollViewDelegate {
    private typealias Geometry = HCImageZoomGeometry

    private let imageView = UIImageView()
    private var cgImage: CGImage
    private var fittedSize: CGSize = .zero
    /// Viewport the content was last fitted to. A new one (rotation, split view, Stage Manager
    /// resize, the viewer's status pill appearing or fading) re-fits the image and keeps the zoom
    /// and the spot in the middle of the view.
    private var fittedViewport: CGSize = .zero
    private var reduceMotion: Bool
    private var isActivePage = true
    private var lastResetZoomToken = 0
    /// Keep-or-reset decision of an image swapped in while it could not be laid out (zero-size
    /// viewport, or mid-pinch); used by the next layout.
    private var pendingKeepZoom: Bool?
    /// Visible-centre fraction while the viewport is the fitted one. UIKit clamps
    /// `contentOffset` as soon as the frame changes (before `layoutSubviews`), so a rotation
    /// must restore the centre recorded before it, not one read from the clamped offset.
    private var stableCenter = CGPoint(x: 0.5, y: 0.5)
    /// Tests stand in for a pinch in progress (XCTest cannot drive `isZooming`).
    public var userZoomingOverride: Bool?
    /// An animated double-tap zoom is running; cleared when it ends (or by a fallback timer if
    /// UIKit reports no end because nothing changed).
    private var isAnimatingZoom = false
    private var zoomAnimationGeneration = 0

    public init(cgImage: CGImage, reduceMotion: Bool) {
        self.cgImage = cgImage
        self.reduceMotion = reduceMotion
        super.init(frame: .zero)
        delegate = self
        minimumZoomScale = Geometry.minimumScale
        maximumZoomScale = Geometry.maximumScale
        // The rubber band follows the fingers, so it stays on with Reduce Motion; only the
        // double-tap / VoiceOver zoom animations are dropped.
        bouncesZoom = true
        // At 1× (`contentSize.width <= bounds.width`), horizontal drags must pass straight through
        // to the outer gallery pager instead of bouncing horizontally inside this scroll view.
        alwaysBounceHorizontal = false
        alwaysBounceVertical = false
        // A tap on the status bar (right above the viewer's buttons) must not jump a zoomed image
        // to its top edge, as Photos does.
        scrollsToTop = false
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast
        backgroundColor = .clear
        clipsToBounds = true

        imageView.image = UIImage(cgImage: cgImage)
        imageView.contentMode = .scaleToFill // sized to the aspect-fit rect, so never distorted
        imageView.isAccessibilityElement = false
        addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)

        // Adjustable, not direct interaction: a full-screen direct-touch element would trap
        // VoiceOver swipes. Swipe up / down steps the zoom, double tap toggles it.
        isAccessibilityElement = true
        accessibilityIdentifier = HCZoomAccessibility.identifier
        accessibilityLabel = HCZoomAccessibility.label
        accessibilityHint = HCZoomAccessibility.hint
        accessibilityTraits = [.image, .adjustable]
        accessibilityValue = HCZoomAccessibility.value(scale: zoomScale)
    }

    public required init?(coder: NSCoder) { nil }

    /// Frame of the zoomed image in scroll-view content coordinates.
    public var contentFrame: CGRect { imageView.frame }

    public func update(
        cgImage newImage: CGImage,
        reduceMotion: Bool,
        isActivePage: Bool = true,
        resetZoomToken: Int = 0
    ) {
        self.reduceMotion = reduceMotion
        let wasActivePage = self.isActivePage
        self.isActivePage = isActivePage
        isAccessibilityElement = isActivePage
        accessibilityIdentifier = isActivePage ? HCZoomAccessibility.identifier : nil

        let leftActivePage = wasActivePage && !isActivePage
        let tokenChanged = resetZoomToken != lastResetZoomToken
        lastResetZoomToken = resetZoomToken

        if newImage !== cgImage {
            // Compared with the picture on screen, not one still waiting to be laid out.
            let oldImage = imageView.image?.cgImage ?? cgImage
            cgImage = newImage
            let viewport = bounds.size
            // Another picture starts at 1×; the same picture in a higher resolution keeps the zoom.
            // Both are fitted to one viewport (the current one, else the last fitted one while
            // hidden), so a resize not laid out yet does not count.
            let reference = Geometry.isUsable(viewport) ? viewport : fittedViewport
            let keep = Geometry.isUsable(reference)
                && !Geometry.shouldResetZoom(previousFitted: Geometry.fittedSize(image: oldImage.naturalSize, in: reference),
                                             newFitted: Geometry.fittedSize(image: newImage.naturalSize, in: reference))
            if Geometry.isUsable(viewport), !isZoomInFlight {
                apply(fitted: Geometry.fittedSize(image: newImage.naturalSize, in: viewport), in: viewport, keepingZoom: keep)
            } else {
                // A pending decision marks the refit for the next layout. The image view keeps the
                // old picture until `apply` lays the new one out, so it is never drawn stretched.
                pendingKeepZoom = (pendingKeepZoom ?? true) && keep
                setNeedsLayout()
            }
        }

        if leftActivePage {
            resetZoom(animated: false)
        } else if tokenChanged {
            resetZoom(animated: !reduceMotion)
        }
    }

    /// Resets magnification back to 1× and re-centres the fitted image (used when swiping away
    /// from a zoomed gallery page).
    public func resetZoom(animated requested: Bool = false) {
        guard Geometry.isZoomed(zoomScale, minimum: minimumZoomScale) else {
            stableCenter = CGPoint(x: 0.5, y: 0.5)
            return
        }
        if isZoomInFlight, isActivePage {
            pendingKeepZoom = false
            setNeedsLayout()
            return
        }
        if requested && !reduceMotion {
            zoom(to: minimumZoomScale, around: visibleImageCenter, animated: true)
            return
        }
        isAnimatingZoom = false
        setZoomScale(minimumZoomScale, animated: false)
        updateCenteringInsets()
        stableCenter = CGPoint(x: 0.5, y: 0.5)
        if Geometry.isUsable(bounds.size) {
            let insets = Geometry.Insets(top: contentInset.top, left: contentInset.left,
                                         bottom: contentInset.bottom, right: contentInset.right)
            contentOffset = Geometry.contentOffset(centering: stableCenter, content: contentSize, viewport: bounds.size, insets: insets)
        }
        accessibilityValue = HCZoomAccessibility.value(scale: zoomScale)
    }

    /// A pinch, its rubber band or an animated double-tap zoom is in progress; re-fitting now
    /// would fight it, so layout waits for `scrollViewDidEndZooming`.
    private var isZoomInFlight: Bool {
        if let userZoomingOverride { return userZoomingOverride }
        // Also while the user pans or the pan decelerates: setting `contentOffset` would stop the
        // fling and snap an edge bounce back.
        if isZooming || isZoomBouncing || isAnimatingZoom || isDragging || isDecelerating { return true }
        switch pinchGestureRecognizer?.state {
        case .began?, .changed?: return true
        default: return false
        }
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let viewport = bounds.size
        if needsRefit, Geometry.isUsable(viewport), !isZoomInFlight {
            let newFitted = Geometry.fittedSize(image: cgImage.naturalSize, in: viewport)
            apply(fitted: newFitted, in: viewport, keepingZoom: pendingKeepZoom ?? Geometry.isUsable(fittedSize))
        }
        updateCenteringInsets()
    }

    // MARK: UIScrollViewDelegate

    public func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    public func scrollViewDidZoom(_ scrollView: UIScrollView) {
        updateCenteringInsets()
        accessibilityValue = HCZoomAccessibility.value(scale: zoomScale)
        recordStableCenter()
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) { recordStableCenter() }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate, needsRefit { setNeedsLayout() }
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        if needsRefit { setNeedsLayout() }
    }

    public func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        isAnimatingZoom = false
        // A resize or image swap that arrived mid-zoom is applied now, and once more on the next
        // turn in case the bounce flags were still set during this layout pass.
        guard needsRefit else { return }
        setNeedsLayout()
        Task { @MainActor [weak self] in
            guard let self, self.needsRefit else { return }
            self.setNeedsLayout()
        }
    }

    /// The viewport changed, or an image swap is waiting, since the last `apply`.
    private var needsRefit: Bool { bounds.size != fittedViewport || pendingKeepZoom != nil }

    /// While the viewport is the fitted one, or during a zoom (UIKit does not clamp the offset
    /// then and the fraction does not depend on the viewport), remember the visible centre.
    private func recordStableCenter() {
        guard Geometry.isUsable(bounds.size), bounds.size == fittedViewport || isZoomInFlight else { return }
        stableCenter = Geometry.normalizedVisibleCenter(contentOffset: contentOffset, content: contentSize, viewport: bounds.size)
    }

    // MARK: Layout

    /// Lays the image out at `fitted` (its 1× size in `viewport`), then restores the zoom and the
    /// visible centre when `keepingZoom`, else shows it whole at 1×.
    private func apply(fitted: CGSize, in viewport: CGSize, keepingZoom: Bool) {
        pendingKeepZoom = nil
        if imageView.image?.cgImage !== cgImage { imageView.image = UIImage(cgImage: cgImage) }
        let scale = keepingZoom ? zoomScale : minimumZoomScale
        let center = keepingZoom ? stableCenter : CGPoint(x: 0.5, y: 0.5)
        fittedViewport = viewport
        fittedSize = fitted
        // Back to the identity transform before touching the frame (undefined under a transform).
        zoomScale = minimumZoomScale
        imageView.transform = .identity
        imageView.frame = CGRect(origin: .zero, size: fitted)
        contentSize = fitted
        zoomScale = Geometry.clampedScale(scale, minimum: minimumZoomScale, maximum: maximumZoomScale)
        updateCenteringInsets()
        let insets = Geometry.Insets(top: contentInset.top, left: contentInset.left,
                                     bottom: contentInset.bottom, right: contentInset.right)
        contentOffset = Geometry.contentOffset(centering: center, content: contentSize, viewport: viewport, insets: insets)
        accessibilityValue = HCZoomAccessibility.value(scale: zoomScale)
        // Keep what the user aimed at, not the offset the new viewport clamped it to: rotating
        // there and back returns to the same spot. Their own scroll or zoom updates it.
        stableCenter = center
    }

    private func updateCenteringInsets() {
        let insets = Geometry.centeringInsets(content: imageView.frame.size, viewport: bounds.size)
        let next = UIEdgeInsets(top: insets.top, left: insets.left, bottom: insets.bottom, right: insets.right)
        if contentInset != next { contentInset = next }
    }

    // MARK: Double tap

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        toggleZoom(at: recognizer.location(in: imageView))
    }

    /// Zooms to `HCImageZoomGeometry.doubleTapScale` around `point` (unscaled image coordinates),
    /// or back to 1×.
    public func toggleZoom(at point: CGPoint) {
        let target = Geometry.doubleTapTargetScale(current: zoomScale, minimum: minimumZoomScale, maximum: maximumZoomScale)
        zoom(to: target, around: point)
    }

    private func zoom(to target: CGFloat, around point: CGPoint, animated requested: Bool = true) {
        let animated = requested && !reduceMotion
        let moves = abs(target - zoomScale) > Geometry.zoomedEpsilon
        guard target > minimumZoomScale else {
            if animated, moves { markZoomAnimation() }
            setZoomScale(minimumZoomScale, animated: animated)
            return
        }
        let rect = Geometry.zoomRect(centeredAt: point, targetScale: target,
                                     viewport: bounds.size, content: imageView.bounds.size)
        guard !rect.isEmpty else { return }
        if animated, moves { markZoomAnimation() }
        zoom(to: rect, animated: animated)
    }

    private func markZoomAnimation() {
        isAnimatingZoom = true
        zoomAnimationGeneration += 1
        let generation = zoomAnimationGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            // Only this animation's own fallback: a later double tap has its own.
            guard let self, self.isAnimatingZoom, self.zoomAnimationGeneration == generation else { return }
            self.isAnimatingZoom = false
            if self.needsRefit { self.setNeedsLayout() }
        }
    }

    /// The image point in the middle of the viewport (unscaled image coordinates).
    public var visibleImageCenter: CGPoint {
        let scale = max(zoomScale, .leastNonzeroMagnitude)
        return CGPoint(x: (contentOffset.x + bounds.width / 2) / scale, y: (contentOffset.y + bounds.height / 2) / scale)
    }

    /// One VoiceOver adjust step around the middle of the view. Not animated, so the value
    /// VoiceOver reads right after the step is the new zoom.
    public func step(zoomIn: Bool) {
        zoom(to: Geometry.steppedScale(current: zoomScale, zoomIn: zoomIn, minimum: minimumZoomScale, maximum: maximumZoomScale),
             around: visibleImageCenter, animated: false)
    }

    // MARK: Accessibility

    public override func accessibilityActivate() -> Bool {
        zoom(to: Geometry.doubleTapTargetScale(current: zoomScale, minimum: minimumZoomScale, maximum: maximumZoomScale),
             around: visibleImageCenter, animated: false)
        return true
    }

    public override func accessibilityIncrement() { step(zoomIn: true) }

    public override func accessibilityDecrement() { step(zoomIn: false) }
}

#elseif canImport(AppKit)

private struct HCZoomScrollContainer: NSViewRepresentable {
    let cgImage: CGImage
    let reduceMotion: Bool
    let isActivePage: Bool
    let resetZoomToken: Int

    func makeNSView(context: Context) -> HCMagnifyingScrollView {
        let view = HCMagnifyingScrollView(cgImage: cgImage, reduceMotion: reduceMotion)
        view.update(cgImage: cgImage, reduceMotion: reduceMotion, isActivePage: isActivePage, resetZoomToken: resetZoomToken)
        return view
    }

    func updateNSView(_ view: HCMagnifyingScrollView, context: Context) {
        view.update(cgImage: cgImage, reduceMotion: reduceMotion, isActivePage: isActivePage, resetZoomToken: resetZoomToken)
    }
}

/// Keeps a document smaller than the visible area in the middle instead of the bottom-left corner.
private final class HCCenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let document = documentView else { return rect }
        let insets = HCImageZoomGeometry.centeringInsets(content: document.frame.size, viewport: rect.size)
        if insets.left > 0 { rect.origin.x = -insets.left }
        if insets.top > 0 { rect.origin.y = -insets.top }
        return rect
    }
}

/// `NSScrollView` magnification: trackpad pinch at the cursor, double-click, ⌘+ / ⌘- / ⌘0.
public final class HCMagnifyingScrollView: NSScrollView {
    private typealias Geometry = HCImageZoomGeometry

    private let imageView = NSImageView()
    private var cgImage: CGImage
    private var fittedSize: CGSize = .zero
    private var fittedViewport: CGSize = .zero
    private var reduceMotion: Bool
    private var isActivePage = true
    private var lastResetZoomToken = 0
    private var pendingKeepZoom: Bool?
    /// Visible-centre fraction captured just before a resize: AppKit re-constrains the clip
    /// view's origin while resizing, so it is gone by the time `layout()` runs.
    private var centerBeforeResize: CGPoint?
    /// Centre the last `apply` aimed at, with the clip origin and magnification it produced: while
    /// the user has not moved since, a resize restores the aim, not the clamped position, so
    /// resizing there and back returns to the same spot (as on iOS).
    private var intendedCenter: (center: CGPoint, origin: CGPoint, magnification: CGFloat)?
    /// A trackpad pinch is in progress; re-fitting waits for it to end (like the iOS view).
    public private(set) var isLiveMagnifying = false
    /// The bitmap the image view draws; a swap waits for `apply` so it is never drawn stretched.
    private var shownImage: CGImage

    public init(cgImage: CGImage, reduceMotion: Bool) {
        self.cgImage = cgImage
        self.shownImage = cgImage
        self.reduceMotion = reduceMotion
        super.init(frame: .zero)
        imageView.image = NSImage(cgImage: cgImage, size: cgImage.naturalSize)
        imageView.imageScaling = .scaleAxesIndependently // sized to the aspect-fit rect
        imageView.translatesAutoresizingMaskIntoConstraints = true
        imageView.setAccessibilityElement(false)
        contentView = HCCenteringClipView()
        contentView.drawsBackground = false
        documentView = imageView
        drawsBackground = false
        hasHorizontalScroller = true
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        allowsMagnification = true
        minMagnification = Geometry.minimumScale
        maxMagnification = Geometry.maximumScale

        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(handleDoubleClick(_:)))
        doubleClick.numberOfClicksRequired = 2
        contentView.addGestureRecognizer(doubleClick) // not the scrollers

        NotificationCenter.default.addObserver(self, selector: #selector(liveMagnifyWillStart),
                                               name: NSScrollView.willStartLiveMagnifyNotification, object: self)
        NotificationCenter.default.addObserver(self, selector: #selector(liveMagnifyDidEnd),
                                               name: NSScrollView.didEndLiveMagnifyNotification, object: self)

        setAccessibilityIdentifier(HCZoomAccessibility.identifier)
        setAccessibilityLabel(HCZoomAccessibility.label)
        setAccessibilityHelp(HCZoomAccessibility.hint)
    }

    public required init?(coder: NSCoder) { nil }

    public override func accessibilityValue() -> Any? { HCZoomAccessibility.value(scale: magnification) }

    /// Frame of the image in document coordinates (unaffected by magnification).
    public var contentFrame: CGRect { imageView.frame }

    public func update(
        cgImage newImage: CGImage,
        reduceMotion: Bool,
        isActivePage: Bool = true,
        resetZoomToken: Int = 0
    ) {
        self.reduceMotion = reduceMotion
        let wasActivePage = self.isActivePage
        self.isActivePage = isActivePage
        setAccessibilityIdentifier(isActivePage ? HCZoomAccessibility.identifier : nil)

        let leftActivePage = wasActivePage && !isActivePage
        let tokenChanged = resetZoomToken != lastResetZoomToken
        lastResetZoomToken = resetZoomToken

        if newImage !== cgImage {
            let oldImage = shownImage
            cgImage = newImage
            let viewport = bounds.size
            // Both fitted to one viewport (see the iOS view).
            let reference = Geometry.isUsable(viewport) ? viewport : fittedViewport
            let keep = Geometry.isUsable(reference)
                && !Geometry.shouldResetZoom(previousFitted: Geometry.fittedSize(image: oldImage.naturalSize, in: reference),
                                             newFitted: Geometry.fittedSize(image: newImage.naturalSize, in: reference))
            if Geometry.isUsable(viewport), !isLiveMagnifying {
                apply(fitted: Geometry.fittedSize(image: newImage.naturalSize, in: viewport), in: viewport, keepingZoom: keep)
            } else {
                pendingKeepZoom = (pendingKeepZoom ?? true) && keep // marks the refit (see the iOS view)
                needsLayout = true
            }
        }

        if leftActivePage {
            resetZoom(animated: false)
        } else if tokenChanged {
            resetZoom(animated: !reduceMotion)
        }
    }

    public func resetZoom(animated requested: Bool = false) {
        guard Geometry.isZoomed(magnification, minimum: minMagnification) else { return }
        if isLiveMagnifying {
            pendingKeepZoom = false
            needsLayout = true
            return
        }
        if requested && !reduceMotion {
            setScale(minMagnification, centeredAt: visibleCenter)
        } else {
            setMagnification(minMagnification, centeredAt: visibleCenter)
            if Geometry.isUsable(bounds.size), Geometry.isUsable(fittedSize) {
                let size = contentView.bounds.size
                let insets = Geometry.centeringInsets(content: fittedSize, viewport: size)
                let origin = Geometry.contentOffset(centering: CGPoint(x: 0.5, y: 0.5), content: fittedSize, viewport: size, insets: insets)
                contentView.scroll(to: contentView.constrainBoundsRect(NSRect(origin: origin, size: size)).origin)
                reflectScrolledClipView(contentView)
            }
        }
    }

    @objc private func liveMagnifyWillStart(_ note: Notification) {
        isLiveMagnifying = true
        centerBeforeResize = nil // once the pinch ends, the spot it left in view is the one to keep
    }

    @objc private func liveMagnifyDidEnd(_ note: Notification) {
        isLiveMagnifying = false
        if needsRefit { needsLayout = true }
    }

    /// The viewport changed, or an image swap is waiting, since the last `apply`.
    private var needsRefit: Bool { bounds.size != fittedViewport || pendingKeepZoom != nil }

    public override func setFrameSize(_ newSize: NSSize) {
        // Only the first resize since the last fit records it: a later step (e.g. hidden at zero
        // size, then shown) would read a clip view AppKit has already re-constrained.
        if newSize != frame.size, Geometry.isUsable(fittedViewport), centerBeforeResize == nil, !isLiveMagnifying {
            let untouched = intendedCenter.map {
                $0.origin == contentView.bounds.origin && $0.magnification == magnification
            } ?? false
            centerBeforeResize = untouched ? intendedCenter?.center : Geometry.normalizedVisibleCenter(contentOffset: contentView.bounds.origin,
                                                                  content: imageView.frame.size,
                                                                  viewport: contentView.bounds.size)
        }
        super.setFrameSize(newSize)
    }

    /// The scroll view's own size, not `contentSize`: legacy scrollers appearing on zoom shrink
    /// `contentSize`, which would otherwise read as a resize and fight the zoom.
    public override func layout() {
        super.layout()
        let viewport = bounds.size
        guard needsRefit else {
            centerBeforeResize = nil // back to the fitted size: nothing to restore
            return
        }
        guard Geometry.isUsable(viewport), !isLiveMagnifying else { return }
        let newFitted = Geometry.fittedSize(image: cgImage.naturalSize, in: viewport)
        apply(fitted: newFitted, in: viewport, keepingZoom: pendingKeepZoom ?? Geometry.isUsable(fittedSize))
    }

    /// Lays the image out at `fitted` (1× in `viewport`); keeps the magnification and the spot in
    /// the middle of the view when `keepingZoom`, else shows it whole at 1×.
    private func apply(fitted: CGSize, in viewport: CGSize, keepingZoom: Bool) {
        pendingKeepZoom = nil
        if shownImage !== cgImage {
            shownImage = cgImage
            imageView.image = NSImage(cgImage: cgImage, size: cgImage.naturalSize)
        }
        let current = Geometry.normalizedVisibleCenter(contentOffset: contentView.bounds.origin,
                                                       content: imageView.frame.size, viewport: contentView.bounds.size)
        let center = keepingZoom ? (centerBeforeResize ?? current) : CGPoint(x: 0.5, y: 0.5)
        centerBeforeResize = nil
        fittedViewport = viewport
        fittedSize = fitted
        if !keepingZoom { magnification = minMagnification }
        if imageView.frame.size != fitted {
            imageView.frame = CGRect(origin: .zero, size: fitted)
        }
        let size = contentView.bounds.size
        let insets = Geometry.centeringInsets(content: fitted, viewport: size)
        let origin = Geometry.contentOffset(centering: center, content: fitted, viewport: size, insets: insets)
        contentView.scroll(to: contentView.constrainBoundsRect(NSRect(origin: origin, size: size)).origin)
        reflectScrolledClipView(contentView)
        intendedCenter = (center, contentView.bounds.origin, magnification)
    }

    /// Visible part of the document (clip view bounds, in document coordinates).
    public var visibleDocumentRect: CGRect { contentView.bounds }

    private func setScale(_ scale: CGFloat, centeredAt point: CGPoint) {
        let target = Geometry.clampedScale(scale, minimum: minMagnification, maximum: maxMagnification)
        guard target != magnification else { return }
        if reduceMotion {
            setMagnification(target, centeredAt: point)
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                context.allowsImplicitAnimation = true
                animator().setMagnification(target, centeredAt: point)
            }
        }
    }

    private var visibleCenter: CGPoint {
        CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
    }

    @objc private func handleDoubleClick(_ recognizer: NSClickGestureRecognizer) {
        toggleZoom(at: recognizer.location(in: imageView))
    }

    /// Double-click: 2.5× around `point` (document coordinates), or back to 1×.
    public func toggleZoom(at point: CGPoint) {
        let clamped = CGPoint(x: min(max(point.x, 0), imageView.bounds.width),
                              y: min(max(point.y, 0), imageView.bounds.height))
        setScale(Geometry.doubleTapTargetScale(current: magnification, minimum: minMagnification, maximum: maxMagnification),
                 centeredAt: clamped)
    }

    /// One ⌘+ / ⌘- step around the middle of the visible area.
    public func step(zoomIn: Bool) {
        setScale(Geometry.steppedScale(current: magnification, zoomIn: zoomIn, minimum: minMagnification, maximum: maxMagnification),
                 centeredAt: visibleCenter)
    }

    /// Handles ⌘+ / ⌘- / ⌘0 while the viewer's window is key, before the menu bar sees them. No menu
    /// item uses these today; a future app-wide zoom command would be shadowed while a viewer is open.
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.shift, .numericPad, .function, .capsLock])
        guard isActivePage, flags == .command, window?.isKeyWindow == true, !isHiddenOrHasHiddenAncestor,
              let key = event.charactersIgnoringModifiers else { return super.performKeyEquivalent(with: event) }
        switch key {
        case "=", "+": step(zoomIn: true)
        case "-": step(zoomIn: false)
        case "0": setScale(minMagnification, centeredAt: visibleCenter)
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }
}

#endif
