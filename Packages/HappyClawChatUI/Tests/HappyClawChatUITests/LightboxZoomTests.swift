import CoreGraphics
import Testing
@testable import HappyClawChatUI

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

    @Test func doubleTapPutsTheTappedPointInTheMiddle() throws {
        let view = try makeView()
        view.toggleZoom(at: CGPoint(x: 100, y: 100))
        #expect(abs(view.visibleImageCenter.x - 100) < 0.5)
        #expect(abs(view.visibleImageCenter.y - 100) < 0.5)
    }

    @Test func letterboxTapStillZoomsTheImage() throws {
        let view = try makeView()
        view.toggleZoom(at: CGPoint(x: -50, y: 900))
        #expect(abs(view.zoomScale - 2.5) < 0.01)
        #expect(view.contentOffset.x >= -view.contentInset.left)
    }

    /// Review blocker: the original-image status pill fading out shortens the viewport ~40pt a few
    /// seconds after opening; that used to snap a zoomed image back to 1×.
    @Test func viewportHeightChangeKeepsZoomAndCenter() throws {
        let view = try makeView()
        view.toggleZoom(at: CGPoint(x: 300, y: 100))
        let before = view.visibleImageCenter
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 760)
        view.layoutIfNeeded()
        #expect(abs(view.zoomScale - 2.5) < 0.01)
        #expect(abs(view.visibleImageCenter.x - before.x) < 1)
        #expect(abs(view.visibleImageCenter.y - before.y) < 1)
    }

    @Test func rotationRefitsAndKeepsZoom() throws {
        let view = try makeView()
        view.toggleZoom(at: CGPoint(x: 200, y: 100))
        view.frame = CGRect(x: 0, y: 0, width: 800, height: 400) // rotation / split-view resize
        view.layoutIfNeeded()
        #expect(abs(view.zoomScale - 2.5) < 0.01)
        #expect(view.contentFrame.width > 800)
        view.toggleZoom(at: .zero)
        #expect(view.contentFrame.size == CGSize(width: 800, height: 400))
    }

    /// Review: an image swapped in while the view had no size was drawn stretched to the old fit.
    @Test func imageSwappedWhileHiddenIsFittedWhenShownAgain() throws {
        let view = try makeView()
        view.frame = .zero
        view.layoutIfNeeded()
        view.update(cgImage: try makeImage(width: 100, height: 400), reduceMotion: true)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        view.layoutIfNeeded()
        #expect(view.contentFrame.size == CGSize(width: 200, height: 800))
        #expect(view.zoomScale == 1)
    }

    /// Review: UIKit clamps `contentOffset` when the frame changes, before `layoutSubviews`;
    /// reading the clamped offset made a rotation jump from the right edge to the middle.
    @Test func rotationKeepsTheCenterEvenWhenUIKitClampsTheOffset() throws {
        let view = try makeView()
        view.toggleZoom(at: CGPoint(x: 400, y: 50))
        let before = view.visibleImageCenter.x / view.contentFrame.width * view.zoomScale
        view.frame = CGRect(x: 0, y: 0, width: 800, height: 400)
        view.layoutIfNeeded()
        let after = view.visibleImageCenter.x / view.contentFrame.width * view.zoomScale
        #expect(abs(view.zoomScale - 2.5) < 0.01)
        #expect(abs(before - 0.8) < 0.01)
        #expect(abs(after - 0.8) < 0.01)
    }

    @Test func aDecisionFromAHiddenSwapDoesNotLinger() throws {
        let view = try makeView()
        view.frame = .zero
        view.layoutIfNeeded()
        view.update(cgImage: try makeImage(width: 100, height: 400), reduceMotion: true)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        view.update(cgImage: try makeImage(width: 200, height: 800), reduceMotion: true) // same picture, sharper
        view.layoutIfNeeded()
        view.toggleZoom(at: CGPoint(x: 100, y: 400))
        view.frame = CGRect(x: 0, y: 0, width: 800, height: 400)
        view.layoutIfNeeded()
        #expect(abs(view.zoomScale - 2.5) < 0.01, "旋转不应被残留的「重置」决定打回 1×")
    }

    @Test func midPinchChangesWaitForThePinchToEnd() throws {
        let view = try makeView()
        view.userZoomingOverride = true
        view.frame = CGRect(x: 0, y: 0, width: 800, height: 400)
        view.update(cgImage: try makeImage(width: 100, height: 400), reduceMotion: true)
        view.layoutIfNeeded()
        #expect(view.contentFrame.size == CGSize(width: 400, height: 200), "捏合中不重排")
        view.userZoomingOverride = false
        view.scrollViewDidEndZooming(view, with: nil, atScale: 1)
        view.layoutIfNeeded()
        #expect(view.contentFrame.size == CGSize(width: 100, height: 400), "捏合结束后按新图和新视口适配")
        #expect(view.zoomScale == 1)
    }

    /// Review: the original arriving mid-pinch used to restore the spot from before the swap
    /// instead of where the fingers had moved the image.
    @Test func midPinchSharperImageKeepsTheSpotThePinchMovedTo() throws {
        let view = try makeView()
        view.toggleZoom(at: CGPoint(x: 200, y: 100))
        view.userZoomingOverride = true
        view.update(cgImage: try makeImage(width: 400, height: 200), reduceMotion: true) // same picture, sharper
        view.contentOffset = CGPoint(x: view.contentSize.width - view.bounds.width, y: view.contentOffset.y)
        view.userZoomingOverride = false
        view.scrollViewDidEndZooming(view, with: nil, atScale: view.zoomScale)
        view.layoutIfNeeded()
        #expect(abs(view.zoomScale - 2.5) < 0.01)
        let center = view.visibleImageCenter.x / view.contentFrame.width * view.zoomScale
        #expect(abs(center - 0.8) < 0.01)
    }

    @Test func voiceOverReadsTheNewZoomEvenWithAnimationsOn() throws {
        let view = HCZoomingScrollView(cgImage: try makeImage(width: 200, height: 100), reduceMotion: false)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        view.layoutIfNeeded()
        view.accessibilityIncrement()
        #expect(abs(view.zoomScale - 1.5) < 0.01)
        #expect(view.accessibilityValue == "缩放 150%")
    }

    /// Review: the clamped offset in landscape used to overwrite the centre, so rotating back
    /// to portrait no longer returned to the spot the user had zoomed into.
    @Test func rotatingThereAndBackReturnsToTheSameSpot() throws {
        let view = try makeView()
        view.toggleZoom(at: CGPoint(x: 360, y: 50))
        let before = view.contentOffset
        view.frame = CGRect(x: 0, y: 0, width: 800, height: 400)
        view.layoutIfNeeded()
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        view.layoutIfNeeded()
        #expect(abs(view.contentOffset.x - before.x) < 1)
        #expect(abs(view.zoomScale - 2.5) < 0.01)
    }

    @Test func twoSwapsMidPinchResetWhenEitherWasAnotherPicture() throws {
        let view = try makeView()
        view.toggleZoom(at: CGPoint(x: 200, y: 100))
        view.userZoomingOverride = true
        view.update(cgImage: try makeImage(width: 100, height: 400), reduceMotion: true) // another picture
        view.update(cgImage: try makeImage(width: 200, height: 800), reduceMotion: true) // its sharper copy
        view.userZoomingOverride = false
        view.scrollViewDidEndZooming(view, with: nil, atScale: view.zoomScale)
        view.layoutIfNeeded()
        #expect(view.zoomScale == 1)
        #expect(view.contentFrame.size == CGSize(width: 200, height: 800))
    }

    @Test func statusBarTapDoesNotJumpTheImage() throws {
        #expect(!(try makeView()).scrollsToTop)
    }

    /// The end of a drag (or its fling) applies a refit that waited for it.
    @Test func refitDeferredByAPanRunsWhenThePanEnds() throws {
        let view = try makeView()
        view.userZoomingOverride = true // stands in for isDragging / isDecelerating
        view.frame = CGRect(x: 0, y: 0, width: 800, height: 400)
        view.layoutIfNeeded()
        #expect(view.contentFrame.size == CGSize(width: 400, height: 200))
        view.userZoomingOverride = false
        view.scrollViewDidEndDecelerating(view)
        view.layoutIfNeeded()
        #expect(view.contentFrame.size == CGSize(width: 800, height: 400))
    }

    /// An animated double tap holds refits until UIKit reports its end.
    @Test func animatedDoubleTapHoldsRefitsUntilItEnds() throws {
        let view = HCZoomingScrollView(cgImage: try makeImage(width: 200, height: 100), reduceMotion: false)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        view.layoutIfNeeded()
        view.toggleZoom(at: CGPoint(x: 100, y: 50))
        view.update(cgImage: try makeImage(width: 100, height: 400), reduceMotion: false)
        view.layoutIfNeeded()
        #expect(view.contentFrame.width > 300, "动画进行中不重排")
        view.scrollViewDidEndZooming(view, with: nil, atScale: view.zoomScale)
        view.layoutIfNeeded()
        #expect(view.contentFrame.size == CGSize(width: 200, height: 800))
        #expect(view.zoomScale == 1)
    }

    @Test func voiceOverAdjustsTheZoomWithoutDirectTouch() throws {
        let view = try makeView()
        #expect(view.accessibilityTraits.contains(.adjustable))
        #expect(!view.accessibilityTraits.contains(.allowsDirectInteraction))
        view.accessibilityIncrement()
        #expect(abs(view.zoomScale - 1.5) < 0.01)
        view.accessibilityDecrement()
        #expect(view.zoomScale == 1)
        #expect(view.accessibilityActivate())
        #expect(abs(view.zoomScale - 2.5) < 0.01)
    }

    @Test func zeroSizedViewportDoesNotLayOut() throws {
        let view = HCZoomingScrollView(cgImage: try makeImage(width: 10, height: 10), reduceMotion: false)
        view.layoutIfNeeded()
        #expect(view.contentFrame.size == .zero)
        #expect(view.bouncesZoom)
        view.update(cgImage: try makeImage(width: 10, height: 10), reduceMotion: true)
        #expect(view.bouncesZoom, "回弹跟手，减弱动态效果时也保留")
    }

    @Test func horizontalSwipePassesThroughAtOneXAndLeavingPageResetsZoomAndAccessibilityID() throws {
        let image = try makeImage(width: 200, height: 100)
        let view = HCZoomingScrollView(cgImage: image, reduceMotion: true)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        view.layoutIfNeeded()

        #expect(!view.alwaysBounceHorizontal)
        #expect(!view.alwaysBounceVertical)
        #expect(view.contentSize.width <= view.bounds.width)
        #expect(view.isAccessibilityElement)
        #expect(view.accessibilityIdentifier == HCZoomAccessibility.identifier)

        view.toggleZoom(at: CGPoint(x: 100, y: 100))
        #expect(abs(view.zoomScale - 2.5) < 0.01)

        // Swiping away to another gallery page resets zoom to 1× and clears the accessibility ID
        // so UI tests and VoiceOver only see the currently active page.
        view.update(cgImage: image, reduceMotion: true, isActivePage: false, resetZoomToken: 0)
        #expect(view.zoomScale == 1)
        #expect(view.accessibilityValue == "缩放 100%")
        #expect(!view.isAccessibilityElement)
        #expect(view.accessibilityIdentifier == nil)

        // Returning to this page restores accessibility identity and supports token-based reset.
        view.update(cgImage: image, reduceMotion: true, isActivePage: true, resetZoomToken: 0)
        #expect(view.isAccessibilityElement)
        #expect(view.accessibilityIdentifier == HCZoomAccessibility.identifier)
        view.toggleZoom(at: CGPoint(x: 100, y: 100))
        #expect(abs(view.zoomScale - 2.5) < 0.01)
        view.update(cgImage: image, reduceMotion: true, isActivePage: true, resetZoomToken: 1)
        #expect(view.zoomScale == 1)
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

    @Test func smallDocumentIsCentred() throws {
        let view = try makeView()
        #expect(view.visibleDocumentRect.origin.y == -300)
        #expect(view.visibleDocumentRect.origin.x == 0)
    }

    @Test func resizeKeepsMagnificationAndCenter() throws {
        let view = try makeView()
        view.toggleZoom(at: CGPoint(x: 300, y: 150))
        let before = view.visibleDocumentRect.midX / view.contentFrame.width
        view.frame = CGRect(x: 0, y: 0, width: 800, height: 400)
        view.layoutSubtreeIfNeeded()
        #expect(abs(view.magnification - 2.5) < 0.01)
        #expect(view.contentFrame.size == CGSize(width: 800, height: 400))
        #expect(abs(view.visibleDocumentRect.midX / view.contentFrame.width - before) < 0.02)
    }

    @Test func livePinchDefersTheRefitUntilItEnds() throws {
        let view = try makeView()
        NotificationCenter.default.post(name: NSScrollView.willStartLiveMagnifyNotification, object: view)
        #expect(view.isLiveMagnifying)
        view.update(cgImage: try makeImage(width: 100, height: 400), reduceMotion: true)
        view.layoutSubtreeIfNeeded()
        #expect(view.contentFrame.size == CGSize(width: 400, height: 200), "捏合中不重排")
        NotificationCenter.default.post(name: NSScrollView.didEndLiveMagnifyNotification, object: view)
        view.layoutSubtreeIfNeeded()
        #expect(view.contentFrame.size == CGSize(width: 200, height: 800))
    }

    /// Review: each resize re-read the clamped position, so widening and narrowing back drifted.
    @Test func resizingThereAndBackReturnsToTheSameSpot() throws {
        let view = HCMagnifyingScrollView(cgImage: try makeImage(width: 100, height: 400), reduceMotion: true)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        view.layoutSubtreeIfNeeded()
        view.toggleZoom(at: CGPoint(x: 200, y: 400)) // right edge of the 200×800 image
        view.contentView.scroll(to: CGPoint(x: view.contentFrame.width - view.visibleDocumentRect.width,
                                            y: view.visibleDocumentRect.minY))
        view.reflectScrolledClipView(view.contentView)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 760) // nudge: records the user's spot
        view.layoutSubtreeIfNeeded()
        let before = view.visibleDocumentRect.midX / view.contentFrame.width
        view.frame = CGRect(x: 0, y: 0, width: 2000, height: 760) // wide enough to fit across
        view.layoutSubtreeIfNeeded()
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 760)
        view.layoutSubtreeIfNeeded()
        #expect(abs(view.visibleDocumentRect.midX / view.contentFrame.width - before) < 0.02)
    }

    @Test func hidingAndShowingLeavesNoStaleCenter() throws {
        let view = try makeView()
        view.toggleZoom(at: CGPoint(x: 300, y: 100))
        view.frame = .zero
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        view.layoutSubtreeIfNeeded()
        view.contentView.scroll(to: CGPoint(x: 20, y: view.visibleDocumentRect.minY))
        view.reflectScrolledClipView(view.contentView)
        view.update(cgImage: try makeImage(width: 400, height: 200), reduceMotion: true) // same picture, sharper
        #expect(abs(view.visibleDocumentRect.minX - 20) < 1)
    }

    @Test func imageSwappedWhileHiddenIsFittedWhenShownAgain() throws {
        let view = try makeView()
        view.frame = .zero
        view.update(cgImage: try makeImage(width: 100, height: 400), reduceMotion: true)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        view.layoutSubtreeIfNeeded()
        #expect(view.contentFrame.size == CGSize(width: 200, height: 800))
    }

    @Test func zoomShortcutsNeedTheKeyWindow() throws {
        let view = try makeView()
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                  timestamp: 0, windowNumber: 0, context: nil,
                                                  characters: "=", charactersIgnoringModifiers: "=",
                                                  isARepeat: false, keyCode: 24))
        #expect(!view.performKeyEquivalent(with: event))
        #expect(view.magnification == 1)
    }

    @Test func differentImageResetsMagnification() throws {
        let view = try makeView()
        view.toggleZoom(at: CGPoint(x: 200, y: 100))
        view.update(cgImage: try makeImage(width: 100, height: 400), reduceMotion: true)
        #expect(view.magnification == 1)
        #expect(view.contentFrame.size == CGSize(width: 200, height: 800))
    }

    @Test func leavingActivePageResetsMagnificationAndClearsAccessibilityID() throws {
        let image = try makeImage(width: 200, height: 100)
        let view = HCMagnifyingScrollView(cgImage: image, reduceMotion: true)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        view.layoutSubtreeIfNeeded()
        #expect(view.accessibilityIdentifier() == HCZoomAccessibility.identifier)

        view.toggleZoom(at: CGPoint(x: 200, y: 100))
        #expect(abs(view.magnification - 2.5) < 0.01)

        view.update(cgImage: image, reduceMotion: true, isActivePage: false, resetZoomToken: 0)
        #expect(view.magnification == 1)
        #expect(view.accessibilityIdentifier().isEmpty)

        view.update(cgImage: image, reduceMotion: true, isActivePage: true, resetZoomToken: 0)
        #expect(view.accessibilityIdentifier() == HCZoomAccessibility.identifier)
    }
}

#endif
