import SwiftUI
import Testing
import HappyClawCore
@testable import HappyClawFeatures

@Suite("RFC-0008: sidebar layout and section continuity")
struct SidebarAndTabContinuityTests {
    private func style(inCompactStack: Bool) -> SessionsSidebarStylePolicy {
        SessionsSidebarStylePolicy(isSidebarColumn: HCShellChromePolicy.isSidebarColumn(
            inCompactStack: inCompactStack
        ))
    }

    @Test("Compact stack keeps inset cards regardless of device")
    func compactStackCards() {
        let layout = style(inCompactStack: true)
        #expect(layout.listStyle == .insetGrouped)
        #expect(layout.rowBackground == .groupedCard)
        #expect(layout.directoryInsets == nil)
        #expect(layout.leadingInset == 16)
        #expect(layout.filterBarHorizontalInset == 0)
        #expect(layout.sectionSpacing == 20)
        #expect(layout.sideMargin(isiPadOnMac: false, listWidth: 390) == 16)
        #expect(layout.sideMargin(isiPadOnMac: false, listWidth: 320) == 16)
        #expect(layout.sideMargin(isiPadOnMac: true, listWidth: 320) == 10)
        #expect(layout.sideMargin(isiPadOnMac: false, listWidth: 1024) == 152)
        // Standard displays apply the computed margin; iPhone Duo vertical-toolbar displays
        // return `nil` so `.insetGrouped` preserves the asymmetric vertical-rail safe area (FLP-478).
        #expect(layout.scrollContentHorizontalMargin(isiPadOnMac: false, listWidth: 390, hasVerticalToolbar: false) == 16)
        #expect(layout.scrollContentHorizontalMargin(isiPadOnMac: false, listWidth: 1024, hasVerticalToolbar: false) == 152)
        #expect(layout.scrollContentHorizontalMargin(isiPadOnMac: false, listWidth: 384, hasVerticalToolbar: true) == nil)
        #expect(layout.scrollContentHorizontalMargin(isiPadOnMac: true, listWidth: 384, hasVerticalToolbar: true) == nil)
    }

    @Test("Regular split sidebar uses native Liquid Glass .sidebar list with clear rows and hidden separators (iPad, unfolded Duo, Designed for iPad on Mac)", arguments: [false, true])
    func flatSidebar(isiPadOnMac: Bool) {
        let layout = style(inCompactStack: false)
        let width = HCShellChromePolicy.sidebarColumnWidth(isiPadOnMac: isiPadOnMac).ideal
        #expect(layout.listStyle == .sidebar)
        #expect(layout.rowBackground == .clear)
        #expect(layout.hidesRowSeparators == true)
        #expect(layout.leadingInset == 16)
        #expect(layout.filterBarHorizontalInset == 8)
        #expect(layout.directoryInsets == EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
        #expect(layout.sectionSpacing == 0)
        #expect(layout.sideMargin(isiPadOnMac: isiPadOnMac, listWidth: width) == 0)
        #expect(layout.sideMargin(isiPadOnMac: isiPadOnMac, listWidth: 1024) == 0)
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
