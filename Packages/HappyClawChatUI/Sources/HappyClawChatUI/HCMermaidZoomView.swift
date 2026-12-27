import Observation
import SwiftUI
import HappyClawCore
import HappyClawDesignSystem

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Fullscreen Interactive Zoom Canvas

public struct HCMermaidFullscreenZoomCanvas: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.hcPalette) private var palette
    public let diagram: HCMermaidRenderedDiagram

    #if canImport(AppKit)
    @State private var macController = HCMermaidMacZoomController()
    #endif

    public init(diagram: HCMermaidRenderedDiagram) {
        self.diagram = diagram
    }

    public var body: some View {
        #if canImport(UIKit)
        HCMermaidUIKitZoomRepresentable(diagram: diagram, reduceMotion: reduceMotion)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        #elseif canImport(AppKit)
        VStack(spacing: 0) {
            HCMermaidAppKitZoomRepresentable(
                diagram: diagram,
                reduceMotion: reduceMotion,
                controller: macController
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().overlay(palette.border.opacity(0.6))

            HStack(spacing: 12) {
                Text("\(macController.effectivePercent)%")
                    .hcFont(.caption, weight: .semibold)
                    .monospacedDigit()
                    .foregroundStyle(palette.textSecondary)
                    .frame(minWidth: 46, alignment: .leading)

                Spacer(minLength: 8)

                Button {
                    HCHaptics.selection()
                    macController.zoomOut()
                } label: {
                    Label("缩小", systemImage: "minus.magnifyingglass")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 32, minHeight: 32)
                }
                .buttonStyle(.bordered)
                .disabled(!macController.canZoomOut)
                .accessibilityLabel("缩小图表")

                Button {
                    HCHaptics.selection()
                    macController.zoomToFit()
                } label: {
                    Text("适应窗口")
                        .hcFont(.caption, weight: .medium)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("适应窗口大小")

                Button {
                    HCHaptics.selection()
                    macController.zoomToActualSize()
                } label: {
                    Text("100%")
                        .hcFont(.caption, weight: .medium)
                        .monospacedDigit()
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("缩放到 100%")

                Button {
                    HCHaptics.selection()
                    macController.zoomIn()
                } label: {
                    Label("放大", systemImage: "plus.magnifyingglass")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 32, minHeight: 32)
                }
                .buttonStyle(.bordered)
                .disabled(!macController.canZoomIn)
                .accessibilityLabel("放大图表")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(palette.surface)
        }
        #endif
    }
}

#if canImport(UIKit)

private struct HCMermaidUIKitZoomRepresentable: UIViewRepresentable {
    let diagram: HCMermaidRenderedDiagram
    let reduceMotion: Bool

    func makeUIView(context: Context) -> HCMermaidZoomingScrollView {
        HCMermaidZoomingScrollView(diagram: diagram, reduceMotion: reduceMotion)
    }

    func updateUIView(_ view: HCMermaidZoomingScrollView, context: Context) {
        view.update(diagram: diagram, reduceMotion: reduceMotion)
    }
}

/// Native iOS/iPadOS `UIScrollView` providing 1×–6× pinch zoom, double-tap toggle, and single-finger pan.
final class HCMermaidZoomingScrollView: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()
    private var diagram: HCMermaidRenderedDiagram
    private var fittedSize: CGSize = .zero
    private var fittedViewport: CGSize = .zero
    private var reduceMotion: Bool
    private var pendingKeepZoom: Bool?
    private var stableCenter = CGPoint(x: 0.5, y: 0.5)
    private var isAnimatingZoom = false
    private var zoomAnimationGeneration = 0

    init(diagram: HCMermaidRenderedDiagram, reduceMotion: Bool) {
        self.diagram = diagram
        self.reduceMotion = reduceMotion
        super.init(frame: .zero)

        delegate = self
        minimumZoomScale = HCMermaidZoomGeometry.minimumScale
        maximumZoomScale = HCMermaidZoomGeometry.maximumScale
        bouncesZoom = true
        scrollsToTop = false
        showsHorizontalScrollIndicator = true
        showsVerticalScrollIndicator = true
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast
        backgroundColor = .clear
        clipsToBounds = true

        imageView.image = UIImage(cgImage: diagram.cgImage, scale: diagram.scale, orientation: .up)
        imageView.contentMode = .scaleToFill
        imageView.isAccessibilityElement = false
        addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)

        isAccessibilityElement = true
        accessibilityIdentifier = "hc-mermaid-zoom"
        accessibilityLabel = "Mermaid 图表"
        accessibilityHint = HCZoomAccessibility.hint
        accessibilityTraits = [.image, .adjustable]
        accessibilityValue = HCZoomAccessibility.value(scale: zoomScale)
    }

    required init?(coder: NSCoder) { nil }

    func update(diagram newDiagram: HCMermaidRenderedDiagram, reduceMotion: Bool) {
        self.reduceMotion = reduceMotion
        guard newDiagram.cgImage !== diagram.cgImage else { return }
        let oldLogical = diagram.logicalSize
        diagram = newDiagram
        let viewport = bounds.size
        let reference = HCImageZoomGeometry.isUsable(viewport) ? viewport : fittedViewport
        let keep = HCImageZoomGeometry.isUsable(reference)
            && !HCImageZoomGeometry.shouldResetZoom(
                previousFitted: HCMermaidZoomGeometry.fittedSize(logicalSize: oldLogical, in: reference),
                newFitted: HCMermaidZoomGeometry.fittedSize(logicalSize: newDiagram.logicalSize, in: reference)
            )
        guard HCImageZoomGeometry.isUsable(viewport), !isZoomInFlight else {
            pendingKeepZoom = (pendingKeepZoom ?? true) && keep
            setNeedsLayout()
            return
        }
        apply(
            fitted: HCMermaidZoomGeometry.fittedSize(logicalSize: newDiagram.logicalSize, in: viewport),
            in: viewport,
            keepingZoom: keep
        )
    }

    private var isZoomInFlight: Bool {
        if isZooming || isZoomBouncing || isAnimatingZoom || isDragging || isDecelerating { return true }
        switch pinchGestureRecognizer?.state {
        case .began?, .changed?: return true
        default: return false
        }
    }

    private var needsRefit: Bool { bounds.size != fittedViewport || pendingKeepZoom != nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        let viewport = bounds.size
        if needsRefit, HCImageZoomGeometry.isUsable(viewport), !isZoomInFlight {
            let newFitted = HCMermaidZoomGeometry.fittedSize(logicalSize: diagram.logicalSize, in: viewport)
            apply(fitted: newFitted, in: viewport, keepingZoom: pendingKeepZoom ?? HCImageZoomGeometry.isUsable(fittedSize))
        }
        updateCenteringInsets()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        updateCenteringInsets()
        accessibilityValue = HCZoomAccessibility.value(scale: zoomScale)
        recordStableCenter()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) { recordStableCenter() }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate, needsRefit { setNeedsLayout() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        if needsRefit { setNeedsLayout() }
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        isAnimatingZoom = false
        guard needsRefit else { return }
        setNeedsLayout()
        Task { @MainActor [weak self] in
            guard let self, self.needsRefit else { return }
            self.setNeedsLayout()
        }
    }

    private func recordStableCenter() {
        guard HCImageZoomGeometry.isUsable(bounds.size), bounds.size == fittedViewport || isZoomInFlight else { return }
        stableCenter = HCImageZoomGeometry.normalizedVisibleCenter(
            contentOffset: contentOffset,
            content: contentSize,
            viewport: bounds.size
        )
    }

    private func apply(fitted: CGSize, in viewport: CGSize, keepingZoom: Bool) {
        pendingKeepZoom = nil
        if imageView.image?.cgImage !== diagram.cgImage {
            imageView.image = UIImage(cgImage: diagram.cgImage, scale: diagram.scale, orientation: .up)
        }
        let scale = keepingZoom ? zoomScale : minimumZoomScale
        let center = keepingZoom ? stableCenter : CGPoint(x: 0.5, y: 0.5)
        fittedViewport = viewport
        fittedSize = fitted
        zoomScale = minimumZoomScale
        imageView.transform = .identity
        imageView.frame = CGRect(origin: .zero, size: fitted)
        contentSize = fitted
        zoomScale = HCImageZoomGeometry.clampedScale(scale, minimum: minimumZoomScale, maximum: maximumZoomScale)
        updateCenteringInsets()
        let insets = HCImageZoomGeometry.Insets(
            top: contentInset.top,
            left: contentInset.left,
            bottom: contentInset.bottom,
            right: contentInset.right
        )
        contentOffset = HCImageZoomGeometry.contentOffset(
            centering: center,
            content: contentSize,
            viewport: viewport,
            insets: insets
        )
        accessibilityValue = HCZoomAccessibility.value(scale: zoomScale)
        stableCenter = center
    }

    private func updateCenteringInsets() {
        let insets = HCImageZoomGeometry.centeringInsets(content: imageView.frame.size, viewport: bounds.size)
        let next = UIEdgeInsets(top: insets.top, left: insets.left, bottom: insets.bottom, right: insets.right)
        if contentInset != next { contentInset = next }
    }

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        HCHaptics.selection()
        let target = HCMermaidZoomGeometry.doubleTapTarget(
            current: zoomScale,
            logicalSize: diagram.logicalSize,
            fittedSize: fittedSize
        )
        zoom(to: target, around: recognizer.location(in: imageView))
    }

    private func zoom(to target: CGFloat, around point: CGPoint, animated requested: Bool = true) {
        let animated = requested && !reduceMotion
        let moves = abs(target - zoomScale) > HCImageZoomGeometry.zoomedEpsilon
        guard target > minimumZoomScale else {
            if animated, moves { markZoomAnimation() }
            setZoomScale(minimumZoomScale, animated: animated)
            return
        }
        let rect = HCImageZoomGeometry.zoomRect(
            centeredAt: point,
            targetScale: target,
            viewport: bounds.size,
            content: imageView.bounds.size
        )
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
            guard let self, self.isAnimatingZoom, self.zoomAnimationGeneration == generation else { return }
            self.isAnimatingZoom = false
            if self.needsRefit { self.setNeedsLayout() }
        }
    }

    private var visibleImageCenter: CGPoint {
        let scale = max(zoomScale, .leastNonzeroMagnitude)
        return CGPoint(x: (contentOffset.x + bounds.width / 2) / scale, y: (contentOffset.y + bounds.height / 2) / scale)
    }

    override func accessibilityActivate() -> Bool {
        let target = HCMermaidZoomGeometry.doubleTapTarget(
            current: zoomScale,
            logicalSize: diagram.logicalSize,
            fittedSize: fittedSize
        )
        zoom(to: target, around: visibleImageCenter, animated: false)
        return true
    }

    override func accessibilityIncrement() {
        let next = HCImageZoomGeometry.steppedScale(
            current: zoomScale,
            zoomIn: true,
            minimum: minimumZoomScale,
            maximum: maximumZoomScale
        )
        zoom(to: next, around: visibleImageCenter, animated: false)
    }

    override func accessibilityDecrement() {
        let next = HCImageZoomGeometry.steppedScale(
            current: zoomScale,
            zoomIn: false,
            minimum: minimumZoomScale,
            maximum: maximumZoomScale
        )
        zoom(to: next, around: visibleImageCenter, animated: false)
    }
}

