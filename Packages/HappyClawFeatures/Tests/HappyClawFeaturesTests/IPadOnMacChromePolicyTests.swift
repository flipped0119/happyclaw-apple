import Testing
import CoreGraphics
import HappyClawCore
@testable import HappyClawFeatures

@Suite("iPad build on a Mac: chrome and sidebar density")
struct IPadOnMacChromePolicyTests {
    @Test func activeOnlyOnMacOrWithLaunchArgument() {
        #expect(HCiPadOnMacChromePolicy.resolve(isiOSAppOnMac: true, arguments: []))
        #expect(HCiPadOnMacChromePolicy.resolve(isiOSAppOnMac: false, arguments: ["app", "--hc-ipad-on-mac"]))
        #expect(!HCiPadOnMacChromePolicy.resolve(isiOSAppOnMac: false, arguments: ["app", "--open-chat"]))
    }

    @Test func sectionShellReplacesTabViewOnlyInRegularWidthOnMac() {
        #expect(HCiPadOnMacChromePolicy.usesSectionShell(isActive: true, isRegularWidth: true))
        #expect(!HCiPadOnMacChromePolicy.usesSectionShell(isActive: true, isRegularWidth: false))
        #expect(!HCiPadOnMacChromePolicy.usesSectionShell(isActive: false, isRegularWidth: true))
    }

    @Test func sectionBarCoversEveryVisibleTab() {
        #expect(HCiPadOnMacChromePolicy.sectionTabs == [.chat, .agents, .automations, .platform])
        #expect(HCiPadOnMacChromePolicy.section(for: .workspaces) == .chat)
        #expect(HCiPadOnMacChromePolicy.section(for: .platform) == .platform)
    }

    @Test func sidebarIsWiderWithASlimmerGutterOnMac() {
        let mac = HCiPadOnMacChromePolicy.sidebarColumnWidth(isActive: true)
        let pad = HCiPadOnMacChromePolicy.sidebarColumnWidth(isActive: false)
        #expect(pad == .init(min: 240, ideal: 280, max: 360))
        #expect(mac.ideal > pad.ideal && mac.min >= pad.min && mac.max >= mac.ideal)
        #expect(HCiPadOnMacChromePolicy.cardListSideMargin(isActive: true, listWidth: 340) == 10)
        #expect(HCiPadOnMacChromePolicy.cardListSideMargin(isActive: false, listWidth: 340)
            == SessionCardMetrics.sideMargin(forListWidth: 340))
        #expect(HCiPadOnMacChromePolicy.scopeTitleMaxWidth(isActive: false, isRegularWidth: true) == 84)
        #expect(HCiPadOnMacChromePolicy.scopeTitleMaxWidth(isActive: true, isRegularWidth: true) > 84)
        #expect(HCiPadOnMacChromePolicy.scopeTitleMaxWidth(isActive: true, isRegularWidth: false) == 220)
    }

    @Test func macRowsShowStatusOnceInTheTimeSlot() {
        #expect(HCiPadOnMacChromePolicy.rowStyle(isActive: true).statusReplacesTime)
        #expect(!HCiPadOnMacChromePolicy.rowStyle(isActive: false).statusReplacesTime)
        #expect(HCiPadOnMacChromePolicy.rowStyle(isActive: false).verticalInset == 12)
    }
}
