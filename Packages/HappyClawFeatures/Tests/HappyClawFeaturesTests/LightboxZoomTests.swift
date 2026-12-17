import CoreGraphics
import Testing
@testable import HappyClawFeatures

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Solid test bitmap of the given pixel size.
private func makeImage(width: Int, height: Int) throws -> CGImage {
    let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 1, green: 0.5, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(context.makeImage())
}

@Suite("Lightbox zoom: accessibility value")
struct LightboxZoomAccessibilityTests {
    @Test func reportsZoomAsPercent() throws {
        #expect(HCZoomAccessibility.value(scale: 1) == "缩放 100%")
        #expect(HCZoomAccessibility.value(scale: 2.5) == "缩放 250%")
        #expect(HCZoomAccessibility.value(scale: .nan) == "缩放 100%")
    }

    @Test func naturalSizeIsThePixelSize() throws {
        #expect(HCZoomAccessibility.naturalSize(of: try makeImage(width: 30, height: 20)) == CGSize(width: 30, height: 20))
    }
}

#if canImport(UIKit)

@MainActor
@Suite("Lightbox zoom: UIScrollView")
struct LightboxZoomScrollViewTests {
    private func makeView(width: Int = 200, height: Int = 100) throws -> HCZoomingScrollView {
        let view = HCZoomingScrollView(cgImage: try makeImage(width: width, height: height), reduceMotion: true)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        view.layoutIfNeeded()
        return view
    }

    @Test func fitsAndCentresTheImageAtOneX() throws {
        let view = try makeView()
        #expect(view.zoomScale == 1)
        #expect(view.minimumZoomScale == 1)
        #expect(view.maximumZoomScale == 5)
        #expect(view.contentFrame.size == CGSize(width: 400, height: 200))
        #expect(view.contentInset.top == 300)
        #expect(view.contentInset.left == 0)
    }

    @Test func doubleTapZoomsAroundThePointAndBack() throws {
        let view = try makeView()
        view.toggleZoom(at: CGPoint(x: 100, y: 100))
        #expect(abs(view.zoomScale - 2.5) < 0.01)
        // 1000×500 after zooming: wider than the viewport (pans), still shorter (stays centred).
        #expect(view.contentFrame.width > 400)
        #expect(abs(view.contentInset.top - 150) < 1)
        #expect(view.contentInset.left == 0)
        #expect(view.accessibilityValue == "缩放 250%")
        view.toggleZoom(at: .zero)
        #expect(view.zoomScale == 1)
    }

    @Test func sameImageAtHigherResolutionKeepsZoom() throws {
        let view = try makeView()
        view.toggleZoom(at: CGPoint(x: 200, y: 100))
        view.update(cgImage: try makeImage(width: 400, height: 200), reduceMotion: true)
        #expect(abs(view.zoomScale - 2.5) < 0.01)
    }

    @Test func differentImageResetsZoom() throws {
        let view = try makeView()
        view.toggleZoom(at: CGPoint(x: 200, y: 100))
        view.update(cgImage: try makeImage(width: 100, height: 400), reduceMotion: true)
        #expect(view.zoomScale == 1)
        #expect(view.contentFrame.size == CGSize(width: 200, height: 800))
        #expect(view.contentInset.left == 100)
    }

    @Test func viewportChangeRefitsAtOneX() throws {
        let view = try makeView()
        view.toggleZoom(at: CGPoint(x: 200, y: 100))
        view.frame = CGRect(x: 0, y: 0, width: 800, height: 400) // rotation / split-view resize
        view.layoutIfNeeded()
        #expect(view.zoomScale == 1)
        #expect(view.contentFrame.size == CGSize(width: 800, height: 400))
    }

    @Test func zeroSizedViewportDoesNotLayOut() throws {
        let view = HCZoomingScrollView(cgImage: try makeImage(width: 10, height: 10), reduceMotion: false)
        view.layoutIfNeeded()
        #expect(view.contentFrame.size == .zero)
        #expect(view.bouncesZoom)
        view.update(cgImage: try makeImage(width: 10, height: 10), reduceMotion: true)
        #expect(!view.bouncesZoom)
    }
}

#elseif canImport(AppKit)

@MainActor
@Suite("Lightbox zoom: NSScrollView")
struct LightboxZoomMagnifyingViewTests {
    private func makeView() throws -> HCMagnifyingScrollView {
        let view = HCMagnifyingScrollView(cgImage: try makeImage(width: 200, height: 100), reduceMotion: true)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        view.layoutSubtreeIfNeeded()
        return view
    }

    @Test func fitsTheImageAndAllowsMagnification() throws {
        let view = try makeView()
        #expect(view.allowsMagnification)
        #expect(view.minMagnification == 1)
        #expect(view.maxMagnification == 5)
        #expect(view.contentFrame.size == CGSize(width: 400, height: 200))
    }

    @Test func keyboardStepsAndDoubleClickStayInRange() throws {
        let view = try makeView()
        view.step(zoomIn: true)
        #expect(abs(view.magnification - 1.5) < 0.01)
        view.step(zoomIn: false)
        #expect(view.magnification == 1)
        view.toggleZoom(at: CGPoint(x: 200, y: 100))
        #expect(abs(view.magnification - 2.5) < 0.01)
        view.toggleZoom(at: .zero)
        #expect(view.magnification == 1)
    }

    @Test func differentImageResetsMagnification() throws {
        let view = try makeView()
        view.toggleZoom(at: CGPoint(x: 200, y: 100))
        view.update(cgImage: try makeImage(width: 100, height: 400), reduceMotion: true)
        #expect(view.magnification == 1)
        #expect(view.contentFrame.size == CGSize(width: 200, height: 800))
    }
}

#endif
