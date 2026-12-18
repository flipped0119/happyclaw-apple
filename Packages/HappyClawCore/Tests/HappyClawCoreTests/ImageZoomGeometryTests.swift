import CoreGraphics
import HappyClawCore
import Testing

@Suite("Image viewer zoom geometry")
struct ImageZoomGeometryTests {
    typealias G = HCImageZoomGeometry

    @Test func fitsWideAndTallImagesInsideViewport() {
        let viewport = CGSize(width: 400, height: 800)
        #expect(G.fittedSize(image: CGSize(width: 2000, height: 1000), in: viewport) == CGSize(width: 400, height: 200))
        #expect(G.fittedSize(image: CGSize(width: 1000, height: 4000), in: viewport) == CGSize(width: 200, height: 800))
    }

    @Test func smallImagesScaleUpToFit() {
        #expect(G.fittedSize(image: CGSize(width: 40, height: 20), in: CGSize(width: 400, height: 800))
            == CGSize(width: 400, height: 200))
    }

    @Test func unusableSizesFallBackSafely() {
        let viewport = CGSize(width: 300, height: 300)
        #expect(G.fittedSize(image: .zero, in: viewport) == viewport)
        #expect(G.fittedSize(image: CGSize(width: CGFloat.nan, height: 10), in: viewport) == viewport)
        #expect(G.fittedSize(image: CGSize(width: 10, height: 10), in: .zero) == .zero)
        #expect(G.fittedSize(image: CGSize(width: 10, height: 10), in: CGSize(width: CGFloat.infinity, height: 10)) == .zero)
    }

    @Test func clampsScaleIntoRange() {
        #expect(G.clampedScale(0.4) == 1)
        #expect(G.clampedScale(3) == 3)
        #expect(G.clampedScale(9) == 5)
        #expect(G.clampedScale(.nan) == 1)
        #expect(G.clampedScale(.infinity) == 1)
        // An inverted range never yields a value below the minimum.
        #expect(G.clampedScale(3, minimum: 2, maximum: 1) == 2)
    }

    @Test func doubleTapTogglesBetweenFittedAndZoomed() {
        #expect(G.doubleTapTargetScale(current: 1) == 2.5)
        #expect(G.doubleTapTargetScale(current: 1.005) == 2.5)
        #expect(G.doubleTapTargetScale(current: 1.6) == 1)
        #expect(G.doubleTapTargetScale(current: 5) == 1)
        #expect(G.doubleTapTargetScale(current: .nan) == 2.5)
        #expect(G.doubleTapTargetScale(current: 1, maximum: 2) == 2)
    }

    @Test func keyboardStepsStayInRangeAndSnapToFitted() {
        #expect(G.steppedScale(current: 1, zoomIn: true) == 1.5)
        #expect(G.steppedScale(current: 4, zoomIn: true) == 5)
        #expect(G.steppedScale(current: 1.4, zoomIn: false) == 1)
        #expect(G.steppedScale(current: 1, zoomIn: false) == 1)
        #expect(G.steppedScale(current: 3, zoomIn: false) == 2)
    }

    @Test func zoomRectCentresTheTappedPoint() {
        let rect = G.zoomRect(centeredAt: CGPoint(x: 100, y: 300), targetScale: 2.5,
                              viewport: CGSize(width: 400, height: 800), content: CGSize(width: 400, height: 600))
        #expect(rect.size == CGSize(width: 160, height: 320))
        #expect(rect.midX == 100)
        #expect(rect.midY == 300)
    }

    @Test func zoomRectClampsLetterboxTapsIntoContent() {
        let rect = G.zoomRect(centeredAt: CGPoint(x: -50, y: 900), targetScale: 2,
                              viewport: CGSize(width: 400, height: 800), content: CGSize(width: 400, height: 600))
        #expect(rect.midX == 0)
        #expect(rect.midY == 600)
        #expect(G.zoomRect(centeredAt: .zero, targetScale: 0, viewport: CGSize(width: 1, height: 1), content: .zero) == .zero)
        #expect(G.zoomRect(centeredAt: .zero, targetScale: .nan, viewport: CGSize(width: 1, height: 1), content: .zero) == .zero)
    }

    @Test func centersContentSmallerThanViewport() {
        let insets = G.centeringInsets(content: CGSize(width: 400, height: 200), viewport: CGSize(width: 400, height: 800))
        #expect(insets == .init(top: 300, left: 0, bottom: 300, right: 0))
        // Zoomed past the viewport on both axes: no insets, the edges pan flush.
        #expect(G.centeringInsets(content: CGSize(width: 1000, height: 1000), viewport: CGSize(width: 400, height: 800)) == .zero)
        #expect(G.centeringInsets(content: CGSize(width: CGFloat.nan, height: 1), viewport: CGSize(width: 4, height: 4)) == .zero)
    }

    @Test func keepsZoomForSameImageAtHigherResolution() {
        let fitted = CGSize(width: 400, height: 300)
        #expect(!G.shouldResetZoom(previousFitted: fitted, newFitted: CGSize(width: 400, height: 301)))
        #expect(G.shouldResetZoom(previousFitted: fitted, newFitted: CGSize(width: 400, height: 200)))
        #expect(G.shouldResetZoom(previousFitted: .zero, newFitted: fitted))
        // A 1600×40 thumbnail of a 4000×100 panorama: the short side differs by a rounding point.
        #expect(!G.shouldResetZoom(previousFitted: CGSize(width: 400, height: 10), newFitted: CGSize(width: 400, height: 10.8)))
        #expect(G.shouldResetZoom(previousFitted: CGSize(width: 400, height: 10), newFitted: CGSize(width: 400, height: 12)))
    }

    @Test func visibleCenterRoundTripsThroughTheContentOffset() {
        let viewport = CGSize(width: 400, height: 800)
        let content = CGSize(width: 1000, height: 2000)
        let center = G.normalizedVisibleCenter(contentOffset: CGPoint(x: 300, y: 600), content: content, viewport: viewport)
        #expect(center == CGPoint(x: 0.5, y: 0.5))
        #expect(G.contentOffset(centering: center, content: content, viewport: viewport, insets: .zero) == CGPoint(x: 300, y: 600))
        // A shorter viewport (status pill shown) keeps the same spot in the middle.
        let shorter = CGSize(width: 400, height: 760)
        #expect(G.contentOffset(centering: center, content: content, viewport: shorter, insets: .zero) == CGPoint(x: 300, y: 620))
    }

    @Test func contentOffsetStaysInTheScrollableRange() {
        let viewport = CGSize(width: 400, height: 800)
        let content = CGSize(width: 1000, height: 500)
        let insets = G.centeringInsets(content: content, viewport: viewport)
        // Past the trailing edge clamps to the end; the short axis stays centred by its inset.
        let end = G.contentOffset(centering: CGPoint(x: 1, y: 1), content: content, viewport: viewport, insets: insets)
        #expect(end == CGPoint(x: 600, y: -150))
        let start = G.contentOffset(centering: .zero, content: content, viewport: viewport, insets: insets)
        #expect(start == CGPoint(x: 0, y: -150))
        #expect(G.contentOffset(centering: CGPoint(x: CGFloat.nan, y: 0.5), content: content, viewport: viewport, insets: insets).x == 0)
    }

    @Test func fittingAxesReportTheMiddle() {
        let center = G.normalizedVisibleCenter(contentOffset: CGPoint(x: -10, y: 900),
                                               content: CGSize(width: 300, height: 1000), viewport: CGSize(width: 400, height: 200))
        #expect(center.x == 0.5)
        #expect(center.y == 1)
        #expect(G.normalizedVisibleCenter(contentOffset: .zero, content: .zero, viewport: .zero) == CGPoint(x: 0.5, y: 0.5))
    }
}
