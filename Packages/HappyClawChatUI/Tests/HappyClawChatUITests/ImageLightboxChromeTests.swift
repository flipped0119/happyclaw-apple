#if DEBUG
@testable import HappyClawChatUI
import SwiftUI
import Testing

@Suite("Image viewer chrome: 44pt controls, page indicator, and status pill")
struct ImageLightboxChromeTests {
    @Test func buttonsMeetMinimumTapTarget() {
        #expect(HCLightboxLayout.buttonSize >= 44)
        #expect(HCLightboxLayout.pageIndicatorIdentifier == "hc-lightbox-page-indicator")
    }

    @Test func onlyLoadedOriginalFadesOut() {
        #expect(HCLightboxStatus.done("已加载原图 · 1.2 MB").fadesOut)
        #expect(!HCLightboxStatus.loading("正在加载原图…").fadesOut)
        #expect(!HCLightboxStatus.caption("示意图").fadesOut)
    }

    @Test func statusTextIsPassedThrough() {
        #expect(HCLightboxStatus.done("已加载原图 · 1.2 MB").text == "已加载原图 · 1.2 MB")
    }

    @MainActor
    @Test func lightboxChromeAcceptsOptionalPageIndicator() {
        let single = Color.black.hcLightboxChrome(status: nil, dismiss: {}) { EmptyView() }
        let multi = Color.black.hcLightboxChrome(status: .caption("示意图"), pageIndicator: "2 / 4", isChromeVisible: false, dismiss: {}) { EmptyView() }
        #expect(String(describing: type(of: single)).contains("ModifiedContent"))
        #expect(String(describing: type(of: multi)).contains("ModifiedContent"))
    }

    @Test func almaLightboxInteractionAndNeighborRetentionPolicies() {
        #expect(HCLightboxInteractionPolicy.canPullToDismiss(zoomScale: 1.0))
        #expect(HCLightboxInteractionPolicy.canPullToDismiss(zoomScale: 1.01))
        #expect(!HCLightboxInteractionPolicy.canPullToDismiss(zoomScale: 1.05))

        #expect(!HCLightboxInteractionPolicy.shouldAutoHideChrome(zoomScale: 1.05))
        #expect(HCLightboxInteractionPolicy.shouldAutoHideChrome(zoomScale: 1.06))
        #expect(HCLightboxInteractionPolicy.shouldSharpenForZoom(zoomScale: 1.2))
        #expect(!HCLightboxInteractionPolicy.shouldSharpenForZoom(zoomScale: 1.0))

        #expect(HCLightboxInteractionPolicy.shouldShowChrome(manuallyHidden: false, zoomScale: 1.0, dragHeight: 0))
        #expect(!HCLightboxInteractionPolicy.shouldShowChrome(manuallyHidden: true, zoomScale: 1.0, dragHeight: 0))
        #expect(!HCLightboxInteractionPolicy.shouldShowChrome(manuallyHidden: false, zoomScale: 1.5, dragHeight: 0))
        #expect(!HCLightboxInteractionPolicy.shouldShowChrome(manuallyHidden: false, zoomScale: 1.0, dragHeight: 60))

        #expect(HCLightboxInteractionPolicy.backdropOpacity(forDragHeight: 0) == 1.0)
        #expect(HCLightboxInteractionPolicy.backdropOpacity(forDragHeight: 260) < 0.2)
        #expect(HCLightboxInteractionPolicy.contentScale(forDragHeight: 260) < 0.85)
        #expect(HCLightboxInteractionPolicy.shouldDismiss(translationY: 120, velocityY: 50))
        #expect(HCLightboxInteractionPolicy.shouldDismiss(translationY: 48, velocityY: 850))
        #expect(!HCLightboxInteractionPolicy.shouldDismiss(translationY: 40, velocityY: 100))

        struct DummyPage: Identifiable { let id: Int }
        let pages = (0 ..< 10).map(DummyPage.init(id:))
        #expect(HCLightboxInteractionPolicy.retainedPageIDs(items: pages, currentIndex: 0) == Set([0, 1]))
        #expect(HCLightboxInteractionPolicy.retainedPageIDs(items: pages, currentIndex: 5) == Set([4, 5, 6]))
        #expect(HCLightboxInteractionPolicy.retainedPageIDs(items: pages, currentIndex: 9) == Set([8, 9]))
    }
}
#endif
