import SwiftUI
import HappyClawCore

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
struct HCZoomableLightboxImage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let bitmap: ChatBitmap

    var body: some View {
        HCZoomScrollContainer(cgImage: bitmap.cgImage, reduceMotion: reduceMotion)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Accessibility of the zooming view: one image element whose value is the zoom level
/// (also how UI tests read the result of a pinch) and whose activation toggles the zoom.
enum HCZoomAccessibility {
    static let identifier = "hc-lightbox-zoom"
    static let label = "图片"
    static let hint = "双指捏合或连按两下可缩放"

    static func value(scale: CGFloat) -> String {
        let percent = scale.isFinite ? Int((scale * 100).rounded()) : 100
        return "缩放 \(percent)%"
    }

    static func naturalSize(of image: CGImage) -> CGSize {
        CGSize(width: image.width, height: image.height)
    }
}

#if canImport(UIKit)

private struct HCZoomScrollContainer: UIViewRepresentable {
    let cgImage: CGImage
    let reduceMotion: Bool

    func makeUIView(context: Context) -> HCZoomingScrollView {
        HCZoomingScrollView(cgImage: cgImage, reduceMotion: reduceMotion)
    }

    func updateUIView(_ view: HCZoomingScrollView, context: Context) {
        view.update(cgImage: cgImage, reduceMotion: reduceMotion)
    }
}

/// `UIScrollView` whose zooming view is a `UIImageView` at the aspect-fit size.
final class HCZoomingScrollView: UIScrollView, UIScrollViewDelegate {
    private typealias Geometry = HCImageZoomGeometry

    private let imageView = UIImageView()
    private var cgImage: CGImage
    private var fittedSize: CGSize = .zero
    /// Viewport the content was last fitted to; a new one (rotation, split view, Stage Manager
    /// resize) re-fits the image at 1×.
    private var fittedViewport: CGSize = .zero
    private var reduceMotion: Bool

    init(cgImage: CGImage, reduceMotion: Bool) {
        self.cgImage = cgImage
        self.reduceMotion = reduceMotion
        super.init(frame: .zero)
        delegate = self
        minimumZoomScale = Geometry.minimumScale
        maximumZoomScale = Geometry.maximumScale
        bouncesZoom = !reduceMotion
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

        isAccessibilityElement = true
        accessibilityIdentifier = HCZoomAccessibility.identifier
        accessibilityLabel = HCZoomAccessibility.label
        accessibilityHint = HCZoomAccessibility.hint
        accessibilityTraits = [.image, .allowsDirectInteraction]
        accessibilityValue = HCZoomAccessibility.value(scale: zoomScale)
    }

    required init?(coder: NSCoder) { nil }

    /// Frame of the zoomed image in scroll-view content coordinates.
    var contentFrame: CGRect { imageView.frame }

    func update(cgImage newImage: CGImage, reduceMotion: Bool) {
        if self.reduceMotion != reduceMotion {
            self.reduceMotion = reduceMotion
            bouncesZoom = !reduceMotion
        }
        guard newImage !== cgImage else { return }
        cgImage = newImage
        imageView.image = UIImage(cgImage: newImage)
        refit(forceReset: false)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != fittedViewport { refit(forceReset: true) }
        updateCenteringInsets()
    }

    // MARK: UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        updateCenteringInsets()
        accessibilityValue = HCZoomAccessibility.value(scale: zoomScale)
    }

    // MARK: Layout

    private func refit(forceReset: Bool) {
        let viewport = bounds.size
        guard Geometry.isUsable(viewport) else { return }
        fittedViewport = viewport
        let newFitted = Geometry.fittedSize(image: HCZoomAccessibility.naturalSize(of: cgImage), in: viewport)
        let reset = forceReset || Geometry.shouldResetZoom(previousFitted: fittedSize, newFitted: newFitted)
        fittedSize = newFitted
        if reset {
            zoomScale = minimumZoomScale
            imageView.frame = CGRect(origin: .zero, size: newFitted)
            contentSize = newFitted
            updateCenteringInsets()
            contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
            accessibilityValue = HCZoomAccessibility.value(scale: zoomScale)
        } else if imageView.bounds.size != newFitted {
            // Same picture at another resolution: keep the zoom, adopt the exact fitted size.
            imageView.bounds = CGRect(origin: .zero, size: newFitted)
            imageView.frame.origin = .zero
            contentSize = imageView.frame.size
            updateCenteringInsets()
        }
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

    /// Zooms to `HCImageZoomGeometry.doubleTapScale` around `point` (content coordinates), or back to 1×.
    func toggleZoom(at point: CGPoint) {
        let target = Geometry.doubleTapTargetScale(current: zoomScale, minimum: minimumZoomScale, maximum: maximumZoomScale)
        let animated = !reduceMotion
        guard target > minimumZoomScale else {
            setZoomScale(minimumZoomScale, animated: animated)
            return
        }
        let rect = Geometry.zoomRect(centeredAt: point, targetScale: target,
                                     viewport: bounds.size, content: imageView.bounds.size)
        guard !rect.isEmpty else { return }
        zoom(to: rect, animated: animated)
    }

    // MARK: Accessibility

    override func accessibilityActivate() -> Bool {
        toggleZoom(at: CGPoint(x: imageView.bounds.midX, y: imageView.bounds.midY))
        return true
    }
}

#elseif canImport(AppKit)

private struct HCZoomScrollContainer: NSViewRepresentable {
    let cgImage: CGImage
    let reduceMotion: Bool

    func makeNSView(context: Context) -> HCMagnifyingScrollView {
        HCMagnifyingScrollView(cgImage: cgImage, reduceMotion: reduceMotion)
    }

    func updateNSView(_ view: HCMagnifyingScrollView, context: Context) {
        view.update(cgImage: cgImage, reduceMotion: reduceMotion)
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
final class HCMagnifyingScrollView: NSScrollView {
    private typealias Geometry = HCImageZoomGeometry

    private let imageView = NSImageView()
    private var cgImage: CGImage
    private var fittedSize: CGSize = .zero
    private var fittedViewport: CGSize = .zero
    private var reduceMotion: Bool

    init(cgImage: CGImage, reduceMotion: Bool) {
        self.cgImage = cgImage
        self.reduceMotion = reduceMotion
        super.init(frame: .zero)
        imageView.image = NSImage(cgImage: cgImage, size: HCZoomAccessibility.naturalSize(of: cgImage))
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
        addGestureRecognizer(doubleClick)

        setAccessibilityIdentifier(HCZoomAccessibility.identifier)
        setAccessibilityLabel(HCZoomAccessibility.label)
        setAccessibilityHelp(HCZoomAccessibility.hint)
    }

    required init?(coder: NSCoder) { nil }

    override func accessibilityValue() -> Any? { HCZoomAccessibility.value(scale: magnification) }

    /// Frame of the image in document coordinates (unaffected by magnification).
    var contentFrame: CGRect { imageView.frame }

    func update(cgImage newImage: CGImage, reduceMotion: Bool) {
        self.reduceMotion = reduceMotion
        guard newImage !== cgImage else { return }
        cgImage = newImage
        imageView.image = NSImage(cgImage: newImage, size: HCZoomAccessibility.naturalSize(of: newImage))
        refit(forceReset: false)
    }

    override func layout() {
        super.layout()
        if contentSize != fittedViewport { refit(forceReset: true) }
    }

    private func refit(forceReset: Bool) {
        let viewport = contentSize
        guard Geometry.isUsable(viewport) else { return }
        fittedViewport = viewport
        let newFitted = Geometry.fittedSize(image: HCZoomAccessibility.naturalSize(of: cgImage), in: viewport)
        let reset = forceReset || Geometry.shouldResetZoom(previousFitted: fittedSize, newFitted: newFitted)
        fittedSize = newFitted
        if reset { magnification = minMagnification }
        if imageView.frame.size != newFitted {
            imageView.frame = CGRect(origin: .zero, size: newFitted)
        }
        contentView.bounds = contentView.constrainBoundsRect(contentView.bounds)
        reflectScrolledClipView(contentView)
    }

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
    func toggleZoom(at point: CGPoint) {
        let clamped = CGPoint(x: min(max(point.x, 0), imageView.bounds.width),
                              y: min(max(point.y, 0), imageView.bounds.height))
        setScale(Geometry.doubleTapTargetScale(current: magnification, minimum: minMagnification, maximum: maxMagnification),
                 centeredAt: clamped)
    }

    /// One ⌘+ / ⌘- step around the middle of the visible area.
    func step(zoomIn: Bool) {
        setScale(Geometry.steppedScale(current: magnification, zoomIn: zoomIn, minimum: minMagnification, maximum: maxMagnification),
                 centeredAt: visibleCenter)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.shift, .numericPad, .function])
        guard flags == .command, window?.isKeyWindow == true, !isHiddenOrHasHiddenAncestor,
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
