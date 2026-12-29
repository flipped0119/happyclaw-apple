import Foundation
import SwiftUI
import Testing
import CoreGraphics
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

/// #300: one navigation structure per window — no sidebar-adaptable tab bar stacked on the
/// split view in regular width, the system tab bar kept in compact width.
@Suite("Shell chrome: one navigation structure per window")
struct ShellChromePolicyTests {
    @Test func regularWidthUsesTheSectionShellCompactWidthKeepsTheTabView() {
        // Any regular-width window: iPad full screen / 1/2 split / wide Stage Manager, iPad on Mac,
        // unfolded iPhone Duo, or regular-width landscape iPhone.
        #expect(HCShellChromePolicy.navigation(isRegularWidth: true) == .sectionShell)
        #expect(HCShellChromePolicy.usesSectionShell(isRegularWidth: true))
        // Any compact-width window: iPhone portrait, folded Duo, iPad Slide Over / 1/3 split.
        #expect(HCShellChromePolicy.navigation(isRegularWidth: false) == .tabView)
        #expect(!HCShellChromePolicy.usesSectionShell(isRegularWidth: false))
    }

    /// Review: switching shells rebuilds Settings, so the shell migrates its navigation. A page
    /// open in a narrow window is still open after widening and narrowing again.
    @Test func settingsPageSurvivesNarrowWideNarrow() {
        let wide = HCAdaptiveNavigationPolicy.transitionPlatformState(toRegular: true, compactPath: [.settings], splitSelection: .appearance)
        #expect(wide.compactPath.isEmpty)
        #expect(wide.splitSelection == .settings)
        let narrow = HCAdaptiveNavigationPolicy.transitionPlatformState(toRegular: false, compactPath: wide.compactPath, splitSelection: wide.splitSelection)
        #expect(narrow.compactPath == [.settings])
        // Applying a transition twice (shell and a surviving section both see it) changes nothing more.
        let again = HCAdaptiveNavigationPolicy.transitionPlatformState(toRegular: false, compactPath: narrow.compactPath, splitSelection: narrow.splitSelection)
        #expect(again.compactPath == narrow.compactPath && again.splitSelection == narrow.splitSelection)
    }

    @Test func sectionSwitcherCoversEveryVisibleTab() {
        #expect(HCShellChromePolicy.sectionTabs == [.chat, .agents, .automations, .platform])
        #expect(HCShellChromePolicy.section(for: .workspaces) == .chat)
        for tab in HCShellChromePolicy.sectionTabs {
            #expect(HCShellChromePolicy.section(for: tab) == tab)
        }
    }

