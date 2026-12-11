import Testing
@testable import HappyClawFeatures

@Suite("Composer capsule / card presentation")
struct ComposerPresentationTests {
    @Test func restsAsCapsuleOnPhone() {
        #expect(HCComposerPresentation.resolve(isDesktop: false, focused: false, hasDraft: false, hasAttachments: false, hasQueuedItems: false) == .capsule)
    }

    @Test func opensIntoCardForAnythingToEditOrSend() {
        #expect(HCComposerPresentation.resolve(isDesktop: false, focused: true, hasDraft: false, hasAttachments: false, hasQueuedItems: false) == .card)
        #expect(HCComposerPresentation.resolve(isDesktop: false, focused: false, hasDraft: true, hasAttachments: false, hasQueuedItems: false) == .card)
        #expect(HCComposerPresentation.resolve(isDesktop: false, focused: false, hasDraft: false, hasAttachments: true, hasQueuedItems: false) == .card)
        #expect(HCComposerPresentation.resolve(isDesktop: false, focused: false, hasDraft: false, hasAttachments: false, hasQueuedItems: true) == .card)
    }

    @Test func desktopAlwaysUsesCard() {
        #expect(HCComposerPresentation.resolve(isDesktop: true, focused: false, hasDraft: false, hasAttachments: false, hasQueuedItems: false) == .card)
    }

    @Test func placeholderFollowsFollowUpMode() {
        #expect(HCComposerPlaceholder.text(streaming: false, steer: true) == "发消息，/ 命令，@ 文件")
        #expect(HCComposerPlaceholder.text(streaming: true, steer: false) == "追问（排队发送）")
        #expect(HCComposerPlaceholder.text(streaming: true, steer: true) == "插队引导当前回复…")
    }

    @Test func motionMatchesSpec() {
        #expect(HCComposerMotion.pressScale == 0.75)
        #expect(HCComposerMotion.swapFrom < 0.01)
        #expect(HCComposerMotion.swapTo == 0.2)
    }
}