#elseif canImport(AppKit)

@MainActor @Observable
final class HCMermaidMacZoomController {
    fileprivate weak var scrollView: HCMermaidMagnifyingScrollView?
    var effectivePercent: Int = 100
    var canZoomIn: Bool = true
    var canZoomOut: Bool = false

    func zoomIn() { scrollView?.step(zoomIn: true) }
    func zoomOut() { scrollView?.step(zoomIn: false) }
    func zoomToFit() { scrollView?.zoomToFit() }
    func zoomToActualSize() { scrollView?.zoomToActualSize() }

    fileprivate func sync(magnification: CGFloat, logicalSize: CGSize, fittedSize: CGSize) {
        let nextPercent = HCMermaidZoomGeometry.effectivePercent(
            zoomScale: magnification,
            logicalSize: logicalSize,
            fittedSize: fittedSize
        )
        let nextCanZoomIn = magnification < HCMermaidZoomGeometry.maximumScale - HCImageZoomGeometry.zoomedEpsilon
        let nextCanZoomOut = magnification > HCMermaidZoomGeometry.minimumScale + HCImageZoomGeometry.zoomedEpsilon
        if effectivePercent != nextPercent { effectivePercent = nextPercent }
        if canZoomIn != nextCanZoomIn { canZoomIn = nextCanZoomIn }
        if canZoomOut != nextCanZoomOut { canZoomOut = nextCanZoomOut }
    }
}

