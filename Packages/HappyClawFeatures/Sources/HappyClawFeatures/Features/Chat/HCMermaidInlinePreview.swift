import SwiftUI
import HappyClawCore

// MARK: - Inline Horizontal Edge-Fade Scroll & Fitted Preview

/// Horizontal scroll container that fades its trailing (and leading when scrolled) edges while
/// additional content overflows, communicating scrollability without stealing vertical scrolling
/// or swipe-to-quote gestures.
struct HCMermaidSidewaysScroll<Content: View>: View {
    @ViewBuilder var content: Content
    @State private var hasMoreLeading = false
    @State private var hasMoreTrailing = false

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            content
        }
        .hcExcludedFromSwipeToQuote()
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .onScrollGeometryChange(for: EdgeState.self) { geo in
            EdgeState(
                leading: geo.visibleRect.minX > 1,
                trailing: geo.visibleRect.maxX < geo.contentSize.width - 1
            )
        } action: { _, next in
            hasMoreLeading = next.leading
            hasMoreTrailing = next.trailing
        }
        .mask {
            LinearGradient(
                stops: [
                    .init(color: hasMoreLeading ? .clear : .black, location: 0),
                    .init(color: .black, location: hasMoreLeading ? 0.06 : 0),
                    .init(color: .black, location: hasMoreTrailing ? 0.88 : 1),
                    .init(color: hasMoreTrailing ? .clear : .black, location: 1),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
    }

    private struct EdgeState: Equatable {
        let leading: Bool
        let trailing: Bool
    }
}

/// Adaptive inline diagram preview: fits the card width while keeping text readable (`minScale`),
/// scrolling horizontally with edge fade when the diagram is wider than the chat column.
struct HCMermaidFittedDiagramView: View {
    let diagram: HCMermaidRenderedDiagram
    let onTap: () -> Void
    @State private var availableWidth: CGFloat = 0

    static let minScale: CGFloat = 0.65

    static func displaySize(logicalSize: CGSize, availableWidth: CGFloat) -> CGSize {
        guard logicalSize.width.isFinite, logicalSize.height.isFinite,
              logicalSize.width > 0, logicalSize.height > 0 else {
            return CGSize(width: 200, height: 120)
        }
        let scale: CGFloat
        if availableWidth > 1 {
            scale = max(min(1.0, availableWidth / logicalSize.width), minScale)
        } else {
            scale = 1.0
        }
        return CGSize(
            width: max(1, (logicalSize.width * scale).rounded()),
            height: max(1, (logicalSize.height * scale).rounded())
        )
    }

    var body: some View {
        let shown = Self.displaySize(logicalSize: diagram.logicalSize, availableWidth: availableWidth)
        let imageView = diagram.swiftUIImage
            .resizable()
            .interpolation(.high)
            .frame(width: shown.width, height: shown.height)
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)

        // Measure the column width via a non-expanding clear frame so wide diagrams never push out
        // the chat row width.
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: shown.height)
            .overlay(alignment: shown.width <= max(availableWidth, 1) ? .center : .leading) {
                if availableWidth > 1, shown.width > availableWidth + 1 {
                    HCMermaidSidewaysScroll {
                        imageView
                    }
                } else {
                    imageView
                }
            }
            .clipped()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                if abs(width - availableWidth) > 0.5 {
                    availableWidth = width
                }
            }
    }
}

// MARK: - Fullscreen Zoom Geometry

/// Pure zoom math for the Mermaid fullscreen viewer (1×–6× pinch/magnify, crisp non-upscaled fit,
/// and 100% actual-size scale calculation).
enum HCMermaidZoomGeometry {
    static let minimumScale: CGFloat = 1.0
    static let maximumScale: CGFloat = 6.0
    static let doubleTapScale: CGFloat = 2.5
    static let stepFactor: CGFloat = 1.35

    /// Fits `logicalSize` inside `viewport` without upscaling compact diagrams past 1:1 logical size.
    static func fittedSize(logicalSize: CGSize, in viewport: CGSize) -> CGSize {
        guard HCImageZoomGeometry.isUsable(viewport) else { return .zero }
        guard HCImageZoomGeometry.isUsable(logicalSize) else { return viewport }
        let ratio = min(1.0, viewport.width / logicalSize.width, viewport.height / logicalSize.height)
        return CGSize(
            width: max(1, min(viewport.width, logicalSize.width * ratio)),
            height: max(1, min(viewport.height, logicalSize.height * ratio))
        )
    }

    /// The zoom scale that displays the diagram at 100% of its native logical size.
    static func actualSizeScale(logicalSize: CGSize, fittedSize: CGSize) -> CGFloat {
        guard HCImageZoomGeometry.isUsable(logicalSize), HCImageZoomGeometry.isUsable(fittedSize) else {
            return minimumScale
        }
        let raw = logicalSize.width / fittedSize.width
        return HCImageZoomGeometry.clampedScale(raw, minimum: minimumScale, maximum: maximumScale)
    }

    /// Target scale for a double tap/click: returns to 1× when zoomed, otherwise zooms to at least
    /// `doubleTapScale` (or `actualSizeScale` if the diagram is very wide).
    static func doubleTapTarget(current: CGFloat, logicalSize: CGSize, fittedSize: CGSize) -> CGFloat {
        if HCImageZoomGeometry.isZoomed(current, minimum: minimumScale) {
            return minimumScale
        }
        let actual = actualSizeScale(logicalSize: logicalSize, fittedSize: fittedSize)
        let desired = max(doubleTapScale, actual)
        return HCImageZoomGeometry.clampedScale(desired, minimum: minimumScale, maximum: maximumScale)
    }

    /// Effective display percentage relative to 1:1 logical size (e.g., 100 means 100%).
    static func effectivePercent(zoomScale: CGFloat, logicalSize: CGSize, fittedSize: CGSize) -> Int {
        guard zoomScale.isFinite, zoomScale > 0,
              HCImageZoomGeometry.isUsable(logicalSize),
              HCImageZoomGeometry.isUsable(fittedSize) else {
            return 100
        }
        let ratio = (fittedSize.width * zoomScale) / logicalSize.width
        return max(10, Int((ratio * 100).rounded()))
    }
}
