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
        let multi = Color.black.hcLightboxChrome(status: .caption("示意图"), pageIndicator: "2 / 4", dismiss: {}) { EmptyView() }
        #expect(String(describing: type(of: single)).contains("ModifiedContent"))
        #expect(String(describing: type(of: multi)).contains("ModifiedContent"))
    }
}
#endif