private struct HCMermaidAppKitZoomRepresentable: NSViewRepresentable {
    let diagram: HCMermaidRenderedDiagram
    let reduceMotion: Bool
    let controller: HCMermaidMacZoomController

    func makeNSView(context: Context) -> HCMermaidMagnifyingScrollView {
        let view = HCMermaidMagnifyingScrollView(diagram: diagram, reduceMotion: reduceMotion, controller: controller)
        controller.scrollView = view
        return view
    }

    func updateNSView(_ view: HCMermaidMagnifyingScrollView, context: Context) {
        controller.scrollView = view
        view.update(diagram: diagram, reduceMotion: reduceMotion)
    }
}

private final class HCMermaidCenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let document = documentView else { return rect }
        let insets = HCImageZoomGeometry.centeringInsets(content: document.frame.size, viewport: rect.size)
        if insets.left > 0 { rect.origin.x = -insets.left }
        if insets.top > 0 { rect.origin.y = -insets.top }
        return rect
    }
}

final class HCMermaidMagnifyingScrollView: NSScrollView {
    private let imageView = NSImageView()
    private var diagram: HCMermaidRenderedDiagram
    private var shownImage: CGImage
    private weak var controller: HCMermaidMacZoomController?
    private var fittedSize: CGSize = .zero
    private var fittedViewport: CGSize = .zero
    private var pendingKeepZoom: Bool?
    private var centerBeforeResize: CGPoint?
    private var reduceMotion: Bool
    private var isLiveMagnifying = false

