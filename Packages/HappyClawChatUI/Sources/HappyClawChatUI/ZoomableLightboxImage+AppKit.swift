#if canImport(AppKit) && !canImport(UIKit)
import AppKit
import HappyClawCore
import HappyClawFeatureSupport
import SwiftUI

struct HCZoomScrollContainer: NSViewRepresentable {
    let cgImage: CGImage
    let reduceMotion: Bool
    let isActivePage: Bool
    let resetZoomToken: Int
    let animatedData: Data?
    let isAnimated: Bool
    let playAnimatedImages: Bool
    let onSingleTap: (() -> Void)?
    let onZoomScaleChanged: ((CGFloat) -> Void)?
    let onPullDismissChanged: ((CGSize) -> Void)?
    let onPullDismissEnded: ((CGSize, CGPoint) -> Void)?

    func makeNSView(context: Context) -> HCMagnifyingScrollView {
        let view = HCMagnifyingScrollView(cgImage: cgImage, reduceMotion: reduceMotion)
        apply(to: view)
        return view
    }

    func updateNSView(_ view: HCMagnifyingScrollView, context: Context) {
        apply(to: view)
    }

    static func dismantleNSView(_ view: HCMagnifyingScrollView, coordinator: ()) {
        view.stopAnimation()
    }

    private func apply(to view: HCMagnifyingScrollView) {
        view.onSingleTap = onSingleTap
        view.onZoomScaleChanged = onZoomScaleChanged
        view.update(
            cgImage: cgImage,
            reduceMotion: reduceMotion,
            isActivePage: isActivePage,
            resetZoomToken: resetZoomToken,
            animatedData: animatedData,
            isAnimated: isAnimated,
            playAnimatedImages: playAnimatedImages
        )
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
public final class HCMagnifyingScrollView: NSScrollView, NSGestureRecognizerDelegate {
    private typealias Geometry = HCImageZoomGeometry

    private let imageView = NSImageView()
    private let animationDriver = HCLightboxAnimationDriver()
    private var cgImage: CGImage
    private var animatedData: Data?
    private var isAnimated = false
    private var playAnimatedImages = true
    public var onSingleTap: (() -> Void)?
    public var onZoomScaleChanged: ((CGFloat) -> Void)?
    private var singleClickRecognizer: NSClickGestureRecognizer?
    private var doubleClickRecognizer: NSClickGestureRecognizer?
    private var lastReportedScale: CGFloat = 1
    /// Suppresses synchronous `onZoomScaleChanged` callbacks while SwiftUI is executing `updateNSView`.
    private var isApplyingSwiftUIUpdate = false
    private var fittedSize: CGSize = .zero
    private var fittedViewport: CGSize = .zero
    private var reduceMotion: Bool
    private var isActivePage = true
    private var lastResetZoomToken = 0
    private var pendingKeepZoom: Bool?
    private var centerBeforeResize: CGPoint?
    private var intendedCenter: (center: CGPoint, origin: CGPoint, magnification: CGFloat)?
    public private(set) var isLiveMagnifying = false
    private var shownImage: CGImage

    public init(cgImage: CGImage, reduceMotion: Bool) {
        self.cgImage = cgImage
        self.shownImage = cgImage
        self.reduceMotion = reduceMotion
        super.init(frame: .zero)
        imageView.image = NSImage(cgImage: cgImage, size: cgImage.naturalSize)
        imageView.imageScaling = .scaleAxesIndependently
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
        contentView.addGestureRecognizer(doubleClick)
        self.doubleClickRecognizer = doubleClick

        let singleClick = NSClickGestureRecognizer(target: self, action: #selector(handleSingleClick(_:)))
        singleClick.numberOfClicksRequired = 1
        singleClick.delegate = self
        contentView.addGestureRecognizer(singleClick)
        self.singleClickRecognizer = singleClick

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

    public var contentFrame: CGRect { imageView.frame }

    public func update(
        cgImage newImage: CGImage,
        reduceMotion: Bool,
        isActivePage: Bool = true,
        resetZoomToken: Int = 0,
        animatedData: Data? = nil,
        isAnimated: Bool = false,
        playAnimatedImages: Bool = true
    ) {
        isApplyingSwiftUIUpdate = true
        defer { isApplyingSwiftUIUpdate = false }
        self.reduceMotion = reduceMotion
        self.animatedData = animatedData
        self.isAnimated = isAnimated
        self.playAnimatedImages = playAnimatedImages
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
            let reference = Geometry.isUsable(viewport) ? viewport : fittedViewport
            let keep = Geometry.isUsable(reference)
                && !Geometry.shouldResetZoom(previousFitted: Geometry.fittedSize(image: oldImage.naturalSize, in: reference),
                                             newFitted: Geometry.fittedSize(image: newImage.naturalSize, in: reference))
            if Geometry.isUsable(viewport), !isLiveMagnifying {
                apply(fitted: Geometry.fittedSize(image: newImage.naturalSize, in: viewport), in: viewport, keepingZoom: keep)
            } else {
                pendingKeepZoom = (pendingKeepZoom ?? true) && keep
                needsLayout = true
            }
        }

        if leftActivePage {
            resetZoom(animated: false)
        } else if tokenChanged {
            resetZoom(animated: !reduceMotion)
        }
        syncAnimation()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncAnimation()
    }

    func stopAnimation() {
        animationDriver.stop()
    }

    private func syncAnimation() {
        animationDriver.sync(
            data: animatedData,
            isAnimated: isAnimated,
            isActivePage: isActivePage,
            playAnimatedImages: playAnimatedImages,
            inWindow: window != nil,
            applyFrame: { [weak self] frame in
                self?.imageView.image = NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height))
            },
            restoreStill: { [weak self] in
                guard let self else { return }
                self.imageView.image = NSImage(cgImage: self.cgImage, size: self.cgImage.naturalSize)
            }
        )
    }

    private func notifyZoomScaleIfChanged() {
        let scale = magnification
        guard abs(scale - lastReportedScale) > 0.005 else { return }
        lastReportedScale = scale
        if isApplyingSwiftUIUpdate {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onZoomScaleChanged?(self.magnification)
            }
        } else {
            onZoomScaleChanged?(scale)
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
            notifyZoomScaleIfChanged()
        }
    }

