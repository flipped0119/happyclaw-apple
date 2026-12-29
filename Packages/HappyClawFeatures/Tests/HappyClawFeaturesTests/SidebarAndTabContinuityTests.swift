import SwiftUI
import Testing
import HappyClawCore
@testable import HappyClawFeatures

@Suite("RFC-0008: sidebar layout and section continuity")
struct SidebarAndTabContinuityTests {
    private func style(inCompactStack: Bool, isPadIdiom: Bool) -> SessionsSidebarStylePolicy {
        SessionsSidebarStylePolicy(isSidebarColumn: HCShellChromePolicy.isSidebarColumn(
            inCompactStack: inCompactStack, isPadIdiom: isPadIdiom
        ))
    }

    @Test("iPhone portrait and landscape keep inset cards", arguments: [true, false])
    func phoneCards(inCompactStack: Bool) {
        let layout = style(inCompactStack: inCompactStack, isPadIdiom: false)
        #expect(layout.listStyle == .insetGrouped)
        #expect(layout.rowBackground == .groupedCard)
        #expect(layout.directoryInsets == nil)
        #expect(layout.leadingInset == 16)
        #expect(layout.filterBarHorizontalInset == 0)
        #expect(layout.sectionSpacing == 20)
        #expect(layout.sideMargin(isiPadOnMac: false, listWidth: inCompactStack ? 390 : 280) == 16)
    }

    @Test("iPad and Designed for iPad on Mac use the whole column", arguments: [false, true])
    func flatSidebar(isiPadOnMac: Bool) {
        let layout = style(inCompactStack: false, isPadIdiom: true)
        let width = HCShellChromePolicy.sidebarColumnWidth(isiPadOnMac: isiPadOnMac).ideal
        #expect(layout.listStyle == .plain)
        #expect(layout.rowBackground == .groupedBackground)
        #expect(layout.leadingInset == 12)
        #expect(layout.filterBarHorizontalInset == 12)
        #expect(layout.directoryInsets == EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 16))
        #expect(layout.sectionSpacing == 0)
        #expect(layout.sideMargin(isiPadOnMac: isiPadOnMac, listWidth: width) == 0)
        #expect(layout.sideMargin(isiPadOnMac: isiPadOnMac, listWidth: 1024) == 0)
    }

    @Test func compactPadRestoresCardMargins() {
        let layout = style(inCompactStack: true, isPadIdiom: true)
        #expect(layout.listStyle == .insetGrouped)
        #expect(layout.rowBackground == .groupedCard)
        #expect(layout.filterBarHorizontalInset == 0)
        #expect(layout.sideMargin(isiPadOnMac: false, listWidth: 320) == 16)
        #expect(layout.sideMargin(isiPadOnMac: true, listWidth: 320) == 10)
        #expect(layout.sideMargin(isiPadOnMac: false, listWidth: 1024) == 152)
    }

    @Test func firstMountAndReselectionDoNotResignFocus() {
        for tab in HCShellChromePolicy.sectionTabs {
            let first = HCSectionKeepAlivePolicy(selected: tab)
            #expect(first.mountedTabs == [tab])
            #expect(!first.shouldResignFocus(from: nil))
            let again = HCSectionKeepAlivePolicy(selected: tab, previous: first)
            #expect(again == first)
            #expect(!again.shouldResignFocus(from: first))
        }
    }

    @Test func legacyWorkspaceRedirectUsesOneChatMount() {
        let legacy = HCSectionKeepAlivePolicy(selected: .workspaces)
        let chat = HCSectionKeepAlivePolicy(selected: .chat, previous: legacy)
        #expect(legacy.mountedTabs == [.chat])
        #expect(chat == legacy)
        #expect(!chat.shouldResignFocus(from: legacy))
    }

    @Test func switchesRetainVisitedSectionsAndOnlyEnableTheSelection() {
        var previous = HCSectionKeepAlivePolicy(selected: .chat)
        var visited: Set<AppTab> = [.chat]
        for tab in [AppTab.agents, .platform, .chat, .automations, .agents] {
            let current = HCSectionKeepAlivePolicy(selected: tab, previous: previous)
            visited.insert(tab)
            #expect(current.mountedTabs == visited)
            #expect(current.shouldResignFocus(from: previous))
            for mounted in visited {
                let state = current.presentation(for: mounted)
                let active = mounted == tab
                #expect(state.isSelected == active)
                #expect(state.opacity == (active ? 1 : 0))
                #expect(state.allowsHitTesting == active)
                #expect(state.accessibilityHidden == !active)
                #expect(state.zIndex == (active ? 1 : 0))
            }
            previous = current
        }
    }

    @Test func compactDowngradeDropsHistoryAndReopensOnlyTheCurrentSection() {
        let chat = HCSectionKeepAlivePolicy(selected: .chat)
        let regular = HCSectionKeepAlivePolicy(selected: .platform, previous: chat)
        #expect(regular.history(keepingAlive: true) == regular)
        let compact = regular.history(keepingAlive: false)
        #expect(compact == nil)
        let reopened = HCSectionKeepAlivePolicy(selected: .agents, previous: compact)
        #expect(reopened.mountedTabs == [.agents])
        #expect(!reopened.shouldResignFocus(from: compact))
    }

    @Test func sectionActiveEnvironmentDefaultsToTrue() {
        #expect(EnvironmentValues().hcIsSectionActive)
    }
}