    init(diagram: HCMermaidRenderedDiagram, reduceMotion: Bool, controller: HCMermaidMacZoomController) {
        self.diagram = diagram
        self.shownImage = diagram.cgImage
        self.reduceMotion = reduceMotion
        self.controller = controller
        super.init(frame: .zero)

        imageView.image = NSImage(cgImage: diagram.cgImage, size: diagram.logicalSize)
        imageView.imageScaling = .scaleAxesIndependently
        imageView.translatesAutoresizingMaskIntoConstraints = true
        imageView.setAccessibilityElement(false)

        contentView = HCMermaidCenteringClipView()
        contentView.drawsBackground = false
        documentView = imageView
        drawsBackground = false
        hasHorizontalScroller = true
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        allowsMagnification = true
        minMagnification = HCMermaidZoomGeometry.minimumScale
        maxMagnification = HCMermaidZoomGeometry.maximumScale

        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(handleDoubleClick(_:)))
        doubleClick.numberOfClicksRequired = 2
        contentView.addGestureRecognizer(doubleClick)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(liveMagnifyWillStart),
            name: NSScrollView.willStartLiveMagnifyNotification,
            object: self
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(liveMagnifyDidEnd),
            name: NSScrollView.didEndLiveMagnifyNotification,
            object: self
        )

        setAccessibilityIdentifier("hc-mermaid-zoom")
        setAccessibilityLabel("Mermaid 图表")
        setAccessibilityHelp(HCZoomAccessibility.hint)
    }

    required init?(coder: NSCoder) { nil }

    override func accessibilityValue() -> Any? {
        HCZoomAccessibility.value(scale: magnification)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private var needsRefit: Bool { bounds.size != fittedViewport || pendingKeepZoom != nil }

    func update(diagram newDiagram: HCMermaidRenderedDiagram, reduceMotion: Bool) {
        self.reduceMotion = reduceMotion
        guard newDiagram.cgImage !== diagram.cgImage else { return }
        let oldLogical = diagram.logicalSize
        diagram = newDiagram
        let viewport = bounds.size
        let reference = HCImageZoomGeometry.isUsable(viewport) ? viewport : fittedViewport
        let keep = HCImageZoomGeometry.isUsable(reference)
            && !HCImageZoomGeometry.shouldResetZoom(
                previousFitted: HCMermaidZoomGeometry.fittedSize(logicalSize: oldLogical, in: reference),
                newFitted: HCMermaidZoomGeometry.fittedSize(logicalSize: newDiagram.logicalSize, in: reference)
            )
        pendingKeepZoom = (pendingKeepZoom ?? true) && keep
        needsLayout = true
    }

    @objc private func liveMagnifyWillStart(_ note: Notification) {
        isLiveMagnifying = true
        centerBeforeResize = nil
    }

    @objc private func liveMagnifyDidEnd(_ note: Notification) {
        isLiveMagnifying = false
        if needsRefit {
            needsLayout = true
        }
        scheduleSyncController()
    }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size, HCImageZoomGeometry.isUsable(fittedViewport), centerBeforeResize == nil, !isLiveMagnifying {
            centerBeforeResize = HCImageZoomGeometry.normalizedVisibleCenter(
                contentOffset: contentView.bounds.origin,
                content: imageView.frame.size,
                viewport: contentView.bounds.size
            )
        }
        super.setFrameSize(newSize)
    }

    override func layout() {
        super.layout()
        let viewport = bounds.size
        guard needsRefit else {
            centerBeforeResize = nil
            return
        }
        guard HCImageZoomGeometry.isUsable(viewport), !isLiveMagnifying else { return }
        let keepZoom = pendingKeepZoom ?? HCImageZoomGeometry.isUsable(fittedSize)
        pendingKeepZoom = nil
        if shownImage !== diagram.cgImage {
            shownImage = diagram.cgImage
            imageView.image = NSImage(cgImage: diagram.cgImage, size: diagram.logicalSize)
        }
        let current = HCImageZoomGeometry.normalizedVisibleCenter(
            contentOffset: contentView.bounds.origin,
            content: imageView.frame.size,
            viewport: contentView.bounds.size
        )
        let center = keepZoom ? (centerBeforeResize ?? current) : CGPoint(x: 0.5, y: 0.5)
        centerBeforeResize = nil
        let nextFitted = HCMermaidZoomGeometry.fittedSize(logicalSize: diagram.logicalSize, in: viewport)
        fittedViewport = viewport
        fittedSize = nextFitted
        if !keepZoom { magnification = minMagnification }
        if imageView.frame.size != nextFitted {
            imageView.frame = CGRect(origin: .zero, size: nextFitted)
        }
        let visible = contentView.bounds.size
        let insets = HCImageZoomGeometry.centeringInsets(content: nextFitted, viewport: visible)
        let origin = HCImageZoomGeometry.contentOffset(
            centering: center,
            content: nextFitted,
            viewport: visible,
            insets: insets
        )
        contentView.scroll(to: contentView.constrainBoundsRect(NSRect(origin: origin, size: visible)).origin)
        reflectScrolledClipView(contentView)
        scheduleSyncController()
    }

    private func scheduleSyncController() {
        Task { @MainActor [weak self] in
            self?.syncController()
        }
    }

    private var visibleCenter: CGPoint {
        CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
    }

    private func setScale(_ scale: CGFloat, centeredAt point: CGPoint) {
        let target = HCImageZoomGeometry.clampedScale(scale, minimum: minMagnification, maximum: maxMagnification)
        if reduceMotion {
            setMagnification(target, centeredAt: point)
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                context.allowsImplicitAnimation = true
                animator().setMagnification(target, centeredAt: point)
            }
        }
        syncController(overrideMagnification: target)
    }

    func step(zoomIn: Bool) {
        let next = zoomIn
            ? magnification * HCMermaidZoomGeometry.stepFactor
            : magnification / HCMermaidZoomGeometry.stepFactor
        let clamped = HCImageZoomGeometry.clampedScale(next, minimum: minMagnification, maximum: maxMagnification)
        let snapped = HCImageZoomGeometry.isZoomed(clamped, minimum: minMagnification) ? clamped : minMagnification
        setScale(snapped, centeredAt: visibleCenter)
    }

    func zoomToFit() {
        setScale(minMagnification, centeredAt: visibleCenter)
    }

    func zoomToActualSize() {
        let actual = HCMermaidZoomGeometry.actualSizeScale(logicalSize: diagram.logicalSize, fittedSize: fittedSize)
        setScale(actual, centeredAt: visibleCenter)
    }

    @objc private func handleDoubleClick(_ recognizer: NSClickGestureRecognizer) {
        let point = recognizer.location(in: imageView)
        let clamped = CGPoint(
            x: min(max(point.x, 0), imageView.bounds.width),
            y: min(max(point.y, 0), imageView.bounds.height)
        )
        let target = HCMermaidZoomGeometry.doubleTapTarget(
            current: magnification,
            logicalSize: diagram.logicalSize,
            fittedSize: fittedSize
        )
        setScale(target, centeredAt: clamped)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.shift, .numericPad, .function, .capsLock])
        guard flags == .command, window?.isKeyWindow == true, !isHiddenOrHasHiddenAncestor,
              let key = event.charactersIgnoringModifiers else {
            return super.performKeyEquivalent(with: event)
        }
        switch key {
        case "=", "+": step(zoomIn: true)
        case "-": step(zoomIn: false)
        case "0": zoomToFit()
        case "1": zoomToActualSize()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    private func syncController(overrideMagnification: CGFloat? = nil) {
        controller?.sync(
            magnification: overrideMagnification ?? magnification,
            logicalSize: diagram.logicalSize,
            fittedSize: fittedSize
        )
    }
}

#endif