    @objc private func liveMagnifyWillStart(_ note: Notification) {
        isLiveMagnifying = true
        centerBeforeResize = nil
    }

    @objc private func liveMagnifyDidEnd(_ note: Notification) {
        isLiveMagnifying = false
        notifyZoomScaleIfChanged()
        if needsRefit { needsLayout = true }
    }

    private var needsRefit: Bool { bounds.size != fittedViewport || pendingKeepZoom != nil }

    public override func setFrameSize(_ newSize: NSSize) {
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

    public override func layout() {
        super.layout()
        let viewport = bounds.size
        guard needsRefit else {
            centerBeforeResize = nil
            return
        }
        guard Geometry.isUsable(viewport), !isLiveMagnifying else { return }
        let newFitted = Geometry.fittedSize(image: cgImage.naturalSize, in: viewport)
        apply(fitted: newFitted, in: viewport, keepingZoom: pendingKeepZoom ?? Geometry.isUsable(fittedSize))
    }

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
        notifyZoomScaleIfChanged()
    }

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
        lastReportedScale = target
        onZoomScaleChanged?(target)
    }

    private var visibleCenter: CGPoint {
        CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
    }

    public func gestureRecognizer(
        _ gestureRecognizer: NSGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: NSGestureRecognizer
    ) -> Bool {
        gestureRecognizer === singleClickRecognizer && otherGestureRecognizer === doubleClickRecognizer
    }

    @objc private func handleSingleClick(_ recognizer: NSClickGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        onSingleTap?()
    }

    @objc private func handleDoubleClick(_ recognizer: NSClickGestureRecognizer) {
        toggleZoom(at: recognizer.location(in: imageView))
    }

    public func toggleZoom(at point: CGPoint) {
        let clamped = CGPoint(x: min(max(point.x, 0), imageView.bounds.width),
                              y: min(max(point.y, 0), imageView.bounds.height))
        setScale(Geometry.doubleTapTargetScale(current: magnification, minimum: minMagnification, maximum: maxMagnification),
                 centeredAt: clamped)
    }

    public func step(zoomIn: Bool) {
        setScale(Geometry.steppedScale(current: magnification, zoomIn: zoomIn, minimum: minMagnification, maximum: maxMagnification),
                 centeredAt: visibleCenter)
    }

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
