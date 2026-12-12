#if DEBUG
@testable import HappyClawFeatures
import Testing

@Suite("Image viewer chrome: 44pt controls and status pill")
struct ImageLightboxChromeTests {
    @Test func buttonsMeetMinimumTapTarget() {
        #expect(HCLightboxLayout.buttonSize >= 44)
    }

    @Test func onlyLoadedOriginalFadesOut() {
        #expect(HCLightboxStatus.done("已加载原图 · 1.2 MB").fadesOut)
        #expect(!HCLightboxStatus.loading("正在加载原图…").fadesOut)
        #expect(!HCLightboxStatus.caption("示意图").fadesOut)
    }

    @Test func statusTextIsPassedThrough() {
        #expect(HCLightboxStatus.done("已加载原图 · 1.2 MB").text == "已加载原图 · 1.2 MB")
    }
}
#endif