    @Test func sidebarColumnFitsCardsAndLeavesTheDetailRoom() {
        let standard = HCShellChromePolicy.sidebarColumnWidth(isiPadOnMac: false)
        let mac = HCShellChromePolicy.sidebarColumnWidth(isiPadOnMac: true)
        #expect(standard == .init(min: 260, ideal: 320, max: 400))
        #expect(mac.ideal > standard.ideal && mac.max >= mac.ideal && mac.min >= standard.min)
        // 11" iPad portrait is 834pt wide: the detail keeps at least 400pt beside the ideal column.
        #expect(834 - standard.ideal >= 400)
        // Narrower regular containers (<800pt, e.g. unfolded Duo portrait or narrow Stage Manager)
        // tighten the sidebar so detail retains comfortable width.
        let compactRegular = HCShellChromePolicy.sidebarColumnWidth(isiPadOnMac: false, containerWidth: 720)
        #expect(compactRegular == .init(min: 240, ideal: 280, max: 360))
        #expect(720 - compactRegular.ideal >= 440)
        // Containers >= 800pt (e.g. 11" iPad portrait 834pt, unfolded Duo landscape 810pt) use standard column.
        #expect(HCShellChromePolicy.sidebarColumnWidth(isiPadOnMac: false, containerWidth: 834) == standard)
        for width in [compactRegular, standard, mac] { #expect(width.min <= width.ideal && width.ideal <= width.max) }
    }

    @Test func compactTitleKeepsClearOfTheBarButtons() {
        // iPhone bar: 44pt avatar + three 44pt buttons around a centred title on a 375pt screen.
        #expect(HCShellChromePolicy.compactScopeTitleMaxWidth <= 375 - 4 * 44 - 32)
    }

    @Test func containerDecidesTheSidebarLayoutNotTheIdiomOrSizeClass() {
        // Split view (iPad full/split, unfolded Duo, regular-width window): sidebar layout + detail column.
        #expect(HCShellChromePolicy.isSidebarColumn(inCompactStack: false))
        #expect(HCShellChromePolicy.hasDetailColumn(inCompactStack: false))
        // Compact stack (iPhone portrait, folded Duo, iPad Slide Over / 1/3): neither.
        #expect(!HCShellChromePolicy.isSidebarColumn(inCompactStack: true))
        #expect(!HCShellChromePolicy.hasDetailColumn(inCompactStack: true))
    }

    @Test func sectionButtonsMeetTheTouchTarget() {
        #expect(HCShellChromePolicy.sectionButtonMinHeight(isiPadOnMac: false) >= 44)
        #expect(HCShellChromePolicy.sectionButtonMinHeight(isiPadOnMac: true) == 32)
    }

    @Test func rememberedAgentFallsBackWhenItIsGone() {
        #expect(HCShellChromePolicy.resolvedAgentSelection(remembered: "b", available: ["a", "b"]) == "b")
        #expect(HCShellChromePolicy.resolvedAgentSelection(remembered: "gone", available: ["a", "b"]) == "a")
        #expect(HCShellChromePolicy.resolvedAgentSelection(remembered: nil, available: ["a"]) == "a")
        #expect(HCShellChromePolicy.resolvedAgentSelection(remembered: "a", available: []) == nil)
    }

    /// Review: the section shell mounts only the selected section, so the agents / automations
    /// selections and the list's grouping are stored in `SceneSession` (this checks the storage and
    /// its reset on rebind; the remount itself is covered by HappyClawRegularChromeUITests).
    @MainActor
    @Test func sectionSelectionsAreStoredInTheSceneAndResetOnRebind() throws {
        let suite = "io.happyclaw.tests.shell-chrome.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let env = AppEnvironment(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let scene = env.makeSceneSession(isMainWindow: true)
        defer { scene.disconnect() }
        scene.agentsSelectedProfileId = "profile-1"
        scene.automationsSegment = 1
        scene.automationsWorkItemFilter = .needsMe
        scene.automationsWorkspaceJid = "web:home"
        scene.conversationListGroupedByWorkspace = true
        scene.chatSplitVisibility = .detailOnly
        scene.selectedTab = .platform
        scene.selectedTab = .agents
        #expect(scene.agentsSelectedProfileId == "profile-1", "切换分区不丢选择")
        #expect(scene.automationsSegment == 1 && scene.automationsWorkItemFilter == .needsMe)
        #expect(scene.conversationListGroupedByWorkspace, "对话列表的分组开关也跨分区保留")
        scene.rebind(to: nil)
        #expect(scene.agentsSelectedProfileId == nil)
        #expect(scene.automationsSegment == 0 && scene.automationsWorkItemFilter == .all && scene.automationsWorkspaceJid == nil)
        #expect(!scene.conversationListGroupedByWorkspace)
        #expect(scene.chatSplitVisibility == .automatic)
    }

    /// Review: every section switch rebuilt the conversation list and dropped its filter, search,
    /// loaded screens and expanded groups. The window keeps the feed model; a rebuilt list that
    /// appears before the old one disappears keeps observation running.
    @MainActor
    @Test func conversationListFeedSurvivesARemount() throws {
        let suite = "io.happyclaw.tests.shell-chrome-feed.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let env = AppEnvironment(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let scene = env.makeSceneSession(isMainWindow: true)
        defer { scene.disconnect() }
        let store = scene.store
        let first = SessionsListContentView.feedModel(store: store, scene: scene)
        first.statusFilter = .waiting
        first.query = "设计"
        let again = SessionsListContentView.feedModel(store: store, scene: scene)
        #expect(again === first, "重建列表复用同一个 feed")
        #expect(again.statusFilter == .waiting && again.query == "设计")

        let oldList = UUID(), newList = UUID()
        first.beginObserving(oldList)
        first.beginObserving(newList) // the rebuilt list appears first
        first.endObserving(oldList)   // then the old one disappears
        #expect(first.isObserving, "新列表还在，观察不能停")
        first.endObserving(newList)
        #expect(!first.isObserving)

        first.beginObserving(oldList)
        scene.rebind(to: nil)
        #expect(!first.isObserving, "换账号时丢弃的 feed 不再观察，也不留着旧视图的 token")
        #expect(scene.conversationFeedModel == nil)
        #expect(SessionsListContentView.feedModel(store: store, scene: scene) !== first)
    }
}
